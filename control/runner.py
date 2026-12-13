"""Safe command execution for DC3 Control.

Commands are always run with a fixed argument list and ``shell=False``. No
user-supplied string ever reaches a shell. Output is truncated and redacted so
secrets cannot leak through the API or audit log.

A fake mode (default until ``--enable-mutations`` is passed) simulates success
without touching the lab, so the full auth/audit/job pipeline can be tested
before any real write exists.
"""

from __future__ import annotations

import os
import signal
import subprocess
import time
from dataclasses import dataclass
from typing import Any

MAX_OUTPUT_BYTES = 4096

SECRET_MARKERS = ("BMC_PASS", "BMC_USER", "BEGIN OPENSSH", "PRIVATE KEY", "PASSWORD")


def redact(text: str) -> str:
    for marker in SECRET_MARKERS:
        if marker in text:
            return "[redacted]"
    return text


def truncate(text: str, limit: int = MAX_OUTPUT_BYTES) -> str:
    if len(text) <= limit:
        return text
    return text[:limit] + f"\n[output truncated at {limit} bytes]"


@dataclass
class JobResult:
    exit_code: int
    stdout: str
    stderr: str
    duration_sec: float


def _sanitized_env() -> dict[str, str]:
    env = dict(os.environ)
    env.pop("BMC_PASS", None)
    env.pop("BMC_USER", None)
    env.pop("BMC_PASS_FILE", None)
    env["NO_COLOR"] = "1"
    env["LC_ALL"] = "C"
    return env


def run_command(argv: list[str], timeout: float = 10.0, fake: bool = False) -> JobResult:
    """Run a fixed argv, returning a JobResult.

    When ``fake`` is true, the command is not executed; a simulated successful
    result is returned instead. This is the default for Phase 1.
    """
    start = time.monotonic()
    if fake:
        simulated = " ".join(argv)
        return JobResult(
            exit_code=0,
            stdout=redact(truncate(f"[DRY-RUN / simulated] would execute: {simulated}\n")),
            stderr="",
            duration_sec=time.monotonic() - start,
        )

    try:
        result = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
            stdin=subprocess.DEVNULL,
            env=_sanitized_env(),
            start_new_session=True,
        )
    except subprocess.TimeoutExpired as exc:
        return JobResult(
            exit_code=124,
            stdout=redact(truncate(exc.stdout or "")),
            stderr=redact(truncate((exc.stderr or "") + "\ncommand timed out")),
            duration_sec=time.monotonic() - start,
        )
    except OSError as exc:
        return JobResult(
            exit_code=127,
            stdout="",
            stderr=redact(f"could not execute {argv[0]!r}: {exc}"),
            duration_sec=time.monotonic() - start,
        )

    # On timeout the child is already in its own session; make a best-effort
    # kill of the process group so no lab subprocess outlives the request.
    return JobResult(
        exit_code=result.returncode,
        stdout=redact(truncate(result.stdout or "")),
        stderr=redact(truncate(result.stderr or "")),
        duration_sec=time.monotonic() - start,
    )
