#!/usr/bin/env python3
"""Safe coupled power-to-compute fencing daemon.

Default mode is dry-run. Real actions require explicit ``--arm``. Fencing is
restricted to lab-owned ``srv-main-*`` domains in the active profile's
``VM_LIST`` with ports from ``BMC_IPMI_PORT``. BMC credentials are read only
from environment variables.

Feed states: CLOSED, OPEN, HEARTBEAT_LOST, UNKNOWN. See SPEC.md truth table.
"""
from __future__ import annotations

import argparse
import enum
import json
import os
import re
import socket
import struct
import subprocess
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Iterable, Mapping, Protocol, Sequence


REPO_ROOT = Path(__file__).resolve().parents[1]
PROFILE_NAME = "tier3-dc"
FENCE_PREFIX = "srv-main-"
DOMAIN_RE = re.compile(r"^srv-main-[A-Za-z0-9_-]+$")

# Credentials are deliberately not read from target files or generated targets.
ENV_BMC_USER = "BMC_USER"
ENV_BMC_PASSWORD = "BMC_PASS"
class FeedState(str, enum.Enum):
    CLOSED = "CLOSED"
    OPEN = "OPEN"
    HEARTBEAT_LOST = "HEARTBEAT_LOST"
    UNKNOWN = "UNKNOWN"


class PowerCondition(str, enum.Enum):
    NORMAL = "NORMAL"
    DEGRADED_FEED = "DEGRADED_FEED"
    DUAL_FEED_LOSS = "DUAL_FEED_LOSS"
    UNKNOWN = "UNKNOWN"
    HOLD = "HOLD"


class BMCAction(str, enum.Enum):
    OFF = "off"
    ON = "on"


@dataclass(frozen=True)
class BreakerSnapshot:
    path_a: FeedState = FeedState.UNKNOWN
    path_b: FeedState = FeedState.UNKNOWN


@dataclass(frozen=True)
class PowerTarget:
    name: str
    bmc_port: int
    bmc_host: str


class BreakerReader(Protocol):
    def __call__(self) -> BreakerSnapshot | tuple[FeedState | str, FeedState | str]: ...


class BMCRunner(Protocol):
    def __call__(self, target: PowerTarget, action: BMCAction) -> int: ...


class EventSink(Protocol):
    def __call__(self, event: dict[str, object]) -> None: ...


BreakerReaderResult = BreakerSnapshot | tuple[FeedState | str, FeedState | str]


def normalize_feed_state(value: FeedState | str | int | None) -> FeedState:
    if isinstance(value, FeedState):
        return value
    if value is True or value is False:
        return FeedState.UNKNOWN
    if value == 0 or value == "0":
        return FeedState.CLOSED
    if value == 1 or value == "1":
        return FeedState.OPEN
    if isinstance(value, str):
        upper = value.strip().upper()
        if upper in {"CLOSE", "CLOSED", "OK", "POWERED_ON"}:
            return FeedState.CLOSED
        if upper in {"OPEN", "TRIPPED", "TRIPPED_OPEN"}:
            return FeedState.OPEN
        if upper in {"HEARTBEAT_LOST", "HEARTBEAT-LOST", "LOST", "TIMEOUT"}:
            return FeedState.HEARTBEAT_LOST
        if upper == "UNKNOWN":
            return FeedState.UNKNOWN
    return FeedState.UNKNOWN


