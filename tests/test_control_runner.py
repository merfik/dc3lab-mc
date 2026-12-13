#!/usr/bin/env python3
"""Unit tests for the control-plane command runner."""

from __future__ import annotations

import sys
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from control import runner  # noqa: E402


class RunnerTests(unittest.TestCase):
    def test_fake_mode_does_not_execute(self) -> None:
        # Pass a bogus-but-executable-looking command; fake mode must not run it.
        result = runner.run_command(["/no/such/command-xyz", "start"], fake=True)
        self.assertEqual(result.exit_code, 0)
        self.assertIn("would execute", result.stdout)

    def test_fake_mode_redacts_secrets(self) -> None:
        result = runner.run_command(["lab-manager.sh", "--password", "BMC_PASS=hunter2"], fake=True)
        self.assertNotIn("hunter2", result.stdout)
        self.assertIn("[redacted]", result.stdout)

    def test_redact_helper(self) -> None:
        self.assertEqual(runner.redact("key: BMC_PASS is secret"), "[redacted]")
        self.assertEqual(runner.redact("nothing secret here"), "nothing secret here")

    def test_truncate(self) -> None:
        text = "x" * (runner.MAX_OUTPUT_BYTES * 2)
        truncated = runner.truncate(text)
        self.assertTrue(len(truncated) < len(text))
        self.assertIn("truncated", truncated)

    def test_timeout_kills_process(self) -> None:
        result = runner.run_command(["python3", "-c", "import time; time.sleep(10)"], timeout=0.2, fake=False)
        self.assertEqual(result.exit_code, 124)
        self.assertIn("timed out", result.stderr)

    def test_missing_binary_reports_clean_error(self) -> None:
        result = runner.run_command(["/definitely/not/a/real/binary-xyz"], timeout=5, fake=False)
        self.assertEqual(result.exit_code, 127)
        self.assertIn("could not execute", result.stderr)


if __name__ == "__main__":
    unittest.main()
