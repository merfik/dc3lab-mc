#!/usr/bin/env python3
"""Integration tests for the DC3 Control server (mock mode, mutations off)."""

from __future__ import annotations

import http.client
import json
import sys
import tempfile
import threading
import unittest
from http import HTTPStatus
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "server"))

from control import actions, audit, auth, server  # noqa: E402

WATCHDOG_TIMEOUT = 5


class ControlClient:
    def __init__(self, host: str, port: int):
        self.host = host
        self.port = port
        self.session_cookie = None
        self.csrf_cookie = None

    def request(self, method: str, path: str, body: dict | None = None,
                with_csrf: bool = True, origin: bool = True) -> tuple[int, dict]:
        headers = {"Accept": "application/json", "Content-Type": "application/json"}
        if self.session_cookie:
            cookie = f"dc3_session={self.session_cookie}"
            if self.csrf_cookie:
                cookie += f"; dc3_csrf={self.csrf_cookie}"
            headers["Cookie"] = cookie
        if with_csrf and self.csrf_cookie:
            headers["X-CSRF-Token"] = self.csrf_cookie
        if origin:
            headers["Origin"] = f"http://{self.host}:{self.port}"
        conn = http.client.HTTPConnection(self.host, self.port, timeout=WATCHDOG_TIMEOUT)
        payload = json.dumps(body).encode("utf-8") if body is not None else None
        conn.request(method, path, body=payload, headers=headers)
        resp = conn.getresponse()
        raw = resp.read()
        conn.close()
        for part in resp.headers.get_all("Set-Cookie") or []:
            if "dc3_session=" in part:
                self.session_cookie = part.split("dc3_session=")[1].split(";")[0].strip()
            if "dc3_csrf=" in part:
                self.csrf_cookie = part.split("dc3_csrf=")[1].split(";")[0].strip()
        try:
            return resp.status, json.loads(raw.decode("utf-8"))
        except json.JSONDecodeError:
            return resp.status, {}

    def logout(self) -> None:
        try:
            self.request("POST", "/api/v1/auth/logout", body={})
        except Exception:
            pass
        self.session_cookie = None
        self.csrf_cookie = None


class ControlServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory()
        state_dir = Path(cls.tmp.name)
        auth.STATE_DIR = state_dir / "state"
        auth.USERS_FILE = auth.STATE_DIR / "users.json"
        auth.SESSIONS_FILE = auth.STATE_DIR / "sessions.json"
        auth.ensure_state_dir()
        audit.AUDIT_FILE = auth.STATE_DIR / "audit.jsonl"
        auth.create_user("operator", "correct-horse", "operator")
        cls.server = server.make_server(
            "127.0.0.1", 0,
            mode="mock",
            fixture="all-running",
            lab_root=ROOT.parent / "datacenter-L-III",
            profile="tier3-dc",
            timeout=5.0,
            enable_mutations=False,
        )
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.host, cls.port = cls.server.server_address[:2]

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=5)
        cls.tmp.cleanup()

    def setUp(self) -> None:
        self.client = ControlClient(self.host, self.port)

    def tearDown(self) -> None:
        self.client.logout()

    def login(self) -> bool:
        status, body = self.client.request("POST", "/api/v1/auth/login",
                                           body={"username": "operator", "password": "correct-horse"})
        self.assertEqual(status, 200)
        self.assertEqual(body.get("username"), "operator")
        return True

    def test_healthz(self) -> None:
        status, body = self.client.request("GET", "/api/v1/control/healthz", with_csrf=False)
        self.assertEqual(status, 200)
        self.assertTrue(body["ok"])
        self.assertFalse(body["mutations"])

    def test_requires_auth(self) -> None:
        status, body = self.client.request("GET", "/api/v1/control/actions")
        self.assertEqual(status, 401)

    def test_login_wrong_password(self) -> None:
        status, _ = self.client.request("POST", "/api/v1/auth/login",
                                        body={"username": "operator", "password": "wrong"})
        self.assertEqual(status, 401)

    def test_login_missing_origin_rejected(self) -> None:
        status, _ = self.client.request("POST", "/api/v1/auth/login",
                                        body={"username": "operator", "password": "correct-horse"},
                                        origin=False)
        self.assertEqual(status, 403)

    def test_authed_reads_succeed(self) -> None:
        self.login()
        for path in ("/api/v1/control/actions", "/api/v1/control/jobs", "/api/v1/control/audit"):
            status, _ = self.client.request("GET", path)
            self.assertEqual(status, 200, path)

    def test_sensitive_reads_rejected_unauthenticated(self) -> None:
        # No session cookie at all: topology-bearing and job/audit endpoints
        # must refuse with 401 (healthz/schema stay open on purpose).
        for path in ("/api/v1/control/actions", "/api/v1/control/jobs",
                     "/api/v1/control/audit", "/api/v1/control/snapshot",
                     "/api/v1/control/events?limit=10"):
            status, _ = self.client.request("GET", path)
            self.assertEqual(status, 401, path)
        for path in ("/api/v1/control/healthz", "/api/v1/control/schema"):
            status, _ = self.client.request("GET", path, with_csrf=False)
            self.assertEqual(status, 200, path)

    def test_action_role_enforcement(self) -> None:
        # An action declared admin-only must deny an operator session and
        # allow an admin session. The registry entry is temporary.
        actions.ACTIONS["__test_admin_action"] = {
            "label": "test", "description": "test", "risk": "high",
            "role": "admin", "confirm": True, "params": {},
            "argv_builder": None,
        }
        try:
            with self.assertRaises(server.ControlError) as ctx:
                server.require_action_role(
                    {"username": "op", "role": "operator"}, "__test_admin_action")
            self.assertEqual(ctx.exception.status, HTTPStatus.FORBIDDEN)
            # Must not raise for a sufficient role, nor for unknown actions
            # (those fall through to validate_params).
            server.require_action_role(
                {"username": "ad", "role": "admin"}, "__test_admin_action")
            server.require_action_role(
                {"username": "op", "role": "operator"}, "__no_such_action")
        finally:
            actions.ACTIONS.pop("__test_admin_action", None)

    def test_snapshot(self) -> None:
        self.login()
        status, body = self.client.request("GET", "/api/v1/control/snapshot")
        self.assertEqual(status, 200)
        self.assertEqual(body.get("schema_version"), "1.0")
        self.assertTrue(body.get("lab", {}).get("mock"))

    def test_preview_returns_token(self) -> None:
        self.login()
        status, body = self.client.request(
            "POST", "/api/v1/control/preview",
            body={"action": "vm.start", "params": {"host": "srv-main-01"}},
        )
        self.assertEqual(status, 200)
        self.assertEqual(body["action"], "vm.start")
        self.assertFalse(body["mutations_enabled"])
        self.assertIn("confirm_token", body)
        self.assertIn(body["preview"]["mode"], ("simulated", "dry-run"))

    def test_execute_denied_when_mutations_disabled(self) -> None:
        self.login()
        status, preview = self.client.request(
            "POST", "/api/v1/control/preview",
            body={"action": "vm.start", "params": {"host": "srv-main-01"}},
        )
        status, body = self.client.request(
            "POST", "/api/v1/control/execute",
            body={"action": "vm.start", "params": {"host": "srv-main-01"},
                  "confirm_token": preview["confirm_token"]},
        )
        self.assertEqual(status, 403)

    def test_preview_without_csrf_rejected(self) -> None:
        self.login()
        status, _ = self.client.request(
            "POST", "/api/v1/control/preview",
            body={"action": "vm.start", "params": {"host": "srv-main-01"}},
            with_csrf=False,
        )
        self.assertEqual(status, 403)

    def test_unknown_action_denied(self) -> None:
        self.login()
        status, _ = self.client.request(
            "POST", "/api/v1/control/preview",
            body={"action": "not.a.real.action", "params": {}},
        )
        self.assertEqual(status, 400)

    def test_logout_invalidates_session(self) -> None:
        self.login()
        status, _ = self.client.request("POST", "/api/v1/auth/logout", body={})
        self.assertEqual(status, 200)
        status, _ = self.client.request("GET", "/api/v1/control/actions")
        self.assertEqual(status, 401)


if __name__ == "__main__":
    unittest.main()
