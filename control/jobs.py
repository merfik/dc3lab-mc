"""Serialized mutation job queue for DC3 Control.

At most one mutating job runs at a time. Jobs are kept in memory and lost on
restart (acceptable for a single-operator localhost tool); the audit log
persists outcomes.
"""

from __future__ import annotations

import threading
import time
import uuid
from dataclasses import dataclass, field
from typing import Any, Callable

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

_jobs: dict[str, dict[str, Any]] = {}
_queue: list[str] = []
_lock = threading.RLock()
_condition = threading.Condition(_lock)
_worker: threading.Thread | None = None
_worker_started = False


@dataclass
class JobResult:
    exit_code: int
    stdout: str
    stderr: str
    duration_sec: float


def _start_worker() -> None:
    global _worker, _worker_started
    if _worker_started:
        return
    _worker_started = True
    _worker = threading.Thread(target=_loop, name="dc3-control-jobs", daemon=True)
    _worker.start()


def _loop() -> None:
    while True:
        with _condition:
            while not _queue:
                _condition.wait()
            job_id = _queue.pop(0)
        job = _jobs.get(job_id)
        if not isinstance(job, dict):
            continue
        runner = job.get("runner")
        if not callable(runner):
            _set(job_id, status="failed", error="no runner")
            continue
        _set(job_id, status="running")
        try:
            result = runner()
            _set(
                job_id,
                status="done",
                exit_code=result.exit_code,
                stdout=result.stdout,
                stderr=result.stderr,
                duration_sec=result.duration_sec,
            )
        except BaseException as exc:  # noqa: BLE001 - worker must never die
            _set(job_id, status="failed", error=str(exc))


def _set(job_id: str, **fields: Any) -> None:
    with _lock:
        job = _jobs.get(job_id)
        if not isinstance(job, dict):
            return
        job.update(fields)
        if fields.get("status") in ("done", "failed"):
            job["completed_at"] = time.time()


def create(action: str, params: dict[str, Any], runner: Callable[[], JobResult]) -> str:
    """Create and enqueue a job. Returns the job id."""
    _start_worker()
    job_id = uuid.uuid4().hex
    job = {
        "id": job_id,
        "action": action,
        "params": params,
        "status": "queued",
        "created_at": time.time(),
        "completed_at": None,
        "exit_code": None,
        "stdout": "",
        "stderr": "",
        "duration_sec": None,
        "error": None,
        "runner": runner,
    }
    with _lock:
        _jobs[job_id] = job
        _queue.append(job_id)
        _condition.notify()
    return job_id


def get(job_id: str) -> dict[str, Any] | None:
    with _lock:
        job = _jobs.get(job_id)
        if not isinstance(job, dict):
            return None
        return {k: v for k, v in job.items() if k != "runner"}


def list_jobs(limit: int = 50) -> list[dict[str, Any]]:
    with _lock:
        ordered = sorted(_jobs.values(), key=lambda j: j.get("created_at", 0), reverse=True)
        return [{k: v for k, v in j.items() if k != "runner"} for j in ordered[:limit]]
