"""Authentication, sessions, and CSRF for DC3 Control.

Single local operator. Passwords are hashed with scrypt and stored outside the
repository in `.state/control/users.json` (mode 0600). There is no default
password; an operator is created with `control/manage_users.py`.

Session cookies are HttpOnly + SameSite=Strict. State-changing requests require
a CSRF token via the `X-CSRF-Token` header and a matching `Origin`. Login is
rate-limited per client address.
"""

from __future__ import annotations

import hashlib
import json
import os
import secrets
import threading
import time
from http import HTTPStatus
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
STATE_DIR = ROOT / ".state" / "control"
USERS_FILE = STATE_DIR / "users.json"
SESSIONS_FILE = STATE_DIR / "sessions.json"

SESSION_TTL_SEC = 4 * 60 * 60      # idle / absolute session lifetime
LOGIN_RATE_LIMIT_SEC = 5           # minimum seconds between failed login attempts
MAX_LOGIN_ATTEMPTS = 5
SESSION_COOKIE = "dc3_session"
CSRF_COOKIE = "dc3_csrf"
CSRF_HEADER = "X-CSRF-Token"

_lock = threading.RLock()
_users: dict[str, dict[str, Any]] = {}
_sessions: dict[str, dict[str, Any]] = {}
_login_attempts: dict[str, list[float]] = {}  # client -> timestamps


def ensure_state_dir() -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(STATE_DIR, 0o700)
    except OSError:
        pass


def load_users() -> dict[str, dict[str, Any]]:
    ensure_state_dir()
    with _lock:
        if not USERS_FILE.is_file():
            return {}
        try:
            data = json.loads(USERS_FILE.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {}
        return data if isinstance(data, dict) else {}


def save_users(users: dict[str, dict[str, Any]]) -> None:
    ensure_state_dir()
    tmp = USERS_FILE.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(users, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, USERS_FILE)
    try:
        os.chmod(USERS_FILE, 0o600)
    except OSError:
        pass


def create_user(username: str, password: str, role: str = "operator") -> None:
    if not username or not password:
        raise ValueError("username and password are required")
    if role not in ("operator", "admin"):
        raise ValueError("role must be operator or admin")
    users = load_users()
    if username in users:
        raise ValueError(f"user already exists: {username}")
    salt = secrets.token_bytes(16)
    key = hashlib.scrypt(
        password.encode("utf-8"),
        salt=salt,
        n=2**14,
        r=8,
        p=1,
        dklen=32,
    )
    users[username] = {
        "role": role,
        "salt": salt.hex(),
        "key": key.hex(),
        "created_at": time.time(),
    }
    save_users(users)


def verify_password(username: str, password: str) -> tuple[bool, str | None]:
    users = load_users()
    record = users.get(username)
    if not isinstance(record, dict):
        return False, None
    try:
        salt = bytes.fromhex(record["salt"])
        key = bytes.fromhex(record["key"])
    except (KeyError, ValueError):
        return False, record.get("role")
    expected = hashlib.scrypt(
        password.encode("utf-8"),
        salt=salt,
        n=2**14,
        r=8,
        p=1,
        dklen=32,
    )
    if secrets.compare_digest(expected, key):
        return True, record.get("role")
    return False, record.get("role")


def _now() -> float:
    return time.time()


def create_session(username: str, role: str, client: str) -> str:
    with _lock:
        token = secrets.token_urlsafe(32)
        _sessions[token] = {
            "username": username,
            "role": role,
            "created_at": _now(),
            "last_used_at": _now(),
            "client": client,
        }
        _persist_sessions()
        return token


def get_session(token: str | None) -> dict[str, Any] | None:
    if not token:
        return None
    with _lock:
        session = _sessions.get(token)
        if not isinstance(session, dict):
            return None
        if _now() - session.get("last_used_at", 0) > SESSION_TTL_SEC:
            _sessions.pop(token, None)
            _persist_sessions()
            return None
        session["last_used_at"] = _now()
        _persist_sessions()
        return session


def destroy_session(token: str | None) -> None:
    if not token:
        return
    with _lock:
        _sessions.pop(token, None)
        _persist_sessions()


def _persist_sessions() -> None:
    ensure_state_dir()
    tmp = SESSIONS_FILE.with_suffix(".json.tmp")
    try:
        tmp.write_text(json.dumps(_sessions, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp, SESSIONS_FILE)
        os.chmod(SESSIONS_FILE, 0o600)
    except OSError:
        pass


def load_sessions() -> None:
    """Load persisted sessions from disk (startup only)."""
    global _sessions
    with _lock:
        if not SESSIONS_FILE.is_file():
            _sessions = {}
            return
        try:
            data = json.loads(SESSIONS_FILE.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            _sessions = {}
            return
        if isinstance(data, dict):
            _sessions = data  # type: ignore[assignment]


def login_rate_ok(client: str) -> bool:
    with _lock:
        now = _now()
        attempts = [t for t in _login_attempts.get(client, []) if now - t < 300]
        if len(attempts) >= MAX_LOGIN_ATTEMPTS:
            return False
        _login_attempts[client] = attempts
        return True


def record_login_attempt(client: str, success: bool) -> None:
    with _lock:
        now = _now()
        attempts = [t for t in _login_attempts.get(client, []) if now - t < 300]
        if success:
            _login_attempts[client] = []
            return
        attempts.append(now)
        _login_attempts[client] = attempts


def csrf_token() -> str:
    return secrets.token_urlsafe(24)


def validate_origin(origin: str | None, host: str) -> bool:
    """The Origin must match the control server host exactly."""
    if not origin:
        return False
    try:
        from urllib.parse import urlparse

        parsed = urlparse(origin)
        return parsed.netloc == host and parsed.scheme in ("http", "https")
    except Exception:
        return False
