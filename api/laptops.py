"""HTTP routes for the refurbished laptop business.

Every route requires a signed login token. Owner-only actions are checked in
the service and rules, not only here. Nothing in these routes moves money: the
acquisition route records an owner's decision after every check passes; paying
the seller happens outside this system.
"""

from __future__ import annotations

import os
import threading
import uuid
from datetime import datetime
from decimal import Decimal
from pathlib import Path
from typing import Any

from fastapi import APIRouter, Depends, Header, HTTPException, Query
from pydantic import BaseModel, Field

from api.service import get_service
from catalog.enums import (
    LaptopCostKind,
    LaptopStatus,
    LeadActivityKind,
    LeadKind,
    LeadStage,
    PriceObservationKind,
)
from database.connection import create_db_engine
from database.migrations import SchemaUpgradeRequired, init_db
from laptops import auth, crm, pricing, rules
from laptops.service import LaptopService, LaptopServiceError, NotFound

POLICY_ENV = "LAPTOP_PRICING_POLICY"
DEFAULT_POLICY = Path("data/laptops/pricing_policy.yaml")

router = APIRouter(tags=["laptops"])

_lock = threading.Lock()
_services: dict[str, LaptopService] = {}


def _load_policy() -> pricing.PricingPolicy | None:
    path = Path(os.environ.get(POLICY_ENV, str(DEFAULT_POLICY)))
    if not path.exists():
        return None
    try:
        return pricing.PricingPolicy.load(path)
    except pricing.PolicyIncomplete:
        return None


def laptop_service() -> LaptopService:
    db_path = get_service().db_path
    key = str(db_path)
    with _lock:
        if key not in _services:
            engine = create_db_engine(db_path)
            try:
                init_db(engine)
            except SchemaUpgradeRequired as exc:
                raise HTTPException(status_code=503, detail=str(exc)) from exc
            _services[key] = LaptopService(engine, policy=_load_policy())
        return _services[key]


def reset_laptop_services() -> None:
    with _lock:
        _services.clear()


def current_user(
    authorization: str | None = Header(default=None),
    svc: LaptopService = Depends(laptop_service),
) -> auth.Principal:
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="login required")
    try:
        return svc.principal_for(authorization.split(" ", 1)[1].strip())
    except auth.AuthError as exc:
        raise HTTPException(status_code=401, detail=str(exc)) from exc


def _fail(exc: Exception) -> HTTPException:
    if isinstance(exc, NotFound):
        return HTTPException(status_code=404, detail=str(exc))
    return HTTPException(status_code=422, detail=str(exc))


# -- auth ------------------------------------------------------------------------


class LoginRequest(BaseModel):
    username: str
    password: str


@router.post("/api/auth/login")
def login(
    body: LoginRequest, svc: LaptopService = Depends(laptop_service)
) -> dict[str, Any]:
    try:
        token = svc.login(body.username, body.password)
    except auth.AuthError as exc:
        raise HTTPException(status_code=401, detail=str(exc)) from exc
    return {"token": token, "token_type": "bearer", "expires_in": auth.TOKEN_TTL_SECONDS}


@router.get("/api/auth/me")
def me(user: auth.Principal = Depends(current_user)) -> dict[str, Any]:
    return {"username": user.username, "role": str(user.role)}


# -- units -----------------------------------------------------------------------


class UnitCreate(BaseModel):
    serial: str
    manufacturer: str
    model: str
    source_lead_id: uuid.UUID | None = None


class TransitionRequest(BaseModel):
    to_status: LaptopStatus
    reason: str


class CostRequest(BaseModel):
    kind: LaptopCostKind
    amount: Decimal = Field(gt=0)
    note: str


class InspectionUpload(BaseModel):
    report_json: str


class Spec(BaseModel):
    manufacturer: str
    model_family: str
    cpu_generation: int | None = None
    ram_gb: int = Field(ge=1, le=256)
    storage_gb: int = Field(ge=16, le=16384)
    grade: str | None = Field(default=None, pattern="^[ABC]$")
    battery_health_pct: Decimal | None = None

    def target(self) -> pricing.TargetSpec:
        return pricing.TargetSpec(**self.model_dump())


class AcquisitionApproval(BaseModel):
    spec: Spec
    agreed_price: Decimal = Field(gt=0)
    ownership_doc_ref: str
    serial_verified: bool
    locks_checked: bool
    locks_clear: bool
    evidence_refs: list[str]
    available_cash: Decimal
    price_override_reason: str | None = None
    lead_id: uuid.UUID | None = None


