#!/usr/bin/env bash
set -euo pipefail

# Read-only record exporter for the DC3 Console status API.
# Emits tab-separated records on stdout. The Python encoder turns them into the
# snapshot contract; this script never mutates lab state.

LAB_ROOT_ARG="${1:-}"
PROFILE_ARG="${2:-}"

if [[ -z "$LAB_ROOT_ARG" || ! -d "$LAB_ROOT_ARG" ]]; then
  printf 'status-export: lab root is required and must exist\n' >&2
  exit 2
fi

LAB_ROOT="$(cd "$LAB_ROOT_ARG" && pwd -P)"
ACTIVE_PROFILE="${PROFILE_ARG:-${ACTIVE_PROFILE:-base}}"
export ACTIVE_PROFILE

# shellcheck disable=SC1091
source "$LAB_ROOT/config.sh"
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/logging.sh"
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/host.sh"
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/qcow2.sh"
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/net.sh"
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/ssh.sh"
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/bmc.sh"
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/oob.sh"

clean() {
  local value="${1-}"
  value="${value//$'\t'/ }"
  value="${value//$'\r'/ }"
  value="${value//$'\n'/; }"
  printf '%s' "$value"
}

emit() {
  local tag="$1" value out
  shift
  out="$tag"
  for value in "$@"; do
    out+=$'\t'"$(clean "$value")"
  done
  printf '%s\n' "$out"
}

err() {
  emit ERR "$1" "$2" "${3:-warning}"
}

normalize_state() {
  case "${1:-unknown}" in
    running) printf 'running' ;;
    "shut off"|"in shutdown") printf 'stopped' ;;
    paused|pmsuspended) printf 'paused' ;;
    undefined) printf 'undefined' ;;
    *) printf 'unknown' ;;
  esac
}

vm_tier_for() {
  local host=$1 tier="${VM_TIER[$1]:-unknown}"
  case "$tier" in
    mmr|fw|spine|leaf|server|bms|gateway|control|compute|storage) printf '%s' "$tier" ;;
    *) printf 'unknown' ;;
  esac
}

net_state_for() {
  local net=$1 info
  if ! command -v "$VIRSH_BIN" >/dev/null 2>&1; then
    printf 'unknown'
    return 0
  fi
  if info="$("$VIRSH_BIN" --connect "$VIRSH_URI" net-info "${NET_NAME[$net]}" 2>/dev/null)"; then
    if grep -qE '^Active:[[:space:]]+yes' <<<"$info"; then
      printf 'active'
    else
      printf 'inactive'
    fi
  else
    printf 'undefined'
  fi
}

iface_link_for() {
  local iface=$1 out state
  if [[ -z "$iface" ]]; then
    printf 'unknown'
    return 0
  fi
  if out="$(ip -brief link show dev "$iface" 2>/dev/null)"; then
    state="$(awk '{print $2; exit}' <<<"$out")"
    case "$state" in
      UP) printf 'up' ;;
      DOWN) printf 'down' ;;
      *) printf 'unknown' ;;
    esac
  else
    printf 'unknown'
  fi
}

vbmc_field_from() {
  local table=$1 key=$2
  awk -F'|' -v key="$key" '
    $2 ~ ("^[[:space:]]*" key "[[:space:]]*$") {
      v=$3
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      print v
      exit
    }
  ' <<<"$table"
}

bridge_to_net() {
  local bridge=$1 net
  for net in "${NET_LIST[@]}"; do
    if [[ "${NET_BRIDGE[$net]:-}" == "$bridge" ]]; then
      printf '%s' "$net"
      return 0
    fi
  done
  printf '%s' "$bridge"
}

can_root=false
if [[ "$EUID" -eq 0 ]]; then
  can_root=true
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
  can_root=true
fi

emit META profile "$ACTIVE_PROFILE"
emit META root_name "$(basename "$LAB_ROOT")"
if commit="$(git -C "$LAB_ROOT" rev-parse --short HEAD 2>/dev/null)"; then
  emit META commit "$commit"
