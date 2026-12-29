"""Supplier and buyer leads: duplicate detection and CSV import.

Leads come from sources you can name (a directory export, a referral, a trade
fair, your own research). The import refuses rows without a source, and it
never fetches anything from the web: scraping is out of scope by design.
"""

from __future__ import annotations

import csv
import io
import re
from dataclasses import dataclass, field
from urllib.parse import urlparse

CSV_COLUMNS = (
    "company",
    "website",
    "city",
    "category",
    "contact_name",
    "designation",
    "email",
    "phone",
    "source",
)

_FREE_MAIL = frozenset(
    {
        "gmail.com",
        "yahoo.com",
        "yahoo.co.in",
        "outlook.com",
        "hotmail.com",
        "rediffmail.com",
        "icloud.com",
    }
)
#: Directory, marketplace and social sites: a page there identifies the listing,
#: not the organisation, so its domain must never become a dedupe key (every
#: IndiaMART lead would otherwise collapse into one).
_DIRECTORY_DOMAINS = (
    "indiamart.com",
    "justdial.com",
    "tradeindia.com",
    "exportersindia.com",
    "sulekha.com",
    "facebook.com",
    "instagram.com",
    "linkedin.com",
    "google.com",
    "goo.gl",
    "wa.me",
    "whatsapp.com",
)
_COMPANY_NOISE = re.compile(r"\b(pvt|private|ltd|limited|llp|inc|co|company|the)\b")


def _domain(website: str | None, email: str | None) -> str | None:
    if website:
        url = website if "://" in website else f"http://{website}"
        host = (urlparse(url).hostname or "").lower()
        host = host.removeprefix("www.")
        is_directory = any(
            host == d or host.endswith("." + d) for d in _DIRECTORY_DOMAINS
        )
        if "." in host and not is_directory:
            return host
    if email and "@" in email:
        host = email.rsplit("@", 1)[1].strip().lower()
        if host and host not in _FREE_MAIL:
            return host
    return None


def _phone(phone: str | None) -> str | None:
    digits = re.sub(r"\D", "", phone or "")
    return digits[-10:] if len(digits) >= 10 else None


def _name(company: str) -> str:
    lowered = _COMPANY_NOISE.sub(" ", company.lower())
    return re.sub(r"[^a-z0-9]", "", lowered)


def dedupe_key(
    company: str, website: str | None, email: str | None, phone: str | None
) -> str:
    """One stable key per real organisation: domain, else phone, else name."""
    domain = _domain(website, email)
    if domain:
        return f"domain:{domain}"
    number = _phone(phone)
    if number:
        return f"phone:{number}"
    name = _name(company)
    if not name:
        raise ValueError("company name is required")
    return f"name:{name}"


@dataclass
class LeadInput:
    company: str
    source: str
    website: str | None = None
    city: str | None = None
    category: str | None = None
    contact_name: str | None = None
    designation: str | None = None
    email: str | None = None
    phone: str | None = None

    def validate(self) -> None:
        if not self.company.strip():
            raise ValueError("company is required")
        if len(self.source.strip()) < 3:
            raise ValueError("source is required: say where this lead came from")
        if self.email and not re.fullmatch(
            r"[^@\s]+@[^@\s]+\.[^@\s]+", self.email.strip()
        ):
            raise ValueError(f"invalid email {self.email!r}")

    @property
    def key(self) -> str:
        return dedupe_key(self.company, self.website, self.email, self.phone)


@dataclass
class ParsedCsv:
    rows: list[LeadInput] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)


def parse_leads_csv(text: str) -> ParsedCsv:
    """Parse a CSV with a header row. Unknown columns are ignored."""
    reader = csv.DictReader(io.StringIO(text.lstrip("﻿")))
    if reader.fieldnames is None:
        return ParsedCsv(errors=["empty file"])
    headers = {h.strip().lower() for h in reader.fieldnames if h}
    missing = {"company", "source"} - headers
    if missing:
        return ParsedCsv(
            errors=[f"missing required column(s): {', '.join(sorted(missing))}"]
        )
    parsed = ParsedCsv()
    for line_no, raw in enumerate(reader, start=2):
        row = {(k or "").strip().lower(): (v or "").strip() for k, v in raw.items()}
        lead = LeadInput(
            company=row.get("company", ""),
            source=row.get("source", ""),
            **{
                c: (row.get(c) or None)
                for c in CSV_COLUMNS
                if c not in ("company", "source")
            },
        )
        try:
            lead.validate()
            _ = lead.key
        except ValueError as exc:
            parsed.errors.append(f"line {line_no}: {exc}")
            continue
        parsed.rows.append(lead)
    return parsed
