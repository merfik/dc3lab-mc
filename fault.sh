#!/usr/bin/env bash
set -euo pipefail

# Chaos and out-of-band engine. Every mutation is scoped to lab VMs,
# lab-owned interfaces, and the lab-owned nftables table (inet dc_lab_fault).
# `reset` is the idempotent cleanup command for all injected state.

LAB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# Optional: --profile <name> (must appear before command)
if [[ "${1:-}" == "--profile" ]]; then
  [[ $# -ge 2 ]] || { echo "ERROR: --profile requires a value" >&2; exit 1; }
  ACTIVE_PROFILE="$2"
  shift 2
fi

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

ARGS=()
NET_OPT=""
DRIVER_OPT=""
DRY_RUN=false

usage() {
  cat <<'EOF'
Usage: fault.sh <command> [args] [--net <logical_net>] [--driver vbmc|sushy|virsh] [--dry-run]

Commands:
  net-lag <host> <ms> [jitter_ms] [--net <net>]   Add netem delay to a VM NIC
  net-loss <host> <percent> [--net <net>]          Add netem packet loss
  net-drop <host> [--net <net>]                    Drop 100% (default: fabric/workload)
  link-down <host> [--net <net>]                   Force guest NIC link down (domif-setlink)
  link-up <host> [--net <net>]                     Restore guest NIC link (domif-setlink)
  partition <netA> <netB>                          Drop traffic between two bridges
  disk-slow <host> <read_iops> <write_iops>        Throttle VM disk via blkdeviotune
  power-cut <host> [--driver vbmc|sushy|virsh]     Immediate hard power off
  bmc-reset <host> [--driver vbmc|sushy]           Out-of-band hard reset
  boot-dev <host> <disk|pxe|cdrom> [--driver ...]  Set next boot device out-of-band
  path-failure <a|b>                               Link-down the path leaf uplink (guest-visible)
  fw-failover                                      Power-cut the primary firewall (HA failover drill)
  power-loss <a|b>                                 Simulate breaker/power loss for path servers via BMC
  status                                          Show active faults and BMC state
  reset                                           Remove all lab faults/limits

Logical networks: oob transit path-a path-b (wan)

Options:
  --dry-run    Print what would be executed without making changes

Note: tc netem is applied to the host end of the tap device, so it shapes
host-to-guest egress. Reply/guest-originated traffic is not delayed or lost.
EOF
}

parse_opts() {
  ARGS=()
  NET_OPT=""
  DRIVER_OPT=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --net)
        [[ $# -ge 2 ]] || die "--net requires a value"
        NET_OPT=$2; shift 2 ;;
      --driver)
        [[ $# -ge 2 ]] || die "--driver requires a value"
        DRIVER_OPT=$2; shift 2 ;;
      --dry-run)
        DRY_RUN=true; shift ;;
      --)
        shift; ARGS+=("$@"); break ;;
      -*)
        die "unknown option: $1" ;;
      *)
        ARGS+=("$1"); shift ;;
    esac
  done
}

require_arg() {
  local index=$1 name=$2
  if [[ -z "${ARGS[$index]:-}" ]]; then
    log_error "missing argument: $name"
    usage >&2
    return 1
  fi
}

is_percent() { [[ "${1:-}" =~ ^[0-9]+([.][0-9]+)?$ ]]; }

validate_percent() {
  local value=${1%\%}
  is_percent "$value" || { log_error "invalid percentage: $1"; return 1; }
  if awk -v v="$value" 'BEGIN { exit !(v >= 0 && v <= 100) }'; then :; else
    log_error "percentage must be 0..100: $1"; return 1
  fi
  printf '%s\n' "$value"
}

resolve_net() {
  local host=$1 requested=${2:-} mode=${3:-impair} net
  vm_require "$host"
  if [[ -n "$requested" ]]; then
    net_in_list "$requested" || { log_error "unknown network: $requested"; return 1; }
    vm_has_net "$host" "$requested" || { log_error "$host is not attached to $requested"; return 1; }
    printf '%s\n' "$requested"
    return 0
  fi
  for net in path-a path-b transit oob; do
    if vm_has_net "$host" "$net"; then
      if [[ "$mode" == "drop" && "$net" == "oob" ]]; then
        log_error "refusing to drop OOB by default; pass --net oob explicitly"
        return 1
      fi
      printf '%s\n' "$net"
      return 0
    fi
  done
  log_error "no usable network attached to $host"
  return 1
}

iface_for() {
  local host=$1 net=$2
  vm_iface_for_net "$host" "$net"
}

