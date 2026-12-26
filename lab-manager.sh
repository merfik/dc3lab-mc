#!/usr/bin/env bash
set -euo pipefail

LAB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

PROFILE_OVERRIDE=""
HOST_FILTER=""
ASSUME_YES=false
BOOT_MODE_OVERRIDE=""
POSITIONAL=()

usage() {
  local profiles=() p
  for p in "$LAB_ROOT/profiles"/*/; do
    [[ -d "$p" ]] && profiles+=("$(basename "$p")")
  done
  cat <<EOF
Usage: lab-manager.sh [--profile <name>] [--host <vm>] [--boot-mode <mode>] <command> [args]

Commands:
  doctor                 Check Debian prerequisites, KVM, libvirt, ACLs, BMC, capacity
  build                  Create networks, keys, overlays, domains, and BMC entries
  start                  Start VMs (rebases overlay backing first)
  stop                   Gracefully stop VMs, force off after the timeout
  reboot                 Reboot running VMs, start stopped ones
  provision              Run the active profile's provision.sh over SSH
  smoke-check            SSH, systemd, OOB, BMC, and profile health table
  status                 Show VM, network, BMC, console, and fault state
  status-json            Emit the read-only DC3 Console snapshot as JSON
  console <host>         Open OOB serial console (telnet/socat to host shim)
  build-image            Bake images/master-net.qcow2 (FRR/OVS/lldpd) from the Debian base
  net-reload             Re-render active libvirt networks (all VMs stopped)
  reset                  Recreate overlays from the base image, boot, provision, check
  destroy                Remove domains, BMC entries, overlays, and lab networks

Global flags:
  --profile <name>       Select profiles/<name> (default: base or \$ACTIVE_PROFILE)
  --host <vm>            Restrict single-VM operations to one host
  --boot-mode <mode>     Override VM_BOOT_MODE for all VMs (bios|uefi|pxe)
  -y, --yes              Do not prompt before destructive reset/destroy
  -h, --help             Show this help

Available profiles: ${profiles[*]:-none}

Examples:
  ./lab-manager.sh doctor
  ./lab-manager.sh --profile base build
  ./lab-manager.sh --host <vm> start
  ./lab-manager.sh --profile tier3-dc provision
  ./lab-manager.sh build-image
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      [[ $# -ge 2 ]] || { printf 'ERROR: --profile requires a value\n' >&2; exit 1; }
      PROFILE_OVERRIDE=$2; shift 2 ;;
    --host)
      [[ $# -ge 2 ]] || { printf 'ERROR: --host requires a value\n' >&2; exit 1; }
      HOST_FILTER=$2; shift 2 ;;
    --boot-mode)
      [[ $# -ge 2 ]] || { printf 'ERROR: --boot-mode requires a value\n' >&2; exit 1; }
      BOOT_MODE_OVERRIDE=$2; shift 2 ;;
    -y|--yes)
      ASSUME_YES=true; shift ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift; POSITIONAL+=("$@"); break ;;
    -*)
      printf 'ERROR: unknown option: %s\n' "$1" >&2; usage >&2; exit 1 ;;
    *)
      POSITIONAL+=("$1"); shift ;;
  esac
done

if [[ -n "$PROFILE_OVERRIDE" ]]; then
  ACTIVE_PROFILE="$PROFILE_OVERRIDE"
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
# shellcheck disable=SC1091
source "$LAB_ROOT/lib/oob.sh"

COMMAND="${POSITIONAL[0]:-}"
if [[ ${#POSITIONAL[@]} -gt 1 ]]; then
  set -- "${POSITIONAL[@]:1}"
else
  set --
fi

if [[ -n "$HOST_FILTER" ]]; then
  vm_require "$HOST_FILTER" || { usage >&2; exit 1; }
fi

target_hosts() {
  if [[ -n "$HOST_FILTER" ]]; then
    printf '%s\n' "$HOST_FILTER"
  else
    printf '%s\n' "${VM_LIST[@]}"
  fi
}

target_name() {
  if [[ -n "$HOST_FILTER" ]]; then printf '%s\n' "$HOST_FILTER"; else printf 'all\n'; fi
}

# Serialize mutating commands so two builds cannot race on nbd devices, vbmc
# ports, or the shared sushy configuration.
lock_lab() {
  command -v flock >/dev/null 2>&1 || return 0
  mkdir -p "$STATE_DIR"
  exec 9>"$STATE_DIR/lab.lock"
  if ! flock -n 9; then
    die "another lab-manager operation is already running"
  fi
}
lock_release() {
  flock -u 9 2>/dev/null || true
  exec 9>&- 2>/dev/null || true
}

confirm_destructive() {
  local action=$1 answer
  [[ "$ASSUME_YES" == "true" ]] && return 0
  [[ -t 0 ]] || return 0
  printf '%s will remove lab state. Continue? [yes/no] ' "$action" >&2
  read -r answer || return 1
  [[ "$answer" == "yes" ]]
}

# ------------------------------- Rendering ----------------------------------
render_domain_xml() {
  local host=$1 domain disk interfaces="" net idx=0 mac
  local boot_element="<boot dev='hd'/>" loader="" graphics="" nvram seed_disk="" seed_iso uuid=""
  local serial_socket
  domain="$(vm_domain "$host")"
  disk="$(overlay_path "$host")"
  if domain_exists "$host"; then
    uuid="<uuid>$(virsh_domain_uuid "$host")</uuid>"
  fi
  seed_iso="$SEED_DIR/$host/seed.iso"
  if [[ -f "$seed_iso" ]]; then
    seed_disk="    <disk type='file' device='cdrom'>"$'\n'
    seed_disk+="      <driver name='qemu' type='raw'/>"$'\n'
    seed_disk+="      <source file='$(xml_escape "$seed_iso")'/>"$'\n'
    seed_disk+="      <target dev='sda' bus='sata'/>"$'\n'
    seed_disk+="      <readonly/>"$'\n'
    seed_disk+="    </disk>"
  fi

  while IFS= read -r net; do
    [[ -z "$net" ]] && continue
    mac="$(mac_for "$host" "$idx")"
    interfaces+="    <interface type='network'>"$'\n'
    interfaces+="      <mac address='${mac}'/>"$'\n'
    interfaces+="      <source network='${NET_NAME[$net]}'/>"$'\n'
    interfaces+="      <model type='${VM_NIC_MODEL_LIBVIRT}'/>"$'\n'
    interfaces+="    </interface>"$'\n'
    idx=$((idx + 1))
  done < <(vm_nets_array "$host")

  # OOB console: every guest exposes its serial console on a unix socket that
  # the host-side console shim (lib/oob.sh) serves over telnet on the OOB net.
  mkdir -p "$CONSOLE_DIR"
  serial_socket="    <serial type='unix'>"$'\n'
  serial_socket+="      <source mode='bind' path='$(xml_escape "$CONSOLE_DIR/$host.sock")'/>"$'\n'
  serial_socket+="      <target port='0'/>"$'\n'
  serial_socket+="    </serial>"

  case "${VM_BOOT_MODE[$host]}" in
    pxe)       boot_element="<boot dev='network'/>" ;;
    bios|uefi) boot_element="<boot dev='hd'/>" ;;
    *)         log_error "invalid VM_BOOT_MODE for $host: ${VM_BOOT_MODE[$host]}"; return 1 ;;
  esac

  if [[ "${VM_BOOT_MODE[$host]}" == "uefi" ]]; then
    if [[ ! -r "$OVMF_CODE" || ! -r "$OVMF_VARS" ]]; then
      log_error "UEFI requested but OVMF firmware is missing: $OVMF_CODE / $OVMF_VARS"
      return 1
    fi
    mkdir -p "$STATE_DIR/nvram"
    nvram="$STATE_DIR/nvram/${host}_VARS.fd"
    [[ -f "$nvram" ]] || cp "$OVMF_VARS" "$nvram"
    grant_libvirt_qemu_access "$nvram" rw-
    loader="<loader readonly='yes' type='pflash'>$(xml_escape "$OVMF_CODE")</loader>"$'\n'
    loader+="    <nvram>$(xml_escape "$nvram")</nvram>"
  fi

  if [[ "$GRAPHICS_TYPE" == "none" ]]; then
    graphics=""
  else
    graphics="<graphics type='vnc' listen='$(xml_escape "$VNC_LISTEN")' autoport='yes'/>"
  fi

  render_template "$TEMPLATES_DIR/domain.xml.tmpl" \
    "DOMAIN=$(xml_escape "$domain")" \
    "UUID=$uuid" \
    "RAM_MB=$(xml_escape "${VM_RAM_MB[$host]}")" \
    "VCPU=$(xml_escape "${VM_VCPU[$host]}")" \
    "MACHINE=$(xml_escape "$QEMU_MACHINE")" \
    "LOADER=$loader" \
    "BOOT_ELEMENT=$boot_element" \
    "DISK=$(xml_escape "$disk")" \
    "DISK_TARGET=$(xml_escape "$VM_DISK_TARGET")" \
    "DISK_BUS=$(xml_escape "$VM_DISK_BUS")" \
    "SEED_DISK=$seed_disk" \
    "INTERFACES=$interfaces" \
    "SERIAL_SOCKET=$serial_socket" \
    "GRAPHICS=$graphics"
}

define_domain() {
  local host=$1 xml
  mkdir -p "$XML_DIR"
  xml="$XML_DIR/${host}.xml"
  render_domain_xml "$host" > "$xml"
  "$VIRSH_BIN" --connect "$VIRSH_URI" define "$xml" >/dev/null
  log_success "domain defined: $host"
}

# Cloud-init NoCloud seed: SSH key injection, hostname, and network config.
# OOB uses libvirt DHCP (static per-MAC leases); every other attached managed
# tier is configured statically from vm_net_ip() so partition/chaos drills
# operate on real unicast addresses instead of link-local traffic.
create_seed_iso() {
  local host=$1 dir iso key idx=0 net mac ip prefix seed_id
  key="$(ssh_key_path "$host")"
  dir="$SEED_DIR/$host"
  iso="$dir/seed.iso"
  rm -rf "$dir"
  mkdir -p "$dir"

  {
    printf '#cloud-config\n'
    printf 'hostname: %s\n' "$host"
    printf 'manage_etc_hosts: true\n'
    printf 'users:\n'
    printf '  - name: %s\n' "$SSH_USER"
    printf '    groups: [adm, sudo]\n'
    printf '    sudo: ALL=(ALL) NOPASSWD:ALL\n'
    printf '    shell: /bin/bash\n'
    printf '    lock_passwd: true\n'
    printf '    ssh_authorized_keys:\n'
    printf '      - %s\n' "$(cat "${key}.pub")"
    printf 'ssh_pwauth: false\n'
    printf 'disable_root: true\n'
    printf 'package_update: false\n'
    printf 'package_upgrade: false\n'
  } > "$dir/user-data"

  {
    printf 'version: 2\n'
    printf 'ethernets:\n'
    while IFS= read -r net; do
      [[ -z "$net" ]] && continue
      mac="$(mac_for "$host" "$idx")"
      printf '  nic%d:\n' "$idx"
      printf '    match:\n'
      printf '      macaddress: "%s"\n' "$mac"
      printf '    set-name: ens%d\n' "$((3 + idx))"
      if [[ "$net" == "oob" ]] || ! net_is_managed "$net"; then
        printf '    dhcp4: true\n'
      else
        ip="$(vm_net_ip "$host" "$net")"
        prefix="$(cidr_prefix "${NET_CIDR[$net]}")"
        printf '    dhcp4: false\n'
        printf '    optional: true\n'
        printf '    addresses:\n'
        printf '      - %s/%s\n' "$ip" "$prefix"
      fi
      idx=$((idx + 1))
    done < <(vm_nets_array "$host")
  } > "$dir/network-config"

  # Tie the NoCloud instance-id to the seed contents. Cloud-init only applies
  # network-config on a new instance, so a changed address/key must look like
  # a new instance; an unchanged build keeps the same id and does not re-run
  # one-shot modules.
  seed_id="$(cat "$dir/user-data" "$dir/network-config" | sha256sum | awk '{print $1}')"
  {
    printf 'instance-id: %s-%s\n' "$host" "${seed_id:0:12}"
    printf 'local-hostname: %s\n' "$host"
  } > "$dir/meta-data"

  require_cmd xorriso
  xorriso -as mkisofs -quiet -output "$iso" -volid "$VM_SEED_VOLID" \
    -joliet -rock "$dir/user-data" "$dir/meta-data" "$dir/network-config" >/dev/null
  chmod 644 "$iso"
  log_event "[SEED] $iso"
}

# ------------------------------- build-image --------------------------------
# Offline bake (NBD + chroot, no guest boot). Produces, from the immutable
# upstream base ($BUILD_IMAGE_SOURCE):
#   images/master-debian.qcow2  — Debian + cloud-init (all nodes)
#   images/master-net.qcow2     — + FRR, frr-pythontools, Open vSwitch, lldpd
# The upstream image is never written to; bake overlays are disposable.
cmd_build_image() {
  local build_dir overlay master out_debian="master-debian.qcow2" out_net="master-net.qcow2"
  master="$(image_path_for_name "$BUILD_IMAGE_SOURCE")"
  [[ -r "$master" ]] || { log_error "upstream base image missing: $master"; return 1; }

  build_dir="$STATE_DIR/image-build"
  rm -rf "$build_dir"
  mkdir -p "$build_dir" "$IMAGES_DIR"

  local ci_cmd net_cmd
  ci_cmd="$(cloud_init_configure_cmd)
apt-get update -qq || apt-get update
apt-get install -y --no-install-recommends cloud-init curl jq lldpd tcpdump keepalived
$(cloud_init_configure_cmd)"

  net_cmd="$(cloud_init_configure_cmd)
apt-get update -qq || apt-get update
apt-get install -y --no-install-recommends cloud-init frr frr-pythontools openvswitch-switch lldpd tcpdump keepalived
sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons
systemctl enable frr openvswitch-switch lldpd >/dev/null 2>&1 || true
$(cloud_init_configure_cmd)"

  log_info "== bake 1/2: $out_debian (Debian + cloud-init) =="
  overlay="$build_dir/debian-build.qcow2"
  qemu-img create -f qcow2 -F qcow2 -b "$(realpath --relative-to="$build_dir" "$master")" \
    "$overlay" "$VM_DISK_SIZE" >/dev/null
  chroot_run "$overlay" "$ci_cmd" || { log_error "cloud-init bake failed"; return 1; }
  qemu-img convert -O qcow2 "$overlay" "$IMAGES_DIR/$out_debian.tmp" \
    && mv "$IMAGES_DIR/$out_debian.tmp" "$IMAGES_DIR/$out_debian"
  chmod 0444 "$IMAGES_DIR/$out_debian"
  rm -f "$overlay"
  # A fresh bake is a new base: drop stale recorded checksums so the next
  # build re-records instead of failing the immutability assertion.
  rm -f "$STATE_DIR/checksums/$out_debian.sha256" \
        "$STATE_DIR/checksums/$out_debian.sha256.cached"
  log_success "baked $IMAGES_DIR/$out_debian"

  log_info "== bake 2/2: $out_net (+ FRR / Open vSwitch / lldpd) =="
  overlay="$build_dir/net-build.qcow2"
  qemu-img create -f qcow2 -F qcow2 -b "$(realpath --relative-to="$build_dir" "$master")" \
    "$overlay" "$VM_DISK_SIZE" >/dev/null
  chroot_run "$overlay" "$net_cmd" || { log_error "network appliance bake failed"; return 1; }
  qemu-img convert -O qcow2 "$overlay" "$IMAGES_DIR/$out_net.tmp" \
    && mv "$IMAGES_DIR/$out_net.tmp" "$IMAGES_DIR/$out_net"
  chmod 0444 "$IMAGES_DIR/$out_net"
  rm -f "$overlay" \
        "$STATE_DIR/checksums/$out_net.sha256" \
        "$STATE_DIR/checksums/$out_net.sha256.cached"
  rm -rf "$build_dir"
  log_success "network appliance base ready: $IMAGES_DIR/$out_net"
  log_event "[IMAGE] baked $out_debian + $out_net from $(basename "$master")"
}


# ------------------------------- Commands -----------------------------------
cmd_doctor() {
  local rc=0 host image mode slot_path
  local -A seen_images=()
  log_info "== host =="
  host_doctor || rc=1
  log_info "== capacity =="
  check_host_capacity || rc=1
  log_info "== BMC =="
  bmc_doctor || rc=1
  log_info "== config =="
  config_validate || rc=1
  log_info "== vendor slots =="
  for host in "${VM_LIST[@]}"; do
    if slot_path="$(image_slot_missing "$host")"; then
      if [[ -n "${VM_IMAGE_FALLBACK[$host]:-}" ]]; then
        log_warn "vendor image absent for $host: $slot_path (fallback active: ${VM_IMAGE_FALLBACK[$host]})"
        log_info "drop the appliance qcow2 at that path and rebuild to switch nodes with zero code changes"
      else
        log_warn "base image absent for $host: $slot_path"
        rc=1
      fi
    else
      log_success "image present: $host -> $(master_image_path "$host")"
    fi
  done
  log_info "== base image =="
  for host in "${VM_LIST[@]}"; do
    image="$(master_image_path "$host")"
    if [[ -n "${seen_images[$image]:-}" ]]; then continue; fi
    seen_images["$image"]=1
    if [[ ! -r "$image" ]]; then
      log_error "base image missing or unreadable: $image"
      rc=1
      continue
    fi
    mode="$(stat -c '%a' "$image" 2>/dev/null || printf '000')"
    if (( (8#$mode & 8#222) != 0 )); then
      log_error "base image has write permission bits: $image (mode $mode)"
      log_info "remediation: sudo chmod 0444 '$image'"
      rc=1
    fi
    assert_master_unchanged "$host" || rc=1
  done
  return "$rc"
}

cmd_build() {
  local host target image
  local -a hosts=()
  local -A seen_images=()
  mapfile -t hosts < <(target_hosts)
  ensure_runtime_dirs
  config_validate
  for host in "${hosts[@]}"; do
    if [[ -n "${BOOT_MODE_OVERRIDE:-}" ]]; then
      VM_BOOT_MODE[$host]="$BOOT_MODE_OVERRIDE"
    fi
  done
  for host in "${hosts[@]}"; do
    image="$(master_image_path "$host")"
    [[ -n "${seen_images[$image]:-}" ]] && continue
    seen_images["$image"]=1
    require_base_image "$host" || return 1
    if [[ ! -r "$(master_checksum_file "$host")" ]]; then
      record_master_checksum "$host"
    else
      assert_master_unchanged "$host" || return 1
    fi
  done
  net_setup
  for host in "${hosts[@]}"; do
    log_info "==> building $host"
    ensure_ssh_key "$host"
    ensure_overlay "$host"
    enable_cloud_init_in_overlay "$host"
    create_seed_iso "$host"
    define_domain "$host"
  done
  target="$(target_name)"
  bmc_register "$target"
  bmc_start "$target"
  # Start console shim outside the lab lock to avoid holding flock in background children.
  lock_release || true
  oob_console_start || log_warn "OOB console shim not started (socat missing?)"
  for host in "${hosts[@]}"; do
    assert_master_unchanged "$host"
  done
  log_event "[BUILD] $target complete"
}

cmd_start() {
  local host
  local -a hosts=()
  mapfile -t hosts < <(target_hosts)
  net_setup
  lock_release || true
  oob_console_start || log_warn "OOB console shim not started (socat missing?)"
  for host in "${hosts[@]}"; do
    if domain_is_running "$host"; then
      log_info "$host already running"
      continue
    fi
    rebase_overlay "$host"
    "$VIRSH_BIN" --connect "$VIRSH_URI" start "$host" >/dev/null
    log_event "[START] $host"
  done
}

cmd_stop() {
  local host waited=0 all_stopped
  local -a hosts=() running=()
  mapfile -t hosts < <(target_hosts)
  for host in "${hosts[@]}"; do
    if domain_is_running "$host"; then
      running+=("$host")
      "$VIRSH_BIN" --connect "$VIRSH_URI" shutdown "$host" >/dev/null 2>&1 || true
      log_info "shutdown requested: $host"
    fi
  done
  if [[ ${#running[@]} -eq 0 ]]; then
    log_info "no running VMs in scope"
    return 0
  fi
  while [[ "$waited" -lt "$STOP_TIMEOUT_SEC" ]]; do
    all_stopped=true
    for host in "${running[@]}"; do
      if domain_is_running "$host"; then all_stopped=false; fi
    done
    if [[ "$all_stopped" == "true" ]]; then break; fi
    sleep 2
    waited=$((waited + 2))
  done
  for host in "${running[@]}"; do
    if domain_is_running "$host"; then
      log_warn "forcing off after ${STOP_TIMEOUT_SEC}s: $host"
      "$VIRSH_BIN" --connect "$VIRSH_URI" destroy "$host" >/dev/null 2>&1 || true
    fi
  done
  log_event "[STOP] scope complete: $(target_name)"
}

cmd_reboot() {
  local host
  local -a hosts=() stopped=()
  mapfile -t hosts < <(target_hosts)
  for host in "${hosts[@]}"; do
    if domain_is_running "$host"; then
      "$VIRSH_BIN" --connect "$VIRSH_URI" reboot "$host" >/dev/null
      log_event "[REBOOT] $host"
    else
      stopped+=("$host")
    fi
  done
  for host in "${stopped[@]}"; do
    rebase_overlay "$host" || return 1
  done
  cmd_start
}

cmd_reset() {
  local host target image
  local -a hosts=()
  local -A seen_images=()
  mapfile -t hosts < <(target_hosts)
  target="$(target_name)"
  confirm_destructive "reset of $target" || { log_info "reset aborted"; return 0; }

  # Preflight every base image and checksum before deleting an overlay. A
  # missing/renamed base must not leave the lab with unrecoverable guests.
  for host in "${hosts[@]}"; do
    image="$(master_image_path "$host")"
    [[ -n "${seen_images[$image]:-}" ]] && continue
    seen_images["$image"]=1
    require_base_image "$host" || return 1
    if [[ -r "$(master_checksum_file "$host")" ]]; then
      assert_master_unchanged "$host" || return 1
    else
      record_master_checksum "$host"
    fi
  done

  net_setup
  for host in "${hosts[@]}"; do
    if domain_exists "$host"; then
      if domain_is_running "$host"; then
        "$VIRSH_BIN" --connect "$VIRSH_URI" destroy "$host" >/dev/null 2>&1 || true
      fi
      # Keep the definition so the domain UUID (and therefore the sushy
      # allow-list) survives the reset; define_domain refreshes it below.
    fi
    rm -f "$STATE_DIR/nvram/${host}_VARS.fd"
    delete_overlay "$host"
    ensure_ssh_key "$host"
    ensure_overlay "$host"
    enable_cloud_init_in_overlay "$host"
    create_seed_iso "$host"
    define_domain "$host"
    "$VIRSH_BIN" --connect "$VIRSH_URI" start "$host" >/dev/null
    log_event "[RESET] $host recreated from $(master_image_path "$host")"
  done
  for host in "${hosts[@]}"; do assert_master_unchanged "$host" || return 1; done
  bmc_register "$target"
  bmc_start "$target"
  if sushy_running; then sushy_reload; fi
  cmd_provision
  cmd_smoke_check
}

cmd_destroy() {
  local host target
  local -a hosts=()
  mapfile -t hosts < <(target_hosts)
  target="$(target_name)"
  confirm_destructive "destroy of $target" || { log_info "destroy aborted"; return 0; }
  for host in "${hosts[@]}"; do
    if domain_exists "$host"; then
      if domain_is_running "$host"; then
        "$VIRSH_BIN" --connect "$VIRSH_URI" destroy "$host" >/dev/null 2>&1 || true
      fi
      "$VIRSH_BIN" --connect "$VIRSH_URI" undefine "$host" --nvram >/dev/null 2>&1 \
        || "$VIRSH_BIN" --connect "$VIRSH_URI" undefine "$host" >/dev/null 2>&1 || true
      log_info "domain removed: $host"
    fi
    delete_overlay "$host" || true
    rm -f "$STATE_DIR/nvram/${host}_VARS.fd" "$XML_DIR/${host}.xml"
    rm -rf "${SEED_DIR:?}/$host" "${STATE_DIR:?}/mnt-$host"
    rm -f "$KEY_DIR/${host}_rsa" "$KEY_DIR/${host}_rsa.pub"
    rm -f "$CONSOLE_DIR/$host.sock"
  done
  bmc_unregister "$target"
  if [[ -z "$HOST_FILTER" ]]; then
    oob_console_stop || true
    net_teardown
    rm -rf "${XML_DIR:?}" "${SEED_DIR:?}"
    rm -rf "${STATE_DIR:?}"/mnt-*
    sushy_cleanup
  elif sushy_running; then
    # Drop the destroyed host from the shared Redfish allow-list.
    sushy_reload
  fi
  log_event "[DESTROY] $target complete"
}

fabric_node_group() {
  local host=$1 x
  for x in ${FABRIC_MMR_NODES[@]+"${FABRIC_MMR_NODES[@]}"}; do [[ "$x" == "$host" ]] && { echo mmr; return; }; done
  for x in ${FABRIC_FW_NODES[@]+"${FABRIC_FW_NODES[@]}"}; do [[ "$x" == "$host" ]] && { echo fw; return; }; done
  for x in ${FABRIC_SPINE_NODES[@]+"${FABRIC_SPINE_NODES[@]}"}; do [[ "$x" == "$host" ]] && { echo spine; return; }; done
  for x in ${FABRIC_LEAF_NODES[@]+"${FABRIC_LEAF_NODES[@]}"}; do [[ "$x" == "$host" ]] && { echo leaf; return; }; done
  for x in ${FABRIC_SERVER_NODES[@]+"${FABRIC_SERVER_NODES[@]}"}; do [[ "$x" == "$host" ]] && { echo server; return; }; done
  # Host belongs to no fabric list (non-fabric profiles such as dc-fabric).
  # "none" keeps cmd_provision's leaf/server env blocks from firing with
  # unset FABRIC_* arrays - the old "server" fallback made provisioning
  # abort on ${FABRIC_LEAF_A_NODES[0]:?} for those hosts.
  echo none
}

fabric_asn_for_host() {
  case "$(fabric_node_group "$1")" in
    mmr) echo "${FABRIC_ASN_MMR:-}" ;;
    fw) echo "${FABRIC_ASN_FW:-}" ;;
    spine|leaf) echo "${FABRIC_ASN_FABRIC:-${FABRIC_ASN_EVPN:-}}" ;;
    *) echo "" ;;
  esac
}
fabric_peer_env() {
  # emits PEER_<HOST>_<NET>=ip and PEER_ASN_<HOST>=asn for all profile peers
  local rec peer_host peer_net key ip asn
  for rec in ${FABRIC_BGP_PEERS[$1]:-}; do
    peer_host="${rec%%:*}"; peer_net="${rec##*:}"
    ip="$(vm_net_ip "$peer_host" "$peer_net" 2>/dev/null || true)"
    asn="$(fabric_asn_for_host "$peer_host")"
    key="PEER_${peer_host}_${peer_net}"
    key="${key^^}"; key="${key//-/_}"
    printf '%s=%q ' "$key" "$ip"
    key="PEER_ASN_${peer_host}"
    key="${key^^}"; key="${key//-/_}"
    printf '%s=%q ' "$key" "$asn"
  done
}

cmd_provision() {
  local host script remote nets packages
  local -a hosts=()
  mapfile -t hosts < <(target_hosts)
  script="$PROFILES_DIR/$ACTIVE_PROFILE/provision.sh"
  if [[ ! -r "$script" ]]; then
    log_error "profile provision script missing: $script"
    return 1
  fi
  for host in "${hosts[@]}"; do
    wait_for_ssh "$host" "$PROVISION_WAIT_SEC"
    remote="/tmp/dc3-provision-${host}.sh"
    scp_to "$host" "$script" "$remote"
    # also copy guest helpers when present
    if [[ -r "$PROFILES_DIR/$ACTIVE_PROFILE/guest-fabric.sh" ]]; then
      scp_to "$host" "$PROFILES_DIR/$ACTIVE_PROFILE/guest-fabric.sh" "/tmp/dc3-guest-fabric-${host}.sh"
    fi
    if [[ -r "$PROFILES_DIR/$ACTIVE_PROFILE/path-health.sh" ]]; then
      scp_to "$host" "$PROFILES_DIR/$ACTIVE_PROFILE/path-health.sh" "/tmp/dc3-path-health-${host}.sh"
    fi

    nets="$(vm_nets_array "$host" | paste -sd, -)"
    packages="${PROFILE_PACKAGES[*]:-}"
    local transit_ip="" path_a_ip="" path_b_ip="" wan_ip=""
    vm_has_net "$host" transit 2>/dev/null && transit_ip="$(vm_net_ip "$host" transit 2>/dev/null || true)" || true
    vm_has_net "$host" path-a 2>/dev/null && path_a_ip="$(vm_net_ip "$host" path-a 2>/dev/null || true)" || true
    vm_has_net "$host" path-b 2>/dev/null && path_b_ip="$(vm_net_ip "$host" path-b 2>/dev/null || true)" || true
    vm_has_net "$host" wan 2>/dev/null && wan_ip="dhcp" || true

    local node_group path_side fabric_peers
    node_group="$(fabric_node_group "$host")"
    path_side="none"
    # derive path side by membership (no literal hostnames)
    local n
    for n in ${FABRIC_LEAF_A_NODES[@]+"${FABRIC_LEAF_A_NODES[@]}"} ${FABRIC_SPINE_NODES[@]+"${FABRIC_SPINE_NODES[0]:-}"}; do [[ "$n" == "$host" ]] && path_side="path-a"; done
    for n in ${FABRIC_LEAF_B_NODES[@]+"${FABRIC_LEAF_B_NODES[@]}"}; do
      [[ "$n" == "$host" ]] && path_side="path-b"
    done
    # spine-b heuristic only when profile declares two spines
    if [[ ${#FABRIC_SPINE_NODES[@]} -ge 2 && "$host" == "${FABRIC_SPINE_NODES[1]}" ]]; then path_side="path-b"; fi
    if [[ ${#FABRIC_SPINE_NODES[@]} -ge 1 && "$host" == "${FABRIC_SPINE_NODES[0]}" ]]; then path_side="path-a"; fi
    for n in ${FABRIC_LEAF_A_NODES[@]+"${FABRIC_LEAF_A_NODES[@]}"}; do [[ "$n" == "$host" ]] && path_side="path-a"; done
    for n in ${FABRIC_LEAF_B_NODES[@]+"${FABRIC_LEAF_B_NODES[@]}"}; do [[ "$n" == "$host" ]] && path_side="path-b"; done

    fabric_peers="${FABRIC_BGP_PEERS[$host]:-}"

    local local_vtep="" remote_vtep="" local_svi_a="" local_svi_b="" fabric_path_ip="" fabric_path_vip=""
    local server_ip_a="" server_ip_b="" server_gw_a="" server_gw_b=""
    local transit_iface="" path_a_iface="" path_b_iface="" oob_iface=""

    if [[ "$node_group" == "leaf" ]]; then
      local_vtep="${FABRIC_LEAF_VTEP[$host]:-}"
      local_svi_a="${FABRIC_LEAF_SVI_A[$host]:-}"
      local_svi_b="${FABRIC_LEAF_SVI_B[$host]:-}"
      if [[ "$path_side" == "path-a" ]]; then
        fabric_path_ip="$path_a_ip"; fabric_path_vip="${FW_VIP_PATH_A:-}"
        local other; other="${FABRIC_LEAF_B_NODES[0]:?FABRIC_LEAF_B_NODES required}"; remote_vtep="${FABRIC_LEAF_VTEP[$other]:-}"
      else
        fabric_path_ip="$path_b_ip"; fabric_path_vip="${FW_VIP_PATH_B:-}"
        local other; other="${FABRIC_LEAF_A_NODES[0]:?FABRIC_LEAF_A_NODES required}"; remote_vtep="${FABRIC_LEAF_VTEP[$other]:-}"
      fi
    fi
    if [[ "$node_group" == "server" ]]; then
      server_ip_a="${VM_SERVER_VLAN_IP_A[$host]:-}"
      server_ip_b="${VM_SERVER_VLAN_IP_B[$host]:-}"
      server_gw_a="${FABRIC_LEAF_SVI_A[${FABRIC_LEAF_A_NODES[0]:?FABRIC_LEAF_A_NODES required}]:-}"
      server_gw_b="${FABRIC_LEAF_SVI_B[${FABRIC_LEAF_B_NODES[0]:?FABRIC_LEAF_B_NODES required}]:-}"
    fi

    # derive guest interface names from VM_NETS index (ens3 = NIC0)
    local idx
    if idx="$(vm_net_index "$host" transit 2>/dev/null)"; then transit_iface="ens$((3+idx))"; fi
    if idx="$(vm_net_index "$host" path-a 2>/dev/null)"; then path_a_iface="ens$((3+idx))"; fi
    if idx="$(vm_net_index "$host" path-b 2>/dev/null)"; then path_b_iface="ens$((3+idx))"; fi
    if idx="$(vm_net_index "$host" oob 2>/dev/null)"; then oob_iface="ens$((3+idx))"; fi

    # peer IP env vars
    local peer_env=""
    peer_env="$(fabric_peer_env "$host")"

    log_info "provisioning $host (${VM_ROLE[$host]}, profile $ACTIVE_PROFILE)"
    # shellcheck disable=SC2086
    if ! ssh_run "$host" "sudo -n env HOST=$(shell_quote "$host") ROLE=$(shell_quote "${VM_ROLE[$host]}") IP=$(shell_quote "${VM_IP[$host]}") NETS=$(shell_quote "$nets") PROFILE=$(shell_quote "$ACTIVE_PROFILE") PROFILE_PACKAGES=$(shell_quote "$packages") TRANSIT_IP=$(shell_quote "$transit_ip") PATH_A_IP=$(shell_quote "$path_a_ip") PATH_B_IP=$(shell_quote "$path_b_ip") WAN_IP=$(shell_quote "$wan_ip") NODE_GROUP=$(shell_quote "$node_group") PATH_SIDE=$(shell_quote "$path_side") FABRIC_PEERS=$(shell_quote "$fabric_peers") FABRIC_ASN_MMR=$(shell_quote "${FABRIC_ASN_MMR:-}") FABRIC_ASN_FW=$(shell_quote "${FABRIC_ASN_FW:-}") FABRIC_ASN_FABRIC=$(shell_quote "${FABRIC_ASN_FABRIC:-}") FABRIC_ASN_EVPN=$(shell_quote "${FABRIC_ASN_EVPN:-}") FABRIC_VLAN_SERVER_A=$(shell_quote "${FABRIC_VLAN_SERVER_A:-}") FABRIC_VLAN_SERVER_B=$(shell_quote "${FABRIC_VLAN_SERVER_B:-}") FABRIC_VNI_SERVER_A=$(shell_quote "${FABRIC_VNI_SERVER_A:-}") FABRIC_VNI_SERVER_B=$(shell_quote "${FABRIC_VNI_SERVER_B:-}") FABRIC_SERVER_NET_A=$(shell_quote "${FABRIC_SERVER_NET_A:-}") FABRIC_SERVER_NET_B=$(shell_quote "${FABRIC_SERVER_NET_B:-}") FABRIC_SVI_BRIDGE_A=$(shell_quote "${FABRIC_SVI_BRIDGE_A:-}") FABRIC_SVI_BRIDGE_B=$(shell_quote "${FABRIC_SVI_BRIDGE_B:-}") FABRIC_VXLAN_IF_A=$(shell_quote "${FABRIC_VXLAN_IF_A:-}") FABRIC_VXLAN_IF_B=$(shell_quote "${FABRIC_VXLAN_IF_B:-}") FABRIC_VTEP_IF=$(shell_quote "${FABRIC_VTEP_IF:-}") FABRIC_VXLAN_MTU=$(shell_quote "${FABRIC_VXLAN_MTU:-}") FABRIC_VXLAN_PORT=$(shell_quote "${FABRIC_VXLAN_PORT:-}") FABRIC_VTEP_NET_A=$(shell_quote "${FABRIC_VTEP_NET_A:-}") FABRIC_VTEP_NET_B=$(shell_quote "${FABRIC_VTEP_NET_B:-}") FABRIC_LEGACY_OVS_BRIDGE=$(shell_quote "${FABRIC_LEGACY_OVS_BRIDGE:-}") FABRIC_LOCAL_VTEP=$(shell_quote "$local_vtep") FABRIC_REMOTE_VTEP=$(shell_quote "$remote_vtep") FABRIC_LOCAL_SVI_A=$(shell_quote "$local_svi_a") FABRIC_LOCAL_SVI_B=$(shell_quote "$local_svi_b") FABRIC_PATH_IP=$(shell_quote "$fabric_path_ip") FABRIC_PATH_VIP=$(shell_quote "$fabric_path_vip") FABRIC_SERVER_IP_A=$(shell_quote "$server_ip_a") FABRIC_SERVER_IP_B=$(shell_quote "$server_ip_b") FABRIC_SERVER_GW_A=$(shell_quote "$server_gw_a") FABRIC_SERVER_GW_B=$(shell_quote "$server_gw_b") FABRIC_SERVER_DEFAULT_METRIC_A=$(shell_quote "${FABRIC_SERVER_DEFAULT_METRIC_A:-}") FABRIC_SERVER_DEFAULT_METRIC_B=$(shell_quote "${FABRIC_SERVER_DEFAULT_METRIC_B:-}") FABRIC_OOB_DEFAULT_METRIC=$(shell_quote "${FABRIC_OOB_DEFAULT_METRIC:-}") FABRIC_SERVER_HEALTH_POLL_SEC=$(shell_quote "${FABRIC_SERVER_HEALTH_POLL_SEC:-}") FABRIC_SERVER_HEALTH_FAILS=$(shell_quote "${FABRIC_SERVER_HEALTH_FAILS:-}") FABRIC_SERVER_HEALTH_RECOVERS=$(shell_quote "${FABRIC_SERVER_HEALTH_RECOVERS:-}") FW_VIP_PATH_A=$(shell_quote "${FW_VIP_PATH_A:-}") FW_VIP_PATH_B=$(shell_quote "${FW_VIP_PATH_B:-}") FW_VRRP_TRANSIT_VIP=$(shell_quote "${FW_VRRP_TRANSIT_VIP:-}") FW_VRRP_ID_TRANSIT=$(shell_quote "${FW_VRRP_ID_TRANSIT:-}") FW_VRRP_ID_PATH_A=$(shell_quote "${FW_VRRP_ID_PATH_A:-}") FW_VRRP_ID_PATH_B=$(shell_quote "${FW_VRRP_ID_PATH_B:-}") FW_VRRP_AUTH=$(shell_quote "${FW_VRRP_AUTH:-}") FW_VRRP_PRIORITY_MASTER=$(shell_quote "${FW_VRRP_PRIORITY_MASTER:-}") FW_VRRP_PRIORITY_BACKUP=$(shell_quote "${FW_VRRP_PRIORITY_BACKUP:-}") FABRIC_FW_PRIMARY=$(shell_quote "${FABRIC_FW_PRIMARY:-}") FABRIC_FW_SECONDARY=$(shell_quote "${FABRIC_FW_SECONDARY:-}") TRANSIT_IFACE=$(shell_quote "$transit_iface") PATH_A_IFACE=$(shell_quote "$path_a_iface") PATH_B_IFACE=$(shell_quote "$path_b_iface") OOB_IFACE=$(shell_quote "$oob_iface") DC3_FABRIC_HELPER_SRC=$(shell_quote "/tmp/dc3-guest-fabric-${host}.sh") DC3_PATH_HEALTH_SRC=$(shell_quote "/tmp/dc3-path-health-${host}.sh") $peer_env bash $(shell_quote "$remote")"; then
      log_error "provisioning failed on $host"
      ssh_run "$host" "rm -f $(shell_quote "$remote") /tmp/dc3-guest-fabric-${host}.sh /tmp/dc3-path-health-${host}.sh" >/dev/null 2>&1 || true
      return 1
    fi
    ssh_run "$host" "rm -f $(shell_quote "$remote") /tmp/dc3-guest-fabric-${host}.sh /tmp/dc3-path-health-${host}.sh" >/dev/null 2>&1 || true
    log_success "provisioned $host"
  done
}

smoke_ssh_probe() {
  local host=$1 attempt=0 retries="${SMOKE_RETRIES:-1}" interval="${SMOKE_INTERVAL:-2}"
  is_uint "$retries" && (( retries > 0 )) || retries=1
  is_uint "$interval" || interval=2
  # Waiting for a booting guest is useful; waiting for a deliberately stopped
  # guest would make smoke-check needlessly slow.
  domain_is_running "$host" || { ssh_probe "$host"; return; }
  while (( attempt < retries )); do
    if ssh_probe "$host"; then return 0; fi
    attempt=$((attempt + 1))
    (( attempt < retries )) && sleep "$interval"
  done
  return 1
}

cmd_status() {
  local host
  printf '== VMs ==
'
  for host in $(target_hosts); do
    printf '%-14s %s
' "$host" "$(domain_state "$host" 2>/dev/null || echo unknown)"
  done
  printf '
== networks ==
'
  net_status || true
  printf '
== BMC ==
'
  bmc_status || true
  printf '
== OOB consoles ==
'
  oob_console_status || true
  if command -v nft >/dev/null 2>&1 && sudo -n nft list table inet "$NFT_FAULT_TABLE" >/dev/null 2>&1; then
    printf '
== fault table (%s) ==
' "$NFT_FAULT_TABLE"
    sudo -n nft list table inet "$NFT_FAULT_TABLE"
  fi
}

cmd_status_json() {
  command -v python3 >/dev/null 2>&1 || { log_error "status-json requires python3"; return 1; }
  python3 "$LAB_ROOT/lib/status_json.py" --root "$LAB_ROOT" --profile "$ACTIVE_PROFILE"
}

cmd_console() {
  local host=${1:-}
  [[ -n "$host" ]] || { log_error "console requires a host"; return 1; }
  vm_require "$host"
  local bind port
  bind="$(oob_console_bind_ip)"
  port="$(oob_console_port "$host")"
  log_info "connecting to $host OOB console at ${bind}:${port} (Ctrl-] then quit to exit)"
  if command -v telnet >/dev/null 2>&1; then
    exec telnet "$bind" "$port"
  elif command -v nc >/dev/null 2>&1; then
    exec nc "$bind" "$port"
  else
    exec socat -,rawer TCP:"$bind":"$port"
  fi
}

cmd_smoke_check() {
  local host role ip ssh_state systemd_state bmc_state profile_state
  local rc=0 failed_units health health_out health_rc
  local -a hosts=()
  mapfile -t hosts < <(target_hosts)

  # Columns: HOST | ROLE | OOB_IP | SSH | SYSTEMD | BMC | PROFILE
  printf '%-14s | %-8s | %-12s | %-5s | %-7s | %-5s | %-7s\n' \
    "HOST" "ROLE" "OOB_IP" "SSH" "SYSTEMD" "BMC" "PROFILE"
  printf '%s\n' "---------------------------------------------------------------------------------"

  for host in "${hosts[@]}"; do
    role="${VM_ROLE[$host]}"
    ip="${VM_IP[$host]}"
    ssh_state="FAIL"; systemd_state="FAIL"; bmc_state="FAIL"; profile_state="n/a"

    if smoke_ssh_probe "$host"; then
      ssh_state="OK"
      if failed_units="$(ssh_run "$host" 'systemctl --failed --no-legend' 2>/dev/null)"; then
        if [[ -z "${failed_units//[[:space:]]/}" ]]; then
          systemd_state="OK"
        else
          # Multi-NIC lab VMs may fail wait-online when non-essential links are down/slow;
          # treat it as non-fatal when it is the only failed unit.
          filtered_units="$(printf '%s\n' "$failed_units" | grep -v 'systemd-networkd-wait-online\.service' || true)"
          if [[ -z "${filtered_units//[[:space:]]/}" ]]; then
            log_warn "ignored non-fatal failed unit on $host: systemd-networkd-wait-online.service"
            systemd_state="OK"
          else
            log_warn "failed systemd units on $host: ${failed_units//$'\n'/, }"
          fi
        fi
      else
        log_warn "could not query systemd on $host"
      fi

      health="$PROFILES_DIR/$ACTIVE_PROFILE/health.sh"
      if [[ -r "$health" ]]; then
        profile_state="FAIL"
        health_rc=0
        # shellcheck disable=SC1090
        health_out="$( source "$health"; profile_health_check "$host" "$role" 2>&1 )" || health_rc=$?
        if [[ "$health_rc" -eq 0 ]]; then
          profile_state="OK"
        else
          log_warn "profile check failed on $host: ${health_out:-unknown}"
        fi
      else
        log_warn "profile health script not found: $health"
      fi
    else
      log_warn "SSH unreachable: $host (${VM_IP[$host]}); key $(ssh_key_path "$host" 2>/dev/null || true)"
    fi

    if bmc_check_host "$host"; then bmc_state="OK"; fi

    printf '%-14s | %-8s | %-12s | %-5s | %-7s | %-5s | %-7s\n' \
      "$host" "$role" "$ip" "$ssh_state" "$systemd_state" "$bmc_state" "$profile_state"

    if [[ "$ssh_state" != "OK" || "$systemd_state" != "OK" || "$bmc_state" != "OK" || "$profile_state" == "FAIL" ]]; then
      rc=1
    fi
  done

  if ping -c 1 -W 1 "$(net_gateway_ip oob)" >/dev/null 2>&1; then
    log_success "OOB gateway $(net_gateway_ip oob) reachable"
  else
    log_error "OOB gateway $(net_gateway_ip oob) unreachable"
    rc=1
  fi
  return "$rc"
}

case "$COMMAND" in
  build|start|stop|reboot|provision|net-reload|reset|destroy|build-image) lock_lab ;;
esac

case "$COMMAND" in
  doctor)      cmd_doctor ;;
  build)       cmd_build ;;
  start)       cmd_start ;;
  stop)        cmd_stop ;;
  reboot)      cmd_reboot ;;
  provision)   cmd_provision ;;
  smoke-check) cmd_smoke_check ;;
  status)      cmd_status ;;
  status-json) cmd_status_json ;;
  console)     cmd_console "${POSITIONAL[1]:-}" ;;
  build-image) cmd_build_image ;;
  net-reload)  net_reload ;;
  reset)       cmd_reset ;;
  destroy)     cmd_destroy ;;
  "")          usage ;;
  *)           log_error "unknown command: $COMMAND"; usage >&2; exit 1 ;;
esac
