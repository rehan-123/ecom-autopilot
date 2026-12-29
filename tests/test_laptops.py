"""Refurbished laptop business: pricing, rules, intake, CRM, auth, service and API.

The load-bearing assertions are the refusals: no price without evidence, no
acquisition without every check, no sale-ready status from simulated data or an
unsanitized drive, no outreach to a lead that opted out, no login without a
secret. A test that only checks the happy path would not notice those eroding.
"""

from __future__ import annotations

import json
from datetime import UTC, datetime, timedelta
from decimal import Decimal
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import text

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
from database.connection import create_db_engine
from database.migrations import SchemaUpgradeRequired, init_db
from laptops import auth, crm, intake, pricing, rules
from laptops.service import LaptopService, LaptopServiceError
from ledger.events import EventRepository

FIXTURE = Path("tests/fixtures/laptops/laptopcheck-simulated-t480.json")
NOW = datetime(2026, 12, 7, 12, 0, tzinfo=UTC)

POLICY = {
    "version": "test-1",
    "refurbishment_cost": "800",
    "logistics_cost": "300",
    "packaging_cost": "150",
    "selling_fee_pct": "0",
    "payment_fee_pct": "2",
    "warranty_reserve_pct": "3",
    "return_reserve": "250",
    "target_contribution": "3000",
    "listing_to_sale_ratio": "0.90",
    "negotiation_margin_pct": "8",
    "rounding_step": "100",
    "max_observation_age_days": 45,
    "min_cash_reserve": "10000",
}

T480 = pricing.TargetSpec("LENOVO", "ThinkPad T480", 8, 16, 256, "B")


def obs(
    price: str,
    kind=PriceObservationKind.SOLD_PRICE,
    days_ago: int = 3,
    ram: int = 16,
    **kw,
) -> pricing.Observation:
    return pricing.Observation(
        id=f"o{price}{days_ago}{ram}{kind}",
        manufacturer=kw.get("manufacturer", "LENOVO"),
        model_family=kw.get("family", "THINKPAD T480"),
        cpu_generation=kw.get("gen", 8),
        ram_gb=ram,
        storage_gb=256,
        grade="B",
        price=Decimal(price),
        kind=kind,
        observed_at=NOW - timedelta(days=days_ago),
    )


@pytest.fixture
def policy() -> pricing.PricingPolicy:
    return pricing.PricingPolicy.from_mapping(POLICY)


# --------------------------------------------------------------------------- pricing


def test_no_comparables_means_no_price(policy):
    q = pricing.quote(T480, [], policy, as_of=NOW)
    assert q.recommendation is pricing.Recommendation.INSUFFICIENT_DATA
    assert q.max_buy_price is None


def test_sold_prices_set_the_expected_price_and_every_cost_is_shown(policy):
    q = pricing.quote(T480, [obs("20000"), obs("21000"), obs("22000")], policy, as_of=NOW)
    assert q.expected_selling_price == Decimal("21000.00")
    # 21000 - 5% (1050) - fixed 1500 - target 3000 = 15450 -> rounded down to 15400
    assert q.max_buy_price == Decimal("15400.00")
    assert q.recommended_buy_price == Decimal("14100.00")  # 15400 x 0.92 = 14168 -> 14100
    assert q.expected_contribution_at_max == Decimal("3050.00")
    assert q.components["fixed_costs"] == "1500.00"


def test_asking_prices_are_discounted_by_the_owner_ratio(policy):
    q = pricing.quote(
        T480, [obs("20000", PriceObservationKind.LISTED_PRICE)], policy, as_of=NOW
    )
    assert q.expected_selling_price == Decimal("18000.00")
    assert "no recorded sale prices" in " ".join(q.risk_reasons)


def test_stale_observations_are_ignored(policy):
    q = pricing.quote(T480, [obs("20000", days_ago=90)], policy, as_of=NOW)
    assert q.recommendation is pricing.Recommendation.INSUFFICIENT_DATA


