#!/usr/bin/env bash
set -euo pipefail

# Debian host, KVM, libvirt, filesystem-permission, and capacity helpers.

declare -A CMD_CACHE=()

have_cmd() {
  local cmd=$1
  [[ -n "${CMD_CACHE[$cmd]:-}" ]] && return "${CMD_CACHE[$cmd]}"
  if command -v "$cmd" >/dev/null 2>&1; then
    CMD_CACHE[$cmd]=0
  else
    CMD_CACHE[$cmd]=1
  fi
  return "${CMD_CACHE[$cmd]}"
}

run_root() {
  if [[ "$EUID" -eq 0 ]]; then
    "$@"
  else
    sudo -n "$@"
  fi
}

require_cmd() {
  local cmd=$1
  if ! have_cmd "$cmd"; then
    local hint=""
    hint="$(apt_hint "$cmd" || true)"
    if [[ -n "$hint" ]]; then
      log_error "required command not found: $cmd (Debian package: $hint)"
    else
      log_error "required command not found: $cmd"
    fi
    return 127
  fi
}

is_true() {
  case "${1:-}" in
    1|true|TRUE|True|yes|YES|Yes|on|ON|On) return 0 ;;
    *) return 1 ;;
  esac
}

is_uint() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }

apt_hint() {
  case "$1" in
    qemu-system-x86_64) echo "qemu-system-x86" ;;
    qemu-img)           echo "qemu-utils" ;;
    qemu-nbd)           echo "qemu-utils" ;;
    virsh)              echo "libvirt-clients" ;;
    virt-install)       echo "virtinst" ;;
    nft)                echo "nftables" ;;
    tc|ip)              echo "iproute2" ;;
    ipmitool)           echo "ipmitool" ;;
    vbmc)               echo "python3-virtualbmc" ;;
    sushy-emulator)     echo "" ;;
    socat)              echo "socat" ;;
    ser2net)            echo "ser2net" ;;
    curl)               echo "curl" ;;
    jq)                 echo "jq" ;;
    ssh|scp|ssh-keygen) echo "openssh-client" ;;
    python3)            echo "python3" ;;
    ping)               echo "iputils-ping" ;;
    getfacl|setfacl)    echo "acl" ;;
    xmllint)            echo "libxml2-utils" ;;
    xorriso)            echo "xorriso" ;;
    *)                  echo "" ;;
  esac
}

check_host_os() {
  local id="" codename="" pretty=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    {
      id=$(. /etc/os-release; printf '%s' "${ID:-}")
      codename=$(. /etc/os-release; printf '%s' "${VERSION_CODENAME:-}")
      pretty=$(. /etc/os-release; printf '%s' "${PRETTY_NAME:-}")
    }
  fi
  if [[ "$id" == "debian" ]]; then
    log_success "host OS: ${pretty:-Debian $codename}"
    return 0
  fi
  log_warn "expected Debian; detected ${pretty:-unknown} (continuing, but package names may differ)"
  return 0
}

check_kvm() {
  if [[ ! -e /dev/kvm ]]; then
    log_error "/dev/kvm is missing; enable KVM (kvm_intel/kvm_amd) in the host kernel"
    return 1
  fi
  if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    log_success "KVM: /dev/kvm is accessible"
    return 0
  fi
  log_error "/dev/kvm is not readable/writable by $(id -un); add the user to the kvm group and re-login"
  return 1
}

check_nested_virt() {
  local file value
  for file in /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested; do
    [[ -r "$file" ]] || continue
    value="$(cat "$file")"
    if [[ "$value" == "1" || "$value" == "Y" || "$value" == "y" ]]; then
      log_success "nested virtualization enabled ($file)"
    else
      log_warn "nested virtualization disabled ($file=$value); VMs inside VMs may not work"
    fi
    return 0
  done
  log_debug "nested virtualization parameter not exposed"
  return 0
}

check_bridge_support() {
  have_cmd ip || { log_error "ip command missing (iproute2)"; return 1; }
  if sudo -n true 2>/dev/null; then
    # Keep the temporary name under IFNAMSIZ (15 chars).
    local br="brdc$$"
    if sudo -n ip link add name "$br" type bridge 2>/dev/null; then
      sudo -n ip link delete "$br" type bridge 2>/dev/null || true
      log_success "bridge networking supported"
      return 0
    fi
    log_error "cannot create a Linux bridge; check the bridge kernel module and sudo rights"
    return 1
  fi
  if [[ -d /sys/module/bridge ]] || grep -qw bridge /proc/modules 2>/dev/null; then
    log_success "bridge module available (create test skipped: no passwordless sudo)"
    return 0
  fi
  log_warn "could not verify bridge support without root; ensure 'modprobe bridge' works"
  return 0
}

