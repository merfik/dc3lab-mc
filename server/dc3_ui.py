#!/usr/bin/env python3
"""Read-only HTTP server for DC3 Console.

Serves the static UI and a small read-only JSON API. There are no write
endpoints. Live mode runs exactly one fixed lab command:

    lab-manager.sh --profile <profile> status-json

The lab project is never modified.
"""

from __future__ import annotations

import argparse
import json
import mimetypes
import os
import sys
import threading
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

# Make the co-located lab_status module importable whether this file is run
# directly (`python3 server/dc3_ui.py`) or imported (`from server import dc3_ui`).
sys.path.insert(0, str(Path(__file__).resolve().parent))

from lab_status import (
    DEFAULT_LAB_ROOT,
    DEFAULT_PROFILE,
    DEFAULT_TIMEOUT,
    MOCK_FIXTURES,
    SCHEMA_VERSION,
    SnapshotError,
    empty_events_response,
    live_snapshot,
    load_fixture,
    mock_snapshot,
    read_power_events,
    read_json,
    run_status_json,
    snapshot_events,
    validate_snapshot,
)

ROOT = Path(__file__).resolve().parents[1]
PUBLIC = ROOT / "public"
FIXTURES = ROOT / "fixtures"
SCHEMA = ROOT / "schema" / "snapshot.schema.json"
DEFAULT_BIND = "127.0.0.1"
DEFAULT_PORT = 8765
CSP = (
    "default-src 'self'; "
    "script-src 'self'; "
    "style-src 'self'; "
    "connect-src 'self'; "
    "img-src 'self' data:; "
    "frame-ancestors 'none'; "
    "base-uri 'none'"
)