def test_dealer_quotes_never_set_a_selling_price(policy):
    q = pricing.quote(
        T480, [obs("15000", PriceObservationKind.DEALER_QUOTE)], policy, as_of=NOW
    )
    assert q.recommendation is pricing.Recommendation.INSUFFICIENT_DATA


def test_costs_above_price_mean_do_not_buy(policy):
    q = pricing.quote(T480, [obs("4000"), obs("4200")], policy, as_of=NOW)
    assert q.recommendation is pricing.Recommendation.DO_NOT_BUY
    assert q.max_buy_price == Decimal("0.00")


def test_old_cpu_thin_evidence_goes_to_review(policy):
    old = pricing.TargetSpec("LENOVO", "ThinkPad T480", 6, 16, 256, "C", Decimal("50"))
    q = pricing.quote(
        old, [obs("20000", PriceObservationKind.LISTED_PRICE, gen=6)], policy, as_of=NOW
    )
    assert q.recommendation is pricing.Recommendation.REVIEW
    assert q.risk_score >= 60


def test_other_models_and_generations_are_not_comparables(policy):
    q = pricing.quote(
        T480,
        [obs("20000", family="LATITUDE 5400"), obs("20000", gen=7)],
        policy,
        as_of=NOW,
    )
    assert q.recommendation is pricing.Recommendation.INSUFFICIENT_DATA


def test_blank_policy_is_refused():
    with pytest.raises(pricing.PolicyIncomplete, match="target_contribution"):
        pricing.PricingPolicy.from_mapping({**POLICY, "target_contribution": None})


def test_shipped_policy_template_is_blank_until_the_owner_fills_it():
    with pytest.raises(pricing.PolicyIncomplete):
        pricing.PricingPolicy.load("data/laptops/pricing_policy.yaml")


# --------------------------------------------------------------------------- rules

S = LaptopStatus


def test_new_units_start_sourced_and_unknown_moves_are_refused():
    rules.check_transition(
        None,
        S.SOURCED,
        role=UserRole.TECHNICIAN,
        has_acquisition=False,
        latest_inspection=None,
    )
    with pytest.raises(rules.TransitionRefused):
        rules.check_transition(
            S.SOURCED,
            S.LISTED,
            role=UserRole.OWNER,
            has_acquisition=False,
            latest_inspection=None,
        )


def test_approved_only_through_the_gate():
    with pytest.raises(rules.TransitionRefused, match="acquisition approval"):
        rules.check_transition(
            S.QUOTED,
            S.APPROVED,
            role=UserRole.OWNER,
            has_acquisition=False,
            latest_inspection=None,
        )


@pytest.mark.parametrize(
    ("facts", "message"),
    [
        (None, "no LaptopCheck"),
        (rules.InspectionFacts(True, True, True), "simulated"),
        (rules.InspectionFacts(True, False, False), "sanitization"),
        (rules.InspectionFacts(False, False, True), "blockers"),
    ],
)
def test_ready_for_sale_needs_a_clean_real_inspection(facts, message):
    with pytest.raises(rules.TransitionRefused, match=message):
        rules.check_transition(
            S.QUALITY_CONTROL,
            S.READY_FOR_SALE,
            role=UserRole.OWNER,
            has_acquisition=True,
            latest_inspection=facts,
        )


def test_owner_only_moves():
    with pytest.raises(rules.TransitionRefused, match="only the owner"):
        rules.check_transition(
            S.RESERVED,
            S.SOLD,
            role=UserRole.TECHNICIAN,
            has_acquisition=True,
            latest_inspection=None,
        )


def _request(**kw) -> rules.AcquisitionRequest:
    base = {
        "agreed_price": Decimal("14000"),
        "ownership_doc_ref": "INV-881",
        "serial_verified": True,
        "locks_checked": True,
        "locks_clear": True,
        "evidence_refs": ["photos/1.jpg"],
        "available_cash": Decimal("60000"),
    }
    base.update(kw)
    return rules.AcquisitionRequest(**base)


def test_gate_passes_only_when_everything_holds():
    ok = rules.evaluate_acquisition(
        _request(),
        max_buy_price=Decimal("15400"),
        min_cash_reserve=Decimal("10000"),
        role=UserRole.OWNER,
    )
    assert ok.approved and not ok.failed