def classify_feeds(path_a: FeedState, path_b: FeedState) -> PowerCondition:
    """Pure truth table for Path A/Path B breaker combinations."""
    a = normalize_feed_state(path_a)
    b = normalize_feed_state(path_b)

    if a is FeedState.UNKNOWN or b is FeedState.UNKNOWN:
        return PowerCondition.UNKNOWN

    if a is FeedState.CLOSED and b is FeedState.CLOSED:
        return PowerCondition.NORMAL

    # Single-feed loss: N+1 survivability; do not fence srv-main-*.
    if (a is FeedState.OPEN and b is FeedState.CLOSED) or (a is FeedState.CLOSED and b is FeedState.OPEN):
        return PowerCondition.DEGRADED_FEED

    # Dual-feed loss. HEARTBEAT_LOST here means heartbeat timeout has expired.
    if a is FeedState.OPEN and b in {FeedState.OPEN, FeedState.HEARTBEAT_LOST}:
        return PowerCondition.DUAL_FEED_LOSS
    if b is FeedState.OPEN and a is FeedState.HEARTBEAT_LOST:
        return PowerCondition.DUAL_FEED_LOSS

    # HEARTBEAT_LOST on one side alone, HEARTBEAT_LOST on both, etc. fail safe.
    return PowerCondition.HOLD


def condition_name(condition: PowerCondition) -> str:
    return condition.value.lower().replace("_", "-")


def is_fenceable_domain(name: str) -> bool:
    """Strict lab-owned target name check; no wildcards, separators, or aliases."""
    return (
        isinstance(name, str)
        and name.startswith(FENCE_PREFIX)
        and name != FENCE_PREFIX
        and name != FENCE_PREFIX + "*"
        and DOMAIN_RE.fullmatch(name) is not None
    )


def validate_target(
    target: PowerTarget,
    *,
    allowed_domains: Iterable[str] | None = None,
    assigned_ports: Mapping[str, int] | None = None,
) -> None:
    if not isinstance(target.name, str) or not is_fenceable_domain(target.name):
        raise ValueError(f"refusing non-lab-owned or non-server target: {target.name!r}")
    if not target.name.startswith(FENCE_PREFIX):  # explicit, not relying on regex alone
        raise ValueError(f"target must start with {FENCE_PREFIX!r}: {target.name!r}")
    if not isinstance(target.bmc_port, int) or isinstance(target.bmc_port, bool):
        raise ValueError(f"invalid BMC port for {target.name}: {target.bmc_port!r}")
    if not 1 <= target.bmc_port <= 65535:
        raise ValueError(f"BMC port out of range for {target.name}: {target.bmc_port}")
    if not isinstance(target.bmc_host, str) or not target.bmc_host:
        raise ValueError(f"missing BMC host for {target.name}")
    if allowed_domains is not None and target.name not in set(allowed_domains):
        raise ValueError(f"target not in active profile VM_LIST allowlist: {target.name}")
    if assigned_ports is not None and assigned_ports.get(target.name) != target.bmc_port:
        raise ValueError(
            f"BMC port mismatch for {target.name}: {target.bmc_port} != {assigned_ports.get(target.name)!r}"
        )


def _coerce_port(value: object, name: str) -> int:
    if isinstance(value, bool):
        raise ValueError(f"invalid BMC port for {name}: {value!r}")
    try:
        port = int(str(value))
    except (TypeError, ValueError) as exc:
        raise ValueError(f"invalid BMC port for {name}: {value!r}") from exc
    if not 1 <= port <= 65535:
        raise ValueError(f"BMC port out of range for {name}: {port}")
    return port


def filter_tier3_dc_targets(
    vm_list: Iterable[str],
    bmc_ipmi_ports: Mapping[str, int | str],
    bmc_address: str,
    *,
    require_scope_targets: bool = True,
) -> list[PowerTarget]:
    """Build targets from VM_LIST + BMC_IPMI_PORT, retaining only srv-main-*."""
    targets: list[PowerTarget] = []
    seen: set[str] = set()
    scoped_names = [name for name in vm_list if is_fenceable_domain(str(name))]

    for name in scoped_names:
        if name in seen:
            raise ValueError(f"duplicate VM_LIST entry: {name}")
        seen.add(name)
        if name not in bmc_ipmi_ports:
            if require_scope_targets:
                raise ValueError(f"missing config-assigned BMC_IPMI_PORT for {name}")
            continue
        port = _coerce_port(bmc_ipmi_ports[name], name)
        target = PowerTarget(name=name, bmc_port=port, bmc_host=bmc_address)
        validate_target(target)
        targets.append(target)

    return targets


