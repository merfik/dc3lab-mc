#!/usr/bin/env bash
set -euo pipefail

# Multi-tier networking: libvirt networks (DHCP/NAT) + scoped nftables
# isolation with the Tier-3 Path A / Path B air-gap. No global firewall flush
# and no unrelated interface changes; everything lives in inet dc3_lab.

# ------------------------------- IPv4 math ----------------------------------
is_ipv4() {
  local ip=${1:-} octet
  local -a octets=()
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r -a octets <<< "$ip"
  for octet in "${octets[@]}"; do
    (( 10#$octet <= 255 )) || return 1
  done
  return 0
}

ipv4_to_int() {
  local IFS=. a b c d
  read -r a b c d <<< "${1%/*}"
  printf '%s\n' "$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))"
}

int_to_ipv4() {
  local n=$1
  printf '%d.%d.%d.%d\n' \
    "$(( (n >> 24) & 255 ))" "$(( (n >> 16) & 255 ))" \
    "$(( (n >> 8) & 255 ))" "$(( n & 255 ))"
}

cidr_prefix() {
  local cidr=$1
  printf '%s\n' "${cidr#*/}"
}

cidr_network_int() {
  local cidr=$1 ip prefix mask
  ip="$(ipv4_to_int "$cidr")"
  prefix="$(cidr_prefix "$cidr")"
  if (( prefix == 0 )); then mask=0; else mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF )); fi
  printf '%s\n' "$(( ip & mask ))"
}

cidr_network() { int_to_ipv4 "$(cidr_network_int "$1")"; }

cidr_broadcast() {
  local cidr=$1 prefix mask
  prefix="$(cidr_prefix "$cidr")"
  if (( prefix == 0 )); then mask=0; else mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF )); fi
  int_to_ipv4 "$(( $(cidr_network_int "$cidr") | (~mask & 0xFFFFFFFF) ))"
}

ipv4_in_cidr() {
  local ip=$1 cidr=$2 prefix mask ip_int net_int
  prefix="$(cidr_prefix "$cidr")"
  if (( prefix == 0 )); then mask=0; else mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF )); fi
  ip_int="$(ipv4_to_int "$ip")"
  net_int="$(cidr_network_int "$cidr")"
  (( (ip_int & mask) == net_int ))
}

cidr_host_ip() {
  local cidr=$1 offset=$2
  int_to_ipv4 "$(( $(cidr_network_int "$cidr") + offset ))"
}

net_gateway_ip() { cidr_host_ip "${NET_CIDR[$1]}" 1; }
net_gateway_cidr() {
  local net=$1
  printf '%s/%s\n' "$(net_gateway_ip "$net")" "$(cidr_prefix "${NET_CIDR[$net]}")"
}

# ------------------------------- Topology -----------------------------------
vm_has_net() {
  local host=$1 wanted=$2 net
  while IFS= read -r net; do
    [[ -z "$net" ]] && continue
    if [[ "$net" == "$wanted" ]]; then return 0; fi
  done < <(vm_nets_array "$host")
  return 1
}

# Address assigned to a VM on a logical network. OOB uses the static DHCP
# lease from VM_IP; other managed tiers default to 20 + VM_INDEX in their
# subnet so the guest's static configuration and libvirt's DHCP reservations
# agree. VM_NET_IP["host,net"] overrides the derived value (not valid for OOB).
# Unmanaged networks (wan) are DHCP-only; no host-side address is derived.
vm_net_ip() {
  local host=${1:-} net=${2:-} key idx
  vm_require "$host" || return 1
  net_in_list "$net" || { log_error "unknown network: $net"; return 1; }
  vm_has_net "$host" "$net" || { log_error "$host is not attached to network $net"; return 1; }
  if ! net_is_managed "$net"; then
    log_error "network $net is externally managed (DHCP); no static address is derived"
    return 1
  fi
  key="${host},${net}"
  if [[ -n "${VM_NET_IP[$key]:-}" ]]; then
    printf '%s\n' "${VM_NET_IP[$key]}"
    return 0
  fi
  if [[ "$net" == "oob" ]]; then
    printf '%s\n' "${VM_IP[$host]}"
  else
    idx="${VM_INDEX[$host]}"
    printf '%s\n' "$(cidr_host_ip "${NET_CIDR[$net]}" "$((20 + idx))")"
  fi
}

