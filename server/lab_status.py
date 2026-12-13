#!/usr/bin/env python3
"""Shared read-only snapshot collection for DC3 Console.

Extracted from server/dc3_ui.py so the read-only BFF and the control plane can
share the same snapshot contract without duplicating subprocess or fixture logic.

This module is read-only: it never mutates lab state. It runs exactly one fixed
lab command (lab-manager.sh --profile <profile> status-json) with fixed
arguments.
"""

from __future__ import annotations

import copy
import json
import os
import subprocess
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

DEFAULT_LAB_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_PROFILE = "tier3-dc"
DEFAULT_TIMEOUT = 10.0
SCHEMA_VERSION = "1.0"
MOCK_FIXTURES = ("all-running", "partial", "faults", "power-loss", "empty")


class SnapshotError(RuntimeError):
    """The lab or fixture did not produce a usable snapshot."""


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def read_json(path: Path) -> Any:
    with path.open("r", encoding="utf-8") as handle:
        return json.load(handle)


def load_fixture(path: Path, name: str) -> dict[str, Any]:
    if name not in MOCK_FIXTURES:
        raise SnapshotError(f"unknown fixture: {name}")
    fixture_path = path / f"{name}.json"
    if not fixture_path.is_file():
        raise SnapshotError(f"fixture not found: {fixture_path.name}")
    data = read_json(fixture_path)
    if not isinstance(data, dict):
        raise SnapshotError(f"fixture is not an object: {fixture_path.name}")
    return data


def validate_snapshot(data: Any, source: str) -> dict[str, Any]:
    if not isinstance(data, dict):
        raise SnapshotError(f"{source}: snapshot is not an object")
    if data.get("schema_version") != SCHEMA_VERSION:
        raise SnapshotError(f"{source}: unsupported schema_version")
    if data.get("read_only") is not True:
        raise SnapshotError(f"{source}: read_only must be true")
    if not isinstance(data.get("nodes"), list):
        raise SnapshotError(f"{source}: nodes must be a list")
    if not isinstance(data.get("networks"), list):
        raise SnapshotError(f"{source}: networks must be a list")
    if not isinstance(data.get("links"), list):
        raise SnapshotError(f"{source}: links must be a list")
    if not isinstance(data.get("faults"), list):
        raise SnapshotError(f"{source}: faults must be a list")
    if not isinstance(data.get("errors"), list):
        raise SnapshotError(f"{source}: errors must be a list")
    if not isinstance(data.get("power"), dict):
        raise SnapshotError(f"{source}: power must be an object")
    return data


def mock_snapshot(path: Path, fixture: str) -> dict[str, Any]:
    data = copy.deepcopy(load_fixture(path, fixture))
    validate_snapshot(data, f"fixture {fixture}")
    data["generated_at"] = utc_now()
    lab = data.setdefault("lab", {})
    if isinstance(lab, dict):
        lab["mock"] = True
    return data


def run_status_json(lab_root: Path, profile: str, timeout: float) -> dict[str, Any]:
    command = lab_root / "lab-manager.sh"
    if not command.is_file():
        raise SnapshotError(f"lab-manager.sh not found under {lab_root}")
    argv = [str(command), "--profile", profile, "status-json"]
    try:
        result = subprocess.run(
            argv,
            cwd=str(lab_root),
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise SnapshotError("status-json timed out") from exc
    except OSError as exc:
        raise SnapshotError(f"status-json could not run: {exc}") from exc

    if result.returncode != 0:
        detail = (result.stderr or "").strip()
        if detail:
            print(f"status-json stderr: {detail}", file=__import__("sys").stderr)
        raise SnapshotError("status-json failed; see server log")

    try:
        data = json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        raise SnapshotError("status-json returned invalid JSON") from exc
    return validate_snapshot(data, "status-json")


def live_snapshot(lab_root: Path, profile: str, timeout: float) -> dict[str, Any]:
    return run_status_json(lab_root, profile, timeout)


def read_power_events(lab_root: Path, limit: int) -> list[dict[str, Any]]:
    raw = os.environ.get("OT_POWER_LOG", "")
    if raw:
        path = Path(raw)
        if not path.is_absolute():
            path = lab_root / path
    else:
        path = lab_root / "logs" / "power-events.log"
    if not path.is_file():
        return []
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []
    events: list[dict[str, Any]] = []
    for line in lines[-max(limit * 4, 200):]:
        line = line.strip()
        if not line:
            continue
        try:
            item = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(item, dict):
            events.append(item)
    return events[-limit:]


def snapshot_events(snapshot: dict[str, Any], limit: int) -> list[dict[str, Any]]:
    power = snapshot.get("power")
    if not isinstance(power, dict):
        return []
    events = power.get("events")
    if not isinstance(events, list):
        return []
    return [event for event in events if isinstance(event, dict)][-limit:]


def empty_events_response(snapshot: dict[str, Any], limit: int) -> dict[str, Any]:
    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": snapshot.get("generated_at", utc_now()),
        "read_only": True,
        "events": snapshot_events(snapshot, limit),
    }
