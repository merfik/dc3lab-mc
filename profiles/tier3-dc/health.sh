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
  # Data-plane roles must have their baked stack active.
  case "$role" in
    main|standby)
      if ! ssh_run "$host" 'command -v vtysh >/dev/null 2>&1' >/dev/null 2>&1; then
        printf 'FRR tooling missing on %s\n' "$host" >&2
        return 1
      fi
      ;;
  esac
  return 0
}
