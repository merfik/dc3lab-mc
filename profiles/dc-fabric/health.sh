#!/usr/bin/env bash
# Sourced by lab-manager.sh smoke-check. Must define profile_health_check.

profile_health_check() {
  local host=${1:?} role=${2:-}
  local identity rc=0
  identity="$(ssh_run "$host" 'cat /etc/dc-lab/identity 2>/dev/null' || true)"
  if [[ "$identity" != *"host=$host"* ]]; then
    printf 'identity file missing or host mismatch on %s\n' "$host" >&2
    return 1
  fi
  if [[ -n "$role" && "$identity" != *"role=$role"* ]]; then
    printf 'identity role mismatch on %s (expected %s)\n' "$host" "$role" >&2
    return 1
  fi

  case "$role" in
    gateway)
      # shellcheck disable=SC2016  # expanded on the guest, not the host
      ssh_run "$host" 'test "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" = "1"' || rc=1
      # shellcheck disable=SC2016
      ssh_run "$host" 'if command -v vtysh >/dev/null 2>&1; then systemctl is-active --quiet frr; fi' || rc=1
      ;;
    ctrl-primary|ctrl-replica)
      # shellcheck disable=SC2016
      ssh_run "$host" 'if command -v etcd >/dev/null 2>&1; then systemctl is-active --quiet etcd; fi' || rc=1
      # shellcheck disable=SC2016
      ssh_run "$host" 'if systemctl cat keepalived >/dev/null 2>&1; then systemctl is-active --quiet keepalived; fi' || rc=1
      ;;
    compute)
      # shellcheck disable=SC2016
      ssh_run "$host" 'if command -v podman >/dev/null 2>&1; then command -v podman >/dev/null; fi' || rc=1
      ;;
    storage)
      # shellcheck disable=SC2016
      ssh_run "$host" 'test -d /srv/dc-storage' || rc=1
      # shellcheck disable=SC2016
      ssh_run "$host" 'if systemctl cat nfs-server >/dev/null 2>&1; then systemctl is-active --quiet nfs-server; fi' || rc=1
      ;;
    *)
      printf 'unknown role for health check: %s\n' "$role" >&2
      return 1 ;;
  esac

  # shellcheck disable=SC2016
  ssh_run "$host" 'if systemctl cat prometheus-node-exporter >/dev/null 2>&1; then systemctl is-active --quiet prometheus-node-exporter; fi' || rc=1
  if [[ "$rc" -ne 0 ]]; then
    printf 'dc-fabric service assertion failed on %s (%s)\n' "$host" "$role" >&2
  fi
  return "$rc"
}