# Deterministic per-NIC MAC. NIC index increments the 5th octet so NICs never
# collide with another host's base MAC.
mac_for() {
  local host=$1 idx=${2:-0} base
  vm_require "$host"
  base="${VM_MAC[$host]:-}"
  if [[ ! "$base" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]; then
    log_error "invalid base MAC for $host: $base"
    return 1
  fi
  local -a parts=()
  IFS=: read -r -a parts <<< "$base"
  local fifth=$(( 16#${parts[4]} + idx ))
  if (( fifth > 255 )); then
    log_error "MAC space exhausted for $host NIC $idx"
    return 1
  fi
  printf '%s:%s:%s:%s:%02x:%s\n' \
    "${parts[0]}" "${parts[1]}" "${parts[2]}" "${parts[3]}" "$fifth" "${parts[5]}"
}

# ----------------------------- libvirt XML ----------------------------------
net_dhcp_block() {
  local net=$1 cidr="${NET_CIDR[$1]}" start end host idx mac ip
  is_true "${NET_DHCP[$net]:-false}" || return 0
  start="$(cidr_host_ip "$cidr" 100)"
  end="$(cidr_host_ip "$cidr" 199)"
  printf '    <dhcp>\n'
  printf "      <range start='%s' end='%s'/>\n" "$start" "$end"
  for host in "${VM_LIST[@]}"; do
    vm_has_net "$host" "$net" || continue
    idx="$(vm_net_index "$host" "$net")"
    mac="$(mac_for "$host" "$idx")"
    ip="$(vm_net_ip "$host" "$net")"
    printf "      <host mac='%s' name='%s' ip='%s'/>\n" "$mac" "$host" "$ip"
  done
  printf '    </dhcp>\n'
}

render_network_xml() {
  local net=$1 forward="" dhcp
  if ! net_is_managed "$net"; then
    log_error "network $net is externally managed; nothing to render"
    return 1
  fi
  if is_true "${NET_NAT[$net]:-false}"; then forward="<forward mode='nat'/>"; fi
  dhcp="$(net_dhcp_block "$net")"
  render_template "$TEMPLATES_DIR/network.xml.tmpl" \
    "NET_NAME=$(xml_escape "${NET_NAME[$net]}")" \
    "BRIDGE=$(xml_escape "${NET_BRIDGE[$net]}")" \
    "GATEWAY=$(xml_escape "$(net_gateway_ip "$net")")" \
    "PREFIX=$(xml_escape "$(cidr_prefix "${NET_CIDR[$net]}")")" \
    "FORWARD=$forward" \
    "DHCP=$dhcp"
}

net_config_hash() {
  local net=$1 xml="$XML_DIR/network-${1}.xml"
  sha256sum "$xml" | awk '{print $1}'
}

net_hash_file() { printf '%s/net-%s.sha256\n' "$STATE_DIR" "$1"; }

net_define() {
  local net=$1 name="${NET_NAME[$1]}" xml active hash hash_file drifted=false
  if ! net_is_managed "$net"; then
    log_debug "network $net is externally managed (${NET_NAME[$net]}); skipping define"
    return 0
  fi
  xml="$XML_DIR/network-${net}.xml"
  hash_file="$(net_hash_file "$net")"
  mkdir -p "$XML_DIR"
  render_network_xml "$net" > "$xml"
  hash="$(net_config_hash "$net")"

  if "$VIRSH_BIN" --connect "$VIRSH_URI" net-info "$name" >/dev/null 2>&1; then
    active="$("$VIRSH_BIN" --connect "$VIRSH_URI" net-info "$name" | awk '/^Active:/{print $2}')"
    if [[ "$active" == "yes" ]]; then
      if [[ -r "$hash_file" && "$(cat "$hash_file")" != "$hash" ]]; then
        # Do not record the new hash: the active network still uses the old
        # definition, and the drift warning must survive repeated builds.
        drifted=true
        log_warn "network $name is active with an older definition; run 'lab-manager.sh net-reload' (requires all lab VMs stopped)"
      else
        log_debug "libvirt network $name already active"
      fi
    else
      "$VIRSH_BIN" --connect "$VIRSH_URI" net-start "$name"
    fi
  else
    "$VIRSH_BIN" --connect "$VIRSH_URI" net-define "$xml"
    "$VIRSH_BIN" --connect "$VIRSH_URI" net-start "$name"
    "$VIRSH_BIN" --connect "$VIRSH_URI" net-autostart "$name"
  fi
  [[ "$drifted" == "true" ]] || printf '%s\n' "$hash" > "$hash_file"
  log_success "network $name (${NET_BRIDGE[$net]}) ready"
}

# Apply edited network definitions. Refuses while any lab VM is running so a
# bridge redefinition cannot silently disconnect a live guest.
net_reload() {
  local host net name
  for host in "${VM_LIST[@]}"; do
    if domain_is_running "$host"; then
      log_error "refusing to reload networks while $host is running; stop the lab first"
      return 1
    fi
  done
  if is_true "${NET_ISOLATE:-false}"; then
    log_error "NET_ISOLATE=true: net-reload would recreate inet $NFT_TABLE; stop lab and run net-teardown/net-setup instead"
    return 1
  fi
  for net in "${NET_LIST[@]}"; do
    name="${NET_NAME[$net]}"
    net_is_managed "$net" || continue
    if "$VIRSH_BIN" --connect "$VIRSH_URI" net-info "$name" >/dev/null 2>&1; then
      "$VIRSH_BIN" --connect "$VIRSH_URI" net-destroy "$name" >/dev/null 2>&1 || true
      "$VIRSH_BIN" --connect "$VIRSH_URI" net-undefine "$name" >/dev/null 2>&1 || true
    fi
    net_define "$net"
  done
  log_event "[NET] networks re-rendered from config.sh"
}

# ------------------------------- Lifecycle ----------------------------------
net_setup() {
  local net
  require_cmd "$VIRSH_BIN"
  for net in "${NET_LIST[@]}"; do
    net_define "$net"
  done
  if is_true "${NET_ISOLATE:-false}"; then
    net_apply_isolation
  fi
  net_apply_lldp_forward
  log_event "[NET] libvirt networks ready: ${NET_LIST[*]}"
}

net_teardown() {
  local net name bridge
  if command -v "$VIRSH_BIN" >/dev/null 2>&1; then
    for net in "${NET_LIST[@]}"; do
      net_is_managed "$net" || continue
      name="${NET_NAME[$net]}"
      bridge="${NET_BRIDGE[$net]}"
      if "$VIRSH_BIN" --connect "$VIRSH_URI" net-info "$name" >/dev/null 2>&1; then
        "$VIRSH_BIN" --connect "$VIRSH_URI" net-destroy "$name" >/dev/null 2>&1 || true
        "$VIRSH_BIN" --connect "$VIRSH_URI" net-undefine "$name" >/dev/null 2>&1 || true
      fi
      if command -v ip >/dev/null 2>&1 && ip link show "$bridge" >/dev/null 2>&1; then
        ip link delete "$bridge" type bridge >/dev/null 2>&1 || true
      fi
    done
  fi
  net_clear_lldp_forward || true
  if command -v nft >/dev/null 2>&1 && run_root nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
    run_root nft delete table inet "$NFT_TABLE"
  fi
  for net in "${NET_LIST[@]}"; do rm -f "$(net_hash_file "$net")"; done
  log_event "[NET] lab networks and scoped firewall state removed."
}

net_status() {
  local net
  if command -v "$VIRSH_BIN" >/dev/null 2>&1; then
    for net in "${NET_LIST[@]}"; do
      printf '\n== %s (%s) ==\n' "${NET_NAME[$net]}" "${NET_BRIDGE[$net]:-external}"
      "$VIRSH_BIN" --connect "$VIRSH_URI" net-info "${NET_NAME[$net]}" 2>/dev/null || printf 'not defined\n'
    done
  fi
  if command -v ip >/dev/null 2>&1; then
    printf '\n== lab bridges ==\n'
    for net in "${NET_LIST[@]}"; do
      net_is_managed "$net" || continue
      ip -brief address show dev "${NET_BRIDGE[$net]}" 2>/dev/null || true
    done
  fi
  if command -v nft >/dev/null 2>&1 && run_root nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
    printf '\n== inet %s ==\n' "$NFT_TABLE"
    run_root nft list table inet "$NFT_TABLE"
  fi
}

# ----------------------------- LLDP opt-in ----------------------------------
# Default off: Linux bridges consume IEEE LLDP (01:80:c2:00:00:0e). Enabling
# forwarding makes LLDP a segment-membership signal, NOT point-to-point proof.
net_managed_bridges() {
  local net
  for net in "${NET_LIST[@]}"; do
    net_is_managed "$net" || continue
    [[ -n "${NET_BRIDGE[$net]:-}" ]] || continue
    printf '%s\n' "${NET_BRIDGE[$net]}"
  done
}

net_lldp_mask_planned() {
  # Pure helper for tests/planning: lists managed bridges that would be touched.
  net_managed_bridges
}

net_apply_lldp_forward() {
  is_true "${NET_LLDP_FORWARD:-false}" || return 0
  local bridge mask path
  mask="${NET_LLDP_GROUP_FWD_MASK:-0x4000}"
  while IFS= read -r bridge; do
    [[ -n "$bridge" ]] || continue
    path="/sys/class/net/${bridge}/bridge/group_fwd_mask"
    if [[ ! -e "$path" ]]; then
      log_warn "bridge $bridge has no group_fwd_mask; skipping LLDP opt-in"
      continue
    fi
    if run_root sh -c "printf '%s\n' \"\$1\" > \"\$2\"" _ "$mask" "$path"; then
      log_event "[NET] LLDP forward mask $mask applied to $bridge"
    else
      log_warn "failed to set LLDP group_fwd_mask on $bridge"
    fi
  done < <(net_lldp_mask_planned)
}

net_clear_lldp_forward() {
  local bridge path
  while IFS= read -r bridge; do
    [[ -n "$bridge" ]] || continue
    path="/sys/class/net/${bridge}/bridge/group_fwd_mask"
    [[ -e "$path" ]] || continue
    run_root sh -c "printf '0x0\n' > \"\$1\"" _ "$path" >/dev/null 2>&1 || true
  done < <(net_lldp_mask_planned)
}

# --------------------------- Scoped nft isolation ---------------------------
net_default_wan_if() {
  if [[ -n "${NAT_WAN_IF:-}" ]]; then
    printf '%s\n' "$NAT_WAN_IF"
    return 0
  fi
  ip route show default 2>/dev/null | awk '{print $5; exit}'
}

# The Tier-3 air-gap (SPEC wiring rule 1): host-routed traffic between the
# Path A and Path B bridges is dropped, except at designated failover
# boundaries. Firewall HA sync and dual-homed server NICs are guest-local
# (inside fw-a/fw-b and the servers themselves), so they never traverse this
# host-level forward chain. All rules live in inet $NFT_TABLE only.
isolation_rules_text() {
  local net bridge_set="" wan
  for net in "${NET_LIST[@]}"; do
    net_is_managed "$net" || continue
    bridge_set+="${bridge_set:+, }\"${NET_BRIDGE[$net]}\""
  done
  wan="$(net_default_wan_if || true)"

  local rules="table inet ${NFT_TABLE} {
  chain forward {
    type filter hook forward priority filter; policy accept;"
  if [[ -n "${NET_BRIDGE[path-a]:-}" && -n "${NET_BRIDGE[path-b]:-}" ]]; then
    rules+="
    # air-gap: Path A <-> Path B is dropped at the host (failover is guest-local)
    iifname \"${NET_BRIDGE[path-a]}\" oifname \"${NET_BRIDGE[path-b]}\" drop
    iifname \"${NET_BRIDGE[path-b]}\" oifname \"${NET_BRIDGE[path-a]}\" drop"
  fi
  rules+="
    ct state established,related accept
    iifname { ${bridge_set} } oifname { ${bridge_set} } accept"
  if [[ -n "$wan" ]]; then
    rules+="
    iifname { ${bridge_set} } oifname \"${wan}\" accept"
  fi
  rules+="
    iifname { ${bridge_set} } drop
  }
}"
  printf '%s\n' "$rules"
}

net_apply_isolation() {
  require_cmd nft
  if run_root nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
    run_root nft delete table inet "$NFT_TABLE"
  fi
  isolation_rules_text | run_root nft -f -
  log_event "[NET] isolation + air-gap rules applied in inet $NFT_TABLE"
}

# --------------------------- Interface lookup -------------------------------
vm_iface_for_net() {
  local host=$1 net=$2 idx mac iface
  idx="$(vm_net_index "$host" "$net")" || {
    log_error "$host is not attached to network $net"
    return 1
  }
  mac="$(mac_for "$host" "$idx")"
  iface=""
  if domain_is_running "$host"; then
    iface="$("$VIRSH_BIN" --connect "$VIRSH_URI" domiflist "$host" 2>/dev/null \
      | awk -v mac="$mac" 'tolower($5) == tolower(mac) { print $1; exit }')"
  fi
  if [[ -z "$iface" ]] && command -v ip >/dev/null 2>&1; then
    iface="$(ip -o link 2>/dev/null \
      | awk -v mac="$mac" 'tolower($0) ~ tolower(mac) { sub(/:$/, "", $2); print $2; exit }')"
  fi
  if [[ -z "$iface" ]]; then
    log_error "cannot resolve interface for $host on $net (mac $mac)"
    return 1
  fi
  printf '%s\n' "$iface"
}
