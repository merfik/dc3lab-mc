#!/usr/bin/env bash
set -euo pipefail

# Non-interactive SSH/SCP helpers using per-host keys.

SSH_OPTS=(
  -o BatchMode=yes
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o "ConnectTimeout=$SSH_CONNECT_TIMEOUT"
)
if [[ ${#SSH_EXTRA_OPTS[@]} -gt 0 ]]; then
  SSH_OPTS+=("${SSH_EXTRA_OPTS[@]}")
fi

ssh_key_path() {
  local host=${1:-}
  vm_require "$host"
  printf '%s/%s_rsa\n' "$KEY_DIR" "$host"
}

ensure_ssh_key() {
  local host=${1:-} key
  key="$(ssh_key_path "$host")"
  mkdir -p "$KEY_DIR"
  chmod 700 "$KEY_DIR" 2>/dev/null || true
  if [[ ! -f "$key" ]]; then
    if ! command -v ssh-keygen >/dev/null 2>&1; then log_error "required command not found: ssh-keygen"; return 127; fi
    ssh-keygen -t "$SSH_KEY_TYPE" -b "$SSH_KEY_BITS" -N "" -f "$key" \
      -C "${SSH_USER}@${host}" >/dev/null
    log_event "[SSH] generated keypair $key"
  fi
  if [[ ! -f "${key}.pub" ]]; then
    ssh-keygen -y -f "$key" > "${key}.pub"
  fi
  chmod 600 "$key"
  chmod 644 "${key}.pub"
}

ssh_probe() {
  local host=${1:-} ip key
  vm_require "$host"
  ip="${VM_IP[$host]}"
  key="$(ssh_key_path "$host")"
  [[ -r "$key" ]] || return 1
  ssh "${SSH_OPTS[@]}" -i "$key" "${SSH_USER}@${ip}" true </dev/null 2>/dev/null
}

ssh_run() {
  local host=${1:-} remote_command=${2:-} ip key
  vm_require "$host"
  ip="${VM_IP[$host]}"
  key="$(ssh_key_path "$host")"
  if ! command -v ssh >/dev/null 2>&1; then log_error "required command not found: ssh"; return 127; fi
  ssh "${SSH_OPTS[@]}" -i "$key" "${SSH_USER}@${ip}" "$remote_command"
}

scp_to() {
  local host=${1:-} source=${2:-} destination=${3:-} ip key
  vm_require "$host"
  ip="${VM_IP[$host]}"
  key="$(ssh_key_path "$host")"
  if ! command -v scp >/dev/null 2>&1; then log_error "required command not found: scp"; return 127; fi
  scp "${SSH_OPTS[@]}" -i "$key" -- "$source" "${SSH_USER}@${ip}:${destination}"
}

wait_for_ssh() {
  local host=${1:-} timeout=${2:-$BOOT_WAIT_SEC} waited=0
  vm_require "$host"
  while [[ "$waited" -lt "$timeout" ]]; do
    if ssh_probe "$host"; then
      log_success "SSH reachable: $host (${VM_IP[$host]})"
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  log_error "SSH did not become reachable: $host (${VM_IP[$host]}) after ${timeout}s"
  return 1
}