def generate_tier3_dc_targets(profile: str = PROFILE_NAME) -> list[PowerTarget]:
    """Source lab config read-only and derive targets; no credentials are read."""
    if profile != PROFILE_NAME:
        raise ValueError(f"unsupported profile for power fencing: {profile!r}")
    config_sh = REPO_ROOT / "config.sh"
    if not config_sh.is_file():
        raise FileNotFoundError(f"config.sh not found at {config_sh}")

    shell = r'''
set -euo pipefail
source "$1"
for _host in "${VM_LIST[@]}"; do
  _port="${BMC_IPMI_PORT[$_host]:-}"
  printf '%s\t%s\t%s\n' "$_host" "$_port" "${BMC_IPMI_ADDRESS:-}"
done
'''
    env = os.environ.copy()
    env["ACTIVE_PROFILE"] = profile
    proc = subprocess.run(
        ["bash", "-c", shell, "dc3-power-targets", str(config_sh)],
        cwd=str(REPO_ROOT),
        env=env,
        check=True,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    vm_list: list[str] = []
    ports: dict[str, int | str] = {}
    bmc_address = os.environ.get("BMC_IPMI_ADDRESS", "")
    for line in proc.stdout.splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) != 3:
            raise ValueError(f"unexpected target renderer output: {line!r}")
        name, port, rendered_address = parts
        vm_list.append(name)
        ports[name] = port
        if rendered_address:
            bmc_address = rendered_address

    if not bmc_address:
        raise ValueError("BMC_IPMI_ADDRESS is not configured")
    return filter_tier3_dc_targets(vm_list, ports, bmc_address)


def target_allowlist(targets: Sequence[PowerTarget]) -> tuple[set[str], dict[str, int]]:
    allowed_domains = {t.name for t in targets}
    assigned_ports = {t.name: t.bmc_port for t in targets}
    return allowed_domains, assigned_ports


class SafeBMCRunner:
    """Scope-checking wrapper around any injectable BMC runner."""

    def __init__(
        self,
        runner: BMCRunner,
        *,
        allowed_domains: Iterable[str],
        assigned_ports: Mapping[str, int],
    ) -> None:
        self.runner = runner
        self.allowed_domains = frozenset(allowed_domains)
        self.assigned_ports = dict(assigned_ports)

    def __call__(self, target: PowerTarget, action: BMCAction) -> int:
        if action not in {BMCAction.OFF, BMCAction.ON}:
            raise ValueError(f"refusing unknown BMC action: {action!r}")
        validate_target(
            target,
            allowed_domains=self.allowed_domains,
            assigned_ports=self.assigned_ports,
        )
        return int(self.runner(target, action))


class IPMIBMCRunner:
    """Real IPMI runner; secrets are read only from environment at call time."""

    def __init__(self, *, allowed_domains: Iterable[str], assigned_ports: Mapping[str, int]) -> None:
        self.allowed_domains = frozenset(allowed_domains)
        self.assigned_ports = dict(assigned_ports)

    def __call__(self, target: PowerTarget, action: BMCAction) -> int:
        validate_target(
            target,
            allowed_domains=self.allowed_domains,
            assigned_ports=self.assigned_ports,
        )
        if action not in {BMCAction.OFF, BMCAction.ON}:
            raise ValueError(f"refusing unknown BMC action: {action!r}")

        user = os.environ.get(ENV_BMC_USER, "")
        password = os.environ.get(ENV_BMC_PASSWORD, "")
        if not user:
            raise RuntimeError(f"{ENV_BMC_USER} is required in the environment for real actions")
        if not password:
            raise RuntimeError(f"{ENV_BMC_PASSWORD} is required in the environment for real actions")

        argv = [
            "ipmitool",
            "-I",
            "lanplus",
            "-H",
            target.bmc_host,
            "-p",
            str(target.bmc_port),
            "-U",
            user,
            # -E reads the secret from IPMI_PASSWORD in the environment:
            # `-P <password>` would expose it in /proc/<pid>/cmdline to every
            # local user for the lifetime of the call.
            "-E",
            "chassis",
            "power",
            action.value,
        ]
        env = os.environ.copy()
        env["IPMI_PASSWORD"] = password
        proc = subprocess.run(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            check=False,
            env=env,
        )
        # Do not log argv, process output, usernames, or passwords.
        print(
            json.dumps(
                {
                    "event": "bmc-command-completed",
                    "target": target.name,
                    "action": action.value,
                    "rc": proc.returncode,
                }
            ),
            flush=True,
        )
        return proc.returncode


