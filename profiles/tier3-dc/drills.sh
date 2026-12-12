#!/usr/bin/env bash
# Tier-3 failover/data-plane drills. Run from repo root.
# Strict: any failed expectation exits non-zero.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
PROFILE="${ACTIVE_PROFILE:-tier3-dc}"
LM="$ROOT/lab-manager.sh"
FAULT="$ROOT/fault.sh"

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
# shellcheck disable=SC1091
source "$ROOT/lib/bmc.sh"

log() { printf '[drill:tier3-dc] %s\n' "$*"; }
die() { printf '[drill:tier3-dc] FAIL: %s\n' "$*" >&2; exit 1; }

restore_drill_state() {
  "$FAULT" --profile "$PROFILE" reset >/dev/null 2>&1 || true
  local h
  for h in ${FABRIC_SPINE_NODES[@]+"${FABRIC_SPINE_NODES[@]}"} ${FABRIC_FW_NODES[@]+"${FABRIC_FW_NODES[@]}"} ${FABRIC_LEAF_NODES[@]+"${FABRIC_LEAF_NODES[@]}"}; do
    "$LM" --profile "$PROFILE" --host "$h" start >/dev/null 2>&1 || true
  done
}
trap restore_drill_state EXIT INT TERM

wait_for_ssh_host() {
  local host=${1:?} tries=0
  while ! ssh_run "$host" 'true' >/dev/null 2>&1; do
    tries=$((tries + 1))
    [[ "$tries" -ge 120 ]] && die "timeout waiting for SSH on $host"
    sleep 1
  done
}

wait_for_bgp_established() {
  local host=$1 tries=0
  while true; do
    local out
    out="$(ssh_run "$host" 'sudo -n vtysh -c "show bgp summary" 2>/dev/null || true')" || true
    if printf '%s\n' "$out" | awk 'NR>1 && $1 ~ /^[0-9]+\./ {for(i=1;i<=NF;i++) if($i ~ /^[0-9]+:[0-9]{2}:[0-9]{2}$/) found=1} END{exit(found?0:1)}'; then
      return 0
    fi
    tries=$((tries + 1))
    [[ "$tries" -ge 90 ]] && { printf '%s\n' "$out" >&2; die "BGP not converged on $host"; }
    sleep 2
  done
}

# Bounded retry: convergence after a fault is legitimate, indefinite failure is not.
retry_until() {
  local tries=$1; shift
  local i=0
  while (( i < tries )); do
    if "$@"; then return 0; fi
    i=$((i + 1)); sleep 2
  done
  return 1
}

retry_until_false() {
  local tries=$1; shift
  local i=0
  while (( i < tries )); do
    if ! "$@"; then return 0; fi
    i=$((i + 1)); sleep 2
  done
  return 1
}

ping_once() {
  local src=$1 dst=$2
  ssh_run "$src" "ping -c2 -W1 $(shell_quote "$dst") >/dev/null 2>&1" >/dev/null 2>&1
}

assert_ping() {
  local src=$1 dst=$2 desc
  desc=${3:-"$src -> $dst"}
  retry_until "${DRILL_RETRIES:-30}" ping_once "$src" "$dst" \
    || die "ping failed: $desc ($dst)"
  log "PASS ping: $desc"
}

assert_ping_fail() {
  local src=$1 dst=$2 desc
  desc=${3:-"$src !-> $dst"}
  retry_until_false "${DRILL_RETRIES:-30}" ping_once "$src" "$dst" \
    || die "ping unexpectedly succeeded: $desc ($dst)"
  log "PASS no-ping: $desc"
}

assert_route_has() {
  local host=$1 prefix=$2
  local out
  out="$(ssh_run "$host" "sudo -n vtysh -c 'show ip route $(shell_quote "$prefix")' 2>/dev/null || true")"
  printf '%s\n' "$out" | grep -Fq "$prefix" || { printf '%s\n' "$out" >&2; die "route missing on $host: $prefix"; }
  log "PASS route: $host has $prefix"
}

first_of() { local -n _a=$1; printf '%s' "${_a[0]:-}"; }

vip_owner() {
  local vip=$1
  local fw
  for fw in ${FABRIC_FW_NODES[@]+"${FABRIC_FW_NODES[@]}"}; do
    if ssh_run "$fw" "ip -4 addr show | grep -Fq '$(shell_quote "$vip")/'" >/dev/null 2>&1; then
      printf '%s' "$fw"; return 0
    fi
  done
  return 1
}

vip_owned_by() {
  local vip=$1 expected=$2 owner=""
  owner="$(vip_owner "$vip" || true)"
  [[ "$owner" == "$expected" ]]
}

assert_vip_owner() {
  local vip=$1 expected=$2
  retry_until "${DRILL_RETRIES:-30}" vip_owned_by "$vip" "$expected" \
    || die "VIP $vip owner expected $expected got $(vip_owner "$vip" || echo none)"
  log "PASS VIP $vip owned by $expected"
}

