#!/usr/bin/env bash
set -euo pipefail

# Profile-specific chaos drills for dc-fabric. Each drill injects a fault with
# fault.sh, observes it, and prints status. A single drill resets when it exits;
# the `all` sequence intentionally accumulates faults until the final exit.

LAB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck disable=SC1091
source "$LAB_ROOT/config.sh"
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/logging.sh"
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/host.sh"

usage() {
  cat <<'EOF'
Usage: drills.sh <drill>

Drills:
  fabric-latency    100ms +/- 20ms on dc-comp01 fabric NIC
  workload-loss     20% loss on dc-comp02 workload NIC
  storage-drop      full drop on dc-stor01 storage NIC
  ctrl-partition    drop forwarded traffic between fabric and workload
  disk-pressure     100 read / 100 write IOPS on dc-stor01
  all               run every drill sequentially
EOF
}

cleanup() {
  local rc=${1:-0}
  trap - EXIT INT TERM
  if [[ -x "$LAB_ROOT/fault.sh" ]]; then
    # fault.sh reset requires root; elevate when passwordless sudo exists.
    if [[ "$EUID" -ne 0 ]] && sudo -n true 2>/dev/null; then
      sudo -n "$LAB_ROOT/fault.sh" reset >/dev/null 2>&1 || true
    else
      "$LAB_ROOT/fault.sh" reset >/dev/null 2>&1 || true
    fi
  fi
  return "$rc"
}

drill_fabric_latency() {
  "$LAB_ROOT/fault.sh" net-lag dc-comp01 100 20 --net fabric
  "$LAB_ROOT/fault.sh" status
  sleep 5
}

drill_workload_loss() {
  "$LAB_ROOT/fault.sh" net-loss dc-comp02 20 --net workload
  "$LAB_ROOT/fault.sh" status
  sleep 5
}

drill_storage_drop() {
  "$LAB_ROOT/fault.sh" net-drop dc-stor01 --net storage
  "$LAB_ROOT/fault.sh" status
  sleep 5
}

drill_ctrl_partition() {
  "$LAB_ROOT/fault.sh" partition fabric workload
  "$LAB_ROOT/fault.sh" status
  sleep 5
}

drill_disk_pressure() {
  "$LAB_ROOT/fault.sh" disk-slow dc-stor01 100 100
  "$LAB_ROOT/fault.sh" status
  sleep 5
}

main() {
  local drill=${1:-}
  if [[ -z "$drill" || "$drill" == "-h" || "$drill" == "--help" ]]; then usage; return 0; fi
  trap 'cleanup $?' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  case "$drill" in
    fabric-latency) drill_fabric_latency ;;
    workload-loss)  drill_workload_loss ;;
    storage-drop)   drill_storage_drop ;;
    ctrl-partition) drill_ctrl_partition ;;
    disk-pressure)  drill_disk_pressure ;;
    all)
      drill_fabric_latency
      drill_workload_loss
      drill_storage_drop
      drill_ctrl_partition
      drill_disk_pressure
      ;;
    *) log_error "unknown drill: $drill"; usage >&2; return 1 ;;
  esac
  # Keep the EXIT handler: it resets injected faults after a successful drill
  # too. Only the signal traps are dropped here.
  trap - INT TERM
  log_event "[DRILL] $drill complete"
}

main "$@"