# Verify that the libvirt-qemu account can traverse $LAB_ROOT. Authoritative
# test when passwordless sudo is available; ACL/mode heuristic otherwise.
check_libvirt_qemu_access() {
  if ! id libvirt-qemu >/dev/null 2>&1; then
    log_warn "libvirt-qemu user not present; skipping directory traversal check"
    return 0
  fi
  local dir failed=0 ok
  dir="$LAB_ROOT"
  while [[ -n "$dir" && "$dir" != "/" ]]; do
    ok=0
    if sudo -n true 2>/dev/null; then
      if sudo -n -u libvirt-qemu test -x "$dir" 2>/dev/null; then ok=1; fi
    else
      if [[ -x "$dir" ]] && [[ "$(stat -c '%A' "$dir")" == *x ]]; then ok=1; fi
      if [[ "$ok" -eq 0 ]] && have_cmd getfacl \
          && getfacl -p "$dir" 2>/dev/null | grep -qE '^user:libvirt-qemu:(r?x|rwx)'; then
        ok=1
      fi
    fi
    if [[ "$ok" -eq 0 ]]; then
      log_error "libvirt-qemu cannot traverse: $dir"
      failed=1
    fi
    dir="$(dirname "$dir")"
  done
  if [[ "$failed" -ne 0 ]]; then
    log_info "remediation: sudo setfacl -m u:libvirt-qemu:x '$LAB_ROOT' (repeat for each parent directory)"
    return 1
  fi
  log_success "libvirt-qemu can traverse $LAB_ROOT"
  return 0
}

check_libvirt() {
  have_cmd "$VIRSH_BIN" || { log_error "virsh missing (libvirt-clients)"; return 1; }
  if "$VIRSH_BIN" --connect "$VIRSH_URI" version >/dev/null 2>&1; then
    log_success "libvirt reachable at $VIRSH_URI"
    return 0
  fi
  if sudo -n "$VIRSH_BIN" --connect "$VIRSH_URI" version >/dev/null 2>&1; then
    log_success "libvirt reachable at $VIRSH_URI (via sudo)"
    return 0
  fi
  log_error "cannot connect to $VIRSH_URI; check libvirtd, group membership, and SASL/polkit policy"
  return 1
}

# Refuse builds whose aggregate roster demand cannot be met by the host.
check_host_capacity() {
  local cpus ram_mb vcpus=0 ram_total=0 host
  cpus="$(nproc 2>/dev/null || printf '0')"
  ram_mb="$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || printf '0')"
  for host in "${VM_LIST[@]}"; do
    vcpus=$((vcpus + ${VM_VCPU[$host]:-1}))
    ram_total=$((ram_total + ${VM_RAM_MB[$host]:-1024}))
  done
  log_info "capacity: host ${cpus} CPU(s) / ${ram_mb} MB RAM; roster ${vcpus} vCPU(s) / ${ram_total} MB"
  if (( cpus < CAPACITY_MIN_CPU )); then
    log_error "host has ${cpus} CPU(s) but ${CAPACITY_MIN_CPU} are required for profile $ACTIVE_PROFILE"
    return 1
  fi
  if (( ram_mb < CAPACITY_MIN_RAM_MB )); then
    log_error "host has ${ram_mb} MB RAM but ${CAPACITY_MIN_RAM_MB} MB are required for profile $ACTIVE_PROFILE"
    return 1
  fi
  if (( vcpus > cpus * 4 )); then
    log_warn "roster wants ${vcpus} vCPUs on ${cpus} host CPUs (4x overcommit); expect slowdown"
  fi
  if (( ram_total > ram_mb - 2048 )); then
    log_error "roster needs ${ram_total} MB RAM; host has ${ram_mb} MB (2 GB host reserve required)"
    return 1
  fi
  log_success "host capacity sufficient for ${#VM_LIST[@]} VMs"
  return 0
}