baseline_matrix() {
  log "baseline matrix"
  local mmr srv leaf spine fw ip a b
  # MMR -> every server VLAN IP
  for mmr in ${FABRIC_MMR_NODES[@]+"${FABRIC_MMR_NODES[@]}"}; do
    for srv in ${FABRIC_SERVER_NODES[@]+"${FABRIC_SERVER_NODES[@]}"}; do
      a="${VM_SERVER_VLAN_IP_A[$srv]:-}"; b="${VM_SERVER_VLAN_IP_B[$srv]:-}"
      [[ -n "$a" ]] && assert_ping "$mmr" "$a" "$mmr -> ${srv}(A)"
      [[ -n "$b" ]] && assert_ping "$mmr" "$b" "$mmr -> ${srv}(B)"
    done
  done
  # server -> both MMR transit IPs
  for srv in ${FABRIC_SERVER_NODES[@]+"${FABRIC_SERVER_NODES[@]}"}; do
    for mmr in ${FABRIC_MMR_NODES[@]+"${FABRIC_MMR_NODES[@]}"}; do
      ip="$(vm_net_ip "$mmr" transit)"
      assert_ping "$srv" "$ip" "$srv -> ${mmr}(transit)"
    done
  done
  # leaf adjacency + remote SVIs
  local leaf_a leaf_b
  leaf_a="$(first_of FABRIC_LEAF_A_NODES)"
  leaf_b="$(first_of FABRIC_LEAF_B_NODES)"
  for leaf in ${FABRIC_LEAF_NODES[@]+"${FABRIC_LEAF_NODES[@]}"}; do
    for spine in ${FABRIC_SPINE_NODES[@]+"${FABRIC_SPINE_NODES[@]}"}; do
      ip="$(vm_net_ip "$spine" "$( [[ "$leaf" == "$leaf_a" ]] && echo path-a || echo path-b )" 2>/dev/null || true)"
      [[ -n "$ip" ]] && assert_ping "$leaf" "$ip" "$leaf -> ${spine}"
    done
    for fw in ${FABRIC_FW_NODES[@]+"${FABRIC_FW_NODES[@]}"}; do
      ip="$(vm_net_ip "$fw" "$( [[ "$leaf" == "$leaf_a" ]] && echo path-a || echo path-b )" 2>/dev/null || true)"
      [[ -n "$ip" ]] && assert_ping "$leaf" "$ip" "$leaf -> ${fw}"
    done
  done
  # remote SVI pings across VXLAN
  [[ -n "$leaf_a" && -n "$leaf_b" ]] || die "leaf roles missing"
  assert_ping "$leaf_a" "${FABRIC_LEAF_SVI_B[$leaf_b]}" "leaf-a -> leaf-b SVI B"
  assert_ping "$leaf_b" "${FABRIC_LEAF_SVI_A[$leaf_a]}" "leaf-b -> leaf-a SVI A"
}

mmr_server_matrix() {
  local mmr srv a b
  for mmr in ${FABRIC_MMR_NODES[@]+"${FABRIC_MMR_NODES[@]}"}; do
    for srv in ${FABRIC_SERVER_NODES[@]+"${FABRIC_SERVER_NODES[@]}"}; do
      a="${VM_SERVER_VLAN_IP_A[$srv]:-}"; b="${VM_SERVER_VLAN_IP_B[$srv]:-}"
      [[ -n "$a" ]] && assert_ping "$mmr" "$a" "$mmr -> ${srv}(A)"
      [[ -n "$b" ]] && assert_ping "$mmr" "$b" "$mmr -> ${srv}(B)"
    done
  done
}

log "precheck: smoke"
"$LM" --profile "$PROFILE" smoke-check

log "precheck: baseline matrix"
baseline_matrix

# EVPN dataplane evidence
leaf_a="$(first_of FABRIC_LEAF_A_NODES)"; leaf_b="$(first_of FABRIC_LEAF_B_NODES)"
srv_a="$(first_of FABRIC_SERVER_NODES)"
a_ip="${VM_SERVER_VLAN_IP_A[$srv_a]:-}"; b_ip="${VM_SERVER_VLAN_IP_B[$srv_a]:-}"
[[ -n "$leaf_a" && -n "$leaf_b" && -n "$a_ip" && -n "$b_ip" ]] || die "missing leaf/server vars for EVPN drill"
log "drill: EVPN dataplane evidence"
assert_ping "$leaf_b" "$a_ip" "leaf-b -> server A VLAN IP"
assert_ping "$leaf_a" "$b_ip" "leaf-a -> server B VLAN IP"
ssh_run "$leaf_a" "sudo -n vtysh -c 'show bgp l2vpn evpn route type 2' | grep -Eq '[0-9a-f]{2}:'" >/dev/null 2>&1 || die "no EVPN type-2 routes on $leaf_a"
ssh_run "$leaf_b" "sudo -n bridge fdb show | grep -Eq 'vxlan-(a|b)'" >/dev/null 2>&1 || die "no VXLAN FDB entries on $leaf_b"
log "PASS EVPN dataplane evidence"

