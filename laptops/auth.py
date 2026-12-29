"""Login for the laptop platform: password hashing and signed session tokens.

Standard library only (hashlib, hmac, secrets), so the repository still adds no
security dependency it cannot exercise. Passwords are stored as PBKDF2-SHA256
with a per-user salt. Tokens are HMAC-SHA256 signed and expire.

The signing secret comes from ``LAPTOP_AUTH_SECRET`` (at least 32 characters).
Without it no token can be issued or accepted: login fails closed.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import secrets
import threading
import time
from dataclasses import dataclass

from catalog.enums import UserRole

PBKDF2_ITERATIONS = 600_000
TOKEN_TTL_SECONDS = 12 * 60 * 60
MAX_FAILURES = 5
LOCKOUT_SECONDS = 15 * 60
SECRET_ENV = "LAPTOP_AUTH_SECRET"


class AuthError(Exception):
    """Login or token check failed. Messages are safe to show."""


def hash_password(password: str, *, iterations: int | None = None) -> str:
    if len(password) < 10:
        raise ValueError("password must be at least 10 characters")
    rounds = iterations or PBKDF2_ITERATIONS
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, rounds)
    return f"pbkdf2_sha256${rounds}${salt.hex()}${digest.hex()}"


def verify_password(password: str, stored: str) -> bool:
    try:
        scheme, rounds, salt_hex, digest_hex = stored.split("$")
    except ValueError:
        return False
    if scheme != "pbkdf2_sha256":
        return False
    digest = hashlib.pbkdf2_hmac(
        "sha256", password.encode("utf-8"), bytes.fromhex(salt_hex), int(rounds)
    )
    return hmac.compare_digest(digest.hex(), digest_hex)


def _secret() -> bytes:
    value = os.environ.get(SECRET_ENV, "")
    if len(value) < 32:
        raise AuthError(
            f"{SECRET_ENV} is not set (or shorter than 32 characters); login is disabled"
        )
    return value.encode("utf-8")


def _b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _unb64(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


@dataclass(frozen=True)
class Principal:
    username: str
    role: UserRole


def issue_token(principal: Principal, *, now: float | None = None) -> str:
    issued = int(now if now is not None else time.time())
    payload = {
        "sub": principal.username,
        "role": str(principal.role),
        "exp": issued + TOKEN_TTL_SECONDS,
    }
    body = _b64(
        json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
    )
    signature = _b64(hmac.new(_secret(), body.encode("ascii"), hashlib.sha256).digest())
    return f"{body}.{signature}"


def read_token(token: str, *, now: float | None = None) -> Principal:
    try:
        body, signature = token.split(".")
    except ValueError as exc:
        raise AuthError("malformed token") from exc
    expected = _b64(hmac.new(_secret(), body.encode("ascii"), hashlib.sha256).digest())
    if not hmac.compare_digest(expected, signature):
        raise AuthError("invalid token")
    payload = json.loads(_unb64(body))
    if int(payload.get("exp", 0)) < int(now if now is not None else time.time()):
        raise AuthError("token expired")
    return Principal(username=str(payload["sub"]), role=UserRole(payload["role"]))


class LoginThrottle:
    """Locks a username after repeated failures. In-memory, per process."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._failures: dict[str, list[float]] = {}

    def check(self, username: str, *, now: float | None = None) -> None:
        current = now if now is not None else time.time()
        with self._lock:
            recent = [
                t
                for t in self._failures.get(username, [])
                if current - t < LOCKOUT_SECONDS
            ]
            self._failures[username] = recent
            if len(recent) >= MAX_FAILURES:
                raise AuthError("too many failed attempts; try again later")

    def fail(self, username: str, *, now: float | None = None) -> None:
        with self._lock:
            self._failures.setdefault(username, []).append(
                now if now is not None else time.time()
            )

    def succeed(self, username: str) -> None:
        with self._lock:
            self._failures.pop(username, None)