def read_breaker(modbus_host: str, port: int, unit: int, register: int) -> int | None:
    """Read one Modbus TCP holding register; return None on read/protocol error."""
    tid = 1
    req = struct.pack(">HHHBBHH", tid, 0, 6, unit, 3, register, 1)
    try:
        with socket.create_connection((modbus_host, port), timeout=2) as s:
            s.sendall(req)
            hdr = s.recv(7)
            if len(hdr) < 7:
                return None
            length = struct.unpack(">H", hdr[4:6])[0]
            payload = s.recv(length - 1)
            if len(payload) < 3 or (payload[0] & 0x80) or payload[1] < 2:
                return None
            return struct.unpack(">H", payload[2:4])[0]
    except Exception:
        return None


@dataclass
class ModbusBreakerReader:
    """Modbus TCP breaker reader with per-feed heartbeat timeout."""

    path_a_host: str
    path_a_port: int
    path_b_host: str
    path_b_port: int
    register: int = 0
    unit: int = 1
    heartbeat_timeout_sec: float = 10.0
    clock: Callable[[], float] = time.monotonic

    def __post_init__(self) -> None:
        now = self.clock()
        self._last_heartbeat = {"path_a": now, "path_b": now}
        self._started_at = now

    def _read_feed(self, name: str, host: str, port: int, now: float) -> FeedState:
        raw = read_breaker(host, port, self.unit, self.register)
        if raw == 0:
            self._last_heartbeat[name] = now
            return FeedState.CLOSED
        if raw == 1:
            self._last_heartbeat[name] = now
            return FeedState.OPEN
        # Other explicitly supplied unknown states are not treated as loss.
        if raw not in {None}:
            return FeedState.UNKNOWN
        if now - self._last_heartbeat.get(name, self._started_at) >= self.heartbeat_timeout_sec:
            return FeedState.HEARTBEAT_LOST
        return FeedState.UNKNOWN

    def __call__(self) -> BreakerSnapshot:
        now = self.clock()
        return BreakerSnapshot(
            path_a=self._read_feed("path_a", self.path_a_host, self.path_a_port, now),
            path_b=self._read_feed("path_b", self.path_b_host, self.path_b_port, now),
        )


def _normalize_snapshot(raw: BreakerReaderResult) -> BreakerSnapshot:
    if isinstance(raw, BreakerSnapshot):
        return BreakerSnapshot(
            path_a=normalize_feed_state(raw.path_a),
            path_b=normalize_feed_state(raw.path_b),
        )
    if isinstance(raw, tuple) and len(raw) == 2:
        return BreakerSnapshot(path_a=normalize_feed_state(raw[0]), path_b=normalize_feed_state(raw[1]))
    return BreakerSnapshot(FeedState.UNKNOWN, FeedState.UNKNOWN)


def emit_event(
    event: str,
    *,
    log_file: str | os.PathLike[str] | None,
    event_sink: EventSink | None = None,
    print_event: bool = True,
    **fields: object,
) -> dict[str, object]:
    record: dict[str, object] = {
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "event": event,
        **fields,
    }
    line = json.dumps(record, sort_keys=True, separators=(",", ":"))
    if print_event:
        print(line, flush=True)
    if log_file:
        path = Path(log_file)
        try:
            if path.parent != Path(""):
                path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("a", encoding="utf-8") as fh:
                fh.write(line + "\n")
        except OSError as exc:
            print(json.dumps({"event": "power-events-log-write-failed", "error": str(exc)}), flush=True)
    if event_sink is not None:
        event_sink(record)
    return record