# Spine-a failure
spine_a="$(first_of FABRIC_SPINE_NODES)"
spine_b="${FABRIC_SPINE_NODES[1]:-}"
[[ -n "$spine_a" && -n "$spine_b" ]] || die "need two spines for spine failover drill"
log "drill: spine failure ($spine_a)"
"$FAULT" --profile "$PROFILE" power-cut "$spine_a"
sleep 5
for leaf in ${FABRIC_LEAF_NODES[@]+"${FABRIC_LEAF_NODES[@]}"}; do
  wait_for_bgp_established "$leaf"
done
mmr_server_matrix
assert_ping "$leaf_a" "${FABRIC_LEAF_SVI_B[$leaf_b]}" "leaf-a -> leaf-b SVI B during spine failover"
assert_ping "$leaf_b" "${FABRIC_LEAF_SVI_A[$leaf_a]}" "leaf-b -> leaf-a SVI A during spine failover"
# spine-a adjacency should fail while down
spine_a_path_ip="$(vm_net_ip "$spine_a" path-a 2>/dev/null || true)"
[[ -n "$spine_a_path_ip" ]] && assert_ping_fail "$leaf_a" "$spine_a_path_ip" "$leaf_a -> down $spine_a"
"$LM" --profile "$PROFILE" --host "$spine_a" start
wait_for_ssh_host "$spine_a"
sleep 10
for leaf in ${FABRIC_LEAF_NODES[@]+"${FABRIC_LEAF_NODES[@]}"}; do wait_for_bgp_established "$leaf"; done
baseline_matrix

# Primary firewall failure
fw_primary="${FABRIC_FW_PRIMARY:-$(first_of FABRIC_FW_NODES)}"
fw_secondary="${FABRIC_FW_SECONDARY:-${FABRIC_FW_NODES[1]:-}}"
[[ -n "$fw_primary" && -n "$fw_secondary" ]] || die "need two firewalls for FW drill"
log "drill: primary firewall cut ($fw_primary)"
"$FAULT" --profile "$PROFILE" fw-failover
sleep 5
assert_vip_owner "$FW_VRRP_TRANSIT_VIP" "$fw_secondary"
assert_vip_owner "$FW_VIP_PATH_A" "$fw_secondary"
assert_vip_owner "$FW_VIP_PATH_B" "$fw_secondary"
mmr_server_matrix
"$LM" --profile "$PROFILE" --host "$fw_primary" start
wait_for_ssh_host "$fw_primary"
sleep 10
assert_vip_owner "$FW_VRRP_TRANSIT_VIP" "$fw_primary"
assert_vip_owner "$FW_VIP_PATH_A" "$fw_primary"
assert_vip_owner "$FW_VIP_PATH_B" "$fw_primary"
baseline_matrix

# Path A access loss (leaf-a1 link down)
log "drill: Path A access loss ($leaf_a link-down path-a)"
"$FAULT" --profile "$PROFILE" link-down "$leaf_a" --net path-a
sleep 10
# B should still work, A should fail from MMRs
for mmr in ${FABRIC_MMR_NODES[@]+"${FABRIC_MMR_NODES[@]}"}; do
  for srv in ${FABRIC_SERVER_NODES[@]+"${FABRIC_SERVER_NODES[@]}"}; do
    b="${VM_SERVER_VLAN_IP_B[$srv]:-}"; a="${VM_SERVER_VLAN_IP_A[$srv]:-}"
    [[ -n "$b" ]] && assert_ping "$mmr" "$b" "$mmr -> ${srv}(B) during path-a loss"
    [[ -n "$a" ]] && assert_ping_fail "$mmr" "$a" "$mmr -> ${srv}(A) during path-a loss"
  done
done
"$FAULT" --profile "$PROFILE" reset
sleep 10
for leaf in ${FABRIC_LEAF_NODES[@]+"${FABRIC_LEAF_NODES[@]}"}; do wait_for_bgp_established "$leaf" || true; done
baseline_matrix

# Firewall path-a partial loss
log "drill: primary FW path-a link-down"
"$FAULT" --profile "$PROFILE" link-down "$fw_primary" --net path-a
sleep 5
assert_vip_owner "$FW_VIP_PATH_A" "$fw_secondary"
assert_vip_owner "$FW_VIP_PATH_B" "$fw_primary"
assert_vip_owner "$FW_VRRP_TRANSIT_VIP" "$fw_primary"
mmr_server_matrix
"$FAULT" --profile "$PROFILE" reset
sleep 10
assert_vip_owner "$FW_VIP_PATH_A" "$fw_primary"
baseline_matrix

log "postcheck: smoke"
"$LM" --profile "$PROFILE" smoke-check
log "drills complete (PASS)"
