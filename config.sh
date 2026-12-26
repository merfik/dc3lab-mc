#!/usr/bin/env bash
# shellcheck disable=SC2034  # configuration is consumed by sourced helpers
set -euo pipefail

# Portable Tier-3 data center lab configuration.
# Everything is derived from LAB_ROOT; machine-specific overrides belong in
# the untracked config.local.sh and/or the active profile. Operational scripts
# never hardcode paths, IPs, bridge names, or hostnames.

LAB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# Standard Debian binary locations (nft/tc/ser2net live in /usr/sbin, pip
# tools in ~/.local/bin). These are not lab-specific paths.
for _std_path in /usr/local/sbin /usr/local/bin /usr/sbin /sbin "$HOME/.local/bin"; do
  case ":$PATH:" in
    *":$_std_path:"*) ;;
    *) PATH="$_std_path:$PATH" ;;
  esac
done
export PATH
unset _std_path

# ------------------------------- Directories --------------------------------
IMAGES_DIR="$LAB_ROOT/images"
OVERLAYS_DIR="$LAB_ROOT/overlays"
KEY_DIR="$LAB_ROOT/keys"
STATE_DIR="$LAB_ROOT/.state"
PROFILES_DIR="$LAB_ROOT/profiles"
TEMPLATES_DIR="$LAB_ROOT/templates"
OT_DIR="$LAB_ROOT/ot"
XML_DIR="$STATE_DIR/xml"
LOG_DIR="$STATE_DIR/logs"
SEED_DIR="$STATE_DIR/seeds"
CONSOLE_DIR="$STATE_DIR/console"

ACTIVE_PROFILE="${ACTIVE_PROFILE:-base}"
PROFILE_NAME="$ACTIVE_PROFILE"
PROFILE_DESCRIPTION=""
PROFILE_PACKAGES=()

# --------------------------- Multi-tier networking --------------------------
# dc3-* naming keeps this lab isolated from sibling labs that may share the
# host (distinct libvirt networks, bridges, nftables tables, BMC ports).
NET_LIST=(oob transit path-a path-b wan)
declare -A NET_NAME=(
  [oob]="dc3-oob" [transit]="dc3-trn" [path-a]="dc3-pa" [path-b]="dc3-pb" [wan]="default"
)
declare -A NET_BRIDGE=(
  [oob]="br-dc3-oob" [transit]="br-dc3-trn" [path-a]="br-dc3-pa" [path-b]="br-dc3-pb" [wan]=""
)
declare -A NET_CIDR=(
  [oob]="10.255.0.0/24" [transit]="10.200.0.0/24" [path-a]="10.30.0.0/24" [path-b]="10.40.0.0/24"
)
declare -A NET_NAT=( [oob]="true" [transit]="false" [path-a]="false" [path-b]="false" [wan]="true" )
declare -A NET_DHCP=( [oob]="true" [transit]="false" [path-a]="false" [path-b]="false" [wan]="true" )
# NET_MANAGED=false networks are provided externally (libvirt default NAT
# network) and are referenced by domains but never defined/torn down here.
declare -A NET_MANAGED=( [oob]="true" [transit]="true" [path-a]="true" [path-b]="true" [wan]="false" )
NET_ISOLATE="${NET_ISOLATE:-true}"
NAT_WAN_IF="${NAT_WAN_IF:-}"
# LLDP is off by default: QEMU/Linux bridges make LLDP a segment-membership
# signal, not point-to-point cabling proof. Opt-in forwards IEEE LLDP multicast
# (01:80:c2:00:00:0e) by setting the lab bridge group_fwd_mask bit 0x4000.
NET_LLDP_FORWARD="${NET_LLDP_FORWARD:-false}"
NET_LLDP_GROUP_FWD_MASK="${NET_LLDP_GROUP_FWD_MASK:-0x4000}"

# ----------------------------- VM topology ----------------------------------
# Default roster: minimal two-node verification topology. The full Tier-3
# 12-node roster lives in profiles/tier3-dc/profile.conf.
VM_LIST=(srv-main-01 srv-standby-01)

declare -A VM_ROLE=(
  [srv-main-01]="node"
  [srv-standby-01]="node"
)

declare -A VM_NETS=(
  [srv-main-01]="oob,path-a,path-b"
  [srv-standby-01]="oob,path-b"
)

declare -A VM_IP=(
  [srv-main-01]="10.255.0.11"
  [srv-standby-01]="10.255.0.12"
)

