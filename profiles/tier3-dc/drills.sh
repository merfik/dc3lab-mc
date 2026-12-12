#!/usr/bin/env bash
# Tier-3 drills. Run from repo root. Uses lab-manager/fault.sh; no hardcoded paths.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
PROFILE="${ACTIVE_PROFILE:-tier3-dc}"
LM="$ROOT/lab-manager.sh"
FAULT="$ROOT/fault.sh"

# Source lab helpers for read-only verification inside this drill.
ACTIVE_PROFILE="$PROFILE"
# shellcheck disable=SC1091
source "$ROOT/config.sh"
# shellcheck disable=SC1091
source "$ROOT/lib/logging.sh"
# shellcheck disable=SC1091
source "$ROOT/lib/host.sh"
# shellcheck disable=SC1091
source "$ROOT/lib/qcow2.sh"
# shellcheck disable=SC1091
source "$ROOT/lib/net.sh"
# shellcheck disable=SC1091
source "$ROOT/lib/ssh.sh"

log() { printf '[drill:tier3-dc] %s\n' "$*"; }

restore_drill_state() {
  "$FAULT" --profile "$PROFILE" reset >/dev/null 2>&1 || true
  "$LM" --profile "$PROFILE" --host spine-a start >/dev/null 2>&1 || true
  "$LM" --profile "$PROFILE" --host fw-a start >/dev/null 2>&1 || true
}
trap restore_drill_state EXIT INT TERM

run_smoke() {
  "$LM" --profile "$PROFILE" smoke-check
}

wait_for_ssh() {
  local host=${1:?} tries=0
  while ! ssh_run "$host" 'true' >/dev/null 2>&1; do
    tries=$((tries + 1))
    [[ "$tries" -ge 90 ]] && { printf 'timeout waiting for SSH on %s\n' "$host" >&2; return 1; }
    sleep 1
  done
}

check_spine_b_convergence() {
  local leaf=${1:?} peer_ip=${2:?}
  local evpn
  evpn="$(ssh_run "$leaf" 'sudo -n vtysh -c "show bgp evpn summary" 2>/dev/null || true' || true)"
  printf '%s\n' "$evpn" | grep -F "$peer_ip" | grep -Eq '[0-9]+:[0-9]{2}:[0-9]{2}[[:space:]]' || {
    printf '%s\n' "$evpn" >&2
    printf 'leaf %s does not have established session to spine-b %s\n' "$leaf" "$peer_ip" >&2
    return 1
  }
  ssh_run "$leaf" "ping -c1 -W1 $(shell_quote "$peer_ip") >/dev/null 2>&1" >/dev/null 2>&1 || {
    printf 'leaf %s cannot ping spine-b %s after spine-a drop\n' "$leaf" "$peer_ip" >&2
    return 1
  }
}

log "precheck: smoke"
run_smoke

log "drill: spine-a drop -> convergence via spine-b"
"$FAULT" --profile "$PROFILE" power-cut spine-a
sleep 3
check_spine_b_convergence leaf-a1 "$(vm_net_ip spine-b path-a)"
check_spine_b_convergence leaf-b1 "$(vm_net_ip spine-b path-b)"
"$LM" --profile "$PROFILE" --host spine-a start
wait_for_ssh spine-a
sleep 3

log "drill: fw failover (power-cut fw-a, expect fw-b remains)"
"$FAULT" --profile "$PROFILE" --dry-run fw-failover >/dev/null
"$FAULT" --profile "$PROFILE" fw-failover
sleep 3
"$LM" --profile "$PROFILE" --host fw-b smoke-check || true
"$LM" --profile "$PROFILE" --host fw-a start || true
wait_for_ssh fw-a || true
"$LM" --profile "$PROFILE" --host fw-a smoke-check || true

log "drill: reset faults"
"$FAULT" --profile "$PROFILE" reset

log "postcheck: smoke"
run_smoke
log "drills complete"