cmd_net_lag() {
  local host ms jitter net iface
  require_arg 0 host; require_arg 1 delay_ms
  host=${ARGS[0]}; ms=${ARGS[1]}; jitter=${ARGS[2]:-0}
  is_uint "$ms" || die "delay must be an integer number of ms"
  is_uint "$jitter" || die "jitter must be an integer number of ms"
  net="$(resolve_net "$host" "${NET_OPT:-}" impair)"
  iface="$(iface_for "$host" "$net")"
  require_cmd tc
  local -a tc_args=(qdisc replace dev "$iface" root netem delay "${ms}ms")
  if [[ "$jitter" -gt 0 ]]; then tc_args+=("${jitter}ms" distribution normal); fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would apply: tc ${tc_args[*]}"
    return 0
  fi
  run_root tc "${tc_args[@]}"
  log_event "[FAULT][$host] net-lag ${ms}ms±${jitter}ms on $net ($iface)"
}

cmd_net_loss() {
  local host percent net iface
  require_arg 0 host; require_arg 1 percent
  host=${ARGS[0]}; percent="$(validate_percent "${ARGS[1]}")"
  net="$(resolve_net "$host" "${NET_OPT:-}" impair)"
  iface="$(iface_for "$host" "$net")"
  require_cmd tc
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would apply: tc qdisc replace dev $iface root netem loss ${percent}%"
    return 0
  fi
  run_root tc qdisc replace dev "$iface" root netem loss "${percent}%"
  log_event "[FAULT][$host] net-loss ${percent}% on $net ($iface)"
}

cmd_net_drop() {
  local host net iface
  require_arg 0 host
  host=${ARGS[0]}
  net="$(resolve_net "$host" "${NET_OPT:-}" drop)"
  iface="$(iface_for "$host" "$net")"
  require_cmd tc
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would apply: tc qdisc replace dev $iface root netem loss 100%"
    return 0
  fi
  run_root tc qdisc replace dev "$iface" root netem loss 100%
  log_event "[FAULT][$host] net-drop 100% on $net ($iface)"
}

rule_exists() {
  local iif=$1 oif=$2
  run_root nft list chain inet "$NFT_FAULT_TABLE" forward 2>/dev/null \
    | grep -F "iifname \"$iif\" oifname \"$oif\"" >/dev/null
}

cmd_partition() {
  local net_a net_b bridge_a bridge_b batch=""
  require_arg 0 netA; require_arg 1 netB
  net_a=${ARGS[0]}; net_b=${ARGS[1]}
  net_in_list "$net_a" || die "unknown network: $net_a"
  net_in_list "$net_b" || die "unknown network: $net_b"
  [[ "$net_a" != "$net_b" ]] || die "partition requires two different networks"
  bridge_a="${NET_BRIDGE[$net_a]}"
  bridge_b="${NET_BRIDGE[$net_b]}"
  if ! ip link show "$bridge_a" >/dev/null 2>&1; then
    log_warn "bridge $bridge_a for network $net_a does not exist; partition may not work"
  fi
  if ! ip link show "$bridge_b" >/dev/null 2>&1; then
    log_warn "bridge $bridge_b for network $net_b does not exist; partition may not work"
  fi
  require_cmd nft

  if [[ "$DRY_RUN" == "true" ]]; then
    if ! run_root nft list table inet "$NFT_FAULT_TABLE" >/dev/null 2>&1; then
      log_info "[DRY-RUN] Would create: nft add table inet $NFT_FAULT_TABLE"
      log_info "[DRY-RUN] Would create: nft add chain inet $NFT_FAULT_TABLE forward { type filter hook forward priority -10; policy accept; }"
    fi
    if ! rule_exists "$bridge_a" "$bridge_b"; then
      log_info "[DRY-RUN] Would add: nft add rule inet $NFT_FAULT_TABLE forward iifname \"$bridge_a\" oifname \"$bridge_b\" drop"
    fi
    if ! rule_exists "$bridge_b" "$bridge_a"; then
      log_info "[DRY-RUN] Would add: nft add rule inet $NFT_FAULT_TABLE forward iifname \"$bridge_b\" oifname \"$bridge_a\" drop"
    fi
    return 0
  fi

  if ! run_root nft list table inet "$NFT_FAULT_TABLE" >/dev/null 2>&1; then
    run_root nft add table inet "$NFT_FAULT_TABLE"
    run_root nft "add chain inet $NFT_FAULT_TABLE forward { type filter hook forward priority -10; policy accept; }"
  fi
  if ! rule_exists "$bridge_a" "$bridge_b"; then
    batch+="add rule inet $NFT_FAULT_TABLE forward iifname \"$bridge_a\" oifname \"$bridge_b\" drop"$'\n'
  fi
  if ! rule_exists "$bridge_b" "$bridge_a"; then
    batch+="add rule inet $NFT_FAULT_TABLE forward iifname \"$bridge_b\" oifname \"$bridge_a\" drop"$'\n'
  fi
  if [[ -n "$batch" ]]; then
    printf '%s' "$batch" | run_root nft -f -
  fi
  log_event "[FAULT] partition $net_a <-> $net_b ($bridge_a / $bridge_b)"
}

