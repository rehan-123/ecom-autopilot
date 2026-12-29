"""Read a LaptopCheck result file into the facts the platform stores.

LaptopCheck (the PowerShell intake tool in ``laptopcheck/``) writes one JSON
document per inspection. This module validates its shape and pulls out the
fields the business needs. It never trusts the report blindly: the serial must
match the laptop it is attached to, and simulated reports are flagged so they
can never make a laptop sellable.
"""

from __future__ import annotations

import hashlib
import json
from dataclasses import dataclass, field
from decimal import Decimal
from typing import Any

SUPPORTED_SCHEMA_VERSIONS = frozenset({"1.0"})


class ReportRejected(ValueError):
    """The file is not a usable LaptopCheck report."""


def normalise_serial(value: str) -> str:
    return "".join(value.split()).upper()


@dataclass
class InspectionSummary:
    report_sha256: str
    tool_version: str
    serial: str
    manufacturer: str
    model: str
    simulated: bool
    cpu: str | None
    cpu_generation: int | None
    ram_gb: int | None
    storage_summary: str
    battery_health_pct: Decimal | None
    cosmetic_grade: str | None
    overall_grade: str | None
    check_status: str
    sale_ready: bool
    sanitization_covered: bool
    blockers: list[str] = field(default_factory=list)
    repairs: list[str] = field(default_factory=list)
    inspected_at: str | None = None
    report: dict[str, Any] = field(default_factory=dict)


def _get(data: dict[str, Any], *path: str) -> Any:
    node: Any = data
    for key in path:
        if not isinstance(node, dict) or key not in node:
            return None
        node = node[key]
    return node


def parse_report(raw: str | bytes) -> InspectionSummary:
    """Validate and summarise one LaptopCheck JSON document."""
    text = raw.decode("utf-8-sig") if isinstance(raw, bytes) else raw.lstrip("﻿")
    try:
        data = json.loads(text)
    except json.JSONDecodeError as exc:
        raise ReportRejected(f"not valid JSON: {exc.msg}") from exc
    if not isinstance(data, dict):
        raise ReportRejected("report must be a JSON object")
    if _get(data, "tool", "name") != "LaptopCheck":
        raise ReportRejected("not a LaptopCheck report")
    schema = str(_get(data, "tool", "schemaVersion") or "")
    if schema not in SUPPORTED_SCHEMA_VERSIONS:
        raise ReportRejected(f"unsupported LaptopCheck schema version {schema!r}")

    serial = normalise_serial(str(_get(data, "device", "device", "serialNumber") or ""))
    if not serial:
        raise ReportRejected("report has no device serial number")
    assessment = _get(data, "assessment")
    if not isinstance(assessment, dict) or "status" not in assessment:
        raise ReportRejected("report has no assessment")

    storage = _get(data, "device", "storage") or []
    if isinstance(storage, dict):
        storage = [storage]
    storage_summary = " + ".join(
        f"{d.get('sizeGB')} GB {d.get('type')}" for d in storage if isinstance(d, dict)
    )
    coverage = assessment.get("sanitization") or []
    if isinstance(coverage, dict):
        coverage = [coverage]
    sanitized = bool(coverage) and all(
        bool(c.get("covered")) for c in coverage if isinstance(c, dict)
    )

    health = _get(data, "device", "battery", "healthPct")
    ram = _get(data, "device", "memory", "totalGB")
    gen = _get(data, "device", "cpu", "generation")

    def as_list(value: Any) -> list[str]:
        if value is None:
            return []
        if isinstance(value, list):
            return [str(v) for v in value]
        return [str(value)]

    return InspectionSummary(
        report_sha256=hashlib.sha256(text.encode("utf-8")).hexdigest(),
        tool_version=str(_get(data, "tool", "version") or ""),
        serial=serial,
        manufacturer=str(_get(data, "device", "device", "manufacturer") or ""),
        model=str(_get(data, "device", "device", "model") or ""),
        simulated=bool(data.get("simulated")),
        cpu=_get(data, "device", "cpu", "name"),
        cpu_generation=int(gen) if isinstance(gen, int | float) else None,
        ram_gb=int(ram) if isinstance(ram, int | float) else None,
        storage_summary=storage_summary,
        battery_health_pct=None if health is None else Decimal(str(health)),
        cosmetic_grade=assessment.get("cosmeticGrade"),
        overall_grade=assessment.get("overallGrade"),
        check_status=str(assessment.get("status")),
        sale_ready=bool(assessment.get("saleReady")),
        sanitization_covered=sanitized,
        blockers=as_list(assessment.get("blockers")),
        repairs=as_list(assessment.get("repairs")),
        inspected_at=data.get("generatedAt"),
        report=data,
    )