# Optional UI/reporting tier per host (mmr|fw|spine|leaf|server|bms).
# Profiles fill this map; unknown/empty values are reported as unknown.
declare -A VM_TIER=()

declare -A VM_MAC=(
  [srv-main-01]="52:54:00:dc:30:11"
  [srv-standby-01]="52:54:00:dc:30:12"
)

# Optional per-host/per-network address overrides, keyed as "host,net".
# When unset, non-OOB tiers use NET_CIDR offset 20 + VM_INDEX (for example
# 10.30.0.21); OOB uses VM_IP and may not be overridden here. Example:
#   VM_NET_IP["srv-main-01,path-a"]="10.30.0.31"
declare -A VM_NET_IP=()

# Vendor drop-in slots: VM_IMAGE may name a licensed appliance image that is
# not present yet. When the slot image is missing, VM_IMAGE_FALLBACK (if set)
# is used with a warning so the lab still builds; dropping the vendor qcow2
# into IMAGES_DIR later switches the node with zero code changes.
declare -A VM_IMAGE_FALLBACK=()

declare -A VM_VCPU=() VM_RAM_MB=() VM_IMAGE=() VM_BOOT_MODE=()

# ------------------------------ Dual BMC ------------------------------------
BMC_DEFAULT_DRIVER="${BMC_DEFAULT_DRIVER:-both}"   # vbmc|sushy|both|virsh
declare -A VM_BMC_DRIVER=()
BMC_IPMI_ADDRESS="${BMC_IPMI_ADDRESS:-127.0.0.1}"
BMC_IPMI_PORT_BASE="${BMC_IPMI_PORT_BASE:-6250}"
declare -A BMC_IPMI_PORT=()
BMC_SUSHY_PORT="${BMC_SUSHY_PORT:-8001}"
BMC_SUSHY_ADDRESS="${BMC_SUSHY_ADDRESS:-127.0.0.1}"
BMC_SUSHY_SCHEME="${BMC_SUSHY_SCHEME:-http}"
BMC_USER="${BMC_USER:-admin}"
# No default password: set BMC_PASS (env/config.local.sh) or, preferred,
# BMC_PASS_FILE pointing at a 0600 file (e.g. keys/bmc.pass). config_validate
# fails when neither is set, so a stale literal can never be committed again.
BMC_PASS="${BMC_PASS:-}"
BMC_PASS_FILE="${BMC_PASS_FILE:-}"
BMC_PRIVILEGE="${BMC_PRIVILEGE:-ADMINISTRATOR}"
BMC_WAIT_SEC="${BMC_WAIT_SEC:-30}"
BMC_WAIT_INTERVAL="${BMC_WAIT_INTERVAL:-1}"

# ------------------------------- OOB console --------------------------------
# Host-side console shim (ser2net/socat) binding each guest serial socket to
# telnet ports on the OOB bridge IP. Survives Path A + Path B failure.
OOB_CONSOLE_BASE_PORT="${OOB_CONSOLE_BASE_PORT:-5000}"
OOB_CONSOLE_BIND="${OOB_CONSOLE_BIND:-auto}"       # auto = OOB gateway IP
OOB_CONSOLE_TYPE="${OOB_CONSOLE_TYPE:-ser2net}"    # ser2net | socat

# ------------------------------- QEMU/libvirt -------------------------------
# Default backing image for hosts that do not override VM_IMAGE. Names without
# a slash resolve inside IMAGES_DIR; names with a slash are relative to
# LAB_ROOT (for example master/master.qcow2). The immutable upstream base is
# BUILD_IMAGE_SOURCE; images/master-debian.qcow2 and master-net.qcow2 are
# baked from it by 'build-image' and must be treated as read-only.
MASTER_IMAGE="${MASTER_IMAGE:-master-debian.qcow2}"
BUILD_IMAGE_SOURCE="${BUILD_IMAGE_SOURCE:-master/master.qcow2}"
QEMU_BIN="${QEMU_BIN:-qemu-system-x86_64}"
QEMU_MACHINE="${QEMU_MACHINE:-q35}"
VIRSH_BIN="${VIRSH_BIN:-virsh}"
VIRSH_URI="${VIRSH_URI:-qemu:///system}"
VM_DISK_SIZE="${VM_DISK_SIZE:-25G}"
VM_DISK_BUS="${VM_DISK_BUS:-virtio}"
VM_DISK_TARGET="${VM_DISK_TARGET:-vda}"
VM_NIC_MODEL_LIBVIRT="${VM_NIC_MODEL_LIBVIRT:-virtio}"
VM_SEED_VOLID="${VM_SEED_VOLID:-cidata}"
_OVMF_CODE_EXPLICIT="${OVMF_CODE:-}"
_OVMF_VARS_EXPLICIT="${OVMF_VARS:-}"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}"
OVMF_VARS="${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}"