cmd_disk_slow() {
  local host read_iops write_iops
  require_arg 0 host; require_arg 1 read_iops; require_arg 2 write_iops
  host=${ARGS[0]}; read_iops=${ARGS[1]}; write_iops=${ARGS[2]}
  vm_require "$host"
  is_uint "$read_iops" || die "read_iops must be an integer"
  is_uint "$write_iops" || die "write_iops must be an integer"
  domain_is_running "$host" || die "$host is not running"
  require_cmd "$VIRSH_BIN"
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would apply: $VIRSH_BIN --connect $VIRSH_URI blkdeviotune $host $VM_DISK_TARGET --read-iops-sec $read_iops --write-iops-sec $write_iops"
    return 0
  fi
  "$VIRSH_BIN" --connect "$VIRSH_URI" blkdeviotune "$host" "$VM_DISK_TARGET" \
    --read-iops-sec "$read_iops" --write-iops-sec "$write_iops" >/dev/null
  log_event "[FAULT][$host] disk-slow read=${read_iops}iops write=${write_iops}iops on $VM_DISK_TARGET"
}

link_set() {
  local host=$1 net=$2 state=$3 mac
  vm_require "$host"
  net_in_list "$net" || die "unknown network: $net"
  vm_has_net "$host" "$net" || die "$host is not attached to $net"
  domain_exists "$host" || die "libvirt domain not defined: $host"
  mac="$(mac_for "$host" "$(vm_net_index "$host" "$net")")"
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would execute: virsh --connect $VIRSH_URI domif-setlink $host $mac $state"
    return 0
  fi
  "$VIRSH_BIN" --connect "$VIRSH_URI" domif-setlink "$host" "$mac" "$state" >/dev/null
  log_event "[FAULT][$host] link-$state $net ($mac)"
}

cmd_link_down() {
  local host net
  require_arg 0 host
  host=${ARGS[0]}
  net="$(resolve_net "$host" "${NET_OPT:-}" impair)"
  link_set "$host" "$net" down
}

cmd_link_up() {
  local host net
  require_arg 0 host
  host=${ARGS[0]}
  net="$(resolve_net "$host" "${NET_OPT:-}" impair)"
  link_set "$host" "$net" up
}

validate_driver() {
  local driver=${1:-} allowed=$2
  [[ -n "$driver" ]] || return 0
  case ",$allowed," in
    *",$driver,"*) printf '%s\n' "$driver" ;;
    *) log_error "unsupported driver: $driver (allowed: $allowed)"; return 1 ;;
  esac
}

cmd_power_cut() {
  local host driver
  require_arg 0 host
  host=${ARGS[0]}
  vm_require "$host"
  driver="$(validate_driver "${DRIVER_OPT:-}" "vbmc,sushy,virsh")" || return 1
  if [[ -z "$driver" ]]; then
    driver="$(bmc_primary_driver "$host")"
  fi
  if [[ "$driver" == "virsh" ]]; then
    domain_exists "$host" || die "libvirt domain not defined: $host"
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would execute: bmc_power_off $host $driver"
    return 0
  fi
  bmc_power_off "$host" "$driver"
}

cmd_bmc_reset() {
  local host driver
  require_arg 0 host
  host=${ARGS[0]}
  vm_require "$host"
  driver="$(validate_driver "${DRIVER_OPT:-}" "vbmc,sushy")" || return 1
  if [[ -z "$driver" ]]; then
    driver="$(bmc_primary_driver "$host")"
    case "$driver" in vbmc|sushy) ;; *) die "bmc-reset requires --driver vbmc|sushy";; esac
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would execute: bmc_power_reset $host $driver"
    return 0
  fi
  bmc_power_reset "$host" "$driver"
}

