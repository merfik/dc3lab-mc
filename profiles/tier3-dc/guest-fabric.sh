#!/usr/bin/env bash
# Render/apply guest-side L2/VXLAN/SVI/VLAN config from /etc/dc3-lab/fabric.env.
# Idempotent; safe to run on boot (systemd) and during provision.
set -euo pipefail

ENV_FILE="${FABRIC_ENV_FILE:-/etc/dc3-lab/fabric.env}"
[[ -r "$ENV_FILE" ]] || { echo "fabric env missing: $ENV_FILE" >&2; exit 1; }
# shellcheck disable=SC1090
. "$ENV_FILE"

log() { printf '[dc3-fabric:%s] %s\n' "${HOST:-unknown}" "$*"; }

run() { "$@"; }

ip_link_exists() { ip link show "$1" >/dev/null 2>&1; }
bridge_exists() { ip link show "$1" >/dev/null 2>&1; }

# Cloned guest images share a machine-id, so systemd's persistent MAC policy
# gives identically-named virtual devices the same MAC on every leaf. That
# breaks L2 VXLAN (the bridge answers its own ARP replies). Assign explicit
# locally-administered MACs derived from the leaf VTEP instead.
vtep_mac() {
  local vtep=$1 suffix=$2
  local IFS=.
  # shellcheck disable=SC2086
  set -- $vtep
  printf '02:%02x:%02x:%02x:%02x:%02x\n' "$((10#$1))" "$((10#$2))" "$((10#$3))" "$((10#$4))" "$suffix"
}

set_mac() {
  local dev=$1 mac=$2
  ip_link_exists "$dev" || return 0
  [[ "$(cat "/sys/class/net/${dev}/address")" == "$mac" ]] && return 0
  ip link set dev "$dev" address "$mac"
}

ensure_dummy() {
  local name=$1
  ip_link_exists "$name" || ip link add "$name" type dummy
  ip link set "$name" up
}

ensure_bridge() {
  local name=$1 mtu=$2
  if ! bridge_exists "$name"; then
    ip link add "$name" type bridge
  fi
  ip link set "$name" mtu "$mtu" up
}

ensure_vlan_link() {
  local parent=$1 vlan=$2 dev=$3
  if ! ip_link_exists "$dev"; then
    ip link add link "$parent" name "$dev" type vlan id "$vlan"
  fi
  ip link set "$dev" up
}

ensure_vxlan() {
  local name=$1 vni=$2 local_ip=$3 remote_ip=$4 dstport=$5 mtu=$6
  if ip_link_exists "$name"; then
    # Recreate if core params drift.
    local cur
    cur="$(ip -d link show "$name" 2>/dev/null || true)"
    if ! printf '%s' "$cur" | grep -q "vxlan id ${vni} " \
      || ! printf '%s' "$cur" | grep -q "local ${local_ip}" \
      || ! printf '%s' "$cur" | grep -q "remote ${remote_ip}" \
      || ! printf '%s' "$cur" | grep -q "dstport ${dstport}"; then
      ip link del "$name" || true
    fi
  fi
  if ! ip_link_exists "$name"; then
    ip link add "$name" type vxlan id "$vni" local "$local_ip" remote "$remote_ip" dstport "$dstport" nolearning
  fi
  ip link set "$name" mtu "$mtu" up
}

ensure_bridge_port() {
  local br=$1 dev=$2
  ip link set "$dev" master "$br" 2>/dev/null || true
}

ensure_addr() {
  local dev=$1 cidr=$2
  ip -4 addr replace "$cidr" dev "$dev"
}

# The baked image ships a netplan catch-all (match: en*, DHCP) whose
# generated networkd config (priority 10-) takes ownership of freshly
# appeared ens*.1xx subinterfaces and flushes addresses added outside
# networkd - a race that silently drops server VLAN IPs (observed: a
# VLAN subinterface came up address-less seconds after the helper added
# the address). Declaring the address in a 05- .network file makes
# networkd the owner at its next start (i.e. reboot): the file wins the
# priority tie-break over netplan's 10- files, so networkd applies the
# correct address itself instead of flushing it.
#
# Deliberately NO `networkctl reload`/`reconfigure` here: a reload makes
# networkd re-sync every link, which flushes the static addresses on the
# parent path NICs - those are managed by ifupdown via cloud-init's
# /etc/network/interfaces.d/50-cloud-init, and a re-sync drops them with
# no DHCP server on the path networks to replace them (this broke parent
# resolution in dc3-fabric-net on all four server hosts). Until the next
# reboot the address is applied directly by the caller (ensure_addr) and
# nothing reconfigures the link afterwards, so it sticks.
ensure_networkd_addr() {
  local dev=$1 cidr=$2 mtu=${3:-1450}
  local f="/etc/systemd/network/05-dc3-${dev}.network"
  cat > "$f" <<EOF
[Match]
Name=${dev}

[Link]
MTUBytes=${mtu}

[Address]
Address=${cidr}
EOF
}