detect_ovmf() {
  # An explicit OVMF_CODE (environment/preset) always wins over detection.
  [[ -n "$_OVMF_CODE_EXPLICIT" ]] && return 0
  local candidates=(
    "/usr/share/OVMF/OVMF_CODE_4M.secboot.fd"
    "/usr/share/OVMF/OVMF_CODE_4M.fd"
    "/usr/share/OVMF/OVMF_CODE.fd"
    "/usr/share/OVMF/OVMF_CODE.secboot.fd"
  )
  for c in "${candidates[@]}"; do
    if [[ -r "$c" ]]; then
      OVMF_CODE="$c"
      [[ -n "$_OVMF_VARS_EXPLICIT" ]] || OVMF_VARS="${c/CODE/VARS}"
      return 0
    fi
  done
}
detect_ovmf

GRAPHICS_TYPE="${GRAPHICS_TYPE:-vnc}"
VNC_LISTEN="${VNC_LISTEN:-127.0.0.1}"

# Host capacity gate for the full Tier-3 roster (doctor refuses to build a
# profile whose aggregate resources exceed these floors with a suggestion).
CAPACITY_MIN_CPU="${CAPACITY_MIN_CPU:-4}"
CAPACITY_MIN_RAM_MB="${CAPACITY_MIN_RAM_MB:-12288}"