@router.get("/api/laptops/summary")
def summary(
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    return svc.summary()


@router.get("/api/laptops/units")
def list_units(
    status: LaptopStatus | None = Query(default=None),
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    return {"units": svc.list_units(status)}


@router.post("/api/laptops/units", status_code=201)
def create_unit(
    body: UnitCreate,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    try:
        unit_id = svc.register_unit(
            body.serial,
            body.manufacturer,
            body.model,
            user,
            source_lead_id=body.source_lead_id,
        )
    except LaptopServiceError as exc:
        raise _fail(exc) from exc
    return svc.unit_view(unit_id)


@router.get("/api/laptops/units/{unit_id}")
def get_unit(
    unit_id: uuid.UUID,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    try:
        return svc.unit_view(unit_id)
    except LaptopServiceError as exc:
        raise _fail(exc) from exc


@router.post("/api/laptops/units/{unit_id}/transitions")
def change_status(
    unit_id: uuid.UUID,
    body: TransitionRequest,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    try:
        svc.transition(unit_id, body.to_status, body.reason, user)
        return svc.unit_view(unit_id)
    except LaptopServiceError as exc:
        raise _fail(exc) from exc


@router.post("/api/laptops/units/{unit_id}/inspections")
def upload_inspection(
    unit_id: uuid.UUID,
    body: InspectionUpload,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    try:
        return svc.import_inspection(unit_id, body.report_json, user)
    except LaptopServiceError as exc:
        raise _fail(exc) from exc


@router.post("/api/laptops/units/{unit_id}/costs")
def add_cost(
    unit_id: uuid.UUID,
    body: CostRequest,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    try:
        svc.record_cost(unit_id, body.kind, body.amount, body.note, user)
        return svc.unit_view(unit_id)
    except LaptopServiceError as exc:
        raise _fail(exc) from exc


@router.post("/api/laptops/units/{unit_id}/acquisition/approve")
def approve_acquisition(
    unit_id: uuid.UUID,
    body: AcquisitionApproval,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    request = rules.AcquisitionRequest(
        agreed_price=body.agreed_price,
        ownership_doc_ref=body.ownership_doc_ref,
        serial_verified=body.serial_verified,
        locks_checked=body.locks_checked,
        locks_clear=body.locks_clear,
        evidence_refs=body.evidence_refs,
        available_cash=body.available_cash,
        price_override_reason=body.price_override_reason,
    )
    try:
        return svc.approve_acquisition(
            unit_id, request, body.spec.target(), user, lead_id=body.lead_id
        )
    except LaptopServiceError as exc:
        raise _fail(exc) from exc


# -- prices --------------------------------------------------------------------


class ObservationCreate(Spec):
    price: Decimal = Field(gt=0)
    kind: PriceObservationKind
    source_ref: str
    observed_at: datetime


@router.post("/api/laptops/price-observations", status_code=201)
def add_observation(
    body: ObservationCreate,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    try:
        obs_id = svc.record_observation(
            manufacturer=body.manufacturer,
            model_family=body.model_family,
            cpu_generation=body.cpu_generation,
            ram_gb=body.ram_gb,
            storage_gb=body.storage_gb,
            grade=body.grade,
            price=body.price,
            kind=body.kind,
            source_ref=body.source_ref,
            observed_at=body.observed_at,
            principal=user,
        )
    except LaptopServiceError as exc:
        raise _fail(exc) from exc
    return {"id": str(obs_id)}


class ObservationImport(BaseModel):
    csv_text: str


@router.post("/api/laptops/price-observations/import")
def import_observations(
    body: ObservationImport,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    return svc.import_observations_csv(body.csv_text, user)


@router.get("/api/laptops/price-observations")
def list_observations(
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    return {
        "observations": [
            {
                "id": o.id,
                "manufacturer": o.manufacturer,
                "model_family": o.model_family,
                "cpu_generation": o.cpu_generation,
                "ram_gb": o.ram_gb,
                "storage_gb": o.storage_gb,
                "grade": o.grade,
                "price": str(o.price),
                "kind": str(o.kind),
                "observed_at": o.observed_at.isoformat(),
            }
            for o in svc.observations()
        ]
    }


@router.post("/api/laptops/pricing/quote")
def price_quote(
    body: Spec,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    try:
        return svc.quote(body.target()).as_dict()
    except LaptopServiceError as exc:
        raise _fail(exc) from exc


# -- CRM ------------------------------------------------------------------------


class LeadCreate(BaseModel):
    kind: LeadKind
    company: str
    source: str
    website: str | None = None
    city: str | None = None
    category: str | None = None
    contact_name: str | None = None
    designation: str | None = None
    email: str | None = None
    phone: str | None = None


class LeadImport(BaseModel):
    kind: LeadKind
    csv_text: str


class ActivityCreate(BaseModel):
    kind: LeadActivityKind
    stage: LeadStage | None = None
    body: dict[str, Any] = Field(default_factory=dict)
    due_at: datetime | None = None


@router.get("/api/laptops/leads")
def list_leads(
    kind: LeadKind | None = Query(default=None),
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    return {"leads": svc.list_leads(kind)}


@router.post("/api/laptops/leads", status_code=201)
def create_lead(
    body: LeadCreate,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    data = body.model_dump()
    kind = data.pop("kind")
    try:
        lead_id = svc.create_lead(crm.LeadInput(**data), kind, user)
    except LaptopServiceError as exc:
        raise _fail(exc) from exc
    return {"id": str(lead_id)}


@router.post("/api/laptops/leads/import")
def import_leads(
    body: LeadImport,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    return svc.import_leads_csv(body.csv_text, body.kind, user)


@router.post("/api/laptops/leads/{lead_id}/activities", status_code=201)
def add_activity(
    lead_id: uuid.UUID,
    body: ActivityCreate,
    user: auth.Principal = Depends(current_user),
    svc: LaptopService = Depends(laptop_service),
) -> dict[str, Any]:
    try:
        svc.add_activity(
            lead_id, body.kind, user, stage=body.stage, body=body.body, due_at=body.due_at
        )
    except LaptopServiceError as exc:
        raise _fail(exc) from exc
    return {"ok": True}
