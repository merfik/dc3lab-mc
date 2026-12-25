"""Append-only JSONL audit log for DC3 Control.

Every authentication event, action preview, execution, denial, and mutation is
recorded here. Output tails are redacted so secrets never reach the audit log.
"""

from __future__ import annotations

import json
import os
import threading
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
AUDIT_FILE = ROOT / ".state" / "control" / "audit.jsonl"

_lock = threading.RLock()

SECRET_MARKERS = ("BMC_PASS", "BMC_USER", "BEGIN OPENSSH", "PRIVATE KEY", "PASSWORD")


def redact(text: str) -> str:
    for marker in SECRET_MARKERS:
        if marker in text:
            return "[redacted]"
    return text


def append(
    *,
    actor: str | None,
    action: str,
    result: str,
    detail: str = "",
    request_id: str | None = None,
) -> None:
    """Append one audit record. Never raises; failures are logged to stderr."""
    record = {
        "ts": __import__("time").time(),
        "actor": actor,
        "action": action,
        "result": result,  # ok | denied | error | login | logout | preview
        "request_id": request_id,
        "detail": redact(detail)[:500],
    }
    line = json.dumps(record, ensure_ascii=False)
    with _lock:
        try:
            AUDIT_FILE.parent.mkdir(parents=True, exist_ok=True)
            # The audit trail holds actor/action detail: keep it (and its
            # directory) owner-only regardless of the process umask.
            try:
                AUDIT_FILE.parent.chmod(0o700)
            except OSError:
                pass
            with AUDIT_FILE.open("a", encoding="utf-8") as handle:
                handle.write(line + "\n")
            try:
                AUDIT_FILE.chmod(0o600)
            except OSError:
                pass
        except OSError:
            import sys

            print(f"audit write failed: {line}", file=sys.stderr)
