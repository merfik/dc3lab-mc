#!/usr/bin/env bash
set -euo pipefail

# Host-side OOB console shim. Each guest serial unix socket is exposed as a
# TCP endpoint on the OOB bridge IP so consoles survive Path A/B failures.

oob_console_port() {
  local host=${1:-}
  vm_require "$host"
  printf '%s\n' "$(( OOB_CONSOLE_BASE_PORT + ${VM_INDEX[$host]} ))"
}

oob_console_bind_ip() {
  case "${OOB_CONSOLE_BIND:-auto}" in
    auto|"") net_gateway_ip oob ;;
    *) printf '%s\n' "$OOB_CONSOLE_BIND" ;;
  esac
}

oob_pid_dir() { printf '%s/oob-console\n' "$STATE_DIR"; }
oob_pid_file() { printf '%s/%s.pid\n' "$(oob_pid_dir)" "$1"; }

oob_console_start() {
  local host bind port sock pidf pid
  require_cmd socat
  bind="$(oob_console_bind_ip)"
  mkdir -p "$(oob_pid_dir)" "$LOG_DIR" "$CONSOLE_DIR"
  for host in "${VM_LIST[@]}"; do
    port="$(oob_console_port "$host")"
    sock="$CONSOLE_DIR/$host.sock"
    pidf="$(oob_pid_file "$host")"
    if [[ -f "$pidf" ]]; then
      pid="$(cat "$pidf" 2>/dev/null || true)"
      if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
        continue
      fi
      rm -f "$pidf"
    fi
    # Bridge TCP clients to the VM's unix serial socket. retry/forever handles
    # VM restarts; fork serves reconnects.
    nohup socat \
      TCP-LISTEN:"$port",bind="$bind",reuseaddr,fork \
      UNIX-CONNECT:"$sock",retry=5,interval=1 \
      >>"$LOG_DIR/oob-console-${host}.log" 2>&1 9>&- &
    printf '%s\n' "$!" > "$pidf"
  done
  log_success "OOB console shim started ($(oob_console_bind_ip):$OOB_CONSOLE_BASE_PORT+ via socat)"
}

oob_console_stop() {
  local host pidf pid
  [[ -d "$(oob_pid_dir)" ]] || return 0
  for host in "${VM_LIST[@]}"; do
    pidf="$(oob_pid_file "$host")"
    [[ -f "$pidf" ]] || continue
    pid="$(cat "$pidf" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
    rm -f "$pidf"
  done
}

oob_console_status() {
  local host pidf pid state
  printf '%-14s %-10s %-8s %s\n' "HOST" "PORT" "STATE" "SOCKET"
  for host in "${VM_LIST[@]}"; do
    pidf="$(oob_pid_file "$host")"
    state="down"
    if [[ -f "$pidf" ]]; then
      pid="$(cat "$pidf" 2>/dev/null || true)"
      if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then state="up"; else state="stale"; fi
    fi
    printf '%-14s %-10s %-8s %s\n' "$host" "$(oob_console_port "$host")" "$state" "$CONSOLE_DIR/$host.sock"
  done
}