@pytest.mark.parametrize(
    ("change", "fragment"),
    [
        ({"ownership_doc_ref": ""}, "ownership document"),
        ({"serial_verified": False}, "serial"),
        ({"locks_checked": False}, "not checked"),
        ({"locks_clear": False}, "unresolved"),
        ({"evidence_refs": []}, "evidence"),
        ({"available_cash": Decimal("20000")}, "reserve"),
        ({"agreed_price": Decimal("16000")}, "maximum"),
    ],
)
def test_each_gate_check_can_refuse(change, fragment):
    out = rules.evaluate_acquisition(
        _request(**change),
        max_buy_price=Decimal("15400"),
        min_cash_reserve=Decimal("10000"),
        role=UserRole.OWNER,
    )
    assert not out.approved
    assert any(fragment in f for f in out.failed)


def test_price_override_needs_owner_and_a_reason():
    req = _request(
        agreed_price=Decimal("16000"),
        price_override_reason="rare 32 GB config, two buyers waiting",
    )
    assert rules.evaluate_acquisition(
        req,
        max_buy_price=Decimal("15400"),
        min_cash_reserve=Decimal("10000"),
        role=UserRole.OWNER,
    ).approved
    assert not rules.evaluate_acquisition(
        req,
        max_buy_price=Decimal("15400"),
        min_cash_reserve=Decimal("10000"),
        role=UserRole.TECHNICIAN,
    ).approved


# --------------------------------------------------------------------------- intake


def test_reads_a_real_laptopcheck_file():
    summary = intake.parse_report(FIXTURE.read_bytes())
    assert summary.serial == "PF1SIM01"
    assert summary.simulated is True
    assert summary.cpu_generation == 8 and summary.ram_gb == 16
    assert summary.storage_summary == "256 GB NVMe SSD"
    assert summary.battery_health_pct == Decimal("87.5")
    assert summary.sanitization_covered is True and summary.sale_ready is True


@pytest.mark.parametrize(
    ("mutate", "message"),
    [
        (lambda d: d["tool"].update(name="Other"), "not a LaptopCheck"),
        (lambda d: d["tool"].update(schemaVersion="9"), "schema"),
        (lambda d: d["device"]["device"].update(serialNumber=""), "serial"),
    ],
)
def test_bad_reports_are_rejected(mutate, message):
    data = json.loads(FIXTURE.read_text(encoding="utf-8-sig"))
    mutate(data)
    with pytest.raises(intake.ReportRejected, match=message):
        intake.parse_report(json.dumps(data))


# --------------------------------------------------------------------------- CRM


@pytest.mark.parametrize(
    ("args", "key"),
    [
        (
            ("Sharma IT Pvt Ltd", "https://www.sharmait.in/contact", None, None),
            "domain:sharmait.in",
        ),
        (("Sharma IT", None, "ravi@sharmait.in", None), "domain:sharmait.in"),
        (
            ("Sharma IT", None, "sharmait@example.com", "+91 98100 12345"),
            "phone:9810012345",
        ),
        (("The Sharma IT Company Pvt. Ltd.", None, None, None), "name:sharmait"),
    ],
)
def test_one_key_per_real_organisation(args, key):
    assert crm.dedupe_key(*args) == key


def test_csv_import_requires_a_source_column_and_reports_bad_rows():
    assert crm.parse_leads_csv("company,email\nA,a@b.in\n").errors
    parsed = crm.parse_leads_csv(
        "company,source,email\nA Traders,IndiaMART export 6 Dec,a@atraders.in\n,x,\nB,s,bad-email\n"
    )
    assert len(parsed.rows) == 1
    assert len(parsed.errors) == 2


# --------------------------------------------------------------------------- auth


@pytest.fixture
def secret(monkeypatch):
    monkeypatch.setenv(auth.SECRET_ENV, "s" * 40)


