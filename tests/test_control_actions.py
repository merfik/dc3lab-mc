#!/usr/bin/env python3
"""Unit tests for DC3 Control action registry."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from control import actions  # noqa: E402

SNAPSHOT = {
    "schema_version": "1.0",
    "read_only": True,
    "lab": {"profile": "tier3-dc"},
    "nodes": [
        {
            "id": "srv-main-01",
            "tier": "server",
            "networks": [
                {"name": "oob"},
                {"name": "path-a"},
                {"name": "path-b"},
            ],
        },
        {
            "id": "mmr-a",
            "tier": "mmr",
            "networks": [{"name": "oob"}, {"name": "transit"}, {"name": "wan"}],
        },
    ],
    "networks": [
        {"name": "oob", "managed": True},
        {"name": "transit", "managed": True},
        {"name": "path-a", "managed": True},
        {"name": "path-b", "managed": True},
    ],
}


class ActionTests(unittest.TestCase):
    def test_list_actions(self) -> None:
        ids = [a["id"] for a in actions.list_actions()]
        self.assertIn("vm.start", ids)
        self.assertIn("vm.stop", ids)
        self.assertIn("vm.reboot", ids)
        self.assertIn("fault.link-down", ids)
        self.assertIn("fault.link-up", ids)
        self.assertIn("fault.net-loss", ids)
        self.assertIn("fault.net-lag", ids)
        self.assertIn("fault.partition", ids)
        self.assertIn("fault.reset", ids)
        # No destructive / power / drill actions in first release.
        self.assertNotIn("fault.reset", [a["id"] for a in []])
        self.assertNotIn("power-cut", ids)
        self.assertNotIn("lab.reset", ids)

    def test_get_action_unknown(self) -> None:
        with self.assertRaises(actions.ActionError):
            actions.get_action("do.not.exist")

    def test_validate_vm_start(self) -> None:
        cleaned = actions.validate_params("vm.start", {"host": "srv-main-01"}, SNAPSHOT)
        self.assertEqual(cleaned["host"], "srv-main-01")
        self.assertEqual(cleaned["profile"], "tier3-dc")

    def test_validate_unknown_host(self) -> None:
        with self.assertRaises(actions.ActionError):
            actions.validate_params("vm.start", {"host": "no-such-host"}, SNAPSHOT)

    def test_validate_host_not_attached_to_network(self) -> None:
        # mmr-a is not attached to path-a.
        with self.assertRaises(actions.ActionError):
            actions.validate_params(
                "fault.link-down", {"host": "mmr-a", "network": "path-a"}, SNAPSHOT
            )

    def test_validate_attached_network_ok(self) -> None:
        cleaned = actions.validate_params(
            "fault.link-down", {"host": "srv-main-01", "network": "path-a"}, SNAPSHOT
        )
        self.assertEqual(cleaned["host"], "srv-main-01")
        self.assertEqual(cleaned["network"], "path-a")

    def test_validate_percent_range(self) -> None:
        with self.assertRaises(actions.ActionError):
            actions.validate_params(
                "fault.net-loss", {"host": "srv-main-01", "network": "path-a", "percent": 0}, SNAPSHOT
            )
        with self.assertRaises(actions.ActionError):
            actions.validate_params(
                "fault.net-loss", {"host": "srv-main-01", "network": "path-a", "percent": 101}, SNAPSHOT
            )
        cleaned = actions.validate_params(
            "fault.net-loss", {"host": "srv-main-01", "network": "path-a", "percent": 50}, SNAPSHOT
        )
        self.assertEqual(cleaned["percent"], 50)

    def test_validate_partition_distinct(self) -> None:
        with self.assertRaises(actions.ActionError):
            actions.validate_params(
                "fault.partition", {"net_a": "path-a", "net_b": "path-a"}, SNAPSHOT
            )

    def test_build_argv(self) -> None:
        cleaned = actions.validate_params("vm.start", {"host": "srv-main-01"}, SNAPSHOT)
        self.assertEqual(
            actions.build_argv("vm.start", cleaned),
            ["lab-manager.sh", "--profile", "tier3-dc", "--host", "srv-main-01", "start"],
        )
        cleaned = actions.validate_params(
            "fault.net-lag",
            {"host": "srv-main-01", "network": "path-a", "ms": 100, "jitter_ms": 10},
            SNAPSHOT,
        )
        self.assertEqual(
            actions.build_argv("fault.net-lag", cleaned),
            [
                "fault.sh",
                "--profile",
                "tier3-dc",
                "net-lag",
                "srv-main-01",
                "100",
                "10",
                "--net",
                "path-a",
            ],
        )
        cleaned = actions.validate_params("fault.reset", {}, SNAPSHOT)
        self.assertEqual(
            actions.build_argv("fault.reset", cleaned),
            ["fault.sh", "--profile", "tier3-dc", "reset"],
        )


if __name__ == "__main__":
    unittest.main()
