#!/usr/bin/env python3
"""Contract tests for the read-only `status-json` command.

These tests do not require a running lab. They execute the CLI against the
local repository and exercise the record-to-snapshot parser with synthetic
records.
"""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SECRET_MARKERS = ("BMC_PASS", "BMC_USER", "BEGIN OPENSSH", "PRIVATE KEY")


def load_encoder():
    path = ROOT / "lib" / "status_json.py"
    spec = importlib.util.spec_from_file_location("status_json", path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class StatusJsonCliTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        process = subprocess.run(
            [
                "bash",
                str(ROOT / "lab-manager.sh"),
                "--profile",
                "tier3-dc",
                "status-json",
            ],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
            timeout=120,
            check=False,
        )
        cls.process = process
        cls.raw = process.stdout
        cls.snapshot = json.loads(process.stdout) if process.stdout.strip() else None

    def test_exit_code_and_json(self) -> None:
        self.assertEqual(self.process.returncode, 0, self.process.stderr)
        self.assertIsNotNone(self.snapshot)

    def test_contract_fields(self) -> None:
        snapshot = self.snapshot
        self.assertEqual(snapshot["schema_version"], "1.0")
        self.assertTrue(snapshot["read_only"])
        self.assertEqual(snapshot["lab"]["profile"], "tier3-dc")
        self.assertEqual(snapshot["lab"]["collector"], "status-json/1.0")
        self.assertFalse(snapshot["lab"]["mock"])
        self.assertIn("generated_at", snapshot)
        for key in ("nodes", "networks", "links", "faults", "errors", "summary", "power"):
            self.assertIn(key, snapshot)

    def test_roster_and_tiers(self) -> None:
        nodes = self.snapshot["nodes"]
        self.assertEqual(len(nodes), 12)
        self.assertEqual(len({node["id"] for node in nodes}), 12)
        tiers = {node["tier"] for node in nodes}
        self.assertEqual(tiers, {"mmr", "fw", "spine", "leaf", "server", "bms"})
        self.assertEqual(self.snapshot["summary"]["nodes_total"], 12)

    def test_air_gap_pair(self) -> None:
        air_gap = self.snapshot["lab"]["air_gap"]
        self.assertIsInstance(air_gap["enabled"], bool)
        self.assertEqual(air_gap["between"], ["path-a", "path-b"])

    def test_no_secret_markers(self) -> None:
        for marker in SECRET_MARKERS:
            self.assertNotIn(marker, self.raw)


class StatusSnapshotParserTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.module = load_encoder()

    def build(self, records):
        return self.module.build_snapshot(
            records,
            root=ROOT,
            profile="tier3-dc",
            events=[],
            extra_errors=[],
        )[0]

    def test_fault_record_is_parsed(self) -> None:
        snapshot = self.build(
            [
                ("META", ["profile", "tier3-dc"]),
                ("FAULT", ["partition", "path-a<->path-b", "confirmed", "nft", "drop rule"]),
            ]
        )
        self.assertEqual(snapshot["summary"]["faults_active"], 1)
        self.assertEqual(snapshot["faults"][0]["kind"], "partition")
        self.assertEqual(snapshot["faults"][0]["detail"], "drop rule")

    def test_error_record_marks_partial(self) -> None:
        snapshot = self.build(
            [
                ("META", ["profile", "tier3-dc"]),
                ("ERR", ["nft", "not inspected", "warning"]),
            ]
        )
        self.assertTrue(snapshot["summary"]["partial"])
        self.assertEqual(snapshot["errors"][0]["collector"], "nft")

    def test_missing_state_is_unknown_not_healthy(self) -> None:
        snapshot = self.build(
            [
                ("META", ["profile", "tier3-dc"]),
                ("VM", ["node-x", "node", "server", "10.255.0.99", "unknown"]),
            ]
        )
        node = snapshot["nodes"][0]
        self.assertEqual(node["state"], "unknown")
        self.assertEqual(node["health"]["state"], "unknown")
        self.assertEqual(node["power"]["feeds"], {"a": "UNKNOWN", "b": "UNKNOWN"})

    def test_power_events_fold_into_power_summary(self) -> None:
        events = [
            {
                "event": "breaker-state",
                "condition": "DUAL_FEED_LOSS",
                "path_a": "OPEN",
                "path_b": "OPEN",
                "armed": True,
                "dry_run": False,
                "fenced": ["node-x"],
            }
        ]
        snapshot = self.module.build_snapshot(
            [("META", ["profile", "tier3-dc"]), ("VM", ["node-x", "node", "server", "10.255.0.99", "running"])],
            root=ROOT,
            profile="tier3-dc",
            events=events,
            extra_errors=[],
        )[0]
        self.assertEqual(snapshot["power"]["condition"], "DUAL_FEED_LOSS")
        self.assertTrue(snapshot["nodes"][0]["power"]["fenced"])
        self.assertFalse(snapshot["power"]["daemon"]["dry_run"])


if __name__ == "__main__":
    unittest.main()