cmd_boot_dev() {
  local host device driver
  require_arg 0 host; require_arg 1 device
  host=${ARGS[0]}; device=${ARGS[1]}
  vm_require "$host"
  case "$device" in disk|pxe|cdrom) ;; *) die "boot device must be disk|pxe|cdrom";; esac
  driver="$(validate_driver "${DRIVER_OPT:-}" "vbmc,sushy")" || return 1
  if [[ -z "$driver" ]]; then
    driver="$(bmc_primary_driver "$host")"
    case "$driver" in vbmc|sushy) ;; *) die "boot-dev requires --driver vbmc|sushy";; esac
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would execute: bmc_boot_dev $host $device $driver"
    return 0
  fi
  bmc_boot_dev "$host" "$device" "$driver"
}

cmd_path_failure() {
  local side=${ARGS[0]:-} leaf=""
  case "$side" in
    a|A) leaf="${FABRIC_LEAF_A_NODES[0]:-}" ;;
    b|B) leaf="${FABRIC_LEAF_B_NODES[0]:-}" ;;
    *) die "path-failure requires a|b" ;;
  esac
  [[ -n "$leaf" ]] || die "path-failure: no leaf node defined for side $side"
  # Link-level cut on the leaf uplink (real guest-visible failure).
  ARGS=("$leaf")
  NET_OPT="path-${side,,}"
  cmd_link_down
  log_event "[FAULT] path-failure path-$side simulated (leaf uplink link-down: $leaf)"
}

cmd_partition_dispatch() {
  ARGS=("$1" "$2")
  cmd_partition
}

cmd_fw_failover() {
  local target="${FABRIC_FW_PRIMARY:-${FABRIC_FW_NODES[0]:-}}"
  [[ -n "$target" ]] || die "fw-failover: FABRIC_FW_PRIMARY/FABRIC_FW_NODES not defined"
  vm_require "$target"
  log_info "simulating FW failover by power-cutting $target"
  ARGS=("$target")
  DRIVER_OPT="${DRIVER_OPT:-virsh}"
  cmd_power_cut
}

cmd_power_loss() {
  local side=${ARGS[0]:-} host driver ref_host=""
  case "$side" in
    a|A) ;;
    b|B) ;;
    *) die "power-loss requires a|b" ;;
  esac
  for host in ${FABRIC_SERVER_NODES[@]+"${FABRIC_SERVER_NODES[@]}"} "${VM_LIST[@]}"; do
    [[ "${VM_ROLE[$host]:-}" == "node" ]] || continue
    ref_host="$host"; break
  done
  driver="${DRIVER_OPT:-$(bmc_primary_driver "${ref_host:-${VM_LIST[0]}}" 2>/dev/null || echo virsh)}"
  for host in ${FABRIC_SERVER_NODES[@]+"${FABRIC_SERVER_NODES[@]}"} "${VM_LIST[@]}"; do
    [[ "${VM_ROLE[$host]:-}" == "node" ]] || continue
    if [[ "$side" == "a" || "$side" == "A" ]] && vm_has_net "$host" path-a && ! vm_has_net "$host" path-b; then
      ARGS=("$host"); DRIVER_OPT="$driver"; cmd_power_cut || true
    fi
    if [[ "$side" == "b" || "$side" == "B" ]] && vm_has_net "$host" path-b && ! vm_has_net "$host" path-a; then
      ARGS=("$host"); DRIVER_OPT="$driver"; cmd_power_cut || true
    fi
  done
  log_event "[FAULT] power-loss path-$side applied to eligible server nodes"
}

cmd_status() {
  local host net iface out state
  printf '== VMs ==\n'
  for host in "${VM_LIST[@]}"; do
    state="$(domain_state "$host")"
    printf '%-12s %s\n' "$host" "$state"
  done

  printf '\n== tc qdiscs (lab interfaces) ==\n'
  if command -v tc >/dev/null 2>&1; then
    for host in "${VM_LIST[@]}"; do
      while IFS= read -r net; do
        [[ -z "$net" ]] && continue
        iface="$(vm_iface_for_net "$host" "$net" 2>/dev/null || true)"
        [[ -n "$iface" ]] || continue
        out="$(run_root tc qdisc show dev "$iface" 2>/dev/null || true)"
        if [[ -n "$out" ]]; then printf '%s (%s/%s):\n%s\n' "$host" "$net" "$iface" "$out"; fi
      done < <(vm_nets_array "$host")
    done
  else
    log_warn "tc not installed"
  fi

  printf '\n== inet %s ==\n' "$NFT_FAULT_TABLE"
  if command -v nft >/dev/null 2>&1; then
    run_root nft list table inet "$NFT_FAULT_TABLE" 2>/dev/null || printf 'no partition rules\n'
  else
    log_warn "nft not installed"
  fi

  printf '\n== disk throttles ==\n'
  for host in "${VM_LIST[@]}"; do
    if domain_is_running "$host"; then
      printf '%s: ' "$host"
      "$VIRSH_BIN" --connect "$VIRSH_URI" blkdeviotune "$host" "$VM_DISK_TARGET" 2>/dev/null \
        | tr '\n' ' ' || true
      printf '\n'
    fi
  done

  printf '\n== BMC ==\n'
  bmc_status
}