# ------------------------------- SSH / guest --------------------------------
SSH_USER="${SSH_USER:-dev}"
SSH_KEY_TYPE="${SSH_KEY_TYPE:-rsa}"
SSH_KEY_BITS="${SSH_KEY_BITS:-4096}"
SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-3}"
SSH_EXTRA_OPTS=("${SSH_EXTRA_OPTS[@]:-}")
if [[ ${#SSH_EXTRA_OPTS[@]} -eq 1 && -z "${SSH_EXTRA_OPTS[0]:-}" ]]; then SSH_EXTRA_OPTS=(); fi

# ------------------------------- Timing -------------------------------------
STOP_TIMEOUT_SEC="${STOP_TIMEOUT_SEC:-60}"
BOOT_WAIT_SEC="${BOOT_WAIT_SEC:-180}"
PROVISION_WAIT_SEC="${PROVISION_WAIT_SEC:-300}"
SMOKE_RETRIES="${SMOKE_RETRIES:-30}"
SMOKE_INTERVAL="${SMOKE_INTERVAL:-2}"

# ------------------------------- nftables -----------------------------------
NFT_TABLE="${NFT_TABLE:-dc3_lab}"
NFT_FAULT_TABLE="${NFT_FAULT_TABLE:-dc3_lab_fault}"
NFT_TABLE_FAMILY="${NFT_TABLE_FAMILY:-inet}"

# ------------------------------- OT / BMS -----------------------------------
# Power-to-compute fencing (ot/power-daemon.py). Modbus TCP panels are bound
# to the OOB/path gateway IPs of the host side; fencing targets are vbmc ports
# on 127.0.0.1 only, and only for domains in VM_LIST.
OT_MODBUS_PORT_A="${OT_MODBUS_PORT_A:-5020}"
OT_MODBUS_PORT_B="${OT_MODBUS_PORT_B:-5021}"
OT_SNMP_AGENT_BASE_PORT="${OT_SNMP_AGENT_BASE_PORT:-1161}"
OT_POWER_POLL_SEC="${OT_POWER_POLL_SEC:-5}"
OT_POWER_LOG="${OT_POWER_LOG:-power-events.log}"
OT_FUXA_PORT="${OT_FUXA_PORT:-1886}"
OT_OPENPLC_PORT="${OT_OPENPLC_PORT:-8080}"

# ----------------------------- Fabric defaults -------------------------------
# Empty roster arrays for non-fabric profiles (base, dc-fabric); fabric
# profiles (tier3-dc) override them in profile.conf, sourced below. Declared
# here so cmd_provision's set -u paths never hit unbound variables
# (bash >= 5.1 errors on ${#unset_array[@]} under set -u).
FABRIC_MMR_NODES=()
FABRIC_FW_NODES=()
FABRIC_SPINE_NODES=()
FABRIC_LEAF_A_NODES=()
FABRIC_LEAF_B_NODES=()
FABRIC_LEAF_NODES=()
FABRIC_SERVER_NODES=()
# Associative maps must be DECLARED even when empty: bash >= 5.1 raises
# "unbound variable" on ${MISSING[$key]:-} for a never-declared associative
# array under set -u (the :- default does not suppress it).
declare -A FABRIC_BGP_PEERS=()
declare -A FABRIC_LEAF_VTEP=()
declare -A FABRIC_LEAF_SVI_A=()
declare -A FABRIC_LEAF_SVI_B=()
declare -A VM_SERVER_VLAN_IP_A=()
declare -A VM_SERVER_VLAN_IP_B=()

# ------------------------------- Overrides ----------------------------------
CONFIG_LOCAL="$LAB_ROOT/config.local.sh"
if [[ -f "$CONFIG_LOCAL" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_LOCAL"
fi

PROFILE_CONF="$PROFILES_DIR/$ACTIVE_PROFILE/profile.conf"
if [[ -f "$PROFILE_CONF" ]]; then
  # shellcheck disable=SC1090
  source "$PROFILE_CONF"
fi

# ------------------------------- Defaults -----------------------------------
declare -A VM_INDEX=()
_vm_i=1
for _vm in "${VM_LIST[@]}"; do
  VM_INDEX["$_vm"]="$_vm_i"
  VM_VCPU["$_vm"]="${VM_VCPU[$_vm]:-1}"
  VM_RAM_MB["$_vm"]="${VM_RAM_MB[$_vm]:-1024}"
  VM_IMAGE["$_vm"]="${VM_IMAGE[$_vm]:-$MASTER_IMAGE}"
  VM_BOOT_MODE["$_vm"]="${VM_BOOT_MODE[$_vm]:-bios}"
  BMC_IPMI_PORT["$_vm"]="${BMC_IPMI_PORT[$_vm]:-$((BMC_IPMI_PORT_BASE + _vm_i))}"
  _vm_i=$((_vm_i + 1))
done
unset _vm _vm_i

# =============================== Helpers ====================================
vm_in_list() {
  local wanted=${1:-} host
  for host in "${VM_LIST[@]}"; do
    if [[ "$host" == "$wanted" ]]; then return 0; fi
  done
  return 1
}

vm_domain() {
  local host=${1:-}
  vm_require "$host" 2>/dev/null || return 1
  printf '%s\n' "$host"
}

vm_require() {
  local host=${1:-}
  if ! vm_in_list "$host"; then
    printf 'ERROR: unknown VM %q; valid hosts: %s\n' "$host" "${VM_LIST[*]}" >&2
    return 1
  fi
}

vm_nets_array() {
  local host=$1
  local -a nets=()
  IFS=',' read -r -a nets <<< "${VM_NETS[$host]:-}"
  printf '%s\n' "${nets[@]}"
}

vm_net_index() {
  local host=$1 wanted=$2 idx=0 net
  while IFS= read -r net; do
    [[ -z "$net" ]] && continue
    if [[ "$net" == "$wanted" ]]; then printf '%s\n' "$idx"; return 0; fi
    idx=$((idx + 1))
  done < <(vm_nets_array "$host")
  return 1
}

net_in_list() {
  local wanted=${1:-} net
  for net in "${NET_LIST[@]}"; do
    if [[ "$net" == "$wanted" ]]; then return 0; fi
  done
  return 1
}

net_is_managed() { is_true "${NET_MANAGED[${1:-}]:-false}"; }

# ------------------------------ Validation ----------------------------------
validate_networks() {
  local rc=0 net bridge cidr ip prefix
  local -A seen_bridge=() net_valid=()
  for net in "${NET_LIST[@]}"; do
    if ! net_is_managed "$net"; then
      [[ -n "${NET_NAME[$net]:-}" ]] \
        || { printf 'ERROR: NET_NAME[%s] must name the external libvirt network\n' "$net" >&2; rc=1; }
      net_valid["$net"]=1
      continue
    fi
    bridge="${NET_BRIDGE[$net]:-}"
    [[ -n "$bridge" ]] || { printf 'ERROR: NET_BRIDGE missing for %s\n' "$net" >&2; rc=1; }
    if [[ -n "${seen_bridge[$bridge]:-}" ]]; then
      printf 'ERROR: duplicate bridge %s\n' "$bridge" >&2; rc=1
    fi
    seen_bridge["$bridge"]=1

    cidr="${NET_CIDR[$net]:-}"
    if [[ ! "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]{1,2})$ ]]; then
      printf 'ERROR: invalid NET_CIDR for %s: %q\n' "$net" "$cidr" >&2; rc=1; continue
    fi
    ip="${cidr%/*}"; prefix="${cidr#*/}"
    if ! is_ipv4 "$ip"; then
      printf 'ERROR: invalid network address for %s: %q\n' "$net" "$ip" >&2; rc=1; continue
    fi
    if (( 10#$prefix < 1 || 10#$prefix > 30 )); then
      printf 'ERROR: NET_CIDR for %s must use a prefix between /1 and /30\n' "$net" >&2; rc=1; continue
    fi
    if [[ "$ip" != "$(cidr_network "$cidr")" ]]; then
      printf 'ERROR: NET_CIDR for %s must start at the network address (%s), not %s\n' \
        "$net" "$(cidr_network "$cidr")" "$ip" >&2; rc=1; continue
    fi
    case "${NET_NAT[$net]:-}" in true|false) ;; *) printf 'ERROR: NET_NAT[%s] must be true or false\n' "$net" >&2; rc=1 ;; esac
    case "${NET_DHCP[$net]:-}" in true|false) ;; *) printf 'ERROR: NET_DHCP[%s] must be true or false\n' "$net" >&2; rc=1 ;; esac
    net_valid["$net"]=1
  done
  for net in "${!net_valid[@]}"; do
    printf '%s\n' "$net"
  done
  return "$rc"
}

validate_hosts() {
  local rc=0 host role
  local -A seen_host=()
  for host in "${VM_LIST[@]}"; do
    [[ -n "$host" ]] || { printf 'ERROR: empty VM_LIST entry\n' >&2; rc=1; continue; }
    [[ -z "${seen_host[$host]:-}" ]] || { printf 'ERROR: duplicate host %s\n' "$host" >&2; rc=1; }
    seen_host["$host"]=1

    role="${VM_ROLE[$host]:-}"
    # Unified role model: tier3-dc lineages use main|standby|node; the
    # dc-fabric micro-emulator lineage uses gateway|ctrl-primary|
    # ctrl-replica|compute|storage. Both vocabularies are valid so either
    # profile can run from this tree.
    case "$role" in
      main|standby|node|gateway|ctrl-primary|ctrl-replica|compute|storage) ;;
      *) printf 'ERROR: invalid role %q for %s (main|standby|node|gateway|ctrl-primary|ctrl-replica|compute|storage)\n' "$role" "$host" >&2; rc=1 ;;
    esac

    case "${VM_BOOT_MODE[$host]:-bios}" in
      bios|uefi|pxe) ;;
      *) printf 'ERROR: invalid VM_BOOT_MODE for %s: %q\n' "$host" "${VM_BOOT_MODE[$host]:-}" >&2; rc=1 ;;
    esac

    if ! is_uint "${VM_VCPU[$host]:-}" || (( VM_VCPU[$host] <= 0 )); then
      printf 'ERROR: VM_VCPU for %s must be a positive integer\n' "$host" >&2; rc=1
    fi
    if ! is_uint "${VM_RAM_MB[$host]:-}" || (( VM_RAM_MB[$host] <= 0 )); then
      printf 'ERROR: VM_RAM_MB for %s must be a positive integer\n' "$host" >&2; rc=1
    fi
    [[ -n "${VM_IMAGE[$host]:-}" ]] \
      || { printf 'ERROR: VM_IMAGE missing for %s\n' "$host" >&2; rc=1; }
  done
  return "$rc"
}

validate_addresses() {
  local rc=0 host ip mac_lc mac idx net
  local -A seen_ip=() seen_mac=() seen_derived_mac=() seen_port=()
  for host in "${VM_LIST[@]}"; do
    ip="${VM_IP[$host]:-}"
    if ! is_ipv4 "$ip"; then
      printf 'ERROR: invalid VM_IP for %s: %q\n' "$host" "$ip" >&2; rc=1
    elif ipv4_in_cidr "$ip" "${NET_CIDR[oob]}"; then
      gateway="$(net_gateway_ip oob)"
      network="$(cidr_network "${NET_CIDR[oob]}")"
      broadcast="$(cidr_broadcast "${NET_CIDR[oob]}")"
      if [[ "$ip" == "$gateway" || "$ip" == "$network" || "$ip" == "$broadcast" ]]; then
        printf 'ERROR: VM_IP %s for %s collides with a reserved OOB address\n' "$ip" "$host" >&2; rc=1
      fi
      if [[ -n "${seen_ip[$ip]:-}" ]]; then
        printf 'ERROR: duplicate VM_IP %s (%s and %s)\n' "$ip" "${seen_ip[$ip]}" "$host" >&2; rc=1
      fi
      seen_ip["$ip"]="$host"
    fi

    mac_lc="${VM_MAC[$host]:-}"
    if [[ ! "$mac_lc" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]; then
      printf 'ERROR: invalid VM_MAC for %s: %q\n' "$host" "$mac_lc" >&2; rc=1
    else
      mac_lc="${mac_lc,,}"
      if [[ -n "${seen_mac[$mac_lc]:-}" ]]; then printf 'ERROR: duplicate VM_MAC %s\n' "$mac_lc" >&2; rc=1; fi
      seen_mac["$mac_lc"]=1
    fi

    [[ -n "${VM_NETS[$host]:-}" ]] || { printf 'ERROR: VM_NETS missing for %s\n' "$host" >&2; rc=1; }
    local -A host_nets=()
    idx=0
    while IFS= read -r net; do
      [[ -z "$net" ]] && continue
      if ! net_in_list "$net"; then
        printf 'ERROR: %s uses unknown network %q\n' "$host" "$net" >&2; rc=1; continue
      fi
      if [[ -n "${host_nets[$net]:-}" ]]; then
        printf 'ERROR: %s lists network %q more than once\n' "$host" "$net" >&2; rc=1
      fi
      host_nets["$net"]=1
      if [[ -n "${VM_MAC[$host]:-}" && "${VM_MAC[$host]:-}" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]; then
        mac="$(mac_for "$host" "$idx" 2>/dev/null || true)"
        if [[ -n "$mac" ]]; then
          mac="${mac,,}"
          if [[ -n "${seen_derived_mac[$mac]:-}" ]]; then
            printf 'ERROR: derived MAC %s collision between %s and %s\n' \
              "$mac" "${seen_derived_mac[$mac]}" "$host/$net" >&2; rc=1
          fi
          seen_derived_mac["$mac"]="$host/$net"
        fi
      fi
      idx=$((idx + 1))
    done < <(vm_nets_array "$host")

    driver="${VM_BMC_DRIVER[$host]:-$BMC_DEFAULT_DRIVER}"
    case "$driver" in vbmc|sushy|both|virsh) ;; *) printf 'ERROR: invalid BMC driver %q for %s\n' "$driver" "$host" >&2; rc=1 ;; esac

    port="${BMC_IPMI_PORT[$host]:-}"
    if [[ ! "$port" =~ ^[0-9]+$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
      printf 'ERROR: invalid BMC_IPMI_PORT for %s: %q\n' "$host" "$port" >&2; rc=1
    elif [[ -n "${seen_port[$port]:-}" ]]; then
      printf 'ERROR: duplicate BMC_IPMI_PORT %s (%s and %s)\n' "$port" "${seen_port[$port]}" "$host" >&2; rc=1
    else
      seen_port["$port"]="$host"
    fi
  done
  return "$rc"
}

validate_per_network_addresses() {
  local rc=0 net gateway network broadcast host ip key
  for net in "${NET_LIST[@]}"; do
    net_is_managed "$net" || continue
    gateway="$(net_gateway_ip "$net")"
    network="$(cidr_network "${NET_CIDR[$net]}")"
    broadcast="$(cidr_broadcast "${NET_CIDR[$net]}")"
    for host in "${VM_LIST[@]}"; do
      vm_has_net "$host" "$net" || continue
      ip="$(vm_net_ip "$host" "$net" 2>/dev/null || true)"
      if ! is_ipv4 "$ip"; then
        printf 'ERROR: cannot derive a valid address for %s on %s\n' "$host" "$net" >&2; rc=1; continue
      fi
      if ! ipv4_in_cidr "$ip" "${NET_CIDR[$net]}"; then
        printf 'ERROR: address %s for %s is outside %s\n' "$ip" "$host" "${NET_CIDR[$net]}" >&2; rc=1
      fi
      if [[ "$ip" == "$gateway" || "$ip" == "$network" || "$ip" == "$broadcast" ]]; then
        printf 'ERROR: address %s for %s on %s collides with a reserved address\n' "$ip" "$host" "$net" >&2; rc=1
      fi
      key="${net},${ip}"
      if [[ -n "${seen_net_ip[$key]:-}" ]]; then
        printf 'ERROR: duplicate address %s on %s (%s and %s)\n' "$ip" "$net" "${seen_net_ip[$key]}" "$host" >&2; rc=1
      fi
      seen_net_ip["$key"]="$host"
    done
  done
  return "$rc"
}

validate_vm_net_ip_overrides() {
  local rc=0 key ohost onet ip
  for key in "${!VM_NET_IP[@]}"; do
    [[ "$key" == *,* ]] || { printf 'ERROR: VM_NET_IP key %q must be host,net\n' "$key" >&2; rc=1; continue; }
    ohost="${key%%,*}"; onet="${key#*,}"
    if ! vm_in_list "$ohost"; then printf 'ERROR: VM_NET_IP references unknown host %q\n' "$ohost" >&2; rc=1; continue; fi
    if ! net_in_list "$onet"; then printf 'ERROR: VM_NET_IP references unknown network %q\n' "$onet" >&2; rc=1; continue; fi
    if [[ "$onet" == "oob" ]]; then
      printf 'ERROR: VM_NET_IP may not override OOB for %s; set VM_IP instead\n' "$ohost" >&2; rc=1; continue
    fi
    if ! vm_has_net "$ohost" "$onet"; then
      printf 'ERROR: VM_NET_IP sets %s for %s, which is not attached to %s\n' "$key" "$ohost" "$onet" >&2; rc=1; continue
    fi
    ip="${VM_NET_IP[$key]}"
    if ! is_ipv4 "$ip"; then
      printf 'ERROR: VM_NET_IP[%s] is not a valid IPv4 address: %q\n' "$key" "$ip" >&2; rc=1
    elif ! ipv4_in_cidr "$ip" "${NET_CIDR[$onet]}"; then
      printf 'ERROR: VM_NET_IP[%s]=%s is outside %s\n' "$key" "$ip" "${NET_CIDR[$onet]}" >&2; rc=1
    fi
  done
  return "$rc"
}

validate_global() {
  local rc=0
  case "${GRAPHICS_TYPE:-vnc}" in
    vnc|none) ;;
    *) printf 'ERROR: GRAPHICS_TYPE must be vnc or none, got %q\n' "${GRAPHICS_TYPE:-}" >&2; rc=1 ;;
  esac
  if [[ ! "${BMC_SUSHY_PORT:-}" =~ ^[0-9]+$ ]] || (( 10#${BMC_SUSHY_PORT:-0} < 1 || 10#${BMC_SUSHY_PORT:-0} > 65535 )); then
    printf 'ERROR: invalid BMC_SUSHY_PORT: %q\n' "${BMC_SUSHY_PORT:-}" >&2; rc=1
  fi
  if [[ -z "${BMC_PASS:-}" && -z "${BMC_PASS_FILE:-}" ]]; then
    printf 'ERROR: BMC_PASS or BMC_PASS_FILE must be set\n' >&2; rc=1
  fi
  # IPMI (lanplus) rejects passwords longer than 20 bytes; catch oversized
  # secrets at validation time instead of at first BMC operation.
  if [[ -n "${BMC_PASS:-}" && ${#BMC_PASS} -gt 20 ]]; then
    printf 'ERROR: BMC_PASS exceeds the 20-byte IPMI password limit\n' >&2; rc=1
  fi
  if [[ -n "${BMC_PASS_FILE:-}" && -r "${BMC_PASS_FILE:-}" ]]; then
    local _bp_len
    _bp_len=$(head -c 64 "${BMC_PASS_FILE}" | tr -d '\r\n' | wc -c)
    if (( _bp_len > 20 )); then
      printf 'ERROR: %s content exceeds the 20-byte IPMI password limit\n' "${BMC_PASS_FILE}" >&2; rc=1
    fi
  fi
  # nft/tc mutations run as root and delete/create these tables: require the
  # lab-scoped prefix so a misconfigured config.local.sh cannot point the
  # scripts at a real host firewall table (e.g. NFT_TABLE=filter).
  if [[ ! "${NFT_TABLE:-}" =~ ^dc3?_ ]]; then
    printf 'ERROR: NFT_TABLE must start with dc3_ or dc_ (got %q)\n' "${NFT_TABLE:-}" >&2; rc=1
  fi
  if [[ ! "${NFT_FAULT_TABLE:-}" =~ ^dc3?_ ]]; then
    printf 'ERROR: NFT_FAULT_TABLE must start with dc3_ or dc_ (got %q)\n' "${NFT_FAULT_TABLE:-}" >&2; rc=1
  fi
  if ! is_uint "${SMOKE_RETRIES:-}" || (( SMOKE_RETRIES < 1 )); then
    printf 'ERROR: SMOKE_RETRIES must be a positive integer\n' >&2; rc=1
  fi
  if ! is_uint "${SMOKE_INTERVAL:-}"; then
    printf 'ERROR: SMOKE_INTERVAL must be a non-negative integer\n' >&2; rc=1
  fi
  case "${NET_LLDP_FORWARD:-false}" in
    true|false) ;;
    *) printf 'ERROR: NET_LLDP_FORWARD must be true|false: %s\n' "$NET_LLDP_FORWARD" >&2; rc=1 ;;
  esac
  if [[ ! "${NET_LLDP_GROUP_FWD_MASK:-}" =~ ^0x[0-9a-fA-F]+$ ]]; then
    printf 'ERROR: NET_LLDP_GROUP_FWD_MASK must be hex (0x...): %s\n' "${NET_LLDP_GROUP_FWD_MASK:-}" >&2
    rc=1
  else
    local _mask_dec=$(( NET_LLDP_GROUP_FWD_MASK ))
    if (( _mask_dec < 0 || _mask_dec > 0xffff )); then
      printf 'ERROR: NET_LLDP_GROUP_FWD_MASK out of range (0x0000..0xffff): %s\n' "$NET_LLDP_GROUP_FWD_MASK" >&2
      rc=1
    fi
  fi
  [[ -d "$PROFILES_DIR/$ACTIVE_PROFILE" ]] \
    || { printf 'ERROR: active profile directory missing: %s\n' "$PROFILES_DIR/$ACTIVE_PROFILE" >&2; rc=1; }
  return "$rc"
}

config_validate() {
  local rc=0
  local -A seen_net_ip=()
  validate_networks || rc=1
  validate_hosts || rc=1
  validate_addresses || rc=1
  validate_per_network_addresses || rc=1
  validate_vm_net_ip_overrides || rc=1
  validate_global || rc=1
  if [[ "$rc" -eq 0 ]] && declare -F profile_config_validate >/dev/null 2>&1; then
    profile_config_validate || rc=1
  fi
  if [[ "$rc" -eq 0 ]]; then
    printf 'Configuration OK: %d VMs, %d networks, profile=%s\n' \
      "${#VM_LIST[@]}" "${#NET_LIST[@]}" "$ACTIVE_PROFILE"
  fi
  return "$rc"
}

config_dump() {
  local host net
  printf 'LAB_ROOT=%s\nACTIVE_PROFILE=%s\n' "$LAB_ROOT" "$ACTIVE_PROFILE"
  printf 'IMAGES_DIR=%s\nOVERLAYS_DIR=%s\nKEY_DIR=%s\nSTATE_DIR=%s\n' \
    "$IMAGES_DIR" "$OVERLAYS_DIR" "$KEY_DIR" "$STATE_DIR"
  for net in "${NET_LIST[@]}"; do
    printf 'NET[%s] name=%s bridge=%s cidr=%s nat=%s dhcp=%s managed=%s\n' \
      "$net" "${NET_NAME[$net]}" "${NET_BRIDGE[$net]}" "${NET_CIDR[$net]:-}" \
      "${NET_NAT[$net]}" "${NET_DHCP[$net]}" "${NET_MANAGED[$net]}"
  done
  for host in "${VM_LIST[@]}"; do
    printf 'VM[%s] role=%s ip=%s mac=%s nets=%s vcpu=%s ram=%s image=%s boot=%s bmc=%s port=%s\n' \
      "$host" "${VM_ROLE[$host]}" "${VM_IP[$host]}" "${VM_MAC[$host]}" "${VM_NETS[$host]}" \
      "${VM_VCPU[$host]}" "${VM_RAM_MB[$host]}" "${VM_IMAGE[$host]}" "${VM_BOOT_MODE[$host]}" \
      "${VM_BMC_DRIVER[$host]:-$BMC_DEFAULT_DRIVER}" "${BMC_IPMI_PORT[$host]}"
    while IFS= read -r net; do
      [[ -z "$net" ]] && continue
      printf '  NET_IP[%s,%s]=%s\n' "$host" "$net" "$(vm_net_ip "$host" "$net" 2>/dev/null || printf 'dhcp')"
    done < <(vm_nets_array "$host")
  done
}
