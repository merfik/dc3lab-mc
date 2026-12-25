#!/usr/bin/env python3
"""DC3 Control — authenticated control plane for the Datacenter-L-III lab.

Runs on 127.0.0.1:8766 beside the read-only console (:8765). It is a separate
product: login, sessions, CSRF, role-based authorisation, an allowlisted action
registry, a serialized job queue, and an append-only audit log.

No user-supplied string ever reaches a shell. Every mutation is a fixed argv
built from the snapshot and executed by control/runner.py. Mutations are
disabled by default; pass --enable-mutations to allow real lab writes.
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import mimetypes
import os
import secrets
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "server"))

from lab_status import (  # noqa: E402
    DEFAULT_LAB_ROOT,
    DEFAULT_PROFILE,
    DEFAULT_TIMEOUT,
    MOCK_FIXTURES,
    SCHEMA_VERSION,
    empty_events_response,
    live_snapshot,
    load_fixture,
    mock_snapshot,
    read_power_events,
    read_json,
    validate_snapshot,
)

from control import auth, actions, audit, jobs, runner  # noqa: E402

DEFAULT_BIND = "127.0.0.1"
DEFAULT_PORT = 8766
CSP = (
    "default-src 'self'; "
    "script-src 'self'; "
    "style-src 'self'; "
    "connect-src 'self'; "
    "img-src 'self' data:; "
    "frame-ancestors 'none'; "
    "base-uri 'none'"
)
PUBLIC = ROOT / "public"
CONTROL_PUBLIC = ROOT / "control" / "public"
FIXTURES = ROOT / "fixtures"
BODY_LIMIT = 65536

auth.load_sessions()


class ControlError(Exception):
    def __init__(self, status: HTTPStatus, message: str, collector: str = "control"):
        super().__init__(message)
        self.status = status
        self.message = message
        self.collector = collector


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def require_session(handler: BaseHTTPRequestHandler) -> dict[str, Any]:
    token = handler.cookies.get(auth.SESSION_COOKIE)
    session = auth.get_session(token)
    if not session:
        raise ControlError(HTTPStatus.UNAUTHORIZED, "authentication required")
    return session


def require_csrf(handler: BaseHTTPRequestHandler, session: dict[str, Any]) -> None:
    provided = handler.headers.get(auth.CSRF_HEADER)
    origin = handler.headers.get("Origin")
    host = handler.headers.get("Host", "")
    if not provided or not auth.validate_origin(origin, host):
        raise ControlError(HTTPStatus.FORBIDDEN, "CSRF or origin check failed")
    expected = session.get("csrf_token")
    if not expected or not secrets.compare_digest(provided, expected):
        raise ControlError(HTTPStatus.FORBIDDEN, "invalid CSRF token")


_ACTION_ROLE_RANK = {"operator": 1, "admin": 2}


def require_action_role(session: dict[str, Any], aid: Any) -> None:
    """Enforce an action's declared minimum role against the session role.

    Without this the `role` field on actions is decorative and an admin-only
    action registered in the future would fail open. Unknown/malformed actions
    fall through to validate_params, which rejects them with a cleaner error.
    """
    if not isinstance(aid, str):
        return
    try:
        required = actions.get_action(aid).get("role", "operator")
    except actions.ActionError:
        return
    have = _ACTION_ROLE_RANK.get(str(session.get("role")), 0)
    need = _ACTION_ROLE_RANK.get(required, 1)
    if have < need:
        audit.append(actor=session.get("username"), action=aid, result="denied",
                     detail=f"role {session.get('role')!r} below required {required!r}")
        raise ControlError(
            HTTPStatus.FORBIDDEN,
            f"role '{session.get('role')}' may not perform '{required}' actions",
        )


def _security_headers(handler: BaseHTTPRequestHandler) -> None:
    handler.send_header("Content-Security-Policy", CSP)
    handler.send_header("X-Content-Type-Options", "nosniff")
    handler.send_header("X-Frame-Options", "DENY")
    handler.send_header("Referrer-Policy", "no-referrer")
    handler.send_header("Permissions-Policy", "geolocation=(), microphone=(), camera=()")


def _send_json(handler: BaseHTTPRequestHandler, status: HTTPStatus, payload: Any) -> None:
    body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    handler.send_response(status)
    handler.send_header("Content-Type", "application/json; charset=utf-8")
    handler.send_header("Content-Length", str(len(body)))
    handler.send_header("Cache-Control", "no-store")
    _security_headers(handler)
    handler.end_headers()
    if handler.command != "HEAD":
        handler.wfile.write(body)


def _send_error(handler: BaseHTTPRequestHandler, status: HTTPStatus, message: str, *, collector: str = "control") -> None:
    _send_json(handler, status, {"error": message, "collector": collector, "status": int(status)})


def _read_body(handler: BaseHTTPRequestHandler) -> bytes:
    raw = handler.headers.get("Content-Length", "0") or "0"
    try:
        length = int(raw)
    except ValueError:
        raise ControlError(HTTPStatus.BAD_REQUEST, "invalid Content-Length")
    # Negative lengths would pass the size check and make rfile.read() block
    # until client EOF, pinning a handler thread.
    if length < 0:
        raise ControlError(HTTPStatus.BAD_REQUEST, "invalid Content-Length")
    if length > BODY_LIMIT:
        raise ControlError(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, "request body too large")
    return handler.rfile.read(length)


def _parse_json(handler: BaseHTTPRequestHandler) -> Any:
    try:
        return json.loads(_read_body(handler).decode("utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError, ControlError):
        raise ControlError(HTTPStatus.BAD_REQUEST, "invalid JSON body")


class Handler(BaseHTTPRequestHandler):
    server_version = "DC3Control/1.0"
    protocol_version = "HTTP/1.1"

    mode: str = "mock"
    fixture: str = "all-running"
    lab_root: Path = DEFAULT_LAB_ROOT
    profile: str = DEFAULT_PROFILE
    timeout: float = DEFAULT_TIMEOUT
    enable_mutations: bool = False

    def log_message(self, fmt: str, *args: object) -> None:
        sys.stderr.write(
            "%s - - [%s] %s\n"
            % (self.address_string(), self.log_date_time_string(), fmt % args)
        )

    @property
    def cookies(self) -> dict[str, Any]:
        cookies: dict[str, Any] = {}
        for part in (self.headers.get("Cookie") or "").split(";"):
            part = part.strip()
            if not part or "=" not in part:
                continue
            name, value = part.split("=", 1)
            cookies[name] = value
        return cookies

    # ---------- static ----------
    def _static_candidates(self, request_path: str) -> list[Path]:
        raw = unquote(request_path)
        if "\x00" in raw or ".." in raw.split("/"):
            return []
        relative = raw.lstrip("/")
        if not relative:
            return []
        return [CONTROL_PUBLIC / relative, PUBLIC / relative]

    def _serve_static(self, path: str) -> None:
        for candidate in self._static_candidates(path):
            candidate = candidate.resolve()
            public_roots = [CONTROL_PUBLIC.resolve(), PUBLIC.resolve()]
            if not any(root in candidate.parents for root in public_roots):
                continue
            if not candidate.is_file():
                continue
            content_type, _ = mimetypes.guess_type(candidate.name)
            if content_type is None:
                content_type = "application/octet-stream"
            if content_type.startswith("text/") or content_type in (
                "application/javascript",
                "application/json",
                "image/svg+xml",
            ):
                content_type = f"{content_type}; charset=utf-8"
            try:
                body = candidate.read_bytes()
            except OSError:
                _send_error(self,HTTPStatus.INTERNAL_SERVER_ERROR, "cannot read file")
                return
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-cache")
            _security_headers(self)
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
            return
        _send_error(self,HTTPStatus.NOT_FOUND, "not found")

    # ---------- snapshot / events ----------
    def _snapshot(self) -> dict[str, Any]:
        if self.mode == "mock":
            return mock_snapshot(FIXTURES, self.fixture)
        return live_snapshot(self.lab_root, self.profile, self.timeout)

    # ---------- routing ----------
    def do_GET(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path
        query = parse_qs(parsed.query, keep_blank_values=True)
        try:
            self._route_get(parsed, path, query)
        except ControlError as exc:
            _send_error(self, exc.status, exc.message, collector=exc.collector)
        except Exception:  # noqa: BLE001
            _send_error(self, HTTPStatus.INTERNAL_SERVER_ERROR, "internal error")

    def _route_get(self, parsed: Any, path: str, query: dict) -> None:
        if path == "/" or path == "/index.html":
            session = self._current_session()
            if session:
                self._serve_static("/control/control.html")
            else:
                self._serve_static("/login.html")
            return
        if path == "/login":
            self._serve_static("/login.html")
            return
        if path.startswith("/api/v1/auth/session"):
            session = self._current_session()
            if not session:
                _send_json(self,HTTPStatus.OK, {"authenticated": False})
                return
            _send_json(self,
                HTTPStatus.OK,
                {"authenticated": True, "username": session["username"], "role": session["role"]},
            )
            return
        if path.startswith("/api/v1/control/snapshot"):
            # Topology is sensitive (hosts, IPs, MACs, OOB, BMC ports):
            # authenticated sessions only. healthz/schema stay open.
            require_session(self)
            try:
                snapshot = self._snapshot()
            except Exception as exc:  # noqa: BLE001
                _send_error(self,HTTPStatus.SERVICE_UNAVAILABLE, str(exc), collector="snapshot")
                return
            _send_json(self,HTTPStatus.OK, snapshot)
            return
        if path.startswith("/api/v1/control/events"):
            require_session(self)
            raw_limit = query.get("limit", ["100"])[0]
            try:
                limit = int(raw_limit)
            except (TypeError, ValueError):
                _send_error(self,HTTPStatus.BAD_REQUEST, "limit must be an integer")
                return
            if limit < 1 or limit > 500:
                _send_error(self,HTTPStatus.BAD_REQUEST, "limit must be between 1 and 500")
                return
            try:
                if self.mode == "mock":
                    snapshot = mock_snapshot(FIXTURES, self.fixture)
                    payload = empty_events_response(snapshot, limit)
                else:
                    events = read_power_events(self.lab_root, limit)
                    payload = {
                        "schema_version": SCHEMA_VERSION,
                        "generated_at": utc_now(),
                        "read_only": True,
                        "events": events,
                    }
            except Exception as exc:  # noqa: BLE001
                _send_error(self,HTTPStatus.SERVICE_UNAVAILABLE, str(exc), collector="power-events")
                return
            _send_json(self,HTTPStatus.OK, payload)
            return
        if path.startswith("/api/v1/control/healthz"):
            _send_json(self,
                HTTPStatus.OK,
                {
                    "ok": True,
                    "schema_version": SCHEMA_VERSION,
                    "read_only": True,
                    "mode": self.mode,
                    "mutations": self.enable_mutations,
                    "profile": self.profile,
                    "fixture": self.fixture if self.mode == "mock" else None,
                },
            )
            return
        if path.startswith("/api/v1/control/schema"):
            try:
                schema = read_json(Path(__file__).resolve().parents[1] / "schema" / "snapshot.schema.json")
            except (OSError, json.JSONDecodeError):
                _send_error(self,HTTPStatus.INTERNAL_SERVER_ERROR, "schema unavailable")
                return
            _send_json(self,HTTPStatus.OK, schema)
            return
        if path.startswith("/api/v1/control/actions"):
            require_session(self)
            _send_json(self,HTTPStatus.OK, {"actions": actions.list_actions()})
            return
        if path.startswith("/api/v1/control/jobs"):
            session = require_session(self)
            job_id = path.rsplit("/", 1)[-1] if path.count("/") > 3 else ""
            if job_id and job_id != "jobs":
                job = jobs.get(job_id)
                if not job:
                    _send_error(self,HTTPStatus.NOT_FOUND, "unknown job")
                    return
                _send_json(self,HTTPStatus.OK, job)
            else:
                _send_json(self,HTTPStatus.OK, {"jobs": jobs.list_jobs()})
            return
        if path.startswith("/api/v1/control/audit"):
            session = require_session(self)
            self._serve_audit()
            return
        self._serve_static(path)

    def _serve_audit(self) -> None:
        entries: list[dict[str, Any]] = []
        try:
            lines = audit.AUDIT_FILE.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            lines = []
        for line in lines[-200:]:
            line = line.strip()
            if not line:
                continue
            try:
                entries.append(json.loads(line))
            except json.JSONDecodeError:
                continue
        _send_json(self,HTTPStatus.OK, {"audit": entries})

    def _current_session(self) -> dict[str, Any] | None:
        token = self.cookies.get(auth.SESSION_COOKIE)
        return auth.get_session(token)

    def do_HEAD(self) -> None:  # noqa: N802
        self.do_GET()

    def _method_not_allowed(self) -> None:
        body = json.dumps({"error": "only GET/POST allowed", "status": 405}).encode("utf-8")
        self.close_connection = True
        self.send_response(HTTPStatus.METHOD_NOT_ALLOWED)
        self.send_header("Allow", "GET, POST")
        self.send_header("Connection", "close")
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        _security_headers(self)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_POST(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path
        try:
            if path == "/api/v1/auth/login":
                self._handle_login()
            elif path == "/api/v1/auth/logout":
                self._handle_logout()
            elif path == "/api/v1/control/preview":
                self._handle_preview()
            elif path == "/api/v1/control/execute":
                self._handle_execute()
            else:
                self._method_not_allowed()
        except ControlError as exc:
            audit.append(
                actor=(self._current_session() or {}).get("username"),
                action=path,
                result="denied",
                detail=exc.message,
            )
            _send_error(self,exc.status, exc.message, collector=exc.collector)
        except Exception as exc:  # noqa: BLE001
            audit.append(actor=None, action=path, result="error", detail=str(exc))
            _send_error(self,HTTPStatus.INTERNAL_SERVER_ERROR, "internal error")

    def do_PUT(self) -> None:  # noqa: N802
        self._method_not_allowed()

    def do_PATCH(self) -> None:  # noqa: N802
        self._method_not_allowed()

    def do_DELETE(self) -> None:  # noqa: N802
        self._method_not_allowed()

    def do_OPTIONS(self) -> None:  # noqa: N802
        self._method_not_allowed()

    # ---------- auth ----------
    def _handle_login(self) -> None:
        origin = self.headers.get("Origin")
        host = self.headers.get("Host", "")
        if not auth.validate_origin(origin, host):
            audit.append(actor=None, action="login", result="denied", detail="origin check failed")
            _send_error(self, HTTPStatus.FORBIDDEN, "origin check failed")
            return
        client = self.address_string()
        if not auth.login_rate_ok(client):
            audit.append(actor=None, action="login", result="denied", detail="rate limited")
            _send_error(self,HTTPStatus.TOO_MANY_REQUESTS, "too many login attempts")
            return
        body = _parse_json(self)
        username = body.get("username", "")
        password = body.get("password", "")
        ok, role = auth.verify_password(username, password)
        auth.record_login_attempt(client, ok)
        if not ok:
            audit.append(actor=username, action="login", result="denied", detail="invalid credentials")
            _send_error(self,HTTPStatus.UNAUTHORIZED, "invalid credentials")
            return
        session_token = auth.create_session(username, role, client)
        csrf = auth.csrf_token()
        with auth._lock:
            sess = auth._sessions.get(session_token)
            if isinstance(sess, dict):
                sess["csrf_token"] = csrf
                auth._persist_sessions()
        audit.append(actor=username, action="login", result="ok")
        body_out = json.dumps({"ok": True, "username": username, "role": role}).encode("utf-8")
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body_out)))
        self.send_header("Cache-Control", "no-store")
        _security_headers(self)
        self.send_header(
            "Set-Cookie",
            f"{auth.SESSION_COOKIE}={session_token}; Path=/; HttpOnly; SameSite=Strict",
        )
        self.send_header(
            "Set-Cookie",
            f"{auth.CSRF_COOKIE}={csrf}; Path=/; SameSite=Strict",
        )
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body_out)

    def _handle_logout(self) -> None:
        session = require_session(self)
        token = self.cookies.get(auth.SESSION_COOKIE)
        auth.destroy_session(token)
        audit.append(actor=session.get("username"), action="logout", result="ok")
        body_out = json.dumps({"ok": True}).encode("utf-8")
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body_out)))
        self.send_header("Cache-Control", "no-store")
        _security_headers(self)
        self.send_header("Set-Cookie", f"{auth.SESSION_COOKIE}=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict")
        self.send_header("Set-Cookie", f"{auth.CSRF_COOKIE}=; Path=/; Max-Age=0; SameSite=Strict")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body_out)

    # ---------- actions ----------
    def _handle_preview(self) -> None:
        session = require_session(self)
        require_csrf(self, session)
        body = _parse_json(self)
        aid = body.get("action")
        params = body.get("params", {})
        if not isinstance(params, dict):
            raise ControlError(HTTPStatus.BAD_REQUEST, "params must be an object")
        require_action_role(session, aid)
        try:
            snapshot = self._snapshot()
        except Exception as exc:  # noqa: BLE001
            raise ControlError(HTTPStatus.SERVICE_UNAVAILABLE, str(exc), collector="snapshot")
        try:
            cleaned = actions.validate_params(aid, params, snapshot)
        except actions.ActionError as exc:
            audit.append(actor=session.get("username"), action=aid, result="denied", detail=str(exc))
            _send_error(self,HTTPStatus.BAD_REQUEST, str(exc), collector="validation")
            return
        argv = actions.build_argv(aid, cleaned)
        dry_run_native = aid in actions.DRY_RUN_NATIVE
        if dry_run_native:
            preview_argv = list(argv) + ["--dry-run"]
            result = runner.run_command(preview_argv, timeout=self.timeout, fake=not self.enable_mutations)
            preview = {
                "mode": "dry-run",
                "argv": argv,
                "exit_code": result.exit_code,
                "stdout": result.stdout,
                "stderr": result.stderr,
            }
        else:
            preview = {
                "mode": "simulated",
                "argv": argv,
                "stdout": f"[simulated] would run: {' '.join(argv)}\n",
                "stderr": "",
            }
        token = hashlib.sha256(os.urandom(24)).hexdigest()
        with auth._lock:
            if not hasattr(auth, "_confirm_tokens"):
                auth._confirm_tokens = {}
            auth._confirm_tokens[token] = {
                "action": aid,
                "params": cleaned,
                "actor": session.get("username"),
                "expires_at": time.time() + 300,
            }
        audit.append(
            actor=session.get("username"), action=aid, result="preview", detail="; ".join(argv)
        )
        _send_json(self,
            HTTPStatus.OK,
            {
                "action": aid,
                "profile": cleaned.get("profile"),
                "preview": preview,
                "confirm_token": token,
                "confirm_expires_in": 300,
                "mutations_enabled": self.enable_mutations,
            },
        )

    def _handle_execute(self) -> None:
        if not self.enable_mutations:
            audit.append(actor=None, action="execute", result="denied", detail="mutations disabled")
            _send_error(self,HTTPStatus.FORBIDDEN, "mutations are disabled; start with --enable-mutations")
            return
        session = require_session(self)
        require_csrf(self, session)
        body = _parse_json(self)
        aid = body.get("action")
        params = body.get("params", {})
        token = body.get("confirm_token", "")
        if not isinstance(params, dict) or not token:
            raise ControlError(HTTPStatus.BAD_REQUEST, "action, params, and confirm_token are required")
        with auth._lock:
            tokens = getattr(auth, "_confirm_tokens", {})
            record = tokens.get(token)
        if not isinstance(record, dict):
            audit.append(actor=session.get("username"), action=aid, result="denied", detail="missing or expired confirm token")
            _send_error(self,HTTPStatus.BAD_REQUEST, "missing or expired confirm token")
            return
        if record.get("action") != aid:
            audit.append(actor=session.get("username"), action=aid, result="denied", detail="confirm token action mismatch")
            _send_error(self,HTTPStatus.BAD_REQUEST, "confirm token does not match action")
            return
        if record.get("actor") != session.get("username"):
            audit.append(actor=session.get("username"), action=aid, result="denied", detail="confirm token actor mismatch")
            _send_error(self,HTTPStatus.FORBIDDEN, "confirm token issued to another user")
            return
        if time.time() > record.get("expires_at", 0):
            audit.append(actor=session.get("username"), action=aid, result="denied", detail="confirm token expired")
            _send_error(self,HTTPStatus.BAD_REQUEST, "confirm token expired")
            return
        # Roles can change between preview and execute: re-check.
        require_action_role(session, aid)
        # Consume the one-time token.
        with auth._lock:
            tokens = getattr(auth, "_confirm_tokens", {})
            tokens.pop(token, None)

        cleaned = record["params"]
        argv = actions.build_argv(aid, cleaned)

        def run() -> runner.JobResult:
            return runner.run_command(argv, timeout=self.timeout, fake=not self.enable_mutations)

        job_id = jobs.create(aid, cleaned, run)
        audit.append(
            actor=session.get("username"), action=aid, result="ok",
            detail=f"job {job_id}: " + " ".join(argv),
        )
        _send_json(self,HTTPStatus.ACCEPTED, {"job_id": job_id, "action": aid, "status": "queued"})


def make_server(
    bind: str,
    port: int,
    *,
    mode: str,
    fixture: str,
    lab_root: Path,
    profile: str,
    timeout: float,
    enable_mutations: bool,
) -> ThreadingHTTPServer:
    if mode not in ("mock", "live"):
        raise ValueError("mode must be mock or live")
    if mode == "mock" and fixture not in MOCK_FIXTURES:
        raise ValueError(f"unknown fixture: {fixture}")

    class BoundHandler(Handler):
        pass

    BoundHandler.mode = mode
    BoundHandler.fixture = fixture
    BoundHandler.lab_root = lab_root
    BoundHandler.profile = profile
    BoundHandler.timeout = timeout
    BoundHandler.enable_mutations = enable_mutations
    return ThreadingHTTPServer((bind, port), BoundHandler)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="DC3 Control authenticated control plane")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--mock", action="store_true", help="serve fixtures (default)")
    group.add_argument("--live", action="store_true", help="serve live lab status")
    parser.add_argument("--fixture", default="all-running", choices=MOCK_FIXTURES)
    parser.add_argument(
        "--lab-root",
        default=os.environ.get("DC3_LAB_ROOT", str(DEFAULT_LAB_ROOT)),
        help="lab project root (default: DC3_LAB_ROOT or current directory)",
    )
    parser.add_argument("--profile", default=DEFAULT_PROFILE)
    parser.add_argument("--bind", default=DEFAULT_BIND)
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT)
    parser.add_argument(
        "--enable-mutations",
        action="store_true",
        help="allow real lab writes (default: disabled / fake mode)",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    mode = "live" if args.live else "mock"
    lab_root = Path(args.lab_root).expanduser().resolve()

    if mode == "live":
        if not lab_root.is_dir():
            print(f"ERROR: lab root not found: {lab_root}", file=sys.stderr)
            return 2
        if not (lab_root / "lab-manager.sh").is_file():
            print(f"ERROR: lab-manager.sh not found under {lab_root}", file=sys.stderr)
            return 2

    try:
        server = make_server(
            args.bind,
            args.port,
            mode=mode,
            fixture=args.fixture,
            lab_root=lab_root,
            profile=args.profile,
            timeout=args.timeout,
            enable_mutations=args.enable_mutations,
        )
    except OSError as exc:
        print(f"ERROR: cannot bind {args.bind}:{args.port}: {exc}", file=sys.stderr)
        return 2

    host, port = server.server_address[:2]
    print(f"DC3 Control ({mode}) on http://{host}:{port}")
    if mode == "mock":
        print(f"fixture: {args.fixture}")
    else:
        print(f"lab: {lab_root} profile: {args.profile}")
    print(f"mutations: {'enabled' if args.enable_mutations else 'disabled (fake mode)'}")
    print("auth: single operator; sessions + CSRF + audit")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nstopping", file=sys.stderr)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
