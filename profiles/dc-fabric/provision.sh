#!/usr/bin/env bash
# Executed inside each guest by: sudo -n env HOST=... ROLE=... ... bash provision.sh
set -euo pipefail

: "${HOST:?HOST is required}"
: "${ROLE:?ROLE is required}"
: "${IP:?IP is required}"
: "${PROFILE:?PROFILE is required}"

export DEBIAN_FRONTEND=noninteractive
log() { printf '[provision:%s:%s] %s\n' "$PROFILE" "$HOST" "$*"; }

install_if_available() {
  local pkg
  for pkg in "$@"; do
    [[ -n "$pkg" ]] || continue
    if ! apt-cache show "$pkg" >/dev/null 2>&1; then
      log "package not available, skipping: $pkg"
      continue
    fi
    if dpkg -s "$pkg" >/dev/null 2>&1; then
      continue
    fi
    log "installing $pkg"
    apt-get install -y --no-install-recommends "$pkg"
  done
}

enable_if_present() {
  local unit=$1
  if systemctl cat "$unit" >/dev/null 2>&1; then
    systemctl enable --now "$unit" || log "could not enable $unit"
  fi
}

apt-get update -qq || log "apt-get update failed (offline?)"
if [[ -n "${PROFILE_PACKAGES:-}" ]]; then
  read -r -a _packages <<< "$PROFILE_PACKAGES"
  install_if_available "${_packages[@]}"
fi

mkdir -p /etc/dc-lab /srv/dc-storage

case "$ROLE" in
  gateway)
    install_if_available frr
    printf 'net.ipv4.ip_forward=1\n' > /etc/sysctl.d/90-dc-lab.conf
    sysctl -q -p /etc/sysctl.d/90-dc-lab.conf
    if [[ -f /etc/frr/daemons ]]; then
      sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons
      enable_if_present frr
    fi
    ;;
  ctrl-primary|ctrl-replica)
    install_if_available keepalived etcd-server
    # keepalived needs a runnable instance block or it idles forever without
    # signalling readiness ("has no configuration to run"). Give it one
    # BACKUP vrrp_instance on the fabric NIC (ens4 = second NIC per the seed
    # config, VIP in the profile's fabric subnet) so the daemon stays
    # active as a placeholder HA service without claiming the VIP.
    mkdir -p /etc/keepalived
    if ! grep -q '^vrrp_instance' /etc/keepalived/keepalived.conf 2>/dev/null; then
      _ka_priority=100
      [[ "$ROLE" == "ctrl-primary" ]] && _ka_priority=110
      {
        printf 'global_defs {\n    router_id %s\n}\n' "$HOST"
        printf 'vrrp_instance VI_DC {\n'
        printf '    state BACKUP\n'
        printf '    interface ens4\n'
        printf '    virtual_router_id 51\n'
        printf '    priority %s\n' "$_ka_priority"
        printf '    advert_int 1\n'
        printf '    authentication {\n        auth_type PASS\n        auth_pass dc-lab\n    }\n'
        printf '    virtual_ipaddress {\n        10.15.0.250/24\n    }\n'
        printf '}\n'
      } > /etc/keepalived/keepalived.conf
    fi
    enable_if_present keepalived
    enable_if_present etcd
    ;;
  compute)
    install_if_available podman qemu-system-x86
    enable_if_present podman
    ;;
  storage)
    install_if_available nfs-kernel-server lvm2
    enable_if_present nfs-server
    ;;
  *)
    log "unknown role $ROLE"
    ;;
esac

install_if_available prometheus-node-exporter
enable_if_present prometheus-node-exporter

{
  printf 'host=%s\n' "$HOST"
  printf 'role=%s\n' "$ROLE"
  printf 'ip=%s\n' "$IP"
  printf 'nets=%s\n' "${NETS:-}"
  printf 'profile=%s\n' "$PROFILE"
} > /etc/dc-lab/identity
printf 'fabric=%s\n' "${NETS:-}" > /etc/dc-lab/role.env
printf 'role=%s\n' "$ROLE" >> /etc/dc-lab/role.env

log "dc-fabric provisioning complete"
