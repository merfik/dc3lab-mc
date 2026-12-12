#!/usr/bin/env python3
"""Tier-3 coupled power-to-compute daemon (scaffold).

Polls Modbus TCP breaker registers (Path A/B) and fences affected lab VMs via
vbmc/ipmitool when a path breaker opens and the other path is unavailable.

Safety: dry-run by default. Requires --arm to issue power commands. Targets are
restricted to the active profile's VM roster/BMC ports passed via CLI/env.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone


def log(msg: str, log_file: str | None) -> None:
    line = f"[{datetime.now(timezone.utc).isoformat()}] {msg}"
    print(line, flush=True)
    if log_file:
        os.makedirs(os.path.dirname(log_file), exist_ok=True)
        with open(log_file, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")


def read_breaker(modbus_host: str, port: int, unit: int, register: int) -> int | None:
    # Minimal Modbus TCP read holding register (function 3), no external deps.
    # Returns register value or None on error.
    import socket
    import struct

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
            if len(payload) < 3:
                return None
            # payload: func, bytecount, data...
            if payload[0] & 0x80:
                return None
            if payload[1] < 2:
                return None
            return struct.unpack(">H", payload[2:4])[0]
    except Exception:
        return None


def ipmi_power(host: str, port: int, user: str, password: str, cmd: str, arm: bool, log_file: str | None) -> int:
    argv = [
        "ipmitool", "-I", "lanplus", "-H", host, "-p", str(port),
        "-U", user, "-P", password, "chassis", "power", cmd,
    ]
    if not arm:
        log(f"DRY-RUN would execute: {' '.join(argv[:-2] + ['***', 'chassis', 'power', cmd])}", log_file)
        return 0
    proc = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False)
    log(f"ipmitool port={port} cmd={cmd} rc={proc.returncode} out={proc.stdout.strip()}", log_file)
    return proc.returncode


def load_targets(path: str) -> list[dict]:
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
    return data["targets"]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--targets", required=True, help="JSON file with BMC targets and path mapping")
    ap.add_argument("--modbus-a-host", default="127.0.0.1")
    ap.add_argument("--modbus-a-port", type=int, default=int(os.environ.get("OT_MODBUS_PORT_A", "5020")))
    ap.add_argument("--modbus-b-host", default="127.0.0.1")
    ap.add_argument("--modbus-b-port", type=int, default=int(os.environ.get("OT_MODBUS_PORT_B", "5021")))
    ap.add_argument("--register", type=int, default=0, help="breaker register (0=closed,1=open)")
    ap.add_argument("--poll", type=float, default=float(os.environ.get("OT_POWER_POLL_SEC", "5")))
    ap.add_argument("--log-file", default=os.environ.get("OT_POWER_LOG", "logs/power-events.log"))
    ap.add_argument("--arm", action="store_true", help="Actually issue power commands")
    args = ap.parse_args()

    targets = load_targets(args.targets)
    log(f"power-daemon start arm={args.arm} targets={len(targets)}", args.log_file)

    last_action: dict[str, str] = {}
    while True:
        a = read_breaker(args.modbus_a_host, args.modbus_a_port, 1, args.register)
        b = read_breaker(args.modbus_b_host, args.modbus_b_port, 1, args.register)
        log(f"breaker_state path_a={a} path_b={b}", args.log_file)

        for t in targets:
            name = t["name"]
            path = t.get("path")
            host = t.get("bmc_host", "127.0.0.1")
            port = int(t["bmc_port"])
            user = t.get("user", "admin")
            password = t.get("password", "dc3-lab-admin")
            # Conservative policy: power off only nodes that depend solely on failed path.
            desired = None
            if path == "a" and a == 1 and b == 0:
                desired = "off"
            elif path == "b" and b == 1 and a == 0:
                desired = "off"
            elif path == "a" and a == 0:
                desired = "on"
            elif path == "b" and b == 0:
                desired = "on"
            if desired and last_action.get(name) != desired:
                ipmi_power(host, port, user, password, desired, args.arm, args.log_file)
                last_action[name] = desired
        time.sleep(args.poll)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130)
