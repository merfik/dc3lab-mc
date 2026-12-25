#!/usr/bin/env python3
"""Offline unit + smoke tests for ot/power-daemon.py (no lab VMs / BMC)."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("dc3_power_daemon", ROOT / "ot" / "power-daemon.py")
assert SPEC and SPEC.loader
power_daemon = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = power_daemon
SPEC.loader.exec_module(power_daemon)

FeedState = power_daemon.FeedState
PowerCondition = power_daemon.PowerCondition
PowerTarget = power_daemon.PowerTarget
BreakerSnapshot = power_daemon.BreakerSnapshot
BMCAction = power_daemon.BMCAction
SafeBMCRunner = power_daemon.SafeBMCRunner


class FakeBMC:
    def __init__(self, *, off_rc: int = 0, on_rc: int = 0) -> None:
        self.calls: list[tuple[str, str]] = []
        self.off_rc = off_rc
        self.on_rc = on_rc

    def __call__(self, target: PowerTarget, action: BMCAction) -> int:
        self.calls.append((target.name, action.value))
        return self.off_rc if action is BMCAction.OFF else self.on_rc


def snapshot(a: FeedState, b: FeedState) -> BreakerSnapshot:
    return BreakerSnapshot(path_a=a, path_b=b)


def target(name: str = "srv-main-01", port: int = 6251) -> PowerTarget:
    return PowerTarget(name=name, bmc_port=port, bmc_host="local-fake-bmc")


def make_daemon(
    reader_result,
    *,
    arm: bool = False,
    auto_restore: bool = False,
    hold_down_sec: float = 30.0,
    fake_bmc: FakeBMC | None = None,
    events: list[dict] | None = None,
    now: list[float] | None = None,
    targets: list[PowerTarget] | None = None,
    log_file=None,
):
    fake_bmc = fake_bmc or FakeBMC()
    events = events if events is not None else []
    now = now if now is not None else [0.0]

    def reader():
        return reader_result() if callable(reader_result) else reader_result

    daemon = power_daemon.PowerDaemon(
        targets=targets if targets is not None else [target()],
        breaker_reader=reader,
        bmc_runner=SafeBMCRunner(
            fake_bmc,
            allowed_domains={t.name for t in (targets or [target()])},
            assigned_ports={t.name: t.bmc_port for t in (targets or [target()])},
        ),
        arm=arm,
        auto_restore=auto_restore,
        hold_down_sec=hold_down_sec,
        event_sink=events.append,
        clock=lambda: now[0],
        log_file=log_file,
        print_events=False,
    )
    return daemon, fake_bmc, events, now


class TruthTableTests(unittest.TestCase):
    def test_all_16_truth_table_combinations(self) -> None:
        states = list(FeedState)
        a = FeedState.OPEN
        h = FeedState.HEARTBEAT_LOST
        c = FeedState.CLOSED
        u = FeedState.UNKNOWN
        expected: dict[tuple[FeedState, FeedState], PowerCondition] = {}

        for left in states:
            for right in states:
                expected[(left, right)] = PowerCondition.UNKNOWN if u in {left, right} else PowerCondition.HOLD

        expected[(c, c)] = PowerCondition.NORMAL
        expected[(a, c)] = PowerCondition.DEGRADED_FEED
        expected[(c, a)] = PowerCondition.DEGRADED_FEED
        expected[(a, a)] = PowerCondition.DUAL_FEED_LOSS
        expected[(a, h)] = PowerCondition.DUAL_FEED_LOSS
        expected[(h, a)] = PowerCondition.DUAL_FEED_LOSS

        for (left, right), want in expected.items():
            with self.subTest(left=left, right=right):
                self.assertEqual(power_daemon.classify_feeds(left, right), want)
        self.assertEqual(len(expected), 16)

    def test_unknown_has_strict_precedence_and_fail_safe_hold(self) -> None:
        for other in FeedState:
            self.assertIs(power_daemon.classify_feeds(FeedState.UNKNOWN, other), PowerCondition.UNKNOWN)
            self.assertIs(power_daemon.classify_feeds(other, FeedState.UNKNOWN), PowerCondition.UNKNOWN)

    def test_invalid_state_is_unknown_not_actionable(self) -> None:
        self.assertIs(power_daemon.classify_feeds("nonsense", FeedState.OPEN), PowerCondition.UNKNOWN)
        self.assertIs(power_daemon.classify_feeds(FeedState.OPEN, None), PowerCondition.UNKNOWN)


class PowerPolicyTests(unittest.TestCase):
    def test_single_feed_open_a_keeps_running_logs_degraded(self) -> None:
        daemon, bmc, events, _ = make_daemon(snapshot(FeedState.OPEN, FeedState.CLOSED), arm=True, auto_restore=True)
        self.assertIs(daemon.tick(), PowerCondition.DEGRADED_FEED)
        self.assertEqual(bmc.calls, [])
        degraded = [e for e in events if e["event"] == "degraded-feed"]
        self.assertEqual(len(degraded), 1)
        self.assertEqual(degraded[0]["action"], "keep-running")
        self.assertEqual(degraded[0]["open_feed"], "path-a")

    def test_single_feed_open_b_keeps_running_logs_degraded(self) -> None:
        daemon, bmc, events, _ = make_daemon(snapshot(FeedState.CLOSED, FeedState.OPEN), arm=True)
        daemon.tick()
        self.assertEqual(bmc.calls, [])
        degraded = [e for e in events if e["event"] == "degraded-feed"]
        self.assertEqual(degraded[0]["open_feed"], "path-b")

    def test_dual_open_dry_run_logs_only(self) -> None:
        daemon, bmc, events, _ = make_daemon(snapshot(FeedState.OPEN, FeedState.OPEN))
        daemon.tick()
        self.assertEqual(bmc.calls, [])
        self.assertTrue(any(e["event"] == "dual-feed-loss" for e in events))
        dry = [e for e in events if e["event"] == "fence-dry-run"]
        self.assertEqual(len(dry), 1)
        self.assertEqual(dry[0]["target"], "srv-main-01")
        self.assertEqual(dry[0]["action"], "off")
        self.assertFalse(any(e["event"] == "fence-completed" for e in events))

    def test_dual_open_arm_fences_srv_main_only(self) -> None:
        targets = [target("srv-main-01", 6251), target("srv-main-02", 6252)]
        daemon, bmc, _, _ = make_daemon(snapshot(FeedState.OPEN, FeedState.OPEN), arm=True, targets=targets)
        daemon.tick()
        self.assertEqual(bmc.calls, [("srv-main-01", "off"), ("srv-main-02", "off")])
        self.assertTrue(all(name.startswith("srv-main-") for name, _ in bmc.calls))

    def test_open_plus_heartbeat_lost_dual_feed_loss(self) -> None:
        daemon, bmc, _, _ = make_daemon(snapshot(FeedState.OPEN, FeedState.HEARTBEAT_LOST), arm=True)
        daemon.tick()
        self.assertEqual(bmc.calls, [("srv-main-01", "off")])

    def test_heartbeat_lost_plus_open_dual_feed_loss(self) -> None:
        daemon, bmc, _, _ = make_daemon(snapshot(FeedState.HEARTBEAT_LOST, FeedState.OPEN), arm=True)
        daemon.tick()
        self.assertEqual(bmc.calls, [("srv-main-01", "off")])

    def test_all_unknown_combinations_fail_safe_hold_even_armed(self) -> None:
        for other in FeedState:
            for snap in (snapshot(FeedState.UNKNOWN, other), snapshot(other, FeedState.UNKNOWN)):
                daemon, bmc, events, _ = make_daemon(snap, arm=True, auto_restore=True, hold_down_sec=0)
                daemon.tick()
                self.assertEqual(bmc.calls, [])
                self.assertTrue(any(e["event"] == "unknown-state" for e in events))
                self.assertTrue(all(e.get("action") != "fence-srv-main" or e["event"] == "dual-feed-loss" for e in events))

    def test_breaker_reader_exception_is_unknown_and_no_action(self) -> None:
        def broken_reader():
            raise OSError("simulated read failure")

        daemon, bmc, events, _ = make_daemon(broken_reader, arm=True, auto_restore=True, hold_down_sec=0)
        daemon.tick()
        self.assertEqual(bmc.calls, [])
        self.assertTrue(any(e.get("reason") == "breaker-reader-error" for e in events))

    def test_known_hold_states_do_not_fence_or_restore(self) -> None:
        for snap in (
            snapshot(FeedState.CLOSED, FeedState.HEARTBEAT_LOST),
            snapshot(FeedState.HEARTBEAT_LOST, FeedState.CLOSED),
            snapshot(FeedState.HEARTBEAT_LOST, FeedState.HEARTBEAT_LOST),
        ):
            daemon, bmc, _, _ = make_daemon(snap, arm=True, auto_restore=True, hold_down_sec=0)
            daemon.tick()
            self.assertEqual(bmc.calls, [])

    def test_fence_failure_does_not_mark_fenced(self) -> None:
        fake = FakeBMC(off_rc=1)
        daemon, _, events, _ = make_daemon(snapshot(FeedState.OPEN, FeedState.OPEN), arm=True, fake_bmc=fake)
        daemon.tick()
        self.assertEqual(fake.calls, [("srv-main-01", "off")])
        self.assertEqual(daemon.fenced_targets, set())
        self.assertTrue(any(e["event"] == "fence-failed" for e in events))

    def test_power_events_jsonl_log(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp/opencode") as tmp:
            log_path = Path(tmp) / "nested" / "power-events.log"
            daemon, _, _, _ = make_daemon(snapshot(FeedState.OPEN, FeedState.CLOSED), log_file=log_path)
            daemon.tick()
            lines = log_path.read_text(encoding="utf-8").splitlines()
            self.assertTrue(lines)
            parsed = [json.loads(line) for line in lines]
            self.assertTrue(any(e["event"] == "degraded-feed" for e in parsed))


class RestorationTests(unittest.TestCase):
    def run_dual_then_normal(self, *, arm: bool, auto_restore: bool, restore_rc: int = 0):
        fake = FakeBMC(on_rc=restore_rc)
        daemon, _, events, now = make_daemon(
            snapshot(FeedState.OPEN, FeedState.OPEN),
            arm=arm,
            auto_restore=auto_restore,
            hold_down_sec=30,
            fake_bmc=fake,
        )
        daemon.tick()  # dual feed loss / fence
        now[0] = 1.0
        daemon.breaker_reader = lambda: snapshot(FeedState.CLOSED, FeedState.CLOSED)
        daemon.tick()  # hold-down starts
        now[0] = 30.0
        daemon.tick()  # still waiting
        mid_events = list(events)
        now[0] = 31.0
        daemon.tick()  # hold-down satisfied
        return daemon, fake, events, mid_events

    def test_restore_requires_explicit_auto_restore(self) -> None:
        daemon, fake, events, _ = self.run_dual_then_normal(arm=True, auto_restore=False)
        self.assertEqual(fake.calls, [("srv-main-01", "off")])
        self.assertNotIn(("srv-main-01", "on"), fake.calls)
        self.assertTrue(any(e["event"] == "restoration-disabled" for e in events))

    def test_restore_requires_arm_for_real_action(self) -> None:
        daemon, fake, events, _ = self.run_dual_then_normal(arm=False, auto_restore=True)
        self.assertEqual(fake.calls, [])  # fencing was dry-run; no real BMC calls at all
        restore_dry_run = [e for e in events if e["event"] == "restore-dry-run"]
        self.assertEqual(len(restore_dry_run), 1)

    def test_restore_requires_hold_down_delay(self) -> None:
        daemon, fake, events, mid_events = self.run_dual_then_normal(arm=True, auto_restore=True)
        self.assertIn(("srv-main-01", "on"), fake.calls)
        waiting = [e for e in mid_events if e["event"] == "restoration-waiting"]
        self.assertTrue(waiting)
        self.assertTrue(all(e["event"] != "restore-completed" for e in mid_events))
        self.assertTrue(any(e["event"] == "restore-completed" for e in events))
        self.assertEqual(daemon.fenced_targets, set())

    def test_restore_failed_is_not_immediate_unguarded_power_on(self) -> None:
        daemon, fake, events, _ = self.run_dual_then_normal(arm=True, auto_restore=True, restore_rc=1)
        self.assertEqual(fake.calls[-1], ("srv-main-01", "on"))
        self.assertEqual(fake.calls.count(("srv-main-01", "on")), 1)  # not retried early in same cycle
        self.assertTrue(any(e["event"] == "restore-failed" for e in events))
        self.assertEqual(daemon.fenced_targets, {"srv-main-01"})

    def test_no_restore_on_normal_without_fenced(self) -> None:
        daemon, fake, _, _ = make_daemon(
            snapshot(FeedState.CLOSED, FeedState.CLOSED), arm=True, auto_restore=True, hold_down_sec=0
        )
        daemon.tick()
        self.assertEqual(fake.calls, [])

    def test_no_restore_on_single_feed_open(self) -> None:
        daemon, fake, _, _ = self.run_dual_then_normal(arm=True, auto_restore=True)
        fake.calls.clear()
        daemon.breaker_reader = lambda: snapshot(FeedState.OPEN, FeedState.CLOSED)
        daemon.tick()
        self.assertEqual(fake.calls, [])

    def test_unknown_blocks_restoration_and_resets_hold_down(self) -> None:
        daemon, fake, _, now = make_daemon(
            snapshot(FeedState.OPEN, FeedState.OPEN), arm=True, auto_restore=True, hold_down_sec=10
        )
        daemon.tick()
        now[0] = 1
        daemon.breaker_reader = lambda: snapshot(FeedState.CLOSED, FeedState.CLOSED)
        daemon.tick()
        now[0] = 2
        daemon.breaker_reader = lambda: snapshot(FeedState.UNKNOWN, FeedState.CLOSED)
        daemon.tick()
        now[0] = 100
        daemon.breaker_reader = lambda: snapshot(FeedState.CLOSED, FeedState.CLOSED)
        daemon.tick()
        self.assertEqual(fake.calls, [("srv-main-01", "off")])
        self.assertIsNotNone(daemon.restoration_stable_since)


class SafetyAllowlistTests(unittest.TestCase):
    def test_reject_non_server_and_non_lab_domains(self) -> None:
        rejected = [
            "srv-standby-01",
            "srv-main",
            "srv-main-",
            "srv-main-*",
            "srv-main-01;reboot",
            "srv-main-01,fw-a",
            "srv-main-01 reboot",
            "srv-main-01/foo",
            "srv-main-01\\foo",
            "SRV-MAIN-01",
            "dc-comp01",
            "dc3-srv-main-01",
            "fw-a",
            "mmr-a",
            "srv-main-01.evil",
            "srv-main-01\n",
            " srv-main-01",
            "srv-main-01 ",
            "",
        ]
        for name in rejected:
            with self.subTest(name=name):
                self.assertFalse(power_daemon.is_fenceable_domain(name))
                with self.assertRaises(ValueError):
                    power_daemon.validate_target(target(name, 6251))
                with self.assertRaises(ValueError):
                    make_daemon(FeedState.CLOSED, targets=[target(name, 6251)])

    def test_safe_runner_scope_checks_domain_allowlist_ports_and_action(self) -> None:
        inner = FakeBMC()
        runner = SafeBMCRunner(inner, allowed_domains={"srv-main-01"}, assigned_ports={"srv-main-01": 6251})
        runner(target("srv-main-01", 6251), BMCAction.OFF)
        self.assertEqual(inner.calls, [("srv-main-01", "off")])

        for bad_target in (
            target("srv-standby-01", 6251),
            target("srv-main-02", 6251),
            target("srv-main-01", 6252),
            target("dc-comp01", 6251),
            target("srv-main-01;reboot", 6251),
        ):
            with self.subTest(target=bad_target):
                with self.assertRaises(ValueError):
                    runner(bad_target, BMCAction.OFF)
        with self.assertRaises(ValueError):
            runner(target("srv-main-01", 6251), "reset")  # type: ignore[arg-type]

    def test_power_target_has_no_credentials_and_unknown_credential_fields_are_not_needed(self) -> None:
        with self.assertRaises(TypeError):
            PowerTarget(name="srv-main-01", bmc_port=6251, bmc_host="x", password="secret")  # type: ignore[call-arg]
        rendered = power_daemon.generate_tier3_dc_targets()
        serialized = json.dumps([t.__dict__ for t in rendered])
        for forbidden in ("password", "secret", "username", "user", "dc3-lab-admin", "BMC_PASS"):
            self.assertNotIn(forbidden, serialized)


class TargetGenerationTests(unittest.TestCase):
    def test_filter_dynamic_targets_from_vm_list_and_assigned_ports(self) -> None:
        vm_list = [
            "srv-main-01",
            "srv-main-02",
            "srv-standby-01",
            "srv-main-01-evil-but-lab-listed",
            "fw-a",
            "mmr-a",
            "spine-a",
            "leaf-a1",
            "bms-node-01",
            "dc-comp01",
            "srv-main-01;reboot",
        ]
        ports = {name: 6250 + i for i, name in enumerate(vm_list, start=1)}
        generated = power_daemon.filter_tier3_dc_targets(vm_list, ports, "local-fake-bmc")
        names = [t.name for t in generated]
        self.assertEqual(names[:2], ["srv-main-01", "srv-main-02"])
        self.assertIn("srv-main-01-evil-but-lab-listed", names)  # still srv-main-* + in VM_LIST
        self.assertNotIn("srv-standby-01", names)
        self.assertNotIn("srv-main-01;reboot", names)
        self.assertNotIn("dc-comp01", names)
        for t in generated:
            self.assertTrue(t.name.startswith("srv-main-"))
            self.assertEqual(t.bmc_port, ports[t.name])

    def test_generate_tier3_dc_targets_from_real_config_read_only(self) -> None:
        generated = power_daemon.generate_tier3_dc_targets()
        names = {t.name for t in generated}
        self.assertIn("srv-main-01", names)
        self.assertIn("srv-main-02", names)
        self.assertNotIn("srv-standby-01", names)
        self.assertNotIn("srv-main-01;reboot", names)
        self.assertTrue(all(name.startswith("srv-main-") for name in names))
        self.assertTrue(all(isinstance(t.bmc_port, int) and 1 <= t.bmc_port <= 65535 for t in generated))

    def test_duplicate_or_missing_scope_entries_fail_closed(self) -> None:
        with self.assertRaises(ValueError):
            power_daemon.filter_tier3_dc_targets(["srv-main-01", "srv-main-01"], {"srv-main-01": 6251}, "x")
        with self.assertRaises(ValueError):
            power_daemon.filter_tier3_dc_targets(["srv-main-01"], {}, "x")
        with self.assertRaises(ValueError):
            power_daemon.filter_tier3_dc_targets(["srv-main-01"], {"srv-main-01": "bogus"}, "x")


class BMCRunnerTests(unittest.TestCase):
    def test_real_runner_uses_only_environment_credentials_and_no_secret_logging(self) -> None:
        secret = "super-secret-password"
        env_user = "lab-bmc-user"
        old_user = os.environ.get("BMC_USER")
        old_pass = os.environ.get("BMC_PASS")
        try:
            os.environ["BMC_USER"] = env_user
            os.environ["BMC_PASS"] = secret
            captured_argv: list[list[str]] = []
            captured_env: list[dict | None] = []

            def fake_subprocess_run(argv, **kwargs):
                captured_argv.append(list(argv))
                captured_env.append(kwargs.get("env"))
                return SimpleNamespace(returncode=0, stdout=f"echo {secret}")

            old_run = power_daemon.subprocess.run
            power_daemon.subprocess.run = fake_subprocess_run
            try:
                runner = power_daemon.IPMIBMCRunner(allowed_domains={"srv-main-01"}, assigned_ports={"srv-main-01": 6251})
                stdout = io.StringIO()
                with contextlib.redirect_stdout(stdout):
                    rc = runner(target("srv-main-01", 6251), BMCAction.OFF)
                self.assertEqual(rc, 0)
            finally:
                power_daemon.subprocess.run = old_run

            argv = captured_argv[0]
            env = captured_env[0] or {}
            self.assertEqual(argv[argv.index("-U") + 1], env_user)
            # The secret must travel via IPMI_PASSWORD in the environment
            # (-E), never via -P in argv (visible in /proc/<pid>/cmdline).
            self.assertNotIn("-P", argv)
            self.assertIn("-E", argv)
            self.assertEqual(env.get("IPMI_PASSWORD"), secret)
            self.assertNotIn(secret, " ".join(argv))
            self.assertEqual(argv[-3:], ["chassis", "power", "off"])
            printed = stdout.getvalue()
            self.assertNotIn(secret, printed)
            self.assertNotIn(env_user, printed)
        finally:
            if old_user is None:
                os.environ.pop("BMC_USER", None)
            else:
                os.environ["BMC_USER"] = old_user
            if old_pass is None:
                os.environ.pop("BMC_PASS", None)
            else:
                os.environ["BMC_PASS"] = old_pass

    def test_real_runner_refuses_without_environment_credentials(self) -> None:
        old_user = os.environ.pop("BMC_USER", None)
        old_pass = os.environ.pop("BMC_PASS", None)
        try:
            runner = power_daemon.IPMIBMCRunner(allowed_domains={"srv-main-01"}, assigned_ports={"srv-main-01": 6251})
            with self.assertRaises(RuntimeError):
                runner(target("srv-main-01", 6251), BMCAction.OFF)
        finally:
            if old_user is not None:
                os.environ["BMC_USER"] = old_user
            if old_pass is not None:
                os.environ["BMC_PASS"] = old_pass

    def test_real_runner_refuses_unsafe_target_even_with_credentials(self) -> None:
        runner = power_daemon.IPMIBMCRunner(allowed_domains={"srv-main-01"}, assigned_ports={"srv-main-01": 6251})
        with self.assertRaises(ValueError):
            runner(target("srv-standby-01", 6251), BMCAction.OFF)


class CLIAndSmokeTests(unittest.TestCase):
    def test_cli_flags_and_defaults(self) -> None:
        args = power_daemon.parse_args([])
        self.assertFalse(args.once)
        self.assertFalse(args.arm)
        self.assertFalse(args.dry_run)
        self.assertFalse(args.auto_restore)
        self.assertEqual(args.profile, "tier3-dc")
        self.assertGreater(args.poll_interval, 0)
        self.assertGreaterEqual(args.hold_down_sec, 0)
        self.assertTrue(str(args.log_file))

        args = power_daemon.parse_args(
            [
                "--once",
                "--dry-run",
                "--auto-restore",
                "--hold-down-sec",
                "12",
                "--poll-interval",
                "3",
                "--log-file",
                "power-events.log",
                "--profile",
                "tier3-dc",
            ]
        )
        self.assertTrue(args.once)
        self.assertTrue(args.dry_run)
        self.assertFalse(args.arm)
        self.assertTrue(args.auto_restore)
        self.assertEqual(args.hold_down_sec, 12)
        self.assertEqual(args.poll_interval, 3)
        self.assertEqual(args.log_file, "power-events.log")

        armed = power_daemon.parse_args(["--once", "--arm", "--auto-restore", "--hold-down-sec", "5"])
        self.assertTrue(armed.arm)
        self.assertFalse(armed.dry_run)
        self.assertTrue(armed.auto_restore)

        with self.assertRaises(SystemExit):
            power_daemon.parse_args(["--dry-run", "--arm"])

    def test_dry_run_once_smoke_with_local_fake_breaker_and_bmc(self) -> None:
        events: list[dict] = []
        bmc = FakeBMC()
        with tempfile.TemporaryDirectory(dir="/tmp/opencode") as tmp:
            log_file = str(Path(tmp) / "power-events.log")
            rc = power_daemon.main(
                ["--once", "--dry-run", "--profile", "tier3-dc", "--log-file", log_file],
                breaker_reader=lambda: snapshot(FeedState.OPEN, FeedState.OPEN),
                bmc_runner=bmc,
                print_events=False,
                event_sink=events.append,
            )
            self.assertEqual(rc, 0)
            self.assertEqual(bmc.calls, [])
            self.assertTrue(any(e["event"] == "dual-feed-loss" for e in events))
            self.assertTrue(any(e["event"] == "fence-dry-run" for e in events))
            self.assertTrue(Path(log_file).is_file())

    def test_dry_run_once_unknown_smoke_with_local_fakes(self) -> None:
        events: list[dict] = []
        bmc = FakeBMC()
        rc = power_daemon.main(
            ["--once", "--dry-run"],
            breaker_reader=lambda: snapshot(FeedState.UNKNOWN, FeedState.OPEN),
            bmc_runner=bmc,
            print_events=False,
            event_sink=events.append,
        )
        self.assertEqual(rc, 0)
        self.assertEqual(bmc.calls, [])
        self.assertTrue(any(e["event"] == "unknown-state" for e in events))


if __name__ == "__main__":
    unittest.main(verbosity=1)