# Self-heal parent path addresses. The parent NICs carry static path IPs
# applied by ifupdown at boot; any networkd re-sync (reload, restart,
# netplan apply, manual networkctl) flushes them and nothing re-adds
# them. Restore from fabric.env before resolving VLAN parents so a
# re-sync can never wedge the fabric unit again.
restore_path_addr() {
  local iface=$1 ip=$2
  [[ -n "$iface" && -n "$ip" ]] || return 0
  ip link show "$iface" >/dev/null 2>&1 || return 0
  [[ -n "$(resolve_parent_for_ip "$ip")" ]] && return 0
  ip -4 addr replace "${ip}/24" dev "$iface"
  log "restored path address on $iface"
}

# Zebra owns the VXLAN FDB and flushes foreign all-zero entries when FRR
# (re)starts, so this is also invoked from an FRR ExecStartPost hook.
ensure_bum_fdb() {
  local dev=$1 dst=$2
  [[ -n "$dev" && -n "$dst" ]] || return 0
  ip_link_exists "$dev" || return 0
  bridge fdb show brport "$dev" 2>/dev/null | grep -q "00:00:00:00:00:00 dst ${dst}" && return 0
  bridge fdb append 00:00:00:00:00:00 dev "$dev" dst "$dst"
}

del_default_via() {
  local gw=$1 dev=$2 metric=$3
  while ip route show default via "$gw" dev "$dev" metric "$metric" | grep -q .; do
    ip route del default via "$gw" dev "$dev" metric "$metric" || break
  done
}

ensure_default_via() {
  local gw=$1 dev=$2 metric=$3
  ip route replace default via "$gw" dev "$dev" metric "$metric"
}

metric_for_default() {
  # prints metric or 0
  awk '{for(i=1;i<=NF;i++) if($i=="metric") {print $(i+1); exit}}'
}

remetric_oob_default() {
  local target_metric=$1 oob_dev="${OOB_IFACE:-}" line gw metric
  # OOB is the management NIC (NIC 0); never let its DHCP default outrank the
  # lab data-plane defaults.
  [[ -n "$oob_dev" ]] || return 0
  ip link show "$oob_dev" >/dev/null 2>&1 || return 0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    gw="$(printf '%s\n' "$line" | awk '{for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}')"
    metric="$(printf '%s\n' "$line" | metric_for_default)"
    [[ -n "$metric" ]] || metric=0
    if [[ "$metric" -lt "$target_metric" ]]; then
      # replace with same route but higher metric
      if [[ -n "$gw" ]]; then
        ip route del default via "$gw" dev "$oob_dev" metric "$metric" 2>/dev/null || true
        ip route replace default via "$gw" dev "$oob_dev" metric "$target_metric"
        log "re-metriced OOB default via $gw on $oob_dev to $target_metric"
      else
        ip route del default dev "$oob_dev" metric "$metric" 2>/dev/null || true
        ip route replace default dev "$oob_dev" metric "$target_metric"
        log "re-metriced OOB default on $oob_dev to $target_metric"
      fi
    fi
  done < <(ip route show default dev "$oob_dev" 2>/dev/null || true)
}

resolve_parent_for_ip() {
  local ip=$1
  ip -o -4 addr show | awk -v ip="$ip" 'BEGIN{p="^"ip"/"} $4 ~ p {print $2; exit}'
}

cleanup_legacy_ovs() {
  local br="${FABRIC_LEGACY_OVS_BRIDGE:-}"
  [[ -n "$br" ]] || return 0
  if command -v ovs-vsctl >/dev/null 2>&1; then
    if ovs-vsctl br-exists "$br" 2>/dev/null; then
      ovs-vsctl --if-exists del-br "$br" || true
      log "removed legacy OVS bridge $br"
    fi
  fi
}