class Handler(BaseHTTPRequestHandler):
    server_version = "DC3Console/1.0"
    protocol_version = "HTTP/1.1"

    mode = "mock"
    fixture = "all-running"
    lab_root = DEFAULT_LAB_ROOT
    profile = DEFAULT_PROFILE
    timeout = DEFAULT_TIMEOUT

    def log_message(self, fmt: str, *args: object) -> None:
        sys.stderr.write(
            "%s - - [%s] %s\n"
            % (self.address_string(), self.log_date_time_string(), fmt % args)
        )

    def _security_headers(self) -> None:
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Permissions-Policy", "geolocation=(), microphone=(), camera=()")

    def _send_json(self, status: HTTPStatus, payload: Any) -> None:
        body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self._security_headers()
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _send_error(
        self,
        status: HTTPStatus,
        message: str,
        *,
        collector: str = "api",
    ) -> None:
        self._send_json(
            status,
            {
                "error": message,
                "collector": collector,
                "status": int(status),
            },
        )

    def _handle_events(self, query: dict[str, list[str]]) -> None:
        raw_limit = query.get("limit", ["100"])[0]
        try:
            limit = int(raw_limit)
        except (TypeError, ValueError):
            self._send_error(HTTPStatus.BAD_REQUEST, "limit must be an integer")
            return
        if limit < 1 or limit > 500:
            self._send_error(HTTPStatus.BAD_REQUEST, "limit must be between 1 and 500")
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
        except SnapshotError as exc:
            self._send_error(HTTPStatus.SERVICE_UNAVAILABLE, str(exc), collector="power-events")
            return
        self._send_json(HTTPStatus.OK, payload)

    def _handle_api(self, path: str, query: dict[str, list[str]]) -> None:
        if path == "/api/v1/snapshot":
            try:
                fixture = self.fixture
                requested = query.get("fixture", [""])[0]
                if requested:
                    if self.mode != "mock":
                        self._send_error(
                            HTTPStatus.BAD_REQUEST,
                            "fixture selection is only available in mock mode",
                        )
                        return
                    if requested not in MOCK_FIXTURES:
                        self._send_error(HTTPStatus.BAD_REQUEST, "unknown fixture")
                        return
                    fixture = requested
                if self.mode == "mock":
                    snapshot = mock_snapshot(FIXTURES, fixture)
                else:
                    snapshot = live_snapshot(self.lab_root, self.profile, self.timeout)
            except SnapshotError as exc:
                self._send_error(HTTPStatus.SERVICE_UNAVAILABLE, str(exc), collector="snapshot")
                return
            self._send_json(HTTPStatus.OK, snapshot)
            return

        if path == "/api/v1/events":
            self._handle_events(query)
            return

        if path == "/api/v1/healthz":
            self._send_json(
                HTTPStatus.OK,
                {
                    "ok": True,
                    "schema_version": SCHEMA_VERSION,
                    "read_only": True,
                    "mode": self.mode,
                    "profile": self.profile,
                    "fixture": self.fixture if self.mode == "mock" else None,
                },
            )
            return

        if path == "/api/v1/schema":
            try:
                schema = read_json(SCHEMA)
            except (OSError, json.JSONDecodeError):
                self._send_error(HTTPStatus.INTERNAL_SERVER_ERROR, "schema unavailable")
                return
            self._send_json(HTTPStatus.OK, schema)
            return

        self._send_error(HTTPStatus.NOT_FOUND, "unknown API endpoint")

    def _static_path(self, request_path: str) -> Path | None:
        raw = unquote(request_path)
        if "\x00" in raw or ".." in raw.split("/"):
            return None
        relative = raw.lstrip("/") or "index.html"
        candidate = (PUBLIC / relative).resolve()
        public_root = PUBLIC.resolve()
        if public_root not in candidate.parents:
            return None
        if not candidate.is_file():
            return None
        return candidate

    def _serve_static(self, path: str) -> None:
        candidate = self._static_path(path)
        if candidate is None:
            self._send_error(HTTPStatus.NOT_FOUND, "not found")
            return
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
            self._send_error(HTTPStatus.INTERNAL_SERVER_ERROR, "cannot read file")
            return
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-cache")
        self._security_headers()
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler contract
        parsed = urlparse(self.path)
        path = parsed.path
        query = parse_qs(parsed.query, keep_blank_values=True)
        if path.startswith("/api/"):
            self._handle_api(path, query)
            return
        self._serve_static(path)

    def do_HEAD(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler contract
        self.do_GET()

    def _method_not_allowed(self) -> None:
        body = json.dumps(
            {"error": "read-only API; only GET is allowed", "status": 405}
        ).encode("utf-8")
        # Do not read or reuse the request connection: a write method may carry
        # a body, and keeping the socket alive would make that body parse as a
        # pipelined request. Close after the 405 instead.
        self.close_connection = True
        self.send_response(HTTPStatus.METHOD_NOT_ALLOWED)
        self.send_header("Allow", "GET")
        self.send_header("Connection", "close")
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self._security_headers()
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self) -> None:  # noqa: N802
        self._method_not_allowed()

    def do_PUT(self) -> None:  # noqa: N802
        self._method_not_allowed()

    def do_PATCH(self) -> None:  # noqa: N802
        self._method_not_allowed()

    def do_DELETE(self) -> None:  # noqa: N802
        self._method_not_allowed()

    def do_OPTIONS(self) -> None:  # noqa: N802
        self._method_not_allowed()


def make_server(
    bind: str,
    port: int,
    *,
    mode: str,
    fixture: str,
    lab_root: Path,
    profile: str,
    timeout: float,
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
    return ThreadingHTTPServer((bind, port), BoundHandler)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="DC3 Console read-only UI server")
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
        )
    except OSError as exc:
        print(f"ERROR: cannot bind {args.bind}:{args.port}: {exc}", file=sys.stderr)
        return 2

    host, port = server.server_address[:2]
    print(f"DC3 Console ({mode}) on http://{host}:{port}")
    if mode == "mock":
        print(f"fixture: {args.fixture}")
    else:
        print(f"lab: {lab_root} profile: {args.profile}")
    print("read-only: no write endpoints")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nstopping", file=sys.stderr)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
