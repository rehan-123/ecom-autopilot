"""Laptop pricing engine: the most you can pay for a laptop and still earn your target.

Pure and deterministic. The inputs are recorded price observations and an
owner-set pricing policy; the output is a maximum buy price with every component
shown. Nothing here invents a number:

- No comparable observations means INSUFFICIENT_DATA, never a guessed price.
- Every rate (fees, reserves, listing discount) comes from the policy file. A
  policy with any value left blank is refused, the same way unverified
  reference data is refused elsewhere in this repository.
- Money is ``Decimal`` throughout, via ``econ.money``.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime, timedelta
from decimal import ROUND_FLOOR, Decimal
from enum import StrEnum
from pathlib import Path
from statistics import median
from typing import Any

import yaml

from catalog.enums import PriceObservationKind
from econ.money import ZERO, money, rupees

CALC_VERSION = "laptop-pricing-1"

#: Policy keys that must all be set before the engine will price anything.
REQUIRED_POLICY_KEYS: tuple[str, ...] = (
    "refurbishment_cost",
    "logistics_cost",
    "packaging_cost",
    "selling_fee_pct",
    "payment_fee_pct",
    "warranty_reserve_pct",
    "return_reserve",
    "target_contribution",
    "listing_to_sale_ratio",
    "negotiation_margin_pct",
    "rounding_step",
    "max_observation_age_days",
    "min_cash_reserve",
)


class PolicyIncomplete(ValueError):
    """The owner has not filled in every pricing assumption."""


@dataclass(frozen=True)
class PricingPolicy:
    refurbishment_cost: Decimal
    logistics_cost: Decimal
    packaging_cost: Decimal
    selling_fee_pct: Decimal
    payment_fee_pct: Decimal
    warranty_reserve_pct: Decimal
    return_reserve: Decimal
    target_contribution: Decimal
    #: Typical sale price as a fraction of asking price, for listed-only data.
    listing_to_sale_ratio: Decimal
    negotiation_margin_pct: Decimal
    rounding_step: Decimal
    max_observation_age_days: int
    min_cash_reserve: Decimal
    version: str = "unversioned"

    @classmethod
    def from_mapping(cls, data: dict[str, Any]) -> PricingPolicy:
        missing = [k for k in REQUIRED_POLICY_KEYS if data.get(k) is None]
        if missing:
            raise PolicyIncomplete(
                "pricing policy has blank values; fill them in before pricing: "
                + ", ".join(missing)
            )
        values: dict[str, Any] = {}
        for key in REQUIRED_POLICY_KEYS:
            raw = data[key]
            values[key] = (
                int(raw) if key == "max_observation_age_days" else money(str(raw))
            )
        ratio = values["listing_to_sale_ratio"]
        if not (Decimal("0") < ratio <= Decimal("1")):
            raise PolicyIncomplete("listing_to_sale_ratio must be above 0 and at most 1")
        if values["rounding_step"] <= ZERO:
            raise PolicyIncomplete("rounding_step must be positive")
        return cls(**values, version=str(data.get("version", "unversioned")))

    @classmethod
    def load(cls, path: str | Path) -> PricingPolicy:
        # utf-8-sig: Windows tools (Notepad, PowerShell 5.1) write a byte-order mark.
        with Path(path).open(encoding="utf-8-sig") as handle:
            return cls.from_mapping(yaml.safe_load(handle) or {})


@dataclass(frozen=True)
class Observation:
    id: str
    manufacturer: str
    model_family: str
    cpu_generation: int | None
    ram_gb: int
    storage_gb: int
    grade: str | None
    price: Decimal
    kind: PriceObservationKind
    observed_at: datetime


@dataclass(frozen=True)
class TargetSpec:
    manufacturer: str
    model_family: str
    cpu_generation: int | None
    ram_gb: int
    storage_gb: int
    grade: str | None = None
    battery_health_pct: Decimal | None = None


class Confidence(StrEnum):
    HIGH = "HIGH"
    MEDIUM = "MEDIUM"
    LOW = "LOW"
    NONE = "NONE"


class Recommendation(StrEnum):
    BUY_UP_TO_MAX = "BUY_UP_TO_MAX"
    REVIEW = "REVIEW"
    DO_NOT_BUY = "DO_NOT_BUY"
    INSUFFICIENT_DATA = "INSUFFICIENT_DATA"


@dataclass
class PriceQuote:
    recommendation: Recommendation
    confidence: Confidence
    match_tier: str | None
    comparable_ids: list[str]
    expected_selling_price: Decimal | None
    max_buy_price: Decimal | None
    recommended_buy_price: Decimal | None
    expected_contribution_at_max: Decimal | None
    contribution_margin_pct: Decimal | None
    risk_score: int
    risk_reasons: list[str] = field(default_factory=list)
    components: dict[str, str] = field(default_factory=dict)
    policy_version: str = ""
    calc_version: str = CALC_VERSION

    def as_dict(self) -> dict[str, Any]:
        def text(value: Decimal | None) -> str | None:
            return None if value is None else str(rupees(value))

        return {
            "recommendation": str(self.recommendation),
            "confidence": str(self.confidence),
            "match_tier": self.match_tier,
            "comparable_ids": self.comparable_ids,
            "expected_selling_price": text(self.expected_selling_price),
            "max_buy_price": text(self.max_buy_price),
            "recommended_buy_price": text(self.recommended_buy_price),
            "expected_contribution_at_max": text(self.expected_contribution_at_max),
            "contribution_margin_pct": text(self.contribution_margin_pct),
            "risk_score": self.risk_score,
            "risk_reasons": self.risk_reasons,
            "components": self.components,
            "policy_version": self.policy_version,
            "calc_version": self.calc_version,
        }


def normalise_family(value: str) -> str:
    return " ".join(value.upper().split())


def _tier_matches(target: TargetSpec, obs: Observation) -> str | None:
    """The tightest comparability tier this observation satisfies, if any."""
    if normalise_family(obs.manufacturer) != normalise_family(target.manufacturer):
        return None
    if normalise_family(obs.model_family) != normalise_family(target.model_family):
        return None
    same_gen = (
        target.cpu_generation is None
        or obs.cpu_generation is None
        or obs.cpu_generation == target.cpu_generation
    )
    if not same_gen:
        return None
    exact = (
        obs.ram_gb == target.ram_gb
        and obs.storage_gb == target.storage_gb
        and (target.grade is None or obs.grade is None or obs.grade == target.grade)
    )
    return "EXACT" if exact else "FAMILY"


def _round_down(value: Decimal, step: Decimal) -> Decimal:
    return (value / step).to_integral_value(rounding=ROUND_FLOOR) * step


def quote(
    target: TargetSpec,
    observations: list[Observation],
    policy: PricingPolicy,
    *,
    as_of: datetime,
) -> PriceQuote:
    """Price one laptop configuration against recorded observations."""
    cutoff = as_of - timedelta(days=policy.max_observation_age_days)
    fresh = [o for o in observations if cutoff <= o.observed_at <= as_of]

    tiers: dict[str, list[Observation]] = {"EXACT": [], "FAMILY": []}
    for obs in fresh:
        tier = _tier_matches(target, obs)
        if tier:
            tiers[tier].append(obs)

    if len(tiers["EXACT"]) >= 3 or (tiers["EXACT"] and not tiers["FAMILY"]):
        tier_name, chosen = "EXACT", tiers["EXACT"]
    elif tiers["EXACT"] or tiers["FAMILY"]:
        tier_name, chosen = "FAMILY", tiers["EXACT"] + tiers["FAMILY"]
    else:
        return PriceQuote(
            recommendation=Recommendation.INSUFFICIENT_DATA,
            confidence=Confidence.NONE,
            match_tier=None,
            comparable_ids=[],
            expected_selling_price=None,
            max_buy_price=None,
            recommended_buy_price=None,
            expected_contribution_at_max=None,
            contribution_margin_pct=None,
            risk_score=100,
            risk_reasons=[
                f"no comparable price observations in the last "
                f"{policy.max_observation_age_days} days"
            ],
            policy_version=policy.version,
        )

    sales = [
        o.price
        for o in chosen
        if o.kind in (PriceObservationKind.SOLD_PRICE, PriceObservationKind.OWN_SALE)
    ]
    asks = [o.price for o in chosen if o.kind == PriceObservationKind.LISTED_PRICE]
    quotes_seen = [o.price for o in chosen if o.kind == PriceObservationKind.DEALER_QUOTE]
    if len(sales) >= 2:
        basis = "median of sold prices"
        esp = money(median(sales))
    elif asks:
        basis = "median of asking prices x listing_to_sale_ratio"
        esp = money(median(asks)) * policy.listing_to_sale_ratio
    elif sales:
        basis = "single sold price"
        esp = money(sales[0])
    else:
        # Dealer quotes describe what dealers pay or charge each other, not
        # what a customer pays; they inform risk but never set a selling price.
        return PriceQuote(
            recommendation=Recommendation.INSUFFICIENT_DATA,
            confidence=Confidence.NONE,
            match_tier=tier_name,
            comparable_ids=[o.id for o in chosen],
            expected_selling_price=None,
            max_buy_price=None,
            recommended_buy_price=None,
            expected_contribution_at_max=None,
            contribution_margin_pct=None,
            risk_score=100,
            risk_reasons=["only dealer quotes recorded; no customer-facing price"],
            policy_version=policy.version,
        )
    esp = rupees(esp)

    hundred = Decimal("100")
    pct_costs = (
        esp
        * (policy.selling_fee_pct + policy.payment_fee_pct + policy.warranty_reserve_pct)
        / hundred
    )
    fixed_costs = (
        policy.refurbishment_cost
        + policy.logistics_cost
        + policy.packaging_cost
        + policy.return_reserve
    )
    raw_max = esp - pct_costs - fixed_costs - policy.target_contribution
    max_buy = _round_down(raw_max, policy.rounding_step) if raw_max > ZERO else ZERO
    recommended = _round_down(
        max_buy * (hundred - policy.negotiation_margin_pct) / hundred,
        policy.rounding_step,
    )
    contribution = esp - pct_costs - fixed_costs - max_buy
    margin_pct = (contribution / esp * hundred) if esp > ZERO else None

    # Confidence: how much evidence, of what kind.
    n = len(chosen)
    if tier_name == "EXACT" and n >= 5 and len(sales) >= 2:
        confidence = Confidence.HIGH
    elif n >= 3:
        confidence = Confidence.MEDIUM
    else:
        confidence = Confidence.LOW

    risk = 0
    reasons: list[str] = []
    if confidence is Confidence.LOW:
        risk += 35
        reasons.append(f"only {n} comparable observation(s)")
    elif confidence is Confidence.MEDIUM:
        risk += 15
        reasons.append("medium evidence: confirm with one more price check")
    if not sales:
        risk += 10
        reasons.append("no recorded sale prices; asking prices only")
    if tier_name == "FAMILY":
        risk += 10
        reasons.append("comparables differ in RAM, storage or grade")
    prices = sorted(o.price for o in chosen)
    if len(prices) >= 3:
        spread = (prices[-1] - prices[0]) / money(median(prices))
        if spread > Decimal("0.35"):
            risk += 15
            reasons.append("wide price spread across comparables")
    if target.cpu_generation is not None and target.cpu_generation < 8:
        risk += 20
        reasons.append("CPU older than Intel 8th gen: likely no Windows 11 support")
    if target.grade == "C":
        risk += 10
        reasons.append("cosmetic grade C sells slowly")
    if target.battery_health_pct is not None and target.battery_health_pct < Decimal(
        "60"
    ):
        risk += 10
        reasons.append("battery below 60% health: budget a replacement")
    if quotes_seen and esp and money(median(quotes_seen)) > esp:
        risk += 10
        reasons.append("dealer quotes are above the expected selling price")
    risk = min(risk, 100)

    if max_buy <= ZERO:
        recommendation = Recommendation.DO_NOT_BUY
        reasons.append("costs and target contribution exceed the expected selling price")
    elif risk >= 60:
        recommendation = Recommendation.REVIEW
    else:
        recommendation = Recommendation.BUY_UP_TO_MAX

    components = {
        "expected_selling_price_basis": basis,
        "percentage_costs": str(rupees(pct_costs)),
        "fixed_costs": str(rupees(fixed_costs)),
        "target_contribution": str(rupees(policy.target_contribution)),
        "rounding_step": str(policy.rounding_step),
    }
    return PriceQuote(
        recommendation=recommendation,
        confidence=confidence,
        match_tier=tier_name,
        comparable_ids=[o.id for o in chosen],
        expected_selling_price=esp,
        max_buy_price=rupees(max_buy),
        recommended_buy_price=rupees(recommended),
        expected_contribution_at_max=rupees(contribution),
        contribution_margin_pct=None if margin_pct is None else rupees(margin_pct),
        risk_score=risk,
        risk_reasons=reasons,
        components=components,
        policy_version=policy.version,
    )