apply_leaf() {
  local mtu="${FABRIC_VXLAN_MTU:-1450}" dstport="${FABRIC_VXLAN_PORT:-4789}"
  local local_vtep="${FABRIC_LOCAL_VTEP:-}" remote_vtep="${FABRIC_REMOTE_VTEP:-}"
  local path_net="${PATH_SIDE:-}" path_vip="${FABRIC_PATH_VIP:-}" path_ip="${FABRIC_PATH_IP:-}"
  local local_svi_a="${FABRIC_LOCAL_SVI_A:-}" local_svi_b="${FABRIC_LOCAL_SVI_B:-}"
  local access_vlan="" access_parent="" access_br="" access_vx="" access_vni="" access_svi=""
  local remote_br="" remote_vx="" remote_vni="" remote_svi=""

  [[ -n "$local_vtep" && -n "$remote_vtep" ]] || { log "leaf VTEP vars missing; skip"; return 0; }

  cleanup_legacy_ovs
  ensure_dummy "${FABRIC_VTEP_IF:-dc3-vtep}"
  ensure_addr "${FABRIC_VTEP_IF:-dc3-vtep}" "${local_vtep}/32"
  set_mac "${FABRIC_VTEP_IF:-dc3-vtep}" "$(vtep_mac "$local_vtep" 1)"

  if [[ "$path_net" == "path-a" ]]; then
    access_vlan="${FABRIC_VLAN_SERVER_A}"; access_br="${FABRIC_SVI_BRIDGE_A}"; access_vx="${FABRIC_VXLAN_IF_A}"; access_vni="${FABRIC_VNI_SERVER_A}"; access_svi="$local_svi_a"
    remote_br="${FABRIC_SVI_BRIDGE_B}"; remote_vx="${FABRIC_VXLAN_IF_B}"; remote_vni="${FABRIC_VNI_SERVER_B}"; remote_svi="$local_svi_b"
  else
    access_vlan="${FABRIC_VLAN_SERVER_B}"; access_br="${FABRIC_SVI_BRIDGE_B}"; access_vx="${FABRIC_VXLAN_IF_B}"; access_vni="${FABRIC_VNI_SERVER_B}"; access_svi="$local_svi_b"
    remote_br="${FABRIC_SVI_BRIDGE_A}"; remote_vx="${FABRIC_VXLAN_IF_A}"; remote_vni="${FABRIC_VNI_SERVER_A}"; remote_svi="$local_svi_a"
  fi

  access_parent="$(resolve_parent_for_ip "$path_ip")"
  [[ -n "$access_parent" ]] || { log "cannot resolve parent for $path_ip"; return 1; }

  ensure_vlan_link "$access_parent" "$access_vlan" "${access_parent}.${access_vlan}"
  ensure_bridge "$access_br" "$mtu"
  ensure_bridge "$remote_br" "$mtu"
  ensure_vxlan "$access_vx" "$access_vni" "$local_vtep" "$remote_vtep" "$dstport" "$mtu"
  ensure_vxlan "$remote_vx" "$remote_vni" "$local_vtep" "$remote_vtep" "$dstport" "$mtu"
  if [[ "$path_net" == "path-a" ]]; then
    set_mac "$access_br" "$(vtep_mac "$local_vtep" 2)"
    set_mac "$remote_br" "$(vtep_mac "$local_vtep" 3)"
    set_mac "$access_vx" "$(vtep_mac "$local_vtep" 4)"
    set_mac "$remote_vx" "$(vtep_mac "$local_vtep" 5)"
  else
    set_mac "$access_br" "$(vtep_mac "$local_vtep" 3)"
    set_mac "$remote_br" "$(vtep_mac "$local_vtep" 2)"
    set_mac "$access_vx" "$(vtep_mac "$local_vtep" 5)"
    set_mac "$remote_vx" "$(vtep_mac "$local_vtep" 4)"
  fi
  ensure_bridge_port "$access_br" "${access_parent}.${access_vlan}"
  ensure_bridge_port "$access_br" "$access_vx"
  ensure_bridge_port "$remote_br" "$remote_vx"
  ensure_addr "$access_br" "${access_svi}/24"
  ensure_addr "$remote_br" "${remote_svi}/24"

  # BUM flood entry for remote VTEP (ARP broadcast needs this with nolearning).
  ensure_bum_fdb "$access_vx" "$remote_vtep"
  ensure_bum_fdb "$remote_vx" "$remote_vtep"

  remetric_oob_default "${FABRIC_OOB_DEFAULT_METRIC:-1000}"
  if [[ -n "$path_vip" && -n "$access_parent" ]]; then
    ensure_default_via "$path_vip" "$access_parent" 100
  fi
  # keep forwarding on
  sysctl -q -w net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0 >/dev/null || true
  log "leaf fabric applied (path=$path_net vtep=$local_vtep remote=$remote_vtep)"
}

