"""Business rules for laptops: the status flow and the acquisition gate.

Pure functions. The service layer calls these before writing anything, so a
rule broken here is a write that never happens.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from decimal import Decimal
from typing import Any

from catalog.enums import LaptopStatus, UserRole

S = LaptopStatus

#: Every allowed move. Anything not listed is refused.
ALLOWED_TRANSITIONS: dict[LaptopStatus, frozenset[LaptopStatus]] = {
    S.SOURCED: frozenset({S.QUOTED, S.REJECTED}),
    S.QUOTED: frozenset({S.APPROVED, S.REJECTED}),
    S.APPROVED: frozenset({S.PURCHASED, S.REJECTED}),
    S.PURCHASED: frozenset({S.RECEIVED}),
    S.RECEIVED: frozenset({S.INSPECTION}),
    S.INSPECTION: frozenset({S.REPAIR, S.SANITIZATION, S.QUALITY_CONTROL}),
    S.REPAIR: frozenset({S.INSPECTION, S.SANITIZATION, S.QUALITY_CONTROL}),
    S.SANITIZATION: frozenset({S.INSPECTION, S.QUALITY_CONTROL}),
    S.QUALITY_CONTROL: frozenset({S.READY_FOR_SALE, S.REPAIR}),
    S.READY_FOR_SALE: frozenset({S.LISTED}),
    S.LISTED: frozenset({S.RESERVED, S.READY_FOR_SALE}),
    S.RESERVED: frozenset({S.SOLD, S.LISTED}),
    S.SOLD: frozenset({S.DISPATCHED}),
    S.DISPATCHED: frozenset({S.RETURNED}),
    S.RETURNED: frozenset({S.INSPECTION}),
    S.REJECTED: frozenset(),
}

#: Statuses in which the laptop is the business's stock (capital is tied up).
IN_STOCK: frozenset[LaptopStatus] = frozenset(
    {
        S.PURCHASED,
        S.RECEIVED,
        S.INSPECTION,
        S.REPAIR,
        S.SANITIZATION,
        S.QUALITY_CONTROL,
        S.READY_FOR_SALE,
        S.LISTED,
        S.RESERVED,
        S.RETURNED,
    }
)

#: Moves only the owner may make.
OWNER_ONLY: frozenset[tuple[LaptopStatus, LaptopStatus]] = frozenset(
    {
        (S.APPROVED, S.PURCHASED),
        (S.QUALITY_CONTROL, S.READY_FOR_SALE),
        (S.RESERVED, S.SOLD),
    }
)


class TransitionRefused(ValueError):
    """A status change broke a rule. Nothing was written."""


@dataclass(frozen=True)
class InspectionFacts:
    """What the latest LaptopCheck import says, as far as the rules care."""

    sale_ready: bool
    simulated: bool
    sanitization_covered: bool


def check_transition(
    current: LaptopStatus | None,
    target: LaptopStatus,
    *,
    role: UserRole,
    has_acquisition: bool,
    latest_inspection: InspectionFacts | None,
) -> None:
    """Raise TransitionRefused if the move is not allowed. Returns None if it is."""
    if current is None:
        if target is not S.SOURCED:
            raise TransitionRefused("a new laptop always starts as SOURCED")
        return
    if target not in ALLOWED_TRANSITIONS[current]:
        raise TransitionRefused(f"{current} cannot move to {target}")
    if (current, target) in OWNER_ONLY and role is not UserRole.OWNER:
        raise TransitionRefused(f"only the owner can move {current} to {target}")
    if target is S.APPROVED:
        # APPROVED is reached only through the acquisition gate, never directly.
        raise TransitionRefused("use the acquisition approval, which runs every check")
    if target is S.PURCHASED and not has_acquisition:
        raise TransitionRefused("no approved acquisition recorded for this laptop")
    if target is S.READY_FOR_SALE:
        if latest_inspection is None:
            raise TransitionRefused("no LaptopCheck inspection imported")
        if latest_inspection.simulated:
            raise TransitionRefused("the latest inspection is simulated data")
        if not latest_inspection.sanitization_covered:
            raise TransitionRefused("drive sanitization is not verified for every drive")
        if not latest_inspection.sale_ready:
            raise TransitionRefused("the latest inspection still has blockers or repairs")


@dataclass
class AcquisitionRequest:
    agreed_price: Decimal
    ownership_doc_ref: str
    serial_verified: bool
    locks_checked: bool
    locks_clear: bool
    evidence_refs: list[str]
    available_cash: Decimal
    price_override_reason: str | None = None


@dataclass
class GateOutcome:
    approved: bool
    failed: list[str] = field(default_factory=list)
    checks: dict[str, Any] = field(default_factory=dict)


def evaluate_acquisition(
    request: AcquisitionRequest,
    *,
    max_buy_price: Decimal | None,
    min_cash_reserve: Decimal,
    role: UserRole,
) -> GateOutcome:
    """Every condition from the build brief; all must pass.

    A price above the engine's maximum (or with no maximum at all) can pass
    only with a written override reason from the owner, and the reason is
    stored with the approval.
    """
    failed: list[str] = []
    checks: dict[str, Any] = {}

    def check(name: str, ok: bool, message: str) -> None:
        checks[name] = ok
        if not ok:
            failed.append(message)

    check(
        "owner_role", role is UserRole.OWNER, "only the owner can approve an acquisition"
    )
    check(
        "ownership_document",
        len(request.ownership_doc_ref.strip()) >= 3,
        "ownership document (invoice or handover sheet) reference is missing",
    )
    check(
        "serial_verified",
        request.serial_verified,
        "serial number not verified against the device",
    )
    check(
        "locks_checked",
        request.locks_checked,
        "BIOS, MDM/Autopilot and Absolute locks not checked",
    )
    check(
        "locks_clear",
        request.locks_clear,
        "the device has an unresolved organisational or firmware lock",
    )
    check(
        "inspection_evidence",
        any(ref.strip() for ref in request.evidence_refs),
        "no inspection evidence (photos, LaptopCheck report) recorded",
    )
    remaining = request.available_cash - request.agreed_price
    check(
        "cash_reserve",
        remaining >= min_cash_reserve,
        f"buying leaves Rs {remaining} cash, below the Rs {min_cash_reserve} reserve",
    )
    override = (request.price_override_reason or "").strip()
    within = max_buy_price is not None and request.agreed_price <= max_buy_price
    checks["price_within_max"] = within
    if not within:
        if len(override) >= 10 and role is UserRole.OWNER:
            checks["price_override"] = True
        else:
            failed.append(
                "price is above the engine's maximum (or no maximum exists); "
                "an owner override with a written reason is required"
            )
    return GateOutcome(approved=not failed, failed=failed, checks=checks)
