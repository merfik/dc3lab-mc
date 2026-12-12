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
{
  printf 'host=%s\n' "$HOST"
  printf 'role=%s\n' "$ROLE"
  printf 'ip=%s\n' "$IP"
  printf 'nets=%s\n' "${NETS:-}"
  printf 'profile=%s\n' "$PROFILE"
} > /etc/dc3-lab/identity

log "base provisioning complete"
