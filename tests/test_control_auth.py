#!/usr/bin/env python3
"""Unit tests for DC3 Control authentication."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from control import auth  # noqa: E402


class AuthTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        auth.USERS_FILE = Path(self.tmp.name) / "users.json"
        auth.SESSIONS_FILE = Path(self.tmp.name) / "sessions.json"
        auth._users = {}
        auth._sessions = {}
        auth._login_attempts = {}

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_create_and_verify_user(self) -> None:
        auth.create_user("alice", "s3cr3t", "operator")
        users = auth.load_users()
        self.assertIn("alice", users)
        self.assertEqual(users["alice"]["role"], "operator")
        ok, role = auth.verify_password("alice", "s3cr3t")
        self.assertTrue(ok)
        self.assertEqual(role, "operator")
        ok, _ = auth.verify_password("alice", "wrong")
        self.assertFalse(ok)
        ok, _ = auth.verify_password("bob", "s3cr3t")
        self.assertFalse(ok)

    def test_create_user_rejects_duplicate(self) -> None:
        auth.create_user("alice", "s3cr3t")
        with self.assertRaises(ValueError):
            auth.create_user("alice", "other")

    def test_session_lifecycle(self) -> None:
        auth.create_user("alice", "s3cr3t")
        token = auth.create_session("alice", "operator", "127.0.0.1")
        session = auth.get_session(token)
        self.assertIsNotNone(session)
        self.assertEqual(session["username"], "alice")
        self.assertEqual(session["role"], "operator")
        self.assertIsNone(auth.get_session("nonexistent"))
        auth.destroy_session(token)
        self.assertIsNone(auth.get_session(token))

    def test_session_expires(self) -> None:
        auth.create_user("alice", "s3cr3t")
        token = auth.create_session("alice", "operator", "127.0.0.1")
        auth._sessions[token]["last_used_at"] = 0
        self.assertIsNone(auth.get_session(token))

    def test_login_rate_limiting(self) -> None:
        client = "127.0.0.1"
        for _ in range(auth.MAX_LOGIN_ATTEMPTS):
            auth.record_login_attempt(client, False)
        self.assertFalse(auth.login_rate_ok(client))
        auth.record_login_attempt(client, True)
        self.assertTrue(auth.login_rate_ok(client))


if __name__ == "__main__":
    unittest.main()
