"""Laptop business service: every write goes to its table and the audit ledger together.

Each public method that changes something runs in one transaction: the row and
its ledger event commit together or not at all. Rules live in ``rules``,
pricing in ``pricing``; this module only orchestrates and persists.
"""

from __future__ import annotations

import csv
import io
import uuid
from dataclasses import asdict
from datetime import UTC, datetime
from decimal import Decimal
from typing import Any

from sqlalchemy import Connection, Engine, func, insert, literal_column, select, update
from sqlalchemy.exc import IntegrityError

from catalog.enums import (
    EventType,
    LaptopCostKind,
    LaptopStatus,
    LeadActivityKind,
    LeadKind,
    LeadStage,
    PriceObservationKind,
    UserRole,
)
from catalog.schemas import AuditEvent
from database.tables import (
    app_user,
    crm_activity,
    crm_lead,
    laptop_acquisition,
    laptop_cost,
    laptop_inspection,
    laptop_status_transition,
    laptop_unit,
    price_observation,
)
from econ.money import ZERO, money, rupees
from laptops import auth, crm, intake, pricing, rules
from ledger.events import EventRepository


class LaptopServiceError(ValueError):
    """A request broke a rule. The message is safe to show the user."""


class NotFound(LaptopServiceError):
    pass


def _now() -> datetime:
    return datetime.now(UTC)


# Ordering note: "latest" means latest inserted. Rows here are append-only, so
# SQLite's rowid is a total insertion order; timestamps can tie on coarse clocks.


def _actor(principal: auth.Principal) -> str:
    return f"HUMAN:{principal.username}"