else
  emit META commit unknown
fi
emit META collector "status-json/1.0"

if [[ -n "${NET_BRIDGE[path-a]:-}" && -n "${NET_BRIDGE[path-b]:-}" ]]; then
  if is_true "${NET_ISOLATE:-false}"; then
    emit AIRGAP true path-a path-b
  else
    emit AIRGAP false path-a path-b
  fi
else
  emit AIRGAP false
fi

for net in "${NET_LIST[@]}"; do
  gateway=""
  if [[ -n "${NET_CIDR[$net]:-}" ]]; then
    gateway="$(net_gateway_ip "$net" 2>/dev/null || true)"
  fi
  emit NET \
    "$net" \
    "${NET_NAME[$net]:-}" \
    "${NET_BRIDGE[$net]:-}" \
    "${NET_CIDR[$net]:-}" \
    "${NET_MANAGED[$net]:-false}" \
    "${NET_NAT[$net]:-false}" \
    "${NET_DHCP[$net]:-false}" \
    "$gateway" \
    "$(net_state_for "$net")"
done

for host in "${VM_LIST[@]}"; do
  state="$(normalize_state "$(domain_state "$host" 2>/dev/null || true)")"
  tier="$(vm_tier_for "$host")"
  oob_ip="${VM_IP[$host]:-}"
  role="${VM_ROLE[$host]:-unknown}"
  emit VM "$host" "$role" "$tier" "$oob_ip" "$state"

  idx=0
  while IFS= read -r net; do
    [[ -n "$net" ]] || continue
    ip="$(vm_net_ip "$host" "$net" 2>/dev/null || true)"
    mac="$(mac_for "$host" "$idx" 2>/dev/null || true)"
    iface=""
    if [[ "$state" == "running" ]]; then
      iface="$(vm_iface_for_net "$host" "$net" 2>/dev/null || true)"
    fi
    link="$(iface_link_for "$iface")"
    emit VMNET "$host" "$net" "$idx" "$ip" "$mac" "$iface" "$link"
    idx=$((idx + 1))

    if [[ "$state" == "running" && -n "$mac" ]]; then
      link_out="$("$VIRSH_BIN" --connect "$VIRSH_URI" domif-getlink "$host" "$mac" 2>/dev/null || true)"
      if [[ "$link_out" == down* ]]; then
        emit FAULT link-down "$host/$net" confirmed virsh "guest NIC link is down"
      fi
    fi
  done < <(vm_nets_array "$host")

  driver_seen=false
  while IFS= read -r driver; do
    [[ -n "$driver" ]] || continue
    address=""
    port=""
    bmc_state="unknown"
    case "$driver" in
      vbmc)
        address="${BMC_IPMI_ADDRESS:-}"
        port="${BMC_IPMI_PORT[$host]:-}"
        if command -v vbmc >/dev/null 2>&1; then
          if show="$(vbmc show "$host" 2>/dev/null)"; then
            bmc_state="$(vbmc_field_from "$show" status)"
            [[ -n "$bmc_state" ]] || bmc_state="unknown"
            address="$(vbmc_field_from "$show" address)"
            [[ -n "$address" ]] || address="${BMC_IPMI_ADDRESS:-}"
            port="$(vbmc_field_from "$show" port)"
            [[ -n "$port" ]] || port="${BMC_IPMI_PORT[$host]:-}"
          else
            bmc_state="missing"
          fi
        else
          bmc_state="unavailable"
        fi
        ;;
      sushy)
        address="${BMC_SUSHY_ADDRESS:-}"
        port="${BMC_SUSHY_PORT:-}"
        bmc_state="configured"
        if declare -F sushy_running >/dev/null 2>&1 && sushy_running; then
          bmc_state="running"
        fi
        ;;
      virsh)
        bmc_state="managed-by-libvirt"
        ;;
      *)
        bmc_state="unknown"
        ;;
    esac
    if [[ "$driver_seen" == false ]]; then
      emit BMC "$host" "$driver" "$address" "$port" "$bmc_state"
      driver_seen=true
    else
      emit BMC_ALT "$host" "$driver" "$address" "$port" "$bmc_state"
    fi
  done < <(bmc_driver_list "$host" 2>/dev/null || printf 'unknown\n')
  if [[ "$driver_seen" == false ]]; then
    emit BMC "$host" unknown "" "" unknown
  fi

  console_port="$(oob_console_port "$host" 2>/dev/null || true)"
  console_state="down"
  pid_file="$(oob_pid_file "$host" 2>/dev/null || true)"
  if [[ -n "$pid_file" && -f "$pid_file" ]]; then
    pid="$(cat "$pid_file" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      console_state="up"
    else
      console_state="stale"
    fi
  fi
  emit CONSOLE "$host" "$console_port" "$console_state"

  if [[ "$state" == "running" ]] && [[ -n "${VM_DISK_TARGET:-}" ]]; then
    tune="$("$VIRSH_BIN" --connect "$VIRSH_URI" blkdeviotune "$host" "$VM_DISK_TARGET" 2>/dev/null || true)"
    if [[ "$tune" =~ (total_bytes_sec|read_bytes_sec|write_bytes_sec|total_iops_sec|read_iops_sec|write_iops_sec)[[:space:]]*:[[:space:]]*([1-9][0-9]*) ]]; then
      emit FAULT disk-throttle "$host/$VM_DISK_TARGET" confirmed virsh "$tune"
    fi
  fi
