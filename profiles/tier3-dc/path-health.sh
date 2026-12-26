#!/usr/bin/env bash
# Probe local leaf SVIs and add/remove per-path default routes.
set -euo pipefail

ENV_FILE="${FABRIC_ENV_FILE:-/etc/dc3-lab/fabric.env}"
[[ -r "$ENV_FILE" ]] || { echo "fabric env missing: $ENV_FILE" >&2; exit 1; }
# shellcheck disable=SC1090
. "$ENV_FILE"

log() { printf '[dc3-path-health:%s] %s\n' "${HOST:-unknown}" "$*"; }

parent_for_ip() { ip -o -4 addr show | awk -v ip="$1" 'BEGIN{p="^"ip"/"} $4 ~ p {print $2; exit}'; }

ensure_default() { ip route replace default via "$1" dev "$2" metric "$3"; }
del_default() { ip route del default via "$1" dev "$2" metric "$3" 2>/dev/null || true; }
has_default() { ip route show default via "$1" dev "$2" metric "$3" | grep -q .; }

probe() {
  local gw=$1 dev=$2
  ping -I "$dev" -c1 -W1 "$gw" >/dev/null 2>&1
}

# The DHCP client may re-add the OOB default at a low metric on renew; keep it
# as the lowest-priority fallback so path defaults always win.
enforce_oob_metric() {
  local target=$1 oob="${OOB_IFACE:-}" line gw metric
  [[ -n "$oob" ]] || return 0
  ip link show "$oob" >/dev/null 2>&1 || return 0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    metric="$(printf '%s\n' "$line" | awk '{for(i=1;i<=NF;i++) if($i=="metric") {print $(i+1); exit}}')"
    [[ -n "$metric" ]] || metric=0
    (( metric < target )) || continue
    gw="$(printf '%s\n' "$line" | awk '{for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}')"
    ip route del default dev "$oob" metric "$metric" 2>/dev/null || true
    if [[ -n "$gw" ]]; then
      ip route add default via "$gw" dev "$oob" metric "$target" 2>/dev/null || true
    else
      ip route add default dev "$oob" metric "$target" 2>/dev/null || true
    fi
    log "raised OOB default on $oob (metric $metric -> $target)"
  done < <(ip route show default dev "$oob" 2>/dev/null || true)
}

main() {
  local poll="${FABRIC_SERVER_HEALTH_POLL_SEC:-2}"
  local fail_n="${FABRIC_SERVER_HEALTH_FAILS:-3}"
  local rec_n="${FABRIC_SERVER_HEALTH_RECOVERS:-3}"
  local a_ip="${FABRIC_SERVER_IP_A:-}" b_ip="${FABRIC_SERVER_IP_B:-}"
  local a_gw="${FABRIC_SERVER_GW_A:-}" b_gw="${FABRIC_SERVER_GW_B:-}"
  local a_metric="${FABRIC_SERVER_DEFAULT_METRIC_A:-100}" b_metric="${FABRIC_SERVER_DEFAULT_METRIC_B:-200}"
  local a_dev="" b_dev=""
  local a_fail=0 a_ok=0 b_fail=0 b_ok=0

  local oob_metric="${FABRIC_OOB_DEFAULT_METRIC:-1000}"
  while true; do
    enforce_oob_metric "$oob_metric"
    # Derive the path devices from the server's own VLAN addresses on
    # every poll. The VLAN child carries the server IP, so this keeps
    # working when the parent NIC gets reconfigured, and - unlike
    # resolving "<parent>.<vlan>" once at service start - never probes
    # a bogus "."-prefixed device when parent resolution comes up empty
    # (observed: a networkd re-sync flushed the parent addresses while
    # this service was starting, wedging it for the whole run).
    if [[ -n "$a_ip" ]]; then a_dev="$(parent_for_ip "$a_ip")"; else a_dev=""; fi
    if [[ -n "$b_ip" ]]; then b_dev="$(parent_for_ip "$b_ip")"; else b_dev=""; fi
    if [[ -n "$a_dev" && -n "$a_gw" ]]; then
      if probe "$a_gw" "$a_dev"; then
        a_ok=$((a_ok+1)); a_fail=0
        if (( a_ok >= rec_n )) && ! has_default "$a_gw" "$a_dev" "$a_metric"; then
          ensure_default "$a_gw" "$a_dev" "$a_metric"
          log "restored path-a default via $a_gw dev $a_dev metric $a_metric"
        fi
      else
        a_fail=$((a_fail+1)); a_ok=0
        if (( a_fail >= fail_n )) && has_default "$a_gw" "$a_dev" "$a_metric"; then
          del_default "$a_gw" "$a_dev" "$a_metric"
          log "removed path-a default via $a_gw dev $a_dev metric $a_metric (probe failed)"
        fi
      fi
    fi
    if [[ -n "$b_dev" && -n "$b_gw" ]]; then
      if probe "$b_gw" "$b_dev"; then
        b_ok=$((b_ok+1)); b_fail=0
        if (( b_ok >= rec_n )) && ! has_default "$b_gw" "$b_dev" "$b_metric"; then
          ensure_default "$b_gw" "$b_dev" "$b_metric"
          log "restored path-b default via $b_gw dev $b_dev metric $b_metric"
        fi
      else
        b_fail=$((b_fail+1)); b_ok=0
        if (( b_fail >= fail_n )) && has_default "$b_gw" "$b_dev" "$b_metric"; then
          del_default "$b_gw" "$b_dev" "$b_metric"
          log "removed path-b default via $b_gw dev $b_dev metric $b_metric (probe failed)"
        fi
      fi
    fi
    sleep "$poll"
  done
}

main "$@"