def test_password_hash_round_trip():
    stored = auth.hash_password("correct horse battery", iterations=1000)
    assert auth.verify_password("correct horse battery", stored)
    assert not auth.verify_password("wrong", stored)
    with pytest.raises(ValueError):
        auth.hash_password("short")


def test_tokens_are_signed_and_expire(secret):
    token = auth.issue_token(auth.Principal("rehan", UserRole.OWNER), now=1_000_000)
    assert auth.read_token(token, now=1_000_010).role is UserRole.OWNER
    body, sig = token.split(".")
    with pytest.raises(auth.AuthError, match="invalid"):
        auth.read_token(body + "." + sig[:-2] + "AA", now=1_000_010)
    with pytest.raises(auth.AuthError, match="expired"):
        auth.read_token(token, now=1_000_000 + auth.TOKEN_TTL_SECONDS + 1)


def test_login_fails_closed_without_a_secret(monkeypatch):
    monkeypatch.delenv(auth.SECRET_ENV, raising=False)
    with pytest.raises(auth.AuthError, match="disabled"):
        auth.issue_token(auth.Principal("rehan", UserRole.OWNER))


def test_repeated_failures_lock_the_username():
    throttle = auth.LoginThrottle()
    for _ in range(auth.MAX_FAILURES):
        throttle.fail("rehan", now=100)
    with pytest.raises(auth.AuthError, match="too many"):
        throttle.check("rehan", now=101)
    throttle.check("rehan", now=100 + auth.LOCKOUT_SECONDS + 1)


# --------------------------------------------------------------------------- service


@pytest.fixture
def svc(tmp_path, policy, secret) -> LaptopService:
    engine = create_db_engine(tmp_path / "laptops.db")
    init_db(engine)
    service = LaptopService(engine, policy=policy, password_iterations=1000)
    service.create_user("rehan", "owner-password-1", UserRole.OWNER)
    service.create_user("tech", "tech-password-1", UserRole.TECHNICIAN)
    return service


OWNER = auth.Principal("rehan", UserRole.OWNER)
TECH = auth.Principal("tech", UserRole.TECHNICIAN)


def _observe(svc: LaptopService) -> None:
    for price in ("20000", "21000", "22000"):
        svc.record_observation(
            manufacturer="Lenovo",
            model_family="ThinkPad T480",
            cpu_generation=8,
            ram_gb=16,
            storage_gb=256,
            grade="B",
            price=Decimal(price),
            kind=PriceObservationKind.SOLD_PRICE,
            source_ref="OLX sold listing, 5 Dec 2026",
            observed_at=datetime.now(UTC) - timedelta(days=2),
            principal=TECH,
        )


def _sale_ready_report(simulated: bool) -> str:
    data = json.loads(FIXTURE.read_text(encoding="utf-8-sig"))
    data["simulated"] = simulated
    if not simulated:
        data["generatedAt"] = (
            "2026-12-07T13:00:00+05:30"  # different bytes, different hash
        )
    return json.dumps(data)


