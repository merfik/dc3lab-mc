#!/usr/bin/env bash
# Sourced by lab-manager.sh smoke-check. Must define profile_health_check.

_health_established() {
  printf '%s\n' "$1" | awk 'NR>1 && $1 ~ /^[0-9]+\./ {for(i=1;i<=NF;i++) if($i ~ /^[0-9]+:[0-9]{2}:[0-9]{2}$/) found=1} END{exit(found?0:1)}'
}

_h_has() {
  local needle=$1; shift
  local x; for x in "$@"; do [[ "$x" == "$needle" ]] && return 0; done; return 1
}

profile_health_check() {
  local host=${1:?} role=${2:-}
  local identity
  identity="$(ssh_run "$host" 'cat /etc/dc3-lab/identity 2>/dev/null' || true)"
  if [[ "$identity" != *"host=$host"* ]]; then
    printf 'identity file missing or host mismatch on %s\n' "$host" >&2
    return 1
  fi
  if [[ -n "$role" && "$identity" != *"role=$role"* ]]; then
    printf 'identity role mismatch on %s (expected %s)\n' "$host" "$role" >&2
    return 1
  fi

  local is_fabric=false is_leaf=false is_fw=false is_server=false is_spine=false is_mmr=false
  _h_has "$host" ${FABRIC_MMR_NODES[@]+"${FABRIC_MMR_NODES[@]}"} && is_mmr=true
  _h_has "$host" ${FABRIC_FW_NODES[@]+"${FABRIC_FW_NODES[@]}"} && is_fw=true
  _h_has "$host" ${FABRIC_SPINE_NODES[@]+"${FABRIC_SPINE_NODES[@]}"} && is_spine=true
  _h_has "$host" ${FABRIC_LEAF_NODES[@]+"${FABRIC_LEAF_NODES[@]}"} && is_leaf=true
  _h_has "$host" ${FABRIC_SERVER_NODES[@]+"${FABRIC_SERVER_NODES[@]}"} && is_server=true
  [[ "$is_mmr" == true || "$is_fw" == true || "$is_spine" == true || "$is_leaf" == true ]] && is_fabric=true

  case "$role" in
    main|standby)
      if $is_fabric; then
        ssh_run "$host" 'command -v vtysh >/dev/null 2>&1' >/dev/null 2>&1 || { printf 'FRR tooling missing on %s\n' "$host" >&2; return 1; }
        local bgp
        bgp="$(ssh_run "$host" 'sudo -n vtysh -c "show bgp summary" 2>/dev/null || true')"
        [[ -n "$bgp" && "$bgp" == *"BGP router identifier"* ]] || { printf 'BGP summary unavailable on %s\n' "$host" >&2; return 1; }
        if [[ -n "${FABRIC_BGP_PEERS[$host]:-}" ]]; then
          printf '%s\n' "$bgp" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+[[:space:]]+4[[:space:]]+[0-9]+' || { printf 'no BGP neighbor rows found on %s\n' "$host" >&2; return 1; }
          _health_established "$bgp" || { printf 'no established BGP session on %s\n' "$host" >&2; return 1; }
        fi

        if $is_spine || $is_leaf; then
          local evpn
          evpn="$(ssh_run "$host" 'sudo -n vtysh -c "show bgp l2vpn evpn summary" 2>/dev/null || sudo -n vtysh -c "show bgp evpn summary" 2>/dev/null || true')"
          [[ -n "$evpn" && "$evpn" == *"BGP router identifier"* ]] || { printf 'BGP EVPN summary unavailable on %s\n' "$host" >&2; return 1; }
          _health_established "$evpn" || { printf 'no established BGP EVPN session on %s\n' "$host" >&2; return 1; }
        fi
      fi

      if $is_leaf; then
        ssh_run "$host" "sudo -n ip link show ${FABRIC_VXLAN_IF_A:-vxlan-a} >/dev/null 2>&1 && sudo -n ip link show ${FABRIC_VXLAN_IF_B:-vxlan-b} >/dev/null 2>&1" >/dev/null 2>&1 \
          || { printf 'VXLAN interfaces missing on %s\n' "$host" >&2; return 1; }
        ssh_run "$host" "sudo -n ip link show ${FABRIC_SVI_BRIDGE_A:-br-svi-a} >/dev/null 2>&1 && sudo -n ip link show ${FABRIC_SVI_BRIDGE_B:-br-svi-b} >/dev/null 2>&1" >/dev/null 2>&1 \
          || { printf 'SVI bridges missing on %s\n' "$host" >&2; return 1; }
        local vx_if
        for vx_if in "${FABRIC_VXLAN_IF_A:-vxlan-a}" "${FABRIC_VXLAN_IF_B:-vxlan-b}"; do
          ssh_run "$host" "sudo -n bridge fdb show brport $vx_if 2>/dev/null | grep -q '00:00:00:00:00:00'" >/dev/null 2>&1 \
            || { printf 'VXLAN BUM FDB missing on %s (%s)\n' "$host" "$vx_if" >&2; return 1; }
        done
      fi

      if $is_fw; then
        ssh_run "$host" 'sudo -n systemctl is-active keepalived >/dev/null 2>&1' >/dev/null 2>&1 \
          || { printf 'keepalived not active on %s\n' "$host" >&2; return 1; }
        # The VTEP underlay must stay on the spine fabric; a firewall route to a
        # leaf VTEP would let VXLAN bypass the spine path.
        local vtep
        for vtep in ${FABRIC_LEAF_VTEP[@]+"${FABRIC_LEAF_VTEP[@]}"}; do
          [[ -n "$vtep" ]] || continue
          if ssh_run "$host" "ip route show $vtep | grep -q ." >/dev/null 2>&1; then
            printf 'firewall %s has an unexpected VTEP route to %s\n' "$host" "$vtep" >&2
            return 1
          fi
        done
      fi

      # Ping selected fabric peers (from FABRIC_BGP_PEERS)
      local rec peer_host peer_net target
      for rec in ${FABRIC_BGP_PEERS[$host]:-}; do
        peer_host="${rec%%:*}"; peer_net="${rec##*:}"
        target="$(vm_net_ip "$peer_host" "$peer_net" 2>/dev/null || true)"
        [[ -n "$target" ]] || continue
        ssh_run "$host" "ping -c1 -W1 $(shell_quote "$target") >/dev/null 2>&1" >/dev/null 2>&1 \
          || { printf 'ping failed on %s -> %s (%s)\n' "$host" "$peer_host" "$target" >&2; return 1; }
      done
      ;;
    node)
      if $is_server; then
        ssh_run "$host" 'systemctl is-active dc3-path-health >/dev/null 2>&1' >/dev/null 2>&1 \
          || { printf 'dc3-path-health not active on %s\n' "$host" >&2; return 1; }
        # verify at least one configured server VLAN IP exists
        local ip_a ip_b
        ip_a="${VM_SERVER_VLAN_IP_A[$host]:-}"
        ip_b="${VM_SERVER_VLAN_IP_B[$host]:-}"
        if [[ -n "$ip_a" ]]; then
          ssh_run "$host" "ip -4 addr show | grep -Fq '$ip_a/'" >/dev/null 2>&1 || { printf 'missing VLAN A IP %s on %s\n' "$ip_a" "$host" >&2; return 1; }
        fi
        if [[ -n "$ip_b" ]]; then
          ssh_run "$host" "ip -4 addr show | grep -Fq '$ip_b/'" >/dev/null 2>&1 || { printf 'missing VLAN B IP %s on %s\n' "$ip_b" "$host" >&2; return 1; }
        fi
      fi
      ;;
  esac

  # LLDP: default off; if enabled, require lldpcli presence (segment membership is validated by drills/manual).
  if is_true "${NET_LLDP_FORWARD:-false}"; then
    if ssh_run "$host" 'command -v lldpcli >/dev/null 2>&1' >/dev/null 2>&1; then
      ssh_run "$host" 'sudo -n lldpcli show neighbors >/dev/null 2>&1' >/dev/null 2>&1 || {
        printf 'LLDP enabled but no neighbor data on %s\n' "$host" >&2; return 1; }
    fi
  fi
  return 0
}
