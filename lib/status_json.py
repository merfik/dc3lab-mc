#!/usr/bin/env python3
"""Encode the read-only lab status records into the DC3 Console snapshot JSON.

The shell exporter (lib/status_export.sh) emits tab-separated records. This
module parses them, folds in the power-event JSONL log, and prints one JSON
object. It never mutates lab state and never prints secret values.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

SCHEMA_VERSION = "1.0"
COLLECTOR = "status-json/1.0"
FEED_STATES = {"CLOSED", "OPEN", "HEARTBEAT_LOST", "UNKNOWN"}
POWER_CONDITIONS = {"NORMAL", "DEGRADED_FEED", "DUAL_FEED_LOSS", "HOLD", "UNKNOWN"}
SECRET_MARKERS = ("BMC_PASS", "BMC_USER", "BEGIN OPENSSH", "PRIVATE KEY")
MAX_EVENTS = 100


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def normalize_state(value: str) -> str:
    mapping = {
        "running": "running",
        "shut off": "stopped",
        "in shutdown": "stopped",
        "paused": "paused",
        "pmsuspended": "paused",
        "undefined": "undefined",
    }
    return mapping.get((value or "").strip().lower(), "unknown")


def normalize_feed(value: Any) -> str:
    text = str(value or "UNKNOWN").upper()
    return text if text in FEED_STATES else "UNKNOWN"


def normalize_condition(value: Any) -> str:
    text = str(value or "UNKNOWN").upper()
    return text if text in POWER_CONDITIONS else "UNKNOWN"


def parse_bool(value: str) -> bool:
    return (value or "").strip().lower() == "true"


def parse_int(value: str) -> int | None:
    try:
        number = int((value or "").strip())
    except (TypeError, ValueError):
        return None
    return number if number > 0 else None


def read_records(text: str) -> list[tuple[str, list[str]]]:
    records: list[tuple[str, list[str]]] = []
    for line in text.splitlines():
        if not line:
            continue
        fields = line.split("\t")
        records.append((fields[0], fields[1:]))
    return records


def run_exporter(root: Path, profile: str, timeout: float) -> tuple[str, str, int, bool]:
    script = root / "lib" / "status_export.sh"
    if not script.is_file():
        raise FileNotFoundError(f"status exporter not found: {script}")
    process = subprocess.Popen(
        ["bash", str(script), str(root), profile],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    timed_out = False
    try:
        stdout, stderr = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        process.kill()
        stdout, stderr = process.communicate()
    return stdout, stderr, process.returncode, timed_out


def read_power_events(root: Path, limit: int = MAX_EVENTS) -> tuple[list[dict[str, Any]], str | None]:
    raw = os.environ.get("OT_POWER_LOG", "")
    if raw:
        path = Path(raw)
        if not path.is_absolute():
            path = root / path
    else:
        path = root / "logs" / "power-events.log"
    if not path.is_file():
        return [], None
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError as exc:
        return [], f"power-events log unreadable: {exc}"
    events: list[dict[str, Any]] = []
    for line in lines[-max(limit * 4, 400):]:
        line = line.strip()
        if not line:
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(event, dict):
            events.append(event)
    return events[-limit:], None


def expand_targets(targets: Any, node_ids: list[str]) -> set[str]:
    result: set[str] = set()
    if not isinstance(targets, list):
        return result
    for target in targets:
        if not isinstance(target, str) or not target:
            continue
        if target in ("all", "*"):
            result.update(node_ids)
        elif any(character in target for character in "*?["):
            result.update(fnmatch.filter(node_ids, target))
        elif target in node_ids:
            result.add(target)
    return result


def power_summary(events: list[dict[str, Any]], node_ids: list[str]) -> tuple[dict[str, Any], set[str]]:
    breaker: dict[str, Any] | None = None
    daemon_state = "unknown"
    for event in events:
        name = event.get("event")
        if name == "breaker-state":
            breaker = event
        elif name == "power-daemon-start":
            daemon_state = "running"
        elif name == "power-daemon-stop":
            daemon_state = "stopped"

    condition = normalize_condition(breaker.get("condition")) if breaker else "UNKNOWN"
    path_a = normalize_feed(breaker.get("path_a")) if breaker else "UNKNOWN"
    path_b = normalize_feed(breaker.get("path_b")) if breaker else "UNKNOWN"
    armed = bool(breaker.get("armed")) if breaker else False
    dry_run = bool(breaker.get("dry_run")) if breaker and "dry_run" in breaker else True

    fenced_raw: Any = breaker.get("fenced") if breaker else None
    if isinstance(fenced_raw, list):
        fenced = expand_targets(fenced_raw, node_ids)
    else:
        current: set[str] = set()
        for event in events:
            name = event.get("event")
            if name == "fence-completed" and event.get("target"):
                current.update(expand_targets([event["target"]], node_ids))
            elif name == "restore-completed" and event.get("target"):
                current.difference_update(expand_targets([event["target"]], node_ids))
        fenced = current

    last_event_at = None
    if events:
        last_event_at = events[-1].get("timestamp")

    power = {
        "condition": condition,
        "path_a": path_a,
        "path_b": path_b,
        "daemon": {
            "state": daemon_state,
            "armed": armed,
            "dry_run": dry_run,
            "last_event_at": last_event_at,
        },
        "events": events,
    }
    return power, fenced


def build_snapshot(
    records: list[tuple[str, list[str]]],
    *,
    root: Path,
    profile: str,
    events: list[dict[str, Any]],
    extra_errors: list[dict[str, str]],
) -> tuple[dict[str, Any], bool]:
    meta: dict[str, str] = {}
    air_gap: dict[str, Any] | None = None
    networks: list[dict[str, Any]] = []
    nodes: list[dict[str, Any]] = []
    node_index: dict[str, dict[str, Any]] = {}
    fault_table: dict[str, Any] = {"state": "unknown", "name": "unknown"}
    faults: list[dict[str, Any]] = []
    errors: list[dict[str, str]] = list(extra_errors)
    saw_meta = False

    for tag, fields in records:
        if tag == "META" and len(fields) >= 2:
            meta[fields[0]] = fields[1]
            saw_meta = True
        elif tag == "AIRGAP":
            enabled = parse_bool(fields[0]) if fields else False
            between = [value for value in fields[1:3] if value]
            air_gap = {"enabled": enabled, "between": between}
        elif tag == "NET" and len(fields) >= 9:
            networks.append(
                {
                    "name": fields[0],
                    "libvirt_name": fields[1],
                    "bridge": fields[2],
                    "cidr": fields[3] or None,
                    "managed": parse_bool(fields[4]),
                    "nat": parse_bool(fields[5]),
                    "dhcp": parse_bool(fields[6]),
                    "gateway": fields[7] or None,
                    "state": fields[8] or "unknown",
                }
            )
        elif tag == "VM" and len(fields) >= 5:
            node = {
                "id": fields[0],
                "role": fields[1] or "unknown",
                "tier": fields[2] or "unknown",
                "state": normalize_state(fields[4]),
                "oob_ip": fields[3] or None,
                "networks": [],
                "bmc": {
                    "driver": "unknown",
                    "address": "",
                    "port": None,
                    "state": "unknown",
                    "alternates": [],
                },
                "console": {"port": None, "state": "unknown"},
                "health": {"state": "unknown", "checks": []},
                "power": {"feeds": {"a": "UNKNOWN", "b": "UNKNOWN"}, "fenced": False},
            }
            nodes.append(node)
            node_index[node["id"]] = node
        elif tag == "VMNET" and len(fields) >= 7:
            node = node_index.get(fields[0])
            if node is None:
                errors.append(
                    {
                        "collector": "status-export",
                        "message": f"network record references unknown node {fields[0]}",
                        "severity": "warning",
                    }
                )
                continue
            link = fields[6] if fields[6] in ("up", "down", "unknown") else "unknown"
            node["networks"].append(
                {
                    "name": fields[1],
                    "nic": parse_int(fields[2]) or 0,
                    "ip": fields[3] or None,
                    "mac": fields[4],
                    "iface": fields[5],
                    "link": link,
                }
            )
        elif tag in ("BMC", "BMC_ALT") and len(fields) >= 5:
            node = node_index.get(fields[0])
            if node is None:
                continue
            entry = {
                "driver": fields[1] or "unknown",
                "address": fields[2],
                "port": parse_int(fields[3]),
                "state": fields[4] or "unknown",
            }
            if tag == "BMC":
                node["bmc"] = {**entry, "alternates": []}
            else:
                node["bmc"]["alternates"].append(entry)
        elif tag == "CONSOLE" and len(fields) >= 3:
            node = node_index.get(fields[0])
            if node is None:
                continue
            node["console"] = {
                "port": parse_int(fields[1]),
                "state": fields[2] or "unknown",
            }
        elif tag == "FAULT_TABLE" and len(fields) >= 2:
            state = fields[0] if fields[0] in ("active", "absent", "unknown") else "unknown"
            fault_table = {"state": state, "name": fields[1] or "unknown"}
        elif tag == "FAULT" and len(fields) >= 5:
            confidence = fields[2] if fields[2] in ("confirmed", "inferred") else "inferred"
            faults.append(
                {
                    "kind": fields[0] or "fault",
                    "scope": fields[1] or "unknown",
                    "active": True,
                    "confidence": confidence,
                    "source": fields[3] or "unknown",
                    "detail": fields[4] if len(fields) == 5 else "\t".join(fields[4:]),
                }
            )
        elif tag == "ERR" and len(fields) >= 3:
            severity = fields[2] if fields[2] in ("warning", "error") else "warning"
            errors.append(
                {
                    "collector": fields[0] or "collector",
                    "message": fields[1] or "unknown collector error",
                    "severity": severity,
                }
            )

    node_ids = [node["id"] for node in nodes]
    power, fenced = power_summary(events, node_ids)
    for node in nodes:
        node["power"] = {
            "feeds": {"a": power["path_a"], "b": power["path_b"]},
            "fenced": node["id"] in fenced,
        }

    links = [
        {
            "source": node["id"],
            "source_nic": entry["nic"],
            "network": entry["name"],
            "plane": entry["name"],
        }
        for node in nodes
        for entry in node["networks"]
    ]

    if air_gap is None:
        air_gap = {"enabled": False, "between": []}

    running = sum(1 for node in nodes if node["state"] == "running")
    stopped = sum(1 for node in nodes if node["state"] in ("stopped", "undefined"))
    active_faults = sum(1 for fault in faults if fault["active"])
    lab = {
        "profile": meta.get("profile", profile),
        "root_name": meta.get("root_name", root.name),
        "commit": meta.get("commit", "unknown"),
        "collector": meta.get("collector", COLLECTOR),
        "mock": False,
        "air_gap": air_gap,
    }
    snapshot = {
        "schema_version": SCHEMA_VERSION,
        "generated_at": utc_now(),
        "read_only": True,
        "lab": lab,
        "summary": {
            "nodes_total": len(nodes),
            "nodes_running": running,
            "nodes_stopped": stopped,
            "faults_active": active_faults,
            "power_condition": power["condition"],
            "partial": bool(errors),
        },
        "nodes": nodes,
        "networks": networks,
        "links": links,
        "faults": faults,
        "fault_table": fault_table,
        "power": power,
        "errors": errors,
    }
    return snapshot, saw_meta


def contains_secret(text: str) -> bool:
    return any(marker in text for marker in SECRET_MARKERS)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Read-only DC3 Console status JSON")
    parser.add_argument(
        "--root",
        default=str(Path(__file__).resolve().parents[1]),
        help="lab root (default: parent of lib/)",
    )
    parser.add_argument(
        "--profile",
        default=os.environ.get("ACTIVE_PROFILE", "base"),
        help="active profile name",
    )
    parser.add_argument("--timeout", type=float, default=30.0, help="exporter timeout in seconds")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.timeout <= 0:
        print("ERROR: --timeout must be positive", file=sys.stderr)
        return 2
    root = Path(args.root).expanduser().resolve()
    if not root.is_dir():
        print(f"ERROR: lab root not found: {root}", file=sys.stderr)
        return 2

    try:
        stdout, stderr, returncode, timed_out = run_exporter(root, args.profile, args.timeout)
    except OSError as exc:
        print(f"ERROR: cannot run status exporter: {exc}", file=sys.stderr)
        return 2

    records = read_records(stdout)
    if not records and returncode != 0:
        detail = stderr.strip()
        if detail:
            print(detail, file=sys.stderr)
        print("ERROR: status exporter failed before producing records", file=sys.stderr)
        return 2

    extra_errors: list[dict[str, str]] = []
    if timed_out:
        extra_errors.append(
            {
                "collector": "status-export",
                "message": f"exporter timed out after {args.timeout:g}s; snapshot is partial",
                "severity": "warning",
            }
        )
    elif returncode != 0:
        extra_errors.append(
            {
                "collector": "status-export",
                "message": f"exporter exited {returncode}; snapshot may be partial",
                "severity": "warning",
            }
        )
        detail = stderr.strip()
        if detail:
            print(detail, file=sys.stderr)

    events, event_error = read_power_events(root)
    if event_error:
        extra_errors.append(
            {
                "collector": "power-events",
                "message": event_error,
                "severity": "warning",
            }
        )

    snapshot, saw_meta = build_snapshot(
        records,
        root=root,
        profile=args.profile,
        events=events,
        extra_errors=extra_errors,
    )
    if not saw_meta and not snapshot["nodes"]:
        print("ERROR: status exporter produced no metadata or nodes", file=sys.stderr)
        return 2

    encoded = json.dumps(snapshot, indent=2, ensure_ascii=False)
    if contains_secret(encoded):
        print("ERROR: refusing to print a snapshot containing secret markers", file=sys.stderr)
        return 3
    print(encoded)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