class PowerDaemon:
    def __init__(
        self,
        *,
        targets: Sequence[PowerTarget],
        breaker_reader: BreakerReader,
        bmc_runner: BMCRunner,
        log_file: str | os.PathLike[str] | None = None,
        arm: bool = False,
        auto_restore: bool = False,
        hold_down_sec: float = 30.0,
        event_sink: EventSink | None = None,
        clock: Callable[[], float] = time.monotonic,
        print_events: bool = True,
    ) -> None:
        if hold_down_sec < 0:
            raise ValueError("hold_down_sec must be non-negative")
        for target in targets:
            validate_target(target)
        self.targets = list(targets)
        self.breaker_reader = breaker_reader
        self.bmc_runner = bmc_runner
        self.log_file = log_file
        self.arm = arm
        self.dry_run = not arm
        self.auto_restore = auto_restore
        self.hold_down_sec = hold_down_sec
        self.event_sink = event_sink
        self.clock = clock
        self.print_events = print_events
        self.fenced_targets: set[str] = set()
        self.restoration_stable_since: float | None = None

    def emit(self, event: str, **fields: object) -> dict[str, object]:
        return emit_event(
            event,
            log_file=self.log_file,
            event_sink=self.event_sink,
            print_event=self.print_events,
            **fields,
        )

    def _target_by_name(self, name: str) -> PowerTarget:
        for target in self.targets:
            if target.name == name:
                return target
        raise ValueError(f"internal target mismatch: {name}")

    def _bmc(self, target: PowerTarget, action: BMCAction) -> int:
        # Final in-daemon allowlist checks happen before any runner call.
        validate_target(
            target,
            allowed_domains={t.name for t in self.targets},
            assigned_ports={t.name: t.bmc_port for t in self.targets},
        )
        if not is_fenceable_domain(target.name) or not target.name.startswith(FENCE_PREFIX):
            raise ValueError(f"refusing unsafe target: {target.name!r}")
        return int(self.bmc_runner(target, action))

    def tick(self) -> PowerCondition:
        now = self.clock()
        try:
            snapshot = _normalize_snapshot(self.breaker_reader())
        except Exception as exc:
            snapshot = BreakerSnapshot(FeedState.UNKNOWN, FeedState.UNKNOWN)
            self.emit("unknown-state", reason="breaker-reader-error", error=str(exc))

        condition = classify_feeds(snapshot.path_a, snapshot.path_b)
        self.emit(
            "breaker-state",
            path_a=snapshot.path_a.value,
            path_b=snapshot.path_b.value,
            condition=condition.value,
            armed=self.arm,
            dry_run=self.dry_run,
            auto_restore=self.auto_restore,
            fenced=sorted(self.fenced_targets),
        )

        if condition is PowerCondition.DEGRADED_FEED:
            self.restoration_stable_since = None
            which = "path-a" if snapshot.path_a is FeedState.OPEN else "path-b"
            self.emit(
                "degraded-feed",
                open_feed=which,
                action="keep-running",
                note="single-feed OPEN; N+1 survivability; do not fence srv-main-*",
                currently_fenced=sorted(self.fenced_targets),
            )
        elif condition is PowerCondition.DUAL_FEED_LOSS:
            self.restoration_stable_since = None
            self.emit(
                "dual-feed-loss",
                path_a=snapshot.path_a.value,
                path_b=snapshot.path_b.value,
                action="fence-srv-main" if self.arm else "dry-run-fence-srv-main",
                armed=self.arm,
                targets=[t.name for t in self.targets],
            )
            for target in self.targets:
                if target.name in self.fenced_targets:
                    self.emit("fence-skipped-already-fenced", target=target.name)
                    continue
                if not self.arm:
                    self.emit(
                        "fence-dry-run",
                        target=target.name,
                        action="off",
                        reason="dual-feed-loss",
                        note="DRY-RUN only; no BMC command was issued",
                    )
                    self.fenced_targets.add(target.name)
                    continue
                try:
                    rc = self._bmc(target, BMCAction.OFF)
                except Exception as exc:
                    rc = 1
                    self.emit("fence-error", target=target.name, action="off", error=str(exc))
                if rc == 0:
                    self.fenced_targets.add(target.name)
                    self.emit("fence-completed", target=target.name, action="off", rc=rc)
                else:
                    self.emit("fence-failed", target=target.name, action="off", rc=rc)
        elif condition is PowerCondition.UNKNOWN:
            self.restoration_stable_since = None
            self.emit(
                "unknown-state",
                path_a=snapshot.path_a.value,
                path_b=snapshot.path_b.value,
                action="fail-safe-hold",
                note="UNKNOWN disables fencing and restoration; no BMC action",
            )
        elif condition is PowerCondition.HOLD:
            self.restoration_stable_since = None
            self.emit(
                "hold",
                path_a=snapshot.path_a.value,
                path_b=snapshot.path_b.value,
                action="fail-safe-hold",
                note="known state does not authorize fencing or restoration",
            )
        elif condition is PowerCondition.NORMAL:
            if self.fenced_targets:
                if self.restoration_stable_since is None:
                    self.restoration_stable_since = now
                elapsed = now - self.restoration_stable_since
                remaining = max(0.0, self.hold_down_sec - elapsed)
                base = {
                    "path_a": snapshot.path_a.value,
                    "path_b": snapshot.path_b.value,
                    "hold_down_sec": self.hold_down_sec,
                    "elapsed_sec": elapsed,
                    "remaining_sec": remaining,
                    "auto_restore": self.auto_restore,
                    "armed": self.arm,
                    "targets": sorted(self.fenced_targets),
                }
                if not self.auto_restore:
                    self.emit("restoration-disabled", action="hold", note="explicit --auto-restore is required", **base)
                elif elapsed < self.hold_down_sec:
                    self.emit("restoration-waiting", action="wait-hold-down", **base)
                elif self.arm:
                    for name in sorted(list(self.fenced_targets)):
                        target = self._target_by_name(name)
                        try:
                            rc = self._bmc(target, BMCAction.ON)
                        except Exception as exc:
                            rc = 1
                            self.emit("restore-error", target=name, action="on", error=str(exc))
                        if rc == 0:
                            self.fenced_targets.remove(name)
                            self.emit("restore-completed", target=name, action="on", rc=rc)
                        else:
                            self.emit("restore-failed", target=name, action="on", rc=rc)
                else:
                    self.emit(
                        "restore-dry-run",
                        action="on",
                        note="DRY-RUN only; explicit --auto-restore + hold-down satisfied; no BMC command was issued",
                        **base,
                    )
                    self.fenced_targets.clear()
            else:
                self.restoration_stable_since = None
                self.emit("normal", action="no-fence", note="both feeds CLOSED")
        return condition

    def run_forever(self, poll_interval_sec: float) -> int:
        if poll_interval_sec <= 0:
            raise ValueError("poll_interval_sec must be positive")
        self.emit("power-daemon-start", armed=self.arm, dry_run=self.dry_run, auto_restore=self.auto_restore)
        try:
            while True:
                self.tick()
                time.sleep(poll_interval_sec)
        except KeyboardInterrupt:
            self.emit("power-daemon-stop")
            return 130


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--profile", default=PROFILE_NAME, help="active profile (only tier3-dc supported)")
    ap.add_argument("--once", action="store_true", help="run one polling cycle and exit")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", help="log only; no BMC actions (default)")
    mode.add_argument("--arm", action="store_true", help="permit real BMC power actions; mandatory for any real action")
    ap.add_argument("--auto-restore", action="store_true", help="with --arm, permit restoration; dry-run logs restoration")
    ap.add_argument("--hold-down-sec", type=float, default=float(os.environ.get("OT_POWER_HOLD_DOWN_SEC", "30")), help="restoration hold-down delay")
    ap.add_argument("--poll-interval", "--poll", type=float, default=float(os.environ.get("OT_POWER_POLL_SEC", "5")), help="polling interval in seconds")
    ap.add_argument("--log-file", default=os.environ.get("OT_POWER_LOG", str(REPO_ROOT / "logs" / "power-events.log")), help="append power events JSONL log")
    ap.add_argument("--heartbeat-timeout-sec", type=float, default=float(os.environ.get("OT_HEARTBEAT_TIMEOUT_SEC", "10")))
    ap.add_argument("--register", type=int, default=int(os.environ.get("OT_MODBUS_REGISTER", "0")))
    ap.add_argument("--modbus-a-host", default=os.environ.get("OT_MODBUS_A_HOST", os.environ.get("OT_MODBUS_HOST_A", "")))
    ap.add_argument("--modbus-a-port", type=int, default=int(os.environ.get("OT_MODBUS_PORT_A", "5020")))
    ap.add_argument("--modbus-b-host", default=os.environ.get("OT_MODBUS_B_HOST", os.environ.get("OT_MODBUS_HOST_B", "")))
    ap.add_argument("--modbus-b-port", type=int, default=int(os.environ.get("OT_MODBUS_PORT_B", "5021")))
    return ap.parse_args(argv)


