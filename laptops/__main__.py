"""Command line for the laptop platform.

    python -m laptops create-user --username rehan --role OWNER [--db PATH]
    python -m laptops check-policy [--policy PATH]
    python -m laptops import-prices --file prices.csv --as rehan [--db PATH]
    python -m laptops import-leads --file leads.csv --kind SUPPLIER --as rehan [--db PATH]

Imports remember each file by its SHA-256 (in data/.imports/), so running a
setup script twice never records the same prices or leads twice.

The password is read from the terminal (never from the command line, where it
would land in shell history), or from LAPTOP_NEW_USER_PASSWORD for scripted
setup.
"""

from __future__ import annotations

import argparse
import getpass
import hashlib
import os
import sys
from pathlib import Path

from sqlalchemy import select

from catalog.enums import LeadKind, UserRole
from database.connection import DEFAULT_DB_PATH, create_db_engine
from database.migrations import init_db
from database.tables import app_user
from laptops.auth import Principal
from laptops.pricing import PolicyIncomplete, PricingPolicy
from laptops.service import LaptopService, LaptopServiceError


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m laptops")
    sub = parser.add_subparsers(dest="command", required=True)
    user = sub.add_parser("create-user", help="create an owner or technician login")
    user.add_argument("--username", required=True)
    user.add_argument("--role", choices=[r.value for r in UserRole], required=True)
    user.add_argument("--db", type=Path, default=DEFAULT_DB_PATH)
    policy = sub.add_parser("check-policy", help="check the pricing policy is complete")
    policy.add_argument(
        "--policy", type=Path, default=Path("data/laptops/pricing_policy.yaml")
    )
    for name, help_text in (
        ("import-prices", "import a price observations CSV"),
        ("import-leads", "import a leads CSV"),
    ):
        cmd = sub.add_parser(name, help=help_text)
        cmd.add_argument("--file", type=Path, required=True)
        cmd.add_argument(
            "--as",
            dest="username",
            required=True,
            help="existing login recorded as the actor",
        )
        cmd.add_argument("--db", type=Path, default=DEFAULT_DB_PATH)
        cmd.add_argument("--markers", type=Path, default=Path("data/.imports"))
        if name == "import-leads":
            cmd.add_argument("--kind", choices=[k.value for k in LeadKind], required=True)
    args = parser.parse_args(argv)

    if args.command in ("import-prices", "import-leads"):
        return _import(args)

    if args.command == "check-policy":
        try:
            loaded = PricingPolicy.load(args.policy)
        except PolicyIncomplete as exc:
            print(f"INCOMPLETE: {exc}")
            return 1
        print(f"OK: pricing policy version {loaded.version}")
        return 0

    password = os.environ.get("LAPTOP_NEW_USER_PASSWORD") or getpass.getpass(
        "New password (10+ characters): "
    )
    engine = create_db_engine(args.db)
    init_db(engine)
    try:
        LaptopService(engine).create_user(
            args.username, password, UserRole(args.role), actor="SYSTEM"
        )
    except LaptopServiceError as exc:
        print(f"ERROR: {exc}")
        return 1
    print(f"created {args.role.lower()} login {args.username.lower()}")
    return 0


def _import(args: argparse.Namespace) -> int:
    if not args.file.exists():
        print(f"ERROR: file not found: {args.file}")
        return 1
    raw = args.file.read_bytes()
    marker = args.markers / f"{args.command}-{hashlib.sha256(raw).hexdigest()}.done"
    if marker.exists():
        print(f"SKIPPED: {args.file.name} was already imported")
        return 0
    engine = create_db_engine(args.db)
    init_db(engine)
    with engine.connect() as conn:
        row = conn.execute(
            select(app_user.c.role, app_user.c.active).where(
                app_user.c.username == args.username.lower()
            )
        ).first()
    if row is None or not row.active:
        print(f"ERROR: no active login {args.username!r}; create it first")
        return 1
    principal = Principal(username=args.username.lower(), role=UserRole(row.role))
    service = LaptopService(engine)
    text = raw.decode("utf-8-sig")
    if args.command == "import-prices":
        result = service.import_observations_csv(text, principal)
        print(f"prices: {result['created']} recorded, {len(result['errors'])} rejected")
    else:
        result = service.import_leads_csv(text, LeadKind(args.kind), principal)
        print(
            f"leads: {result['created']} added, {len(result['duplicates'])} duplicate(s), {len(result['errors'])} rejected"
        )
    for error in result["errors"]:
        print(f"  {error}")
    if result["errors"] and not result["created"]:
        return 1
    marker.parent.mkdir(parents=True, exist_ok=True)
    marker.write_text(args.file.name, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
