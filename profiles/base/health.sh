#!/usr/bin/env bash
# Sourced by lab-manager.sh smoke-check. Must define profile_health_check.

profile_health_check() {
  local host=${1:?} role=${2:-}
  local identity
  identity="$(ssh_run "$host" 'cat /etc/dc3-lab/identity 2>/dev/null' || true)"
  if [[ "$identity" != *"host=$host"* ]]; then
    printf 'identity file missing or host mismatch on %s\n' "$host" >&2
    return 1
  fi
  if [[ -n "$role" && "$identity" != *"role=$role"* ]]; then
    printf 'identity role mismatch on %s (expected %s)\n' "$host" "$role" >&2
    return 1
  fi
  return 0
}