class LaptopService:
    def __init__(
        self,
        engine: Engine,
        *,
        policy: pricing.PricingPolicy | None = None,
        throttle: auth.LoginThrottle | None = None,
        password_iterations: int | None = None,
    ) -> None:
        self.engine = engine
        self.policy = policy
        self.events = EventRepository(engine)
        self.throttle = throttle or auth.LoginThrottle()
        self._iterations = password_iterations

    # -- ledger -------------------------------------------------------------

    def _event(
        self,
        conn: Connection,
        event_type: EventType,
        actor: str,
        inputs: dict[str, Any],
        result: dict[str, Any],
        *,
        rule_id: str | None = None,
        calc_version: str | None = None,
    ) -> None:
        self.events.append_event(
            AuditEvent(
                event_type=event_type,
                actor=actor,
                inputs_json=_jsonable(inputs),
                result_json=_jsonable(result),
                rule_id=rule_id,
                calc_version=calc_version,
            ),
            conn=conn,
        )

    # -- users --------------------------------------------------------------

    def create_user(
        self, username: str, password: str, role: UserRole, *, actor: str = "SYSTEM"
    ) -> uuid.UUID:
        name = username.strip().lower()
        if not name.replace(".", "").replace("_", "").isalnum() or len(name) < 3:
            raise LaptopServiceError(
                "username: 3+ letters or digits (dots and underscores allowed)"
            )
        try:
            hashed = auth.hash_password(password, iterations=self._iterations)
        except ValueError as exc:
            raise LaptopServiceError(str(exc)) from exc
        user_id = uuid.uuid4()
        now = _now()
        try:
            with self.engine.begin() as conn:
                conn.execute(
                    insert(app_user).values(
                        id=user_id,
                        username=name,
                        password_hash=hashed,
                        role=str(role),
                        active=True,
                        created_at=now,
                        updated_at=now,
                    )
                )
                self._event(
                    conn,
                    EventType.USER_CREATED,
                    actor,
                    {"username": name, "role": str(role)},
                    {"user_id": str(user_id)},
                )
        except IntegrityError as exc:
            raise LaptopServiceError(f"user {name!r} already exists") from exc
        return user_id

    def login(self, username: str, password: str) -> str:
        name = username.strip().lower()
        self.throttle.check(name)
        with self.engine.connect() as conn:
            row = conn.execute(
                select(app_user).where(app_user.c.username == name)
            ).first()
        if (
            row is None
            or not row.active
            or not auth.verify_password(password, row.password_hash)
        ):
            self.throttle.fail(name)
            raise auth.AuthError("wrong username or password")
        self.throttle.succeed(name)
        return auth.issue_token(auth.Principal(username=name, role=UserRole(row.role)))

    def principal_for(self, token: str) -> auth.Principal:
        principal = auth.read_token(token)
        with self.engine.connect() as conn:
            row = conn.execute(
                select(app_user.c.active, app_user.c.role).where(
                    app_user.c.username == principal.username
                )
            ).first()
        if row is None or not row.active:
            raise auth.AuthError("account disabled")
        return auth.Principal(username=principal.username, role=UserRole(row.role))

    def set_user_active(self, username: str, active: bool) -> None:
        with self.engine.begin() as conn:
            conn.execute(
                update(app_user)
                .where(app_user.c.username == username.lower())
                .values(active=active, updated_at=_now())
            )

    # -- units and status -----------------------------------------------------

    def _unit_row(self, conn: Connection, unit_id: uuid.UUID) -> Any:
        row = conn.execute(select(laptop_unit).where(laptop_unit.c.id == unit_id)).first()
        if row is None:
            raise NotFound("no such laptop")
        return row

    def _status(self, conn: Connection, unit_id: uuid.UUID) -> LaptopStatus | None:
        value = conn.execute(
            select(laptop_status_transition.c.to_status)
            .where(laptop_status_transition.c.unit_id == unit_id)
            .order_by(literal_column("laptop_status_transition.rowid").desc())
            .limit(1)
        ).scalar()
        return None if value is None else LaptopStatus(value)

    def _latest_inspection(self, conn: Connection, unit_id: uuid.UUID) -> Any:
        return conn.execute(
            select(laptop_inspection)
            .where(laptop_inspection.c.unit_id == unit_id)
            .order_by(literal_column("laptop_inspection.rowid").desc())
            .limit(1)
        ).first()

    def _has_acquisition(self, conn: Connection, unit_id: uuid.UUID) -> bool:
        return (
            conn.execute(
                select(laptop_acquisition.c.id).where(
                    laptop_acquisition.c.unit_id == unit_id
                )
            ).first()
            is not None
        )

    def _write_transition(
        self,
        conn: Connection,
        unit_id: uuid.UUID,
        frm: LaptopStatus | None,
        to: LaptopStatus,
        *,
        reason: str,
        actor: str,
    ) -> None:
        conn.execute(
            insert(laptop_status_transition).values(
                id=uuid.uuid4(),
                unit_id=unit_id,
                from_status=None if frm is None else str(frm),
                to_status=str(to),
                reason=reason,
                actor=actor,
                at=_now(),
            )
        )
        self._event(
            conn,
            EventType.LAPTOP_STATUS_CHANGED,
            actor,
            {
                "unit_id": str(unit_id),
                "from": None if frm is None else str(frm),
                "to": str(to),
                "reason": reason,
            },
            {"status": str(to)},
        )

    def register_unit(
        self,
        serial: str,
        manufacturer: str,
        model: str,
        principal: auth.Principal,
        *,
        source_lead_id: uuid.UUID | None = None,
    ) -> uuid.UUID:
        normalised = intake.normalise_serial(serial)
        if len(normalised) < 4:
            raise LaptopServiceError("serial number is required")
        if not manufacturer.strip() or not model.strip():
            raise LaptopServiceError("manufacturer and model are required")
        unit_id = uuid.uuid4()
        actor = _actor(principal)
        try:
            with self.engine.begin() as conn:
                conn.execute(
                    insert(laptop_unit).values(
                        id=unit_id,
                        serial=normalised,
                        manufacturer=manufacturer.strip(),
                        model=model.strip(),
                        source_lead_id=source_lead_id,
                        created_by=actor,
                        created_at=_now(),
                    )
                )
                self._event(
                    conn,
                    EventType.LAPTOP_UNIT_REGISTERED,
                    actor,
                    {"serial": normalised, "manufacturer": manufacturer, "model": model},
                    {"unit_id": str(unit_id)},
                )
                self._write_transition(
                    conn,
                    unit_id,
                    None,
                    LaptopStatus.SOURCED,
                    reason="registered",
                    actor=actor,
                )
        except IntegrityError as exc:
            raise LaptopServiceError(
                f"a laptop with serial {normalised} is already registered"
            ) from exc
        return unit_id

    def transition(
        self,
        unit_id: uuid.UUID,
        target: LaptopStatus,
        reason: str,
        principal: auth.Principal,
    ) -> LaptopStatus:
        if len(reason.strip()) < 3:
            raise LaptopServiceError("a reason is required for every status change")
        actor = _actor(principal)
        with self.engine.begin() as conn:
            self._unit_row(conn, unit_id)
            current = self._status(conn, unit_id)
            latest = self._latest_inspection(conn, unit_id)
            facts = (
                None
                if latest is None
                else rules.InspectionFacts(
                    latest.sale_ready, latest.simulated, latest.sanitization_covered
                )
            )
            try:
                rules.check_transition(
                    current,
                    target,
                    role=principal.role,
                    has_acquisition=self._has_acquisition(conn, unit_id),
                    latest_inspection=facts,
                )
            except rules.TransitionRefused as exc:
                raise LaptopServiceError(str(exc)) from exc
            self._write_transition(
                conn, unit_id, current, target, reason=reason.strip(), actor=actor
            )
        return target

    # -- inspections ----------------------------------------------------------

    def import_inspection(
        self,
        unit_id: uuid.UUID,
        raw: str | bytes,
        principal: auth.Principal,
        *,
        allow_simulated: bool = False,
    ) -> dict[str, Any]:
        try:
            summary = intake.parse_report(raw)
        except intake.ReportRejected as exc:
            raise LaptopServiceError(str(exc)) from exc
        if summary.simulated and not allow_simulated:
            raise LaptopServiceError(
                "simulated LaptopCheck data cannot be attached to real stock"
            )
        actor = _actor(principal)
        try:
            with self.engine.begin() as conn:
                unit = self._unit_row(conn, unit_id)
                if summary.serial != unit.serial:
                    raise LaptopServiceError(
                        f"report serial {summary.serial} does not match this laptop ({unit.serial})"
                    )
                conn.execute(
                    insert(laptop_inspection).values(
                        id=uuid.uuid4(),
                        unit_id=unit_id,
                        tool="LaptopCheck",
                        tool_version=summary.tool_version,
                        report_sha256=summary.report_sha256,
                        simulated=summary.simulated,
                        cpu=summary.cpu,
                        cpu_generation=summary.cpu_generation,
                        ram_gb=summary.ram_gb,
                        storage_summary=summary.storage_summary,
                        battery_health_pct=summary.battery_health_pct,
                        cosmetic_grade=summary.cosmetic_grade,
                        overall_grade=summary.overall_grade,
                        check_status=summary.check_status,
                        sale_ready=summary.sale_ready,
                        sanitization_covered=summary.sanitization_covered,
                        blockers=summary.blockers,
                        repairs=summary.repairs,
                        report=summary.report,
                        inspected_at=summary.inspected_at,
                        imported_by=actor,
                        imported_at=_now(),
                    )
                )
                result = {k: v for k, v in asdict(summary).items() if k != "report"}
                self._event(
                    conn,
                    EventType.LAPTOP_INSPECTION_IMPORTED,
                    actor,
                    {"unit_id": str(unit_id), "report_sha256": summary.report_sha256},
                    result,
                )
        except IntegrityError as exc:
            raise LaptopServiceError(
                "this exact report has already been imported"
            ) from exc
        return {k: v for k, v in asdict(summary).items() if k != "report"}

    # -- costs ----------------------------------------------------------------

    def record_cost(
        self,
        unit_id: uuid.UUID,
        kind: LaptopCostKind,
        amount: Decimal,
        note: str,
        principal: auth.Principal,
    ) -> None:
        value = money(str(amount))
        if value <= ZERO:
            raise LaptopServiceError("cost must be positive")
        if len(note.strip()) < 3:
            raise LaptopServiceError("describe the cost")
        actor = _actor(principal)
        with self.engine.begin() as conn:
            self._unit_row(conn, unit_id)
            conn.execute(
                insert(laptop_cost).values(
                    id=uuid.uuid4(),
                    unit_id=unit_id,
                    kind=str(kind),
                    amount=value,
                    note=note.strip(),
                    recorded_by=actor,
                    recorded_at=_now(),
                )
            )
            self._event(
                conn,
                EventType.LAPTOP_COST_RECORDED,
                actor,
                {"unit_id": str(unit_id), "kind": str(kind), "amount": str(value)},
                {},
            )

    # -- prices and quotes ------------------------------------------------------

    def record_observation(
        self,
        *,
        manufacturer: str,
        model_family: str,
        cpu_generation: int | None,
        ram_gb: int,
        storage_gb: int,
        grade: str | None,
        price: Decimal,
        kind: PriceObservationKind,
        source_ref: str,
        observed_at: datetime,
        principal: auth.Principal,
    ) -> uuid.UUID:
        value = money(str(price))
        if value <= ZERO:
            raise LaptopServiceError("price must be positive")
        if len(source_ref.strip()) < 5:
            raise LaptopServiceError("source is required: a URL, or dealer name and date")
        if grade is not None and grade not in ("A", "B", "C"):
            raise LaptopServiceError("grade must be A, B or C")
        if observed_at > _now():
            raise LaptopServiceError("observation date is in the future")
        obs_id = uuid.uuid4()
        actor = _actor(principal)
        with self.engine.begin() as conn:
            conn.execute(
                insert(price_observation).values(
                    id=obs_id,
                    manufacturer=manufacturer.strip().upper(),
                    model_family=pricing.normalise_family(model_family),
                    cpu_generation=cpu_generation,
                    ram_gb=ram_gb,
                    storage_gb=storage_gb,
                    grade=grade,
                    price=value,
                    kind=str(kind),
                    source_ref=source_ref.strip(),
                    observed_at=observed_at,
                    recorded_by=actor,
                    recorded_at=_now(),
                )
            )
            self._event(
                conn,
                EventType.PRICE_OBSERVATION_RECORDED,
                actor,
                {
                    "model_family": model_family,
                    "price": str(value),
                    "kind": str(kind),
                    "source_ref": source_ref,
                },
                {"observation_id": str(obs_id)},
            )
        return obs_id

    def import_observations_csv(
        self, text: str, principal: auth.Principal
    ) -> dict[str, Any]:
        """Bulk-record price observations. Each row is validated like a single entry.

        Columns: manufacturer, model_family, cpu_generation, ram_gb, storage_gb,
        grade, price, kind, source_ref, observed_at (YYYY-MM-DD). Rows that fail
        are reported with their line number; valid rows are recorded.
        """
        reader = csv.DictReader(io.StringIO(text.lstrip("\ufeff")))
        required = {
            "manufacturer",
            "model_family",
            "ram_gb",
            "storage_gb",
            "price",
            "kind",
            "source_ref",
            "observed_at",
        }
        headers = {(h or "").strip().lower() for h in (reader.fieldnames or [])}
        missing = required - headers
        if missing:
            return {
                "created": 0,
                "errors": [f"missing column(s): {', '.join(sorted(missing))}"],
            }
        created, errors = 0, []
        for line_no, raw in enumerate(reader, start=2):
            row = {(k or "").strip().lower(): (v or "").strip() for k, v in raw.items()}
            try:
                observed = datetime.fromisoformat(row["observed_at"])
                if observed.tzinfo is None:
                    observed = observed.replace(tzinfo=UTC)
                self.record_observation(
                    manufacturer=row["manufacturer"],
                    model_family=row["model_family"],
                    cpu_generation=int(row["cpu_generation"])
                    if row.get("cpu_generation")
                    else None,
                    ram_gb=int(row["ram_gb"]),
                    storage_gb=int(row["storage_gb"]),
                    grade=row.get("grade") or None,
                    price=Decimal(row["price"].replace(",", "")),
                    kind=PriceObservationKind(row["kind"].upper()),
                    source_ref=row["source_ref"],
                    observed_at=observed,
                    principal=principal,
                )
                created += 1
            except (ValueError, ArithmeticError, LaptopServiceError) as exc:
                errors.append(f"line {line_no}: {exc}")
        return {"created": created, "errors": errors}

    def observations(self) -> list[pricing.Observation]:
        with self.engine.connect() as conn:
            rows = conn.execute(select(price_observation)).all()
        return [
            pricing.Observation(
                id=str(r.id),
                manufacturer=r.manufacturer,
                model_family=r.model_family,
                cpu_generation=r.cpu_generation,
                ram_gb=r.ram_gb,
                storage_gb=r.storage_gb,
                grade=r.grade,
                price=r.price,
                kind=PriceObservationKind(r.kind),
                observed_at=r.observed_at,
            )
            for r in rows
        ]

    def _require_policy(self) -> pricing.PricingPolicy:
        if self.policy is None:
            raise LaptopServiceError(
                "no pricing policy loaded; fill in data/laptops/pricing_policy.yaml"
            )
        return self.policy

    def quote(self, target: pricing.TargetSpec) -> pricing.PriceQuote:
        return pricing.quote(
            target, self.observations(), self._require_policy(), as_of=_now()
        )

    # -- acquisition gate -------------------------------------------------------

    def approve_acquisition(
        self,
        unit_id: uuid.UUID,
        request: rules.AcquisitionRequest,
        target: pricing.TargetSpec,
        principal: auth.Principal,
        *,
        lead_id: uuid.UUID | None = None,
    ) -> dict[str, Any]:
        policy = self._require_policy()
        price_quote = self.quote(target)
        outcome = rules.evaluate_acquisition(
            request,
            max_buy_price=price_quote.max_buy_price,
            min_cash_reserve=policy.min_cash_reserve,
            role=principal.role,
        )
        actor = _actor(principal)
        inputs = {
            "unit_id": str(unit_id),
            "agreed_price": str(request.agreed_price),
            "ownership_doc_ref": request.ownership_doc_ref,
            "evidence_refs": request.evidence_refs,
            "available_cash": str(request.available_cash),
        }
        with self.engine.begin() as conn:
            self._unit_row(conn, unit_id)
            current = self._status(conn, unit_id)
            if current is not LaptopStatus.QUOTED:
                raise LaptopServiceError(
                    f"laptop must be QUOTED to approve acquisition (it is {current})"
                )
            if not outcome.approved:
                self._event(
                    conn,
                    EventType.LAPTOP_ACQUISITION_REFUSED,
                    actor,
                    inputs,
                    {
                        "failed": outcome.failed,
                        "checks": outcome.checks,
                        "quote": price_quote.as_dict(),
                    },
                    rule_id="laptop-acquisition-gate",
                    calc_version=pricing.CALC_VERSION,
                )
            else:
                conn.execute(
                    insert(laptop_acquisition).values(
                        id=uuid.uuid4(),
                        unit_id=unit_id,
                        lead_id=lead_id,
                        agreed_price=money(str(request.agreed_price)),
                        max_price=price_quote.max_buy_price,
                        ownership_doc_ref=request.ownership_doc_ref.strip(),
                        checks={
                            "checks": outcome.checks,
                            "quote": price_quote.as_dict(),
                            "evidence_refs": request.evidence_refs,
                        },
                        price_override_reason=(request.price_override_reason or None),
                        approved_by=actor,
                        approved_at=_now(),
                    )
                )
                self._event(
                    conn,
                    EventType.LAPTOP_ACQUISITION_APPROVED,
                    actor,
                    inputs,
                    {"checks": outcome.checks, "quote": price_quote.as_dict()},
                    rule_id="laptop-acquisition-gate",
                    calc_version=pricing.CALC_VERSION,
                )
                self._write_transition(
                    conn,
                    unit_id,
                    current,
                    LaptopStatus.APPROVED,
                    reason="acquisition gate passed",
                    actor=actor,
                )
        return {
            "approved": outcome.approved,
            "failed": outcome.failed,
            "checks": outcome.checks,
            "quote": price_quote.as_dict(),
        }

    # -- read models ---------------------------------------------------------

    def unit_view(self, unit_id: uuid.UUID) -> dict[str, Any]:
        with self.engine.connect() as conn:
            unit = self._unit_row(conn, unit_id)
            history = conn.execute(
                select(laptop_status_transition)
                .where(laptop_status_transition.c.unit_id == unit_id)
                .order_by(literal_column("laptop_status_transition.rowid"))
            ).all()
            latest = self._latest_inspection(conn, unit_id)
            acq = conn.execute(
                select(laptop_acquisition).where(laptop_acquisition.c.unit_id == unit_id)
            ).first()
            costs = conn.execute(
                select(laptop_cost).where(laptop_cost.c.unit_id == unit_id)
            ).all()
        cost_total = sum((c.amount for c in costs), ZERO)
        capital = cost_total + (acq.agreed_price if acq else ZERO)
        return {
            "id": str(unit.id),
            "serial": unit.serial,
            "manufacturer": unit.manufacturer,
            "model": unit.model,
            "status": history[-1].to_status if history else None,
            # The moves the rules allow from here, so screens never offer an
            # impossible one. APPROVED is reached only through the acquisition gate.
            "allowed_next": sorted(
                str(s)
                for s in rules.ALLOWED_TRANSITIONS.get(
                    LaptopStatus(history[-1].to_status), frozenset()
                )
                if s is not LaptopStatus.APPROVED
            )
            if history
            else [],
            "history": [
                {
                    "from": h.from_status,
                    "to": h.to_status,
                    "reason": h.reason,
                    "actor": h.actor,
                    "at": h.at.isoformat(),
                }
                for h in history
            ],
            "inspection": None
            if latest is None
            else {
                "check_status": latest.check_status,
                "sale_ready": latest.sale_ready,
                "simulated": latest.simulated,
                "overall_grade": latest.overall_grade,
                "battery_health_pct": None
                if latest.battery_health_pct is None
                else str(latest.battery_health_pct),
                "cpu": latest.cpu,
                "ram_gb": latest.ram_gb,
                "storage": latest.storage_summary,
                "blockers": latest.blockers,
                "repairs": latest.repairs,
                "sanitization_covered": latest.sanitization_covered,
            },
            "acquisition": None
            if acq is None
            else {
                "agreed_price": str(rupees(acq.agreed_price)),
                "max_price": None
                if acq.max_price is None
                else str(rupees(acq.max_price)),
                "approved_by": acq.approved_by,
                "override": acq.price_override_reason,
            },
            "costs": [
                {"kind": c.kind, "amount": str(rupees(c.amount)), "note": c.note}
                for c in costs
            ],
            "capital_invested": str(rupees(capital)),
        }

    def list_units(self, status: LaptopStatus | None = None) -> list[dict[str, Any]]:
        with self.engine.connect() as conn:
            ids = [
                r.id
                for r in conn.execute(
                    select(laptop_unit.c.id).order_by(laptop_unit.c.created_at)
                ).all()
            ]
        views = [self.unit_view(i) for i in ids]
        if status is not None:
            views = [v for v in views if v["status"] == str(status)]
        return views

    def summary(self) -> dict[str, Any]:
        units = self.list_units()
        by_status: dict[str, int] = {}
        capital = ZERO
        for view in units:
            by_status[view["status"]] = by_status.get(view["status"], 0) + 1
            if view["status"] and LaptopStatus(view["status"]) in rules.IN_STOCK:
                capital += money(view["capital_invested"])
        with self.engine.connect() as conn:
            observations = (
                conn.execute(select(func.count()).select_from(price_observation)).scalar()
                or 0
            )
        leads = self.list_leads()
        stages: dict[str, int] = {}
        for lead in leads:
            stages[lead["stage"]] = stages.get(lead["stage"], 0) + 1
        return {
            "units_total": len(units),
            "units_by_status": by_status,
            "capital_in_stock": str(rupees(capital)),
            "price_observations": observations,
            "leads_total": len(leads),
            "leads_by_stage": stages,
            "pricing_policy_loaded": self.policy is not None,
        }

    # -- CRM -------------------------------------------------------------------

    def create_lead(
        self, lead: crm.LeadInput, kind: LeadKind, principal: auth.Principal
    ) -> uuid.UUID:
        try:
            lead.validate()
            key = lead.key
        except ValueError as exc:
            raise LaptopServiceError(str(exc)) from exc
        lead_id = uuid.uuid4()
        actor = _actor(principal)
        try:
            with self.engine.begin() as conn:
                conn.execute(
                    insert(crm_lead).values(
                        id=lead_id,
                        kind=str(kind),
                        company=lead.company.strip(),
                        dedupe_key=key,
                        website=lead.website,
                        city=lead.city,
                        category=lead.category,
                        contact_name=lead.contact_name,
                        designation=lead.designation,
                        email=lead.email,
                        phone=lead.phone,
                        source=lead.source.strip(),
                        created_by=actor,
                        created_at=_now(),
                    )
                )
                conn.execute(
                    insert(crm_activity).values(
                        id=uuid.uuid4(),
                        lead_id=lead_id,
                        kind=str(LeadActivityKind.STAGE_CHANGED),
                        stage=str(LeadStage.NEW),
                        body={},
                        actor=actor,
                        at=_now(),
                    )
                )
                self._event(
                    conn,
                    EventType.CRM_LEAD_CREATED,
                    actor,
                    {"company": lead.company, "kind": str(kind), "source": lead.source},
                    {"lead_id": str(lead_id), "dedupe_key": key},
                )
        except IntegrityError as exc:
            raise LaptopServiceError(f"duplicate lead ({key})") from exc
        return lead_id

    def import_leads_csv(
        self, text: str, kind: LeadKind, principal: auth.Principal
    ) -> dict[str, Any]:
        parsed = crm.parse_leads_csv(text)
        created, duplicates = 0, []
        for lead in parsed.rows:
            try:
                self.create_lead(lead, kind, principal)
                created += 1
            except LaptopServiceError as exc:
                if str(exc).startswith("duplicate"):
                    duplicates.append(lead.company)
                else:
                    parsed.errors.append(f"{lead.company}: {exc}")
        return {"created": created, "duplicates": duplicates, "errors": parsed.errors}

    def _lead_stage(self, conn: Connection, lead_id: uuid.UUID) -> LeadStage:
        value = conn.execute(
            select(crm_activity.c.stage)
            .where(crm_activity.c.lead_id == lead_id, crm_activity.c.stage.is_not(None))
            .order_by(literal_column("crm_activity.rowid").desc())
            .limit(1)
        ).scalar()
        return LeadStage(value) if value else LeadStage.NEW

    def add_activity(
        self,
        lead_id: uuid.UUID,
        kind: LeadActivityKind,
        principal: auth.Principal,
        *,
        stage: LeadStage | None = None,
        body: dict[str, Any] | None = None,
        due_at: datetime | None = None,
    ) -> None:
        payload = body or {}
        actor = _actor(principal)
        with self.engine.begin() as conn:
            if (
                conn.execute(
                    select(crm_lead.c.id).where(crm_lead.c.id == lead_id)
                ).first()
                is None
            ):
                raise NotFound("no such lead")
            current = self._lead_stage(conn, lead_id)
            if kind is LeadActivityKind.STAGE_CHANGED and stage is None:
                raise LaptopServiceError("a stage change needs the new stage")
            if (
                kind
                in (LeadActivityKind.OUTREACH_DRAFTED, LeadActivityKind.OUTREACH_APPROVED)
                and current is LeadStage.DO_NOT_CONTACT
            ):
                raise LaptopServiceError("this lead asked not to be contacted")
            if kind is LeadActivityKind.OUTREACH_DRAFTED and not (
                payload.get("subject") and payload.get("text")
            ):
                raise LaptopServiceError("an outreach draft needs a subject and text")
            if kind is LeadActivityKind.OUTREACH_APPROVED:
                if principal.role is not UserRole.OWNER:
                    raise LaptopServiceError("only the owner can approve outreach")
                drafted = conn.execute(
                    select(crm_activity.c.id).where(
                        crm_activity.c.lead_id == lead_id,
                        crm_activity.c.kind == str(LeadActivityKind.OUTREACH_DRAFTED),
                    )
                ).first()
                if drafted is None:
                    raise LaptopServiceError("there is no outreach draft to approve")
            if kind is LeadActivityKind.FOLLOW_UP_SCHEDULED and due_at is None:
                raise LaptopServiceError("a follow-up needs a due date")
            conn.execute(
                insert(crm_activity).values(
                    id=uuid.uuid4(),
                    lead_id=lead_id,
                    kind=str(kind),
                    stage=None if stage is None else str(stage),
                    body=payload,
                    due_at=due_at,
                    actor=actor,
                    at=_now(),
                )
            )
            self._event(
                conn,
                EventType.CRM_ACTIVITY_RECORDED,
                actor,
                {
                    "lead_id": str(lead_id),
                    "kind": str(kind),
                    "stage": None if stage is None else str(stage),
                },
                {},
            )

    def list_leads(self, kind: LeadKind | None = None) -> list[dict[str, Any]]:
        with self.engine.connect() as conn:
            query = select(crm_lead).order_by(crm_lead.c.created_at)
            if kind is not None:
                query = query.where(crm_lead.c.kind == str(kind))
            leads = conn.execute(query).all()
            out = []
            for lead in leads:
                follow = conn.execute(
                    select(func.min(crm_activity.c.due_at)).where(
                        crm_activity.c.lead_id == lead.id,
                        crm_activity.c.kind == str(LeadActivityKind.FOLLOW_UP_SCHEDULED),
                        crm_activity.c.due_at >= _now(),
                    )
                ).scalar()
                out.append(
                    {
                        "id": str(lead.id),
                        "kind": lead.kind,
                        "company": lead.company,
                        "city": lead.city,
                        "category": lead.category,
                        "contact_name": lead.contact_name,
                        "email": lead.email,
                        "phone": lead.phone,
                        "source": lead.source,
                        "stage": str(self._lead_stage(conn, lead.id)),
                        "next_follow_up": None if follow is None else follow.isoformat(),
                    }
                )
        return out


def _jsonable(value: Any) -> Any:
    if isinstance(value, dict):
        return {str(k): _jsonable(v) for k, v in value.items()}
    if isinstance(value, list | tuple):
        return [_jsonable(v) for v in value]
    if isinstance(value, Decimal | uuid.UUID | datetime):
        return str(value)
    return value
