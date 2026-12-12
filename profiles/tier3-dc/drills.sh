#!/usr/bin/env bash
# Tier-3 drills. Run from repo root. Uses lab-manager/fault.sh; no hardcoded paths.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
PROFILE="${ACTIVE_PROFILE:-tier3-dc}"
LM="$ROOT/lab-manager.sh"
FAULT="$ROOT/fault.sh"

log() { printf '[drill:tier3-dc] %s\n' "$*"; }

log "precheck: smoke"
"$LM" --profile "$PROFILE" smoke-check

log "drill: path-a failure (partition path-a <-> transit)"
"$FAULT" --dry-run path-failure a >/dev/null
"$FAULT" path-failure a
"$FAULT" status || true
"$FAULT" reset

log "drill: fw failover (power-cut fw-a, expect fw-b remains)"
"$FAULT" --dry-run fw-failover >/dev/null
"$FAULT" fw-failover
sleep 5
"$LM" --profile "$PROFILE" --host fw-b smoke-check || true
"$LM" --profile "$PROFILE" --host fw-a start || true

log "drill: reset faults"
"$FAULT" reset

log "postcheck: smoke"
"$LM" --profile "$PROFILE" smoke-check
log "drills complete"