def test_full_journey_from_sourced_to_ready_for_sale(svc):
    unit = svc.register_unit("pf1 sim01", "LENOVO", "ThinkPad T480", TECH)
    with pytest.raises(LaptopServiceError, match="already registered"):
        svc.register_unit("PF1SIM01", "LENOVO", "ThinkPad T480", TECH)
    svc.transition(unit, S.QUOTED, "seller quoted 14000", TECH)
    _observe(svc)

    refused = svc.approve_acquisition(unit, _request(locks_clear=False), T480, OWNER)
    assert refused["approved"] is False
    approved = svc.approve_acquisition(unit, _request(), T480, OWNER)
    assert (
        approved["approved"] is True and approved["quote"]["max_buy_price"] == "15400.00"
    )

    with pytest.raises(LaptopServiceError, match="only the owner"):
        svc.transition(unit, S.PURCHASED, "paid", TECH)
    for status, who in ((S.PURCHASED, OWNER), (S.RECEIVED, TECH), (S.INSPECTION, TECH)):
        svc.transition(unit, status, "moving on", who)

    with pytest.raises(LaptopServiceError, match="simulated"):
        svc.import_inspection(unit, FIXTURE.read_bytes(), TECH)
    svc.import_inspection(unit, FIXTURE.read_bytes(), TECH, allow_simulated=True)
    svc.transition(unit, S.QUALITY_CONTROL, "checks done", TECH)
    with pytest.raises(LaptopServiceError, match="simulated"):
        svc.transition(unit, S.READY_FOR_SALE, "qc passed", OWNER)

    svc.import_inspection(unit, _sale_ready_report(simulated=False), TECH)
    with pytest.raises(LaptopServiceError, match="already been imported"):
        svc.import_inspection(unit, _sale_ready_report(simulated=False), TECH)
    svc.transition(unit, S.READY_FOR_SALE, "qc passed", OWNER)

    svc.record_cost(unit, LaptopCostKind.PART, Decimal("1800"), "new battery", TECH)
    view = svc.unit_view(unit)
    assert view["status"] == "READY_FOR_SALE"
    assert view["capital_invested"] == "15800.00"
    assert svc.summary()["capital_in_stock"] == "15800.00"

    repo = EventRepository(svc.engine)
    assert repo.verify_chain()["valid"] is True
    types = [str(e.event_type) for e in repo.get_events()]
    assert str(EventType.LAPTOP_ACQUISITION_REFUSED) in types
    assert str(EventType.LAPTOP_ACQUISITION_APPROVED) in types


def test_inspection_for_another_laptop_is_refused(svc):
    unit = svc.register_unit("OTHER123", "LENOVO", "ThinkPad T480", TECH)
    with pytest.raises(LaptopServiceError, match="does not match"):
        svc.import_inspection(unit, _sale_ready_report(simulated=False), TECH)


def test_acquisition_needs_a_quoted_laptop_and_a_policy(svc, tmp_path):
    unit = svc.register_unit("PF1SIM01", "LENOVO", "ThinkPad T480", TECH)
    with pytest.raises(LaptopServiceError, match="must be QUOTED"):
        svc.approve_acquisition(unit, _request(), T480, OWNER)
    no_policy = LaptopService(svc.engine, policy=None)
    with pytest.raises(LaptopServiceError, match="pricing policy"):
        no_policy.quote(T480)


def test_leads_dedupe_import_and_outreach_rules(svc):
    lead = svc.create_lead(
        crm.LeadInput("Sharma IT", "Referral from Amit, 6 Dec", website="sharmait.in"),
        LeadKind.SUPPLIER,
        TECH,
    )
    with pytest.raises(LaptopServiceError, match="duplicate"):
        svc.create_lead(
            crm.LeadInput("Sharma IT Pvt Ltd", "directory", email="ravi@sharmait.in"),
            LeadKind.SUPPLIER,
            TECH,
        )
    result = svc.import_leads_csv(
        "company,source,email\nNoida Infotech,Trade fair 2026,hr@noidainfo.in\nSharma IT,x list,ops@sharmait.in\n",
        LeadKind.SUPPLIER,
        TECH,
    )
    assert result["created"] == 1 and result["duplicates"] == ["Sharma IT"]

    with pytest.raises(LaptopServiceError, match="no outreach draft"):
        svc.add_activity(lead, LeadActivityKind.OUTREACH_APPROVED, OWNER)
    with pytest.raises(LaptopServiceError, match="subject and text"):
        svc.add_activity(
            lead, LeadActivityKind.OUTREACH_DRAFTED, TECH, body={"subject": "Hi"}
        )
    svc.add_activity(
        lead,
        LeadActivityKind.OUTREACH_DRAFTED,
        TECH,
        body={"subject": "Laptop refresh", "text": "We buy..."},
    )
    with pytest.raises(LaptopServiceError, match="only the owner"):
        svc.add_activity(lead, LeadActivityKind.OUTREACH_APPROVED, TECH)
    svc.add_activity(lead, LeadActivityKind.OUTREACH_APPROVED, OWNER)
    svc.add_activity(
        lead, LeadActivityKind.STAGE_CHANGED, TECH, stage=LeadStage.DO_NOT_CONTACT
    )
    with pytest.raises(LaptopServiceError, match="not to be contacted"):
        svc.add_activity(
            lead,
            LeadActivityKind.OUTREACH_DRAFTED,
            TECH,
            body={"subject": "x", "text": "y"},
        )
    stages = {item["company"]: item["stage"] for item in svc.list_leads()}
    assert stages["Sharma IT"] == "DO_NOT_CONTACT"