done

nft_state="unknown"
nft_out=""
if ! command -v nft >/dev/null 2>&1; then
  err nft "nft not installed; fault table not inspected" warning
elif [[ "$can_root" != true ]]; then
  err nft "nftables read requires passwordless sudo; fault table not inspected" warning
elif nft_out="$(run_root nft list table inet "$NFT_FAULT_TABLE" 2>/dev/null)"; then
  nft_state="active"
else
  nft_state="absent"
fi
emit FAULT_TABLE "$nft_state" "$NFT_FAULT_TABLE"

if [[ "$nft_state" == "active" ]]; then
  declare -A seen_partition=()
  while IFS= read -r line; do
    [[ "$line" == *iifname* && "$line" == *oifname* && "$line" == *drop* ]] || continue
    iif="$(sed -n 's/.*iifname "\([^"]*\)".*/\1/p' <<<"$line")"
    oif="$(sed -n 's/.*oifname "\([^"]*\)".*/\1/p' <<<"$line")"
    [[ -n "$iif" && -n "$oif" ]] || continue
    net_a="$(bridge_to_net "$iif")"
    net_b="$(bridge_to_net "$oif")"
    if [[ "$net_a" > "$net_b" ]]; then
      tmp="$net_a"; net_a="$net_b"; net_b="$tmp"
    fi
    scope="${net_a}<->${net_b}"
    [[ -z "${seen_partition[$scope]:-}" ]] || continue
    seen_partition["$scope"]=1
    emit FAULT partition "$scope" confirmed nft "$line"
  done <<<"$nft_out"
fi

tc_checked=false
if ! command -v tc >/dev/null 2>&1; then
  err tc "tc not installed; tc faults not inspected" warning
elif [[ "$can_root" != true ]]; then
  err tc "tc inspection requires passwordless sudo; tc faults not inspected" warning
else
  tc_checked=true
fi

if [[ "$tc_checked" == true ]]; then
  for host in "${VM_LIST[@]}"; do
    state="$(normalize_state "$(domain_state "$host" 2>/dev/null || true)")"
    [[ "$state" == "running" ]] || continue
    while IFS= read -r net; do
      [[ -n "$net" ]] || continue
      iface="$(vm_iface_for_net "$host" "$net" 2>/dev/null || true)"
      [[ -n "$iface" ]] || continue
      tc_out="$(run_root tc qdisc show dev "$iface" 2>/dev/null || true)"
      if [[ "$tc_out" == *netem* ]]; then
        emit FAULT netem "$host/$net" confirmed tc "$tc_out"
      fi
    done < <(vm_nets_array "$host")
  done
fi