ensure_runtime_dirs() {
  mkdir -p "$IMAGES_DIR" "$OVERLAYS_DIR" "$KEY_DIR" \
           "$STATE_DIR" "$XML_DIR" "$LOG_DIR" "$CONSOLE_DIR"
  chmod 700 "$KEY_DIR" "$STATE_DIR" 2>/dev/null || true
  grant_libvirt_qemu_access "$IMAGES_DIR" r-x
  grant_libvirt_qemu_access "$OVERLAYS_DIR" rwx
  grant_libvirt_qemu_access "$STATE_DIR" rwx
  grant_libvirt_qemu_access "$XML_DIR" r-x
}

# Grant the libvirt-qemu account access to a path via POSIX ACLs. Needed when
# overlays/seeds live inside a portable directory owned by the invoking user.
grant_libvirt_qemu_access() {
  local path=$1 perms=${2:-rw-}
  id libvirt-qemu >/dev/null 2>&1 || return 0
  [[ -e "$path" ]] || return 0
  if ! command -v setfacl >/dev/null 2>&1; then
    log_warn "setfacl missing; cannot grant libvirt-qemu:$perms on $path"
    return 0
  fi
  if [[ "$EUID" -eq 0 ]]; then
    setfacl -m "u:libvirt-qemu:$perms" "$path" 2>/dev/null || true
  elif sudo -n true 2>/dev/null; then
    sudo -n setfacl -m "u:libvirt-qemu:$perms" "$path" 2>/dev/null || true
  else
    log_warn "no root access; cannot grant libvirt-qemu:$perms on $path"
  fi
}

# Aggregate doctor: prints PASS/FAIL per dependency and the exact apt command.
host_doctor() {
  local rc=0 cmd pkg
  local -A packages=()
  local -a cmds=(
    "$QEMU_BIN" qemu-img qemu-nbd "$VIRSH_BIN" nft tc ip
    curl jq ssh scp ssh-keygen python3 ping xorriso getfacl setfacl socat
  )
  # The OOB console shim is optional at build time but required for consoles.
  if [[ ! -r /dev/kvm ]]; then :; fi
  for cmd in "${cmds[@]}"; do
    if have_cmd "$cmd"; then
      printf '  %-6s %s\n' "PASS" "$cmd"
    else
      printf '  %-6s %s\n' "FAIL" "$cmd"
      rc=1
      pkg="$(apt_hint "$cmd" || true)"
      if [[ -n "$pkg" ]]; then packages["$pkg"]=1; fi
    fi
  done

  if have_cmd sushy-emulator; then
    printf '  %-6s sushy-emulator\n' "PASS"
  else
    printf '  %-6s sushy-emulator\n' "FAIL"
    rc=1
    log_info "remediation: pipx install sushy-tools (and ensure PATH includes ~/.local/bin)"
  fi
  if python3 -c 'import bcrypt' >/dev/null 2>&1; then
    printf '  %-6s python3-bcrypt\n' "PASS"
  else
    printf '  %-6s python3-bcrypt\n' "FAIL"
    rc=1
    packages["python3-bcrypt"]=1
  fi
  if have_cmd ser2net || have_cmd socat; then
    printf '  %-6s OOB console shim (%s)\n' "PASS" \
      "$(have_cmd ser2net && printf 'ser2net' || printf 'socat fallback')"
  else
    printf '  %-6s OOB console shim (ser2net/socat)\n' "FAIL"
    packages["ser2net"]=1
    packages["socat"]=1
  fi

  if [[ "$EUID" -ne 0 ]] && ! sudo -n true 2>/dev/null; then
    printf '  %-6s passwordless sudo\n' "FAIL"
    log_error "lab-manager uses 'sudo -n' for nbd/qemu operations; configure sudoers or run as root"
    rc=1
  else
    printf '  %-6s passwordless sudo\n' "PASS"
  fi

  check_host_os          || rc=1
  check_kvm              || rc=1
  check_nested_virt      || rc=1
  check_bridge_support   || rc=1
  check_libvirt_qemu_access || rc=1
  check_libvirt          || rc=1

  if [[ ${#packages[@]} -gt 0 ]]; then
    log_info "install missing Debian packages with:"
    printf '  sudo apt-get update\n  sudo apt-get install -y %s\n' "${!packages[*]}"
  fi
  return "$rc"
}
