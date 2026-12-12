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
    apt-get install -y --no-install-recommends "$pkg" \
      || log "install failed for $pkg (offline?); continuing"
  done
}

enable_if_present() {
  local unit=$1
  if systemctl cat "$unit" >/dev/null 2>&1; then
    systemctl enable "$unit" >/dev/null 2>&1 || log "could not enable $unit"
    systemctl restart "$unit" >/dev/null 2>&1 || true
  else
    log "unit not present, skipping: $unit"
  fi
}

apt-get update -qq || log "apt-get update failed (offline?)"
if [[ -n "${PROFILE_PACKAGES:-}" ]]; then
  read -r -a _packages <<< "$PROFILE_PACKAGES"
  install_if_available "${_packages[@]}"
fi

if [[ "$(hostname)" != "$HOST" ]]; then
  hostnamectl set-hostname "$HOST" 2>/dev/null || printf '%s\n' "$HOST" > /etc/hostname
fi
if ! grep -qE "^[^#]*[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts; then
  printf '127.0.1.1 %s\n' "$HOST" >> /etc/hosts
fi

mkdir -p /etc/dc3-lab

case "$ROLE" in
  main|standby)
    # Data-plane nodes: FRR + Open vSwitch + LLDP are baked into master-net;
    # the firewall fallback node installs its stack from the repos.
    install_if_available frr frr-pythontools openvswitch-switch lldpd keepalived
    printf 'net.ipv4.ip_forward=1\n' > /etc/sysctl.d/90-dc3-lab.conf
    printf 'net.ipv6.conf.all.disable_ipv6=1\n' >> /etc/sysctl.d/90-dc3-lab.conf
    sysctl -q -p /etc/sysctl.d/90-dc3-lab.conf || true
    if [[ -f /etc/frr/daemons ]]; then
      sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons
      sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
      sed -i 's/^zebra=no/zebra=yes/' /etc/frr/daemons
    fi
    enable_if_present frr
    enable_if_present openvswitch-switch
    enable_if_present lldpd
    enable_if_present keepalived
    ;;
  node)
    install_if_available lldpd
    enable_if_present lldpd
    ;;
  *)
    log "unknown role $ROLE"
    ;;
esac

{
  printf 'host=%s\n' "$HOST"
  printf 'role=%s\n' "$ROLE"
  printf 'ip=%s\n' "$IP"
  printf 'nets=%s\n' "${NETS:-}"
  printf 'profile=%s\n' "$PROFILE"
} > /etc/dc3-lab/identity

log "tier3-dc provisioning complete"