def test_login_disabled_accounts_and_wrong_passwords(svc):
    token = svc.login("Rehan", "owner-password-1")
    assert svc.principal_for(token).role is UserRole.OWNER
    with pytest.raises(auth.AuthError):
        svc.login("rehan", "wrong-password")
    svc.set_user_active("rehan", False)
    with pytest.raises(auth.AuthError, match="disabled"):
        svc.principal_for(token)


def test_a_v1_ledger_is_never_extended_silently(tmp_path):
    engine = create_db_engine(tmp_path / "old.db")
    with engine.begin() as conn:
        conn.execute(
            text(
                "CREATE TABLE audit_event (seq INTEGER PRIMARY KEY, event_type TEXT CHECK (event_type IN ('ERROR')))"
            )
        )
    with pytest.raises(SchemaUpgradeRequired, match="new database"):
        init_db(engine)


# --------------------------------------------------------------------------- API


@pytest.fixture
def client(tmp_path, monkeypatch, secret):
    from api.app import app
    from api.laptops import reset_laptop_services
    from api.service import DomainService, reset_service

    monkeypatch.setenv("LAPTOP_PRICING_POLICY", str(tmp_path / "policy.yaml"))
    (tmp_path / "policy.yaml").write_text(
        json.dumps(POLICY), encoding="utf-8"
    )  # JSON is valid YAML
    db = tmp_path / "api.db"
    engine = create_db_engine(db)
    init_db(engine)
    LaptopService(engine, password_iterations=1000).create_user(
        "rehan", "owner-password-1", UserRole.OWNER
    )
    reset_service(DomainService(db_path=db))
    reset_laptop_services()
    with TestClient(app) as test_client:
        yield test_client
    reset_laptop_services()
    reset_service(None)


def test_every_laptop_route_needs_a_login(client):
    from fastapi.routing import APIRoute

    from api.app import app

    for route in app.routes:
        if isinstance(route, APIRoute) and route.path.startswith("/api/laptops"):
            method = sorted(route.methods)[0]
            path = route.path.replace(
                "{unit_id}", "00000000-0000-0000-0000-000000000000"
            ).replace("{lead_id}", "00000000-0000-0000-0000-000000000000")
            assert client.request(method, path).status_code == 401, route.path


def test_api_login_register_and_quote(client):
    assert (
        client.post(
            "/api/auth/login", json={"username": "rehan", "password": "nope-nope-nope"}
        ).status_code
        == 401
    )
    token = client.post(
        "/api/auth/login", json={"username": "rehan", "password": "owner-password-1"}
    ).json()["token"]
    headers = {"Authorization": f"Bearer {token}"}
    created = client.post(
        "/api/laptops/units",
        json={"serial": "PF1SIM01", "manufacturer": "LENOVO", "model": "ThinkPad T480"},
        headers=headers,
    )
    assert created.status_code == 201 and created.json()["status"] == "SOURCED"
    spec = {
        "manufacturer": "LENOVO",
        "model_family": "ThinkPad T480",
        "cpu_generation": 8,
        "ram_gb": 16,
        "storage_gb": 256,
        "grade": "B",
    }
    assert (
        client.post("/api/laptops/pricing/quote", json=spec, headers=headers).json()[
            "recommendation"
        ]
        == "INSUFFICIENT_DATA"
    )
    for price in ("20000", "21000", "22000"):
        r = client.post(
            "/api/laptops/price-observations",
            headers=headers,
            json={
                **spec,
                "price": price,
                "kind": "SOLD_PRICE",
                "source_ref": "OLX sold, 5 Dec",
                "observed_at": (datetime.now(UTC) - timedelta(days=1)).isoformat(),
            },
        )
        assert r.status_code == 201, r.text
    assert (
        client.post("/api/laptops/pricing/quote", json=spec, headers=headers).json()[
            "max_buy_price"
        ]
        == "15400.00"
    )
    summary = client.get("/api/laptops/summary", headers=headers).json()
    assert summary["units_total"] == 1 and summary["pricing_policy_loaded"] is True


