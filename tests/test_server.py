#!/usr/bin/env python3
"""HTTP contract tests for the read-only DC3 Console server."""

from __future__ import annotations

import http.client
import io
import json
import os
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from server import dc3_ui  # noqa: E402

FIXTURE = ROOT / "fixtures" / "all-running.json"
PARTIAL = ROOT / "fixtures" / "partial.json"
SECRET_PATTERNS = ("BMC_PASS", "BMC_USER", "BEGIN OPENSSH", "PRIVATE KEY")


def start_server(**kwargs):
    server = dc3_ui.make_server("127.0.0.1", 0, **kwargs)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, thread


def stop_server(server, thread):
    server.shutdown()
    server.server_close()
    thread.join(timeout=3)


class ServerTestCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        dc3_ui.Handler.log_message = lambda self, fmt, *args: None
        cls.server, cls.thread = start_server(
            mode="mock",
            fixture="all-running",
            lab_root=ROOT.parent / "datacenter-L-III",
            profile="tier3-dc",
            timeout=2.0,
        )
        cls.host, cls.port = cls.server.server_address[:2]

    @classmethod
    def tearDownClass(cls) -> None:
        stop_server(cls.server, cls.thread)

    def request(self, method: str, path: str, body: bytes | None = None):
        connection = http.client.HTTPConnection(self.host, self.port, timeout=5)
        connection.request(method, path, body=body, headers={"Accept": "application/json"})
        response = connection.getresponse()
        payload = response.read()
        headers = dict(response.getheaders())
        status = response.status
        connection.close()
        return status, headers, payload

    def json_request(self, path: str):
        status, headers, payload = self.request("GET", path)
        return status, headers, json.loads(payload)

    def test_snapshot_contract(self) -> None:
        status, headers, snapshot = self.json_request("/api/v1/snapshot")
        self.assertEqual(status, 200)
        self.assertIn("application/json", headers.get("Content-Type", ""))
        self.assertEqual(headers.get("Cache-Control"), "no-store")
        self.assertIn("default-src 'self'", headers.get("Content-Security-Policy", ""))
        self.assertTrue(snapshot["read_only"])
        self.assertEqual(snapshot["schema_version"], "1.0")
        self.assertTrue(snapshot["lab"]["mock"])
        text = json.dumps(snapshot)
        for pattern in SECRET_PATTERNS:
            self.assertNotIn(pattern, text)

    def test_fixture_selection(self) -> None:
        status, _, partial = self.json_request("/api/v1/snapshot?fixture=partial")
        self.assertEqual(status, 200)
        self.assertTrue(partial["summary"]["partial"])
        self.assertTrue(partial["errors"])

    def test_unknown_fixture_is_rejected(self) -> None:
        status, _, payload = self.json_request("/api/v1/snapshot?fixture=unknown")
        self.assertEqual(status, 400)
        self.assertIn("error", payload)

    def test_events_limit(self) -> None:
        status, _, payload = self.json_request("/api/v1/events?limit=2")
        self.assertEqual(status, 200)
        self.assertTrue(payload["read_only"])
        self.assertLessEqual(len(payload["events"]), 2)

    def test_events_limit_validation(self) -> None:
        for query in ("0", "501", "abc"):
            with self.subTest(query=query):
                status, _, payload = self.json_request(f"/api/v1/events?limit={query}")
                self.assertEqual(status, 400)
                self.assertIn("error", payload)

    def test_healthz(self) -> None:
        status, _, payload = self.json_request("/api/v1/healthz")
        self.assertEqual(status, 200)
        self.assertTrue(payload["ok"])
        self.assertTrue(payload["read_only"])
        self.assertEqual(payload["mode"], "mock")
        self.assertEqual(payload["fixture"], "all-running")

    def test_write_methods_close_connection(self) -> None:
        status, headers, _ = self.request("POST", "/api/v1/snapshot", body=b"{}")
        self.assertEqual(status, 405)
        self.assertEqual(headers.get("Connection"), "close")

    def test_schema_endpoint(self) -> None:
        status, _, payload = self.json_request("/api/v1/schema")
        self.assertEqual(status, 200)
        self.assertEqual(payload["title"], "DC3 Console snapshot")

    def test_unknown_api(self) -> None:
        status, _, payload = self.json_request("/api/v1/nope")
        self.assertEqual(status, 404)
        self.assertIn("error", payload)

    def test_write_methods_are_rejected(self) -> None:
        for method in ("POST", "PUT", "PATCH", "DELETE", "OPTIONS"):
            with self.subTest(method=method):
                status, headers, payload = self.request(method, "/api/v1/snapshot", body=b"{}")
                self.assertEqual(status, 405)
                self.assertEqual(headers.get("Allow"), "GET")
                self.assertEqual(json.loads(payload)["status"], 405)

    def test_static_index_and_assets(self) -> None:
        status, headers, payload = self.request("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn("text/html", headers.get("Content-Type", ""))
        self.assertIn(b"DC3 Console", payload)
        status, headers, _ = self.request("GET", "/js/app.js")
        self.assertEqual(status, 200)
        self.assertIn("javascript", headers.get("Content-Type", ""))
        status, headers, _ = self.request("HEAD", "/")
        self.assertEqual(status, 200)
        self.assertIn("text/html", headers.get("Content-Type", ""))

    def test_path_traversal_is_rejected(self) -> None:
        for path in ("/%2e%2e/server/dc3_ui.py", "/..%2fserver%2fdc3_ui.py", "/%2e%2e%2f%2e%2e%2fetc%2fpasswd"):
            with self.subTest(path=path):
                status, _, payload = self.request("GET", path)
                self.assertEqual(status, 404)

    def test_missing_static_file(self) -> None:
        status, _, _ = self.request("GET", "/missing.css")
        self.assertEqual(status, 404)


class LiveServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        dc3_ui.Handler.log_message = lambda self, fmt, *args: None
        cls.tmp = tempfile.TemporaryDirectory()
        cls.lab_root = Path(cls.tmp.name)
        snapshot = json.loads(FIXTURE.read_text(encoding="utf-8"))
        snapshot["lab"]["mock"] = False
        snapshot["generated_at"] = "2026-12-12T18:30:00Z"
        (cls.lab_root / "snapshot.json").write_text(json.dumps(snapshot), encoding="utf-8")
        script = cls.lab_root / "lab-manager.sh"
        script.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            'cat "$(dirname "$0")/snapshot.json"\n',
            encoding="utf-8",
        )
        script.chmod(0o755)
        cls.server, cls.thread = start_server(
            mode="live",
            fixture="all-running",
            lab_root=cls.lab_root,
            profile="tier3-dc",
            timeout=2.0,
        )
        cls.host, cls.port = cls.server.server_address[:2]

    @classmethod
    def tearDownClass(cls) -> None:
        stop_server(cls.server, cls.thread)
        cls.tmp.cleanup()

    def request(self, path: str):
        connection = http.client.HTTPConnection(self.host, self.port, timeout=5)
        connection.request("GET", path)
        response = connection.getresponse()
        payload = response.read()
        status = response.status
        connection.close()
        return status, payload

    def test_live_snapshot_is_not_marked_mock(self) -> None:
        status, payload = self.request("/api/v1/snapshot")
        self.assertEqual(status, 200)
        self.assertFalse(json.loads(payload)["lab"]["mock"])

    def test_fixture_query_is_rejected_in_live_mode(self) -> None:
        status, payload = self.request("/api/v1/snapshot?fixture=partial")
        self.assertEqual(status, 400)
        self.assertIn("mock mode", json.loads(payload)["error"])


class LiveFailureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        dc3_ui.Handler.log_message = lambda self, fmt, *args: None
        cls.tmp = tempfile.TemporaryDirectory()
        cls.server, cls.thread = start_server(
            mode="live",
            fixture="all-running",
            lab_root=Path(cls.tmp.name),
            profile="tier3-dc",
            timeout=1.0,
        )
        cls.host, cls.port = cls.server.server_address[:2]

    @classmethod
    def tearDownClass(cls) -> None:
        stop_server(cls.server, cls.thread)
        cls.tmp.cleanup()

    def test_missing_lab_fails_closed(self) -> None:
        connection = http.client.HTTPConnection(self.host, self.port, timeout=5)
        connection.request("GET", "/api/v1/snapshot")
        response = connection.getresponse()
        payload = json.loads(response.read())
        connection.close()
        self.assertEqual(response.status, 503)
        self.assertIn("lab-manager.sh", payload["error"])


class PowerEventReaderTests(unittest.TestCase):
    def test_reads_jsonl_and_clamps_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "events.log"
            lines = [json.dumps({"timestamp": f"2026-12-12T18:00:0{index}Z", "event": "test"}) for index in range(5)]
            lines.insert(1, "not json")
            path.write_text("\n".join(lines) + "\n", encoding="utf-8")
            with mock.patch.dict(os.environ, {"OT_POWER_LOG": str(path)}):
                events = dc3_ui.read_power_events(Path(tmp), 3)
            self.assertEqual(len(events), 3)
            self.assertTrue(all(event["event"] == "test" for event in events))

    def test_missing_log_is_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(dc3_ui.read_power_events(Path(tmp), 10), [])


if __name__ == "__main__":
    unittest.main()
