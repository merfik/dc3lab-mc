#!/usr/bin/env bash
# Sourced by lab-manager.sh smoke-check. Must define profile_health_check.

_health_established() {
  # Returns success if any BGP summary row has an Up/Down time (i.e. established).
  printf '%s\n' "$1" | awk 'NR>1 && $1 ~ /^[0-9]+\./ {for(i=1;i<=NF;i++) if($i ~ /^[0-9]+:[0-9]{2}:[0-9]{2}$/) found=1} END{exit(found?0:1)}'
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

  case "$role" in
    main|standby)
      if ! ssh_run "$host" 'command -v vtysh >/dev/null 2>&1' >/dev/null 2>&1; then
        printf 'FRR tooling missing on %s\n' "$host" >&2
        return 1
      fi

      local bgp
      bgp="$(ssh_run "$host" 'sudo -n vtysh -c "show bgp summary" 2>/dev/null || true')"
      if [[ -z "$bgp" || "$bgp" != *"BGP router identifier"* ]]; then
        printf 'BGP summary unavailable on %s\n' "$host" >&2
        return 1
      fi

      case "$host" in
        mmr-a|mmr-b|fw-a|fw-b|spine-a|spine-b|leaf-a1|leaf-b1)
          if ! printf '%s\n' "$bgp" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+[[:space:]]+4[[:space:]]+[0-9]+'; then
            printf 'no BGP neighbor rows found on %s\n' "$host" >&2
            return 1
          fi
          if ! _health_established "$bgp"; then
            printf 'no established BGP session on %s\n' "$host" >&2
            return 1
          fi
          ;;
      esac

      case "$host" in
        spine-a|spine-b|leaf-a1|leaf-b1)
          local evpn
          evpn="$(ssh_run "$host" 'sudo -n vtysh -c "show bgp evpn summary" 2>/dev/null || true')"
          if [[ -z "$evpn" || "$evpn" != *"BGP router identifier"* ]]; then
            printf 'BGP EVPN summary unavailable on %s\n' "$host" >&2
            return 1
          fi
          if ! _health_established "$evpn"; then
            printf 'no established BGP EVPN session on %s\n' "$host" >&2
            return 1
          fi
          ;;
      esac

      case "$host" in
        leaf-a1|leaf-b1|spine-a|spine-b)
          if ! ssh_run "$host" 'sudo -n ovs-vsctl br-exists br-dc3' >/dev/null 2>&1; then
            printf 'OVS bridge br-dc3 missing on %s\n' "$host" >&2; return 1
          fi
          ;;
      esac

      case "$host" in
        leaf-a1|leaf-b1)
          local vx_type vx_opts expected_key
          vx_type="$(ssh_run "$host" 'sudo -n ovs-vsctl get interface vx-srv type 2>/dev/null || true')"
          vx_opts="$(ssh_run "$host" 'sudo -n ovs-vsctl get interface vx-srv options 2>/dev/null || true')"
          expected_key="${FABRIC_VNI_SERVER:-1010}"
          if [[ "${vx_type//\"/}" != "vxlan" ]]; then
            printf 'OVS vx-srv not vxlan on %s (type=%s)\n' "$host" "$vx_type" >&2; return 1
          fi
          if [[ "$vx_opts" != *"key=\"${expected_key}\""* && "$vx_opts" != *"key=${expected_key}"* ]]; then
            printf 'OVS vx-srv key mismatch on %s (want %s; got %s)\n' "$host" "$expected_key" "$vx_opts" >&2; return 1
          fi
          if [[ "$vx_opts" != *'dst_port="4789"'* && "$vx_opts" != *"dst_port=4789"* ]]; then
            printf 'OVS vx-srv dst_port mismatch on %s (%s)\n' "$host" "$vx_opts" >&2; return 1
          fi
          ;;
      esac

      # Ping matrix (connectivity feasible in current dual-path topology).
      local -a peers=()
      case "$host" in
        mmr-a|mmr-b)
          [[ -n "${FW_A_TRANSIT:-}" ]] && peers+=("${FW_A_TRANSIT}")
          [[ -n "${FW_B_TRANSIT:-}" ]] && peers+=("${FW_B_TRANSIT}")
          ;;
        fw-a|fw-b)
          [[ -n "${SPINE_A_TRANSIT:-}" ]] && peers+=("${SPINE_A_TRANSIT}")
          [[ -n "${SPINE_B_TRANSIT:-}" ]] && peers+=("${SPINE_B_TRANSIT}")
          ;;
        spine-a)
          [[ -n "${LEAF_A1_PATH_A:-}" ]] && peers+=("${LEAF_A1_PATH_A}")
          [[ -n "${LEAF_B1_PATH_B:-}" ]] && peers+=("${LEAF_B1_PATH_B}")
          ;;
        spine-b)
          [[ -n "${LEAF_A1_PATH_A:-}" ]] && peers+=("${LEAF_A1_PATH_A}")
          [[ -n "${LEAF_B1_PATH_B:-}" ]] && peers+=("${LEAF_B1_PATH_B}")
          ;;
        leaf-a1)
          [[ -n "${SPINE_A_PATH_A:-}" ]] && peers+=("${SPINE_A_PATH_A}")
          [[ -n "${SPINE_B_PATH_A:-}" ]] && peers+=("${SPINE_B_PATH_A}")
          ;;
        leaf-b1)
          [[ -n "${SPINE_A_PATH_B:-}" ]] && peers+=("${SPINE_A_PATH_B}")
          [[ -n "${SPINE_B_PATH_B:-}" ]] && peers+=("${SPINE_B_PATH_B}")
          ;;
      esac
      local target
      for target in "${peers[@]}"; do
        if ! ssh_run "$host" "ping -c1 -W1 $(shell_quote "$target") >/dev/null 2>&1" >/dev/null 2>&1; then
          printf 'ping failed on %s -> %s\n' "$host" "$target" >&2; return 1
        fi
      done
      ;;
    node)
      ;;
  esac

  # LLDP presence is best-effort: QEMU bridge labs may not expose neighbor LLDP.
  if [[ "$role" == "main" || "$role" == "standby" ]]; then
    if ssh_run "$host" 'command -v lldpcli >/dev/null 2>&1' >/dev/null 2>&1; then
      local lldp
      lldp="$(ssh_run "$host" 'sudo -n lldpcli show neighbors 2>/dev/null || true')"
      if [[ -z "$lldp" ]]; then
        printf 'warn: LLDP output empty on %s\n' "$host" >&2
      fi
    fi
  fi
  return 0
}