def test_unit_view_offers_only_allowed_moves(svc):
    unit = svc.register_unit("PF1SIM01", "LENOVO", "ThinkPad T480", TECH)
    assert svc.unit_view(unit)["allowed_next"] == ["QUOTED", "REJECTED"]
    svc.transition(unit, S.QUOTED, "seller quoted", TECH)
    # APPROVED is reached through the acquisition gate, never offered as a move.
    assert svc.unit_view(unit)["allowed_next"] == ["REJECTED"]


def test_price_csv_import_records_valid_rows_and_reports_bad_ones(svc):
    csv_text = (
        "manufacturer,model_family,cpu_generation,ram_gb,storage_gb,grade,price,kind,source_ref,observed_at\n"
        'Lenovo,ThinkPad T480,8,16,256,B,"18,500",LISTED_PRICE,https://example.in/t480 seen 1 Dec,2026-12-01\n'
        "Lenovo,ThinkPad T480,8,16,256,B,abc,LISTED_PRICE,https://example.in/x,2026-12-01\n"
        "Lenovo,ThinkPad T480,8,16,256,B,19000,GUESS,https://example.in/y,2026-12-01\n"
        "Lenovo,ThinkPad T480,8,16,256,B,19000,LISTED_PRICE,x,2026-12-01\n"
    )
    result = svc.import_observations_csv(csv_text, TECH)
    assert result["created"] == 1
    assert len(result["errors"]) == 3
    assert svc.observations()[0].price == Decimal("18500")
    assert svc.import_observations_csv("manufacturer,price\nA,1\n", TECH)["errors"]


def test_directory_pages_never_become_the_identity_of_a_lead():
    # Two different IndiaMART sellers must not collapse into one lead.
    a = crm.dedupe_key(
        "2nd'S Computers", "https://m.indiamart.com/2ndscomputers-new-delhi/", None, None
    )
    b = crm.dedupe_key(
        "TS Infocom Private Limited", "https://m.indiamart.com/tsikart/", None, None
    )
    assert a != b
    assert a == "name:2ndscomputers"


def test_cli_imports_once_and_refuses_unknown_logins(tmp_path, capsys):
    from laptops.__main__ import main

    db = tmp_path / "cli.db"
    engine = create_db_engine(db)
    init_db(engine)
    LaptopService(engine, password_iterations=1000).create_user(
        "rehan", "owner-password-1", UserRole.OWNER
    )
    prices = tmp_path / "prices.csv"
    prices.write_text(
        "manufacturer,model_family,cpu_generation,ram_gb,storage_gb,grade,price,kind,source_ref,observed_at\n"
        "LENOVO,ThinkPad T480,8,8,256,,18500,LISTED_PRICE,https://example.in/t480 seen today,2026-12-01\n",
        encoding="utf-8",
    )
    common = ["--db", str(db), "--markers", str(tmp_path / "markers")]
    assert main(["import-prices", "--file", str(prices), "--as", "nobody", *common]) == 1
    assert main(["import-prices", "--file", str(prices), "--as", "rehan", *common]) == 0
    assert main(["import-prices", "--file", str(prices), "--as", "rehan", *common]) == 0
    assert "already imported" in capsys.readouterr().out
    assert len(LaptopService(engine).observations()) == 1


def test_policy_written_by_windows_tools_with_a_bom_loads(tmp_path):
    path = tmp_path / "policy.yaml"
    body = "\n".join(f"{k}: {v}" for k, v in POLICY.items())
    path.write_bytes(b"\xef\xbb\xbf" + body.encode("utf-8"))
    assert pricing.PricingPolicy.load(path).version == "test-1"