cmd_reset() {
  local host net iface
  if [[ "$DRY_RUN" == "true" ]]; then
    if command -v nft >/dev/null 2>&1 && run_root nft list table inet "$NFT_FAULT_TABLE" >/dev/null 2>&1; then
      log_info "[DRY-RUN] Would delete: nft delete table inet $NFT_FAULT_TABLE"
    fi
    for host in "${VM_LIST[@]}"; do
      while IFS= read -r net; do
        [[ -z "$net" ]] && continue
        iface="$(vm_iface_for_net "$host" "$net" 2>/dev/null || true)"
        [[ -n "$iface" ]] || continue
        if command -v tc >/dev/null 2>&1; then
          log_info "[DRY-RUN] Would delete: tc qdisc del dev $iface root"
        fi
      done < <(vm_nets_array "$host")
      if domain_is_running "$host"; then
        log_info "[DRY-RUN] Would reset: $VIRSH_BIN --connect $VIRSH_URI blkdeviotune $host $VM_DISK_TARGET --read-iops-sec 0 --write-iops-sec 0"
        log_info "[DRY-RUN] Would reset: $VIRSH_BIN --connect $VIRSH_URI blkdeviotune $host $VM_DISK_TARGET --total-bytes-sec 0 --total-iops-sec 0"
      fi
    done
    return 0
  fi
  if command -v nft >/dev/null 2>&1 && run_root nft list table inet "$NFT_FAULT_TABLE" >/dev/null 2>&1; then
    run_root nft delete table inet "$NFT_FAULT_TABLE"
    log_event "[FAULT] deleted inet $NFT_FAULT_TABLE"
  fi
  for host in "${VM_LIST[@]}"; do
    while IFS= read -r net; do
      [[ -z "$net" ]] && continue
      iface="$(vm_iface_for_net "$host" "$net" 2>/dev/null || true)"
      [[ -n "$iface" ]] || continue
      if command -v tc >/dev/null 2>&1; then
        run_root tc qdisc del dev "$iface" root 2>/dev/null || true
      fi
      # restore guest-visible link state (safe if already up)
      local mac=""
      mac="$(mac_for "$host" "$(vm_net_index "$host" "$net")" 2>/dev/null || true)"
      if [[ -n "$mac" ]] && domain_exists "$host"; then
        "$VIRSH_BIN" --connect "$VIRSH_URI" domif-setlink "$host" "$mac" up >/dev/null 2>&1 || true
      fi
    done < <(vm_nets_array "$host")
    if domain_is_running "$host"; then
      "$VIRSH_BIN" --connect "$VIRSH_URI" blkdeviotune "$host" "$VM_DISK_TARGET" \
        --read-iops-sec 0 --write-iops-sec 0 >/dev/null 2>&1 || true
      "$VIRSH_BIN" --connect "$VIRSH_URI" blkdeviotune "$host" "$VM_DISK_TARGET" \
        --total-bytes-sec 0 --total-iops-sec 0 >/dev/null 2>&1 || true
    fi
  done
  log_event "[FAULT] reset complete"
}

# Parse global options first (like --dry-run)
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true; shift ;;
    --)
      shift; break ;;
    -*)
      # Unknown global option, stop parsing globals
      break ;;
    *)
      # First non-option is the command
      break ;;
  esac
done

COMMAND=${1:-}
if [[ $# -gt 0 ]]; then shift; fi
parse_opts "$@"

case "$COMMAND" in
  net-lag)      cmd_net_lag ;;
  net-loss)     cmd_net_loss ;;
  net-drop)     cmd_net_drop ;;
  link-down)    cmd_link_down ;;
  link-up)      cmd_link_up ;;
  partition)    cmd_partition ;;
  disk-slow)    cmd_disk_slow ;;
  power-cut)    cmd_power_cut ;;
  bmc-reset)    cmd_bmc_reset ;;
  boot-dev)     cmd_boot_dev ;;
  path-failure) cmd_path_failure ;;
  fw-failover)  cmd_fw_failover ;;
  power-loss)   cmd_power_loss ;;
  status)       cmd_status ;;
  reset)        cmd_reset ;;
  ""|-h|--help|help) usage ;;
  *) log_error "unknown command: $COMMAND"; usage >&2; exit 1 ;;
esac