apply_server() {
  local mtu="${FABRIC_VXLAN_MTU:-1450}" oob_metric="${FABRIC_OOB_DEFAULT_METRIC:-1000}"
  local a_ip="${FABRIC_SERVER_IP_A:-}" b_ip="${FABRIC_SERVER_IP_B:-}"
  local a_gw="${FABRIC_SERVER_GW_A:-}" b_gw="${FABRIC_SERVER_GW_B:-}"
  local a_vlan="${FABRIC_VLAN_SERVER_A:-110}" b_vlan="${FABRIC_VLAN_SERVER_B:-120}"
  local a_metric="${FABRIC_SERVER_DEFAULT_METRIC_A:-100}" b_metric="${FABRIC_SERVER_DEFAULT_METRIC_B:-200}"
  local parent_a="" parent_b="" dev_a="" dev_b=""

  # Relax rp_filter for asymmetric return paths.
  sysctl -q -w net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0 >/dev/null || true

  # Make sure the parent NICs still carry their static path IPs before
  # resolving VLAN parents off them (a networkd re-sync may have flushed
  # the ifupdown-applied addresses).
  restore_path_addr "${PATH_A_IFACE:-}" "${FABRIC_PATH_A_IP:-}"
  restore_path_addr "${PATH_B_IFACE:-}" "${FABRIC_PATH_B_IP:-}"

  if [[ -n "$a_ip" && -n "${FABRIC_PATH_A_IP:-}" ]]; then
    parent_a="$(resolve_parent_for_ip "${FABRIC_PATH_A_IP}")"
    [[ -n "$parent_a" ]] || { log "cannot resolve path-a parent for ${FABRIC_PATH_A_IP}"; return 1; }
    dev_a="${parent_a}.${a_vlan}"
    ensure_vlan_link "$parent_a" "$a_vlan" "$dev_a"
    ip link set "$dev_a" mtu "$mtu" up
    ensure_networkd_addr "$dev_a" "${a_ip}/24" "$mtu"
    ensure_addr "$dev_a" "${a_ip}/24"
  fi
  if [[ -n "$b_ip" && -n "${FABRIC_PATH_B_IP:-}" ]]; then
    parent_b="$(resolve_parent_for_ip "${FABRIC_PATH_B_IP}")"
    [[ -n "$parent_b" ]] || { log "cannot resolve path-b parent for ${FABRIC_PATH_B_IP}"; return 1; }
    dev_b="${parent_b}.${b_vlan}"
    ensure_vlan_link "$parent_b" "$b_vlan" "$dev_b"
    ip link set "$dev_b" mtu "$mtu" up
    ensure_networkd_addr "$dev_b" "${b_ip}/24" "$mtu"
    ensure_addr "$dev_b" "${b_ip}/24"
  fi

  remetric_oob_default "$oob_metric"

  # Defaults are managed by path-health when present; apply initial state here.
  if [[ -n "$a_gw" && -n "$dev_a" ]]; then
    ensure_default_via "$a_gw" "$dev_a" "$a_metric"
  fi
  if [[ -n "$b_gw" && -n "$dev_b" ]]; then
    ensure_default_via "$b_gw" "$dev_b" "$b_metric"
  fi
  log "server fabric applied"
}

ensure_bum_only() {
  local remote="${FABRIC_REMOTE_VTEP:-}"
  [[ -n "$remote" ]] || return 0
  ensure_bum_fdb "${FABRIC_VXLAN_IF_A:-vxlan-a}" "$remote"
  ensure_bum_fdb "${FABRIC_VXLAN_IF_B:-vxlan-b}" "$remote"
}

if [[ "${BUM_ONLY:-0}" == "1" ]]; then
  ensure_bum_only
  exit 0
fi

case "${NODE_GROUP:-}" in
  leaf) apply_leaf ;;
  server) apply_server ;;
  *) log "no guest fabric action for NODE_GROUP=${NODE_GROUP:-unset}" ;;
esac
