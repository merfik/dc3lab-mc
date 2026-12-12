#!/usr/bin/env bash
set -euo pipefail

# qcow2 overlay management. The base image is immutable: only metadata-only
# rebases of disposable overlays are permitted.

# Resolve a VM image slot to a concrete path. Vendor drop-in slots are warned
# about (never fatal): when VM_IMAGE names a missing appliance and
# VM_IMAGE_FALLBACK[host] is set, the fallback is used.
image_path_for_name() {
  local image=$1
  case "$image" in
    */*) printf '%s/%s\n' "$LAB_ROOT" "$image" ;;
    *)   printf '%s/%s\n' "$IMAGES_DIR" "$image" ;;
  esac
}

image_slot_missing() {
  local host=${1:-} image path
  vm_require "$host"
  image="${VM_IMAGE[$host]}"
  path="$(image_path_for_name "$image")"
  [[ -r "$path" ]] || { printf '%s\n' "$path"; return 0; }
  return 1
}

declare -A _VENDOR_WARNED=()

master_image_path() {
  local host=${1:-} image path fallback
  if [[ -n "$host" ]]; then
    vm_require "$host"
    image="${VM_IMAGE[$host]}"
    path="$(image_path_for_name "$image")"
    if [[ ! -r "$path" && -n "${VM_IMAGE_FALLBACK[$host]:-}" ]]; then
      fallback="$(image_path_for_name "${VM_IMAGE_FALLBACK[$host]}")"
      if [[ -r "$fallback" ]]; then
        if [[ -z "${_VENDOR_WARNED[$host]:-}" ]]; then
          _VENDOR_WARNED[$host]=1
          log_warn "vendor image missing for $host: $path"
          log_warn "using fallback base: $fallback (drop the appliance into place and rebuild to switch)"
        fi
        printf '%s\n' "$fallback"
        return 0
      fi
    fi
    printf '%s\n' "$path"
    return 0
  fi
  image="${MASTER_IMAGE:-master/master.qcow2}"
  image_path_for_name "$image"
}

overlay_path() {
  local host=${1:-}
  vm_require "$host"
  printf '%s/%s.qcow2\n' "$OVERLAYS_DIR" "$host"
}

require_base_image() {
  local host=${1:-} master
  master="$(master_image_path "$host")"
  if [[ ! -r "$master" ]]; then
    log_error "base image missing or unreadable: $master"
    log_info "place the base qcow2 there (see README.md) or set VM_IMAGE_FALLBACK[$host] and retry"
    return 1
  fi
}

domain_state() {
  local host=${1:-}
  "$VIRSH_BIN" --connect "$VIRSH_URI" domstate "$host" 2>/dev/null || printf 'undefined\n'
}

domain_exists() {
  "$VIRSH_BIN" --connect "$VIRSH_URI" dominfo "$1" >/dev/null 2>&1
}

virsh_domain_uuid() {
  "$VIRSH_BIN" --connect "$VIRSH_URI" domuuid "$1"
}

domain_is_running() {
  local state
  state="$(domain_state "$1")"
  case "$state" in
    running|paused|"in shutdown"|pmsuspended) return 0 ;;
    *) return 1 ;;
  esac
}

master_checksum() {
  local image=$1
  sha256sum "$image" | awk '{print $1}'
}

master_checksum_file() {
  local host=${1:-} image
  image="$(master_image_path "$host")"
  printf '%s/checksums/%s.sha256\n' "$STATE_DIR" "$(basename "$image")"
}

record_master_checksum() {
  local host=${1:-} image file
  image="$(master_image_path "$host")"
  file="$(master_checksum_file "$host")"
  mkdir -p "$(dirname "$file")"
  master_checksum "$image" > "$file"
}

assert_master_unchanged() {
  local host=${1:-} image file expected actual cache cache_mtime img_mtime
  image="$(master_image_path "$host")"
  file="$(master_checksum_file "$host")"
  cache="${file}.cached"
  if [[ -r "$cache" && -r "$file" ]]; then
    cache_mtime="$(stat -c %Y "$cache" 2>/dev/null || echo 0)"
    img_mtime="$(stat -c %Y "$image" 2>/dev/null || echo 0)"
    if (( cache_mtime >= img_mtime )); then
      expected="$(cat "$cache")"
      actual="$(cat "$file")"
      [[ "$expected" == "$actual" ]] || { log_error "base image changed"; return 1; }
      return 0
    fi
  fi
  if [[ ! -r "$file" ]]; then
    log_warn "no recorded checksum for $image; recording now"
    record_master_checksum "$host"
    mkdir -p "$(dirname "$cache")" 2>/dev/null || true
    cp "$file" "$cache" 2>/dev/null || log_debug "could not create checksum cache (permission denied)"
    return 0
  fi
  expected="$(cat "$file")"
  actual="$(master_checksum "$image")"
  if [[ "$expected" != "$actual" ]]; then
    log_error "base image changed: $image"
    log_error "expected sha256=$expected actual sha256=$actual"
    return 1
  fi
  log_success "base image unchanged: $(basename "$image")"
  mkdir -p "$(dirname "$cache")" 2>/dev/null || true
  cp "$file" "$cache" 2>/dev/null || log_debug "could not create checksum cache (permission denied)"
}

verify_master_immutable() { assert_master_unchanged "$@"; }

create_overlay() {
  local host=${1:-} overlay master backing
  overlay="$(overlay_path "$host")"
  master="$(master_image_path "$host")"
  require_base_image "$host" || return 1
  if [[ -e "$overlay" ]]; then
    log_error "overlay already exists: $overlay (use reset to recreate)"
    return 1
  fi
  mkdir -p "$OVERLAYS_DIR"
  backing="$(realpath --relative-to="$OVERLAYS_DIR" "$master")"
  qemu-img create -f qcow2 -F qcow2 -b "$backing" "$overlay" "$VM_DISK_SIZE" >/dev/null
  grant_libvirt_qemu_access "$overlay" rw-
  log_event "[QCOW2] created $overlay backing=$backing size=$VM_DISK_SIZE"
}

rebase_overlay() {
  local host=${1:-} overlay master backing
  overlay="$(overlay_path "$host")"
  master="$(master_image_path "$host")"
  require_base_image "$host" || return 1
  if [[ ! -f "$overlay" ]]; then
    log_error "overlay does not exist: $overlay"
    return 1
  fi
  if domain_is_running "$host"; then
    log_error "cannot rebase a running overlay: $host"
    return 1
  fi
  if [[ "$(realpath "$overlay")" == "$(realpath "$master")" ]]; then
    log_error "refusing to rebase the base image"
    return 1
  fi
  backing="$(realpath --relative-to="$OVERLAYS_DIR" "$master")"
  qemu-img rebase -u -f qcow2 -F qcow2 -b "$backing" "$overlay"
  log_event "[QCOW2] rebased $overlay -> $backing (metadata only)"
}

ensure_overlay() {
  local host=${1:-} overlay
  overlay="$(overlay_path "$host")"
  if [[ -f "$overlay" ]]; then
    rebase_overlay "$host"
  else
    create_overlay "$host"
  fi
}

delete_overlay() {
  local host=${1:-} overlay master
  overlay="$(overlay_path "$host")"
  master="$(master_image_path "$host")"
  case "$overlay" in
    "$OVERLAYS_DIR"/*.qcow2) ;;
    *) log_error "refusing to delete unsafe overlay path: $overlay"; return 1 ;;
  esac
  if [[ "$(realpath -m "$overlay")" == "$(realpath -m "$master")" ]]; then
    log_error "refusing to delete the base image"
    return 1
  fi
  rm -f -- "$overlay"
  log_event "[QCOW2] deleted $overlay"
}

overlay_backing() {
  local overlay
  overlay="$(overlay_path "$1")"
  qemu-img info "$overlay" | sed -n 's/^backing file: //p'
}

overlay_check() {
  local host=${1:-} overlay expected actual
  overlay="$(overlay_path "$host")"
  [[ -f "$overlay" ]] || { log_error "overlay missing: $overlay"; return 1; }
  qemu-img check "$overlay" >/dev/null
  expected="$(realpath --relative-to="$OVERLAYS_DIR" "$(master_image_path "$host")")"
  actual="$(overlay_backing "$host")"
  if [[ "$actual" != "$expected" ]]; then
    log_error "backing mismatch for $host: expected '$expected', got '$actual'"
    return 1
  fi
  log_success "overlay $host OK (backing $actual)"
}

list_overlays() {
  find "$OVERLAYS_DIR" -maxdepth 1 -type f -name '*.qcow2' -printf '%f\n' 2>/dev/null | sort
}

# Helper: connect NBD, mount partition, run callback, cleanup. The callback
# receives the mount point as its only argument. Cleanup runs inline on both
# the success and failure paths while the function frame (and its locals) is
# still alive; the EXIT trap is only a safety net for hard exits mid-flight.
with_nbd_mount() {
  local overlay=$1 callback=$2
  local nbd="" mnt connected=0 mounted=0 cleaned=0 rc=0
  mnt="$STATE_DIR/mnt-$(basename "$overlay")"
  require_cmd qemu-nbd || return 1

  # shellcheck disable=SC2329  # invoked via trap or inline below
  cleanup_nbd() {
    (( cleaned == 1 )) && return 0
    cleaned=1
    if [[ "$mounted" -eq 1 ]]; then run_root umount "$mnt" 2>/dev/null || true; fi
    if [[ "$connected" -eq 1 ]]; then run_root qemu-nbd --disconnect "$nbd" >/dev/null 2>&1 || true; fi
    run_root rmdir "$mnt" 2>/dev/null || true
  }
  trap 'cleanup_nbd' EXIT INT TERM

  if [[ ! -e /dev/nbd0 ]]; then
    run_root modprobe nbd max_part=16 2>/dev/null || true
  fi
  for n in /dev/nbd{0..15}; do
    [[ -e "$n" ]] || continue
    if [[ ! -e "/sys/block/$(basename "$n")/pid" ]]; then nbd=$n; break; fi
  done
  if [[ -z "$nbd" ]]; then
    log_error "no free nbd device for overlay preparation"
    trap - EXIT INT TERM
    return 1
  fi

  run_root qemu-nbd --connect="$nbd" "$overlay"
  connected=1
  for _ in {1..30}; do
    if [[ -b "${nbd}p1" ]]; then break; fi
    sleep 0.5
  done
  if [[ ! -b "${nbd}p1" ]]; then
    log_error "root partition not detected on $nbd"
    trap - EXIT INT TERM
    cleanup_nbd
    return 1
  fi
  run_root mkdir -p "$mnt"
  run_root mount "${nbd}p1" "$mnt"
  mounted=1
  "$callback" "$mnt" || rc=$?
  trap - EXIT INT TERM
  cleanup_nbd
  return "$rc"
}

# Enable cloud-init in a stopped overlay (never in the base image). The Debian
# cloud image ships cloud-init.target.wants units but may not pull the target
# into multi-user.target, so cloud-init never runs. Also pin NoCloud.
enable_cloud_init_in_path() {
  local overlay=$1 mnt
  [[ -f "$overlay" ]] || { log_error "overlay missing: $overlay"; return 1; }

  # shellcheck disable=SC2329  # invoked by with_nbd_mount
  _enable_cloud_init_callback() {
    local mnt=$1
    run_root mkdir -p "$mnt/etc/cloud/cloud.cfg.d" \
      "$mnt/etc/systemd/system/multi-user.target.wants" \
      "$mnt/etc/systemd/system/systemd-networkd-wait-online.service.d"
    printf 'datasource_list: [ NoCloud, None ]\n' \
      | run_root tee "$mnt/etc/cloud/cloud.cfg.d/99-dc3-lab.cfg" >/dev/null
    printf '[Service]\nExecStart=\nExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --timeout=5s\n' \
      | run_root tee "$mnt/etc/systemd/system/systemd-networkd-wait-online.service.d/zz-dc3-lab-any.conf" >/dev/null
    run_root ln -sfn /usr/lib/systemd/system/cloud-init.target \
      "$mnt/etc/systemd/system/multi-user.target.wants/cloud-init.target"
    run_root sync
  }
  with_nbd_mount "$overlay" _enable_cloud_init_callback
}

enable_cloud_init_in_overlay() {
  local host=${1:-}
  vm_require "$host"
  local overlay
  overlay="$(overlay_path "$host")"
  if domain_is_running "$host"; then
    log_error "cannot modify a running overlay: $host"
    return 1
  fi
  enable_cloud_init_in_path "$overlay"
  log_event "[QCOW2] cloud-init enabled in overlay: $host"
}

# Run a command inside an offline overlay root filesystem via NBD + chroot.
# Used to bake base images without booting a guest. The callback command runs
# with /proc, /sys, /dev bound and the host resolver copied in.
chroot_run() {
  local overlay=$1 cmd=$2
  [[ -f "$overlay" ]] || { log_error "overlay missing: $overlay"; return 1; }

  # shellcheck disable=SC2329  # invoked by with_nbd_mount
  _chroot_callback() {
    local mnt=$1
    local policy="$mnt/usr/sbin/policy-rc.d"
    run_root mount --bind /proc "$mnt/proc"
    run_root mount --bind /sys "$mnt/sys"
    run_root mount --bind /dev "$mnt/dev"
    printf '%s\n' "exit 101" | run_root tee "$policy" >/dev/null
    # The image ships /etc/resolv.conf as a symlink into the volatile /run
    # tree, which is empty offline; replace it with a real file.
    run_root rm -f "$mnt/etc/resolv.conf"
    if [[ -r /etc/resolv.conf ]]; then
      cat /etc/resolv.conf | run_root tee "$mnt/etc/resolv.conf" >/dev/null
    fi
    local rc=0
    run_root chroot "$mnt" /usr/bin/env -i \
      HOME=/root TERM="${TERM:-dumb}" \
      PATH=/usr/sbin:/usr/bin:/sbin:/bin \
      DEBIAN_FRONTEND=noninteractive \
      bash -eo pipefail -c "$cmd" || rc=$?
    run_root rm -f "$policy"
    run_root umount "$mnt/dev" 2>/dev/null || true
    run_root umount "$mnt/sys" 2>/dev/null || true
    run_root umount "$mnt/proc" 2>/dev/null || true
    return "$rc"
  }
  local rc=0
  with_nbd_mount "$overlay" _chroot_callback || rc=$?
  return "$rc"
}

# Configure cloud-init inside an offline root filesystem (bake step).
cloud_init_configure_cmd() {
  cat <<'CMD'
mkdir -p /etc/cloud/cloud.cfg.d /etc/systemd/system/multi-user.target.wants
mkdir -p /etc/systemd/system/systemd-networkd-wait-online.service.d
printf 'datasource_list: [ NoCloud, None ]\n' > /etc/cloud/cloud.cfg.d/99-dc3-lab.cfg
printf '[Service]\nExecStart=\nExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --timeout=5s\n' > /etc/systemd/system/systemd-networkd-wait-online.service.d/zz-dc3-lab-any.conf
systemctl enable cloud-init-local.service cloud-init.service cloud-config.service cloud-final.service >/dev/null 2>&1 || true
ln -sfn /usr/lib/systemd/system/cloud-init.target /etc/systemd/system/multi-user.target.wants/cloud-init.target
CMD
}