def main(
    argv: Sequence[str] | None = None,
    *,
    breaker_reader: BreakerReader | None = None,
    bmc_runner: BMCRunner | None = None,
    clock: Callable[[], float] | None = None,
    event_sink: EventSink | None = None,
    print_events: bool = True,
) -> int:
    args = parse_args(argv)
    arm = bool(args.arm) and not bool(args.dry_run)
    if args.poll_interval <= 0:
        raise ValueError("--poll-interval must be positive")
    if args.hold_down_sec < 0:
        raise ValueError("--hold-down-sec must be non-negative")

    targets = generate_tier3_dc_targets(args.profile)
    allowed_domains, assigned_ports = target_allowlist(targets)

    if breaker_reader is None:
        if not args.modbus_a_host or not args.modbus_b_host:
            raise ValueError("OT_MODBUS_A_HOST/OT_MODBUS_B_HOST (or CLI equivalents) are required")
        breaker_reader = ModbusBreakerReader(
            path_a_host=args.modbus_a_host,
            path_a_port=args.modbus_a_port,
            path_b_host=args.modbus_b_host,
            path_b_port=args.modbus_b_port,
            register=args.register,
            heartbeat_timeout_sec=args.heartbeat_timeout_sec,
            clock=clock or time.monotonic,
        )

    raw_runner = bmc_runner
    if raw_runner is None:
        raw_runner = IPMIBMCRunner(allowed_domains=allowed_domains, assigned_ports=assigned_ports)
    safe_runner = SafeBMCRunner(raw_runner, allowed_domains=allowed_domains, assigned_ports=assigned_ports)

    daemon = PowerDaemon(
        targets=targets,
        breaker_reader=breaker_reader,
        bmc_runner=safe_runner,
        log_file=args.log_file,
        arm=arm,
        auto_restore=bool(args.auto_restore),
        hold_down_sec=args.hold_down_sec,
        event_sink=event_sink,
        clock=clock or time.monotonic,
        print_events=print_events,
    )

    if args.once:
        daemon.emit("power-daemon-start", armed=arm, dry_run=not arm, auto_restore=bool(args.auto_restore))
        daemon.tick()
        daemon.emit("power-daemon-stop")
        return 0
    return daemon.run_forever(args.poll_interval)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130)
