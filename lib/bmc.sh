#!/usr/bin/env bash
set -euo pipefail

# Dual out-of-band BMC abstraction: VirtualBMC/IPMI and sushy-emulator/Redfish.

bmc_password() {
  local pass=""
  if [[ -n "${BMC_PASS_FILE:-}" ]]; then
    if [[ ! -r "$BMC_PASS_FILE" ]]; then
      log_error "BMC_PASS_FILE is not readable: $BMC_PASS_FILE"
      return 1
    fi
    IFS= read -r pass < "$BMC_PASS_FILE" || true
  else
    pass="${BMC_PASS:-}"
  fi
  if [[ -z "$pass" ]]; then
    log_error "no BMC password configured (BMC_PASS or BMC_PASS_FILE)"
    return 1
  fi
  printf '%s\n' "$pass"
}

bmc_driver() {
  local host=${1:-} driver
  vm_require "$host"
  driver="${VM_BMC_DRIVER[$host]:-${BMC_DEFAULT_DRIVER:-both}}"
  case "$driver" in
    vbmc|sushy|both|virsh) printf '%s\n' "$driver" ;;
    *) log_error "invalid BMC driver for $host: $driver"; return 1 ;;
  esac
}

bmc_driver_list() {
  local host=${1:-} driver
  driver="$(bmc_driver "$host")"
  case "$driver" in
    both) printf 'vbmc\nsushy\n' ;;
    *) printf '%s\n' "$driver" ;;
  esac
}

bmc_primary_driver() {
  local host=${1:-} driver
  driver="$(bmc_driver "$host")"
  if [[ "$driver" == "both" ]]; then printf 'vbmc\n'; else printf '%s\n' "$driver"; fi
}

bmc_domain() {
  local host=${1:-}
  vm_require "$host"
  printf '%s\n' "$host"
}

bmc_targets() {
  local target=${1:-all}
  if [[ "$target" == "all" ]]; then
    printf '%s\n' "${VM_LIST[@]}"
  else
    vm_require "$target"
    printf '%s\n' "$target"
  fi
}

# ------------------------------- VirtualBMC ---------------------------------
# `vbmc show` prints a bordered table with lowercase property names.
vbmc_field() {
  local host=$1 field=$2
  vbmc show "$host" 2>/dev/null | awk -F'|' -v key="$field" '
    $2 ~ ("^[[:space:]]*" key "[[:space:]]*$") {
      v=$3; gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); print v; exit
    }'
}

vbmc_add() {
  local host=$1 domain port pass current other oport
  require_cmd vbmc
  domain="$(bmc_domain "$host")"
  port="${BMC_IPMI_PORT[$host]}"
  if vbmc show "$domain" >/dev/null 2>&1; then
    current="$(vbmc_field "$domain" port)"
    if [[ "$current" == "$port" ]]; then
      log_info "vbmc domain already registered: $domain (port $port)"
      return 0
    fi
    log_warn "vbmc $domain registered on port ${current:-?}, re-registering on $port"
    vbmc stop "$domain" >/dev/null 2>&1 || true
    vbmc delete "$domain" >/dev/null 2>&1 || true
  fi
  # Refuse to steal a port claimed by another vbmc entry (often a stale host
  # left over from a previous topology). Doctor reports the same conflict.
  while IFS=$'\t' read -r other oport; do
    if [[ "$other" != "$domain" && "$oport" == "$port" ]]; then
      log_error "vbmc port $port is already claimed by $other; remove it first: vbmc delete $other"
      return 1
    fi
  done < <(vbmc list 2>/dev/null | awk -F'|' '
    /^\|/ {
      d=$2; p=$5
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", d)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", p)
      if (d != "" && d != "Domain name") print d "\t" p
    }')
  if ! "$VIRSH_BIN" --connect "$VIRSH_URI" dominfo "$domain" >/dev/null 2>&1; then
    log_error "libvirt domain is not defined: $domain (run build first)"
    return 1
  fi
  pass="$(bmc_password)"
  vbmc add "$domain" \
    --username "$BMC_USER" \
    --password "$pass" \
    --port "$port" \
    --address "$BMC_IPMI_ADDRESS" \
    --libvirt-uri "$VIRSH_URI"
  unset pass
  log_event "[BMC] vbmc registered domain=$domain port=$port"
}

vbmc_delete() {
  local host=$1 domain
  domain="$(bmc_domain "$host")"
  if command -v vbmc >/dev/null 2>&1; then
    vbmc stop "$domain" >/dev/null 2>&1 || true
    vbmc delete "$domain" >/dev/null 2>&1 || true
  fi
}

vbmc_start() {
  local host=$1 domain
  require_cmd vbmc
  domain="$(bmc_domain "$host")"
  vbmc start "$domain"
}

vbmc_stop() {
  local host=$1 domain
  domain="$(bmc_domain "$host")"
  if command -v vbmc >/dev/null 2>&1; then vbmc stop "$domain" >/dev/null 2>&1 || true; fi
}

vbmc_status() {
  local host
  if ! command -v vbmc >/dev/null 2>&1; then log_warn "vbmc not installed"; return 0; fi
  printf '%-12s %-8s %-12s %s\n' "DOMAIN" "STATUS" "ADDRESS" "PORT"
  for host in "${VM_LIST[@]}"; do
    local status address port
    if ! vbmc show "$host" >/dev/null 2>&1; then
      printf '%-12s %-8s\n' "$host" "missing"
      continue
    fi
    status="$(vbmc_field "$host" status)"
    address="$(vbmc_field "$host" address)"
    port="$(vbmc_field "$host" port)"
    printf '%-12s %-8s %-12s %s\n' "$host" "${status:-?}" "${address:-?}" "${port:-?}"
  done
}

# --------------------------- sushy-emulator/Redfish -------------------------
sushy_pid_file() { printf '%s/sushy.pid\n' "$STATE_DIR"; }
sushy_conf_file() { printf '%s/sushy.conf\n' "$STATE_DIR"; }
sushy_auth_file() { printf '%s/sushy.htpasswd\n' "$STATE_DIR"; }

# Apache-style bcrypt auth file. The password is fed through stdin so it does
# not appear in `ps` output. Refuse to start an unauthenticated sushy when
# credentials were configured but bcrypt is unavailable.
render_sushy_auth() {
  local file pass hash
  file="$(sushy_auth_file)"
  pass="$(bmc_password)" || return 1
  if ! command -v python3 >/dev/null 2>&1; then
    log_error "python3 is required to render the sushy auth file"
    return 1
  fi
  hash="$(printf '%s' "$pass" | python3 -c '
import sys
import bcrypt
print(bcrypt.hashpw(sys.stdin.buffer.read(), bcrypt.gensalt()).decode())
' 2>/dev/null || true)"
  if [[ -z "$hash" ]]; then
    log_error "python3 bcrypt is required for sushy authentication"
    log_info "remediation: sudo apt-get install -y python3-bcrypt"
    return 1
  fi
  printf '%s:%s\n' "$BMC_USER" "$hash" > "$file"
  chmod 600 "$file"
  printf '%s\n' "$file"
}

# sushy matches SUSHY_EMULATOR_ALLOWED_INSTANCES against libvirt domain UUIDs
# for collections and against URL identifiers for redirects. Include both the
# stable UUID and the friendly domain name.
render_sushy_conf() {
  local host uuid auth_file instance_list=""
  local -a instances=()
  for host in "${VM_LIST[@]}"; do
    instances+=("\"${host}\"")
    uuid="$("$VIRSH_BIN" --connect "$VIRSH_URI" domuuid "$host" 2>/dev/null || true)"
    if [[ -n "$uuid" ]]; then instances+=("\"${uuid}\""); fi
  done
  if [[ ${#instances[@]} -gt 0 ]]; then
    printf -v instance_list '%s, ' "${instances[@]}"
    instance_list="${instance_list%, }"
  fi
  auth_file="$(render_sushy_auth)" || return 1
  render_template "$TEMPLATES_DIR/sushy.conf.tmpl" \
    "SUSHY_ADDRESS=$BMC_SUSHY_ADDRESS" \
    "SUSHY_PORT=$BMC_SUSHY_PORT" \
    "LIBVIRT_URI=$VIRSH_URI" \
    "STATE_DIR=$STATE_DIR" \
    "AUTH_FILE=$auth_file" \
    "ALLOWED_INSTANCES=$instance_list"
}

sushy_running() {
  local pid_file pid cmdline
  pid_file="$(sushy_pid_file)"
  [[ -f "$pid_file" ]] || return 1
  pid="$(cat "$pid_file" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] || { rm -f "$pid_file"; return 1; }
  kill -0 "$pid" 2>/dev/null || { rm -f "$pid_file"; return 1; }
  # sushy-emulator is commonly a Python console script: /proc/PID/exe points at
  # python, while argv[0]/script name lives in /proc/PID/cmdline.
  cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
  [[ "$cmdline" == *sushy-emulator* ]] || { rm -f "$pid_file"; return 1; }
}

sushy_start() {
  local conf pid_file log_file pid
  require_cmd sushy-emulator
  if sushy_running; then
    log_info "sushy-emulator already running (PID $(cat "$(sushy_pid_file)"))"
    return 0
  fi
  mkdir -p "$STATE_DIR" "$LOG_DIR"
  conf="$(sushy_conf_file)"
  pid_file="$(sushy_pid_file)"
  log_file="$LOG_DIR/sushy-emulator.log"
  render_sushy_conf > "$conf"
  chmod 600 "$conf"
  # Close the lab-manager flock descriptor so sushy does not inherit the lock.
  nohup sushy-emulator --config "$conf" >"$log_file" 2>&1 9>&- &
  pid=$!
  printf '%s\n' "$pid" > "$pid_file"
  sleep 2
  if ! kill -0 "$pid" 2>/dev/null; then
    log_error "sushy-emulator failed to start; see $log_file"
    tail -n 20 "$log_file" >&2 || true
    rm -f "$pid_file"
    return 1
  fi
  log_event "[BMC] sushy-emulator started pid=$pid endpoint=${BMC_SUSHY_SCHEME}://${BMC_SUSHY_ADDRESS}:${BMC_SUSHY_PORT}"
}

sushy_stop() {
  local pid_file pid waited=0 conf_cmdline
  pid_file="$(sushy_pid_file)"
  pid=""
  if sushy_running; then
    pid="$(cat "$pid_file" 2>/dev/null || true)"
  elif command -v ss >/dev/null 2>&1; then
    # Recover repo-owned orphan (listener on our port, no valid pidfile).
    pid="$(ss -ltnp 2>/dev/null | awk -v p=":${BMC_SUSHY_PORT}" '$4 ~ p { if (match($0,/pid=[0-9]+/)) { print substr($0,RSTART+4,RLENGTH-4); exit } }')"
  fi
  if [[ -n "$pid" && "$pid" =~ ^[0-9]+$ ]]; then
    if [[ ! -f "$pid_file" ]]; then
      conf_cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
      # Only kill an orphan when it references this repo-owned sushy config.
      if [[ "$conf_cmdline" != *"$(sushy_conf_file)"* ]]; then pid=""; fi
    fi
  fi
  if [[ -n "$pid" && "$pid" =~ ^[0-9]+$ ]]; then
    kill "$pid" 2>/dev/null || true
    while kill -0 "$pid" 2>/dev/null && [[ "$waited" -lt 10 ]]; do
      sleep 1; waited=$((waited + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null || true; fi
  fi
  rm -f "$pid_file"
  log_event "[BMC] sushy-emulator stopped"
}

sushy_status() {
  if sushy_running; then
    printf 'sushy-emulator: running (PID %s) %s://%s:%s\n' \
      "$(cat "$(sushy_pid_file)")" "$BMC_SUSHY_SCHEME" "$BMC_SUSHY_ADDRESS" "$BMC_SUSHY_PORT"
    return 0
  fi
  local pid=""
  if command -v ss >/dev/null 2>&1; then
    pid="$(ss -ltnp 2>/dev/null | awk -v p=":${BMC_SUSHY_PORT}" '$4 ~ p { if (match($0,/pid=[0-9]+/)) { print substr($0,RSTART+4,RLENGTH-4); exit } }')"
  fi
  if [[ -n "$pid" ]]; then
    printf 'sushy-emulator: running (PID %s, no pidfile) %s://%s:%s\n' \
      "$pid" "$BMC_SUSHY_SCHEME" "$BMC_SUSHY_ADDRESS" "$BMC_SUSHY_PORT"
    return 0
  fi
  printf 'sushy-emulator: stopped\n'
}

# Re-render the shared config (domain UUIDs/names and auth) and restart.
sushy_reload() {
  if sushy_running; then sushy_stop; fi
  sushy_start
}

sushy_cleanup() {
  sushy_stop
  rm -f "$(sushy_conf_file)" "$(sushy_auth_file)" "$(sushy_pid_file)"
}

# ------------------------------- IPMI ---------------------------------------
ipmi_run() {
  local host=$1
  shift
  local port pass
  require_cmd ipmitool
  port="${BMC_IPMI_PORT[$host]:-}"
  [[ -n "$port" ]] || { log_error "no IPMI port for $host"; return 1; }
  pass="$(bmc_password)"
  # -E reads IPMI_PASSWORD from the environment; the secret never appears in argv.
  IPMI_PASSWORD="$pass" ipmitool -I lanplus \
    -H "$BMC_IPMI_ADDRESS" -p "$port" -U "$BMC_USER" \
    -L "$BMC_PRIVILEGE" -E "$@"
}

# ------------------------------- Redfish ------------------------------------
# Prefer the libvirt UUID: sushy's alias redirect for domain names is a 307
# that older callers did not follow. Fall back to the name for undefined hosts.
redfish_system_id() {
  local host=$1 uuid
  if command -v "$VIRSH_BIN" >/dev/null 2>&1; then
    uuid="$("$VIRSH_BIN" --connect "$VIRSH_URI" domuuid "$host" 2>/dev/null || true)"
    if [[ -n "$uuid" ]]; then printf '%s\n' "$uuid"; return 0; fi
  fi
  printf '%s\n' "$host"
}

redfish_system_path() {
  printf '/redfish/v1/Systems/%s\n' "$(redfish_system_id "$1")"
}

redfish_request() {
  local host=$1 method=$2 path=$3 json=${4:-}
  local cred_file rc
  require_cmd curl
  cred_file="$(mktemp "${TMPDIR:-/tmp}/dc-redfish.XXXXXX")"
  chmod 600 "$cred_file"
  printf 'user = "%s:%s"\n' "$BMC_USER" "$(bmc_password)" > "$cred_file"

  local -a args=(
    --silent --show-error --insecure --location --fail-with-body
    --config "$cred_file"
    --connect-timeout 3 --max-time 10
    --request "$method"
    "${BMC_SUSHY_SCHEME}://${BMC_SUSHY_ADDRESS}:${BMC_SUSHY_PORT}${path}"
  )
  if [[ -n "$json" ]]; then
    args+=(--header 'Content-Type: application/json' --data "$json")
  fi
  set +e
  curl "${args[@]}"
  rc=$?
  set -e
  rm -f "$cred_file"
  return "$rc"
}

redfish_power_state() {
  local host=$1 body
  body="$(redfish_request "$host" GET "$(redfish_system_path "$host")")" || return 1
  if command -v jq >/dev/null 2>&1; then
    printf '%s\n' "$body" | jq -r '.PowerState // "Unknown"'
  else
    printf '%s\n' "$body" | sed -n 's/.*"PowerState"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p'
  fi
}

redfish_http_code() {
  local host=$1 path=$2 cred_file code
  require_cmd curl
  cred_file="$(mktemp "${TMPDIR:-/tmp}/dc-redfish.XXXXXX")"
  chmod 600 "$cred_file"
  printf 'user = "%s:%s"\n' "$BMC_USER" "$(bmc_password)" > "$cred_file"
  code="$(curl --silent --show-error --insecure --location --config "$cred_file" \
    --connect-timeout 3 --max-time 10 \
    --output /dev/null --write-out '%{http_code}' \
    "${BMC_SUSHY_SCHEME}://${BMC_SUSHY_ADDRESS}:${BMC_SUSHY_PORT}${path}" 2>/dev/null || true)"
  rm -f "$cred_file"
  printf '%s\n' "${code:-000}"
}

redfish_reset() {
  local host=$1 reset_type=$2
  redfish_request "$host" POST "$(redfish_system_path "$host")/Actions/ComputerSystem.Reset" \
    "{\"ResetType\":\"${reset_type}\"}" >/dev/null
  log_event "[BMC] Redfish $reset_type on $host"
}

redfish_boot_dev() {
  local host=$1 target=$2
  redfish_request "$host" PATCH "$(redfish_system_path "$host")" \
    "{\"Boot\":{\"BootSourceOverrideEnabled\":\"Once\",\"BootSourceOverrideTarget\":\"${target}\"}}" >/dev/null
  log_event "[BMC] Redfish next boot=$target on $host"
}

# ------------------------------- Power --------------------------------------
bmc_power_is() {
  local host=$1 wanted=$2 driver=$3 output
  case "$driver" in
    vbmc)
      output="$(ipmi_run "$host" chassis power status 2>/dev/null || true)"
      if [[ "$wanted" == "on" ]]; then grep -qi 'power is on' <<< "$output"
      else grep -qi 'power is off' <<< "$output"; fi ;;
    sushy)
      output="$(redfish_power_state "$host" 2>/dev/null || true)"
      if [[ "$wanted" == "on" ]]; then [[ "$output" == "On" ]]
      else [[ "$output" == "Off" ]]; fi ;;
    virsh)
      output="$("$VIRSH_BIN" --connect "$VIRSH_URI" domstate "$host" 2>/dev/null || true)"
      if [[ "$wanted" == "on" ]]; then [[ "$output" == "running" || "$output" == "paused" ]]
      else [[ "$output" == "shut off" ]]; fi ;;
    *) return 1 ;;
  esac
}

bmc_wait_power() {
  local host=$1 wanted=$2 driver=$3 waited=0
  while [[ "$waited" -lt "${BMC_WAIT_SEC:-30}" ]]; do
    if bmc_power_is "$host" "$wanted" "$driver"; then return 0; fi
    sleep "${BMC_WAIT_INTERVAL:-1}"
    waited=$((waited + ${BMC_WAIT_INTERVAL:-1}))
  done
  log_error "timeout waiting for $host power=$wanted via $driver"
  return 1
}

bmc_power_status() {
  local host=$1 driver
  local -a drivers=()
  mapfile -t drivers < <(bmc_driver_list "$host")
  for driver in "${drivers[@]}"; do
    case "$driver" in
      vbmc)  ipmi_run "$host" chassis power status ;;
      sushy) redfish_power_state "$host" ;;
      virsh) "$VIRSH_BIN" --connect "$VIRSH_URI" domstate "$host" ;;
    esac
  done
}

# Non-destructive BMC responsiveness check used by smoke-check. Succeeds only
# when every configured driver for the host answers.
bmc_check_host() {
  local host=$1 driver code state rc=0
  local -a drivers=()
  mapfile -t drivers < <(bmc_driver_list "$host")
  for driver in "${drivers[@]}"; do
    case "$driver" in
      vbmc)
        if ! ipmi_run "$host" chassis power status >/dev/null 2>&1; then rc=1; fi ;;
      sushy)
        code="$(redfish_http_code "$host" "$(redfish_system_path "$host")")"
        if [[ "$code" != "200" ]]; then
          rc=1
        else
          state="$(redfish_power_state "$host" 2>/dev/null || true)"
          case "$state" in On|Off) ;; *) rc=1 ;; esac
        fi ;;
      virsh)
        if ! "$VIRSH_BIN" --connect "$VIRSH_URI" domstate "$host" >/dev/null 2>&1; then rc=1; fi ;;
    esac
  done
  return "$rc"
}

bmc_power_off() {
  local host=$1 driver=${2:-}
  driver="${driver:-$(bmc_primary_driver "$host")}"
  case "$driver" in
    vbmc)  ipmi_run "$host" chassis power off ;;
    sushy) redfish_reset "$host" ForceOff ;;
    virsh) "$VIRSH_BIN" --connect "$VIRSH_URI" destroy "$host" >/dev/null 2>&1 || true ;;
    *) log_error "unsupported power driver: $driver"; return 1 ;;
  esac
  bmc_wait_power "$host" off "$driver"
  log_event "[BMC] hard power OFF $host via $driver"
}

bmc_power_on() {
  local host=$1 driver=${2:-}
  driver="${driver:-$(bmc_primary_driver "$host")}"
  case "$driver" in
    vbmc)  ipmi_run "$host" chassis power on ;;
    sushy) redfish_reset "$host" On ;;
    virsh) "$VIRSH_BIN" --connect "$VIRSH_URI" start "$host" ;;
    *) log_error "unsupported power driver: $driver"; return 1 ;;
  esac
  bmc_wait_power "$host" on "$driver"
  log_event "[BMC] power ON $host via $driver"
}

bmc_power_reset() {
  local host=$1 driver=${2:-}
  driver="${driver:-$(bmc_primary_driver "$host")}"
  case "$driver" in
    vbmc)  ipmi_run "$host" chassis power reset ;;
    sushy) redfish_reset "$host" ForceRestart ;;
    virsh) "$VIRSH_BIN" --connect "$VIRSH_URI" reset "$host" ;;
    *) log_error "unsupported power driver: $driver"; return 1 ;;
  esac
  log_event "[BMC] hard RESET $host via $driver"
}

bmc_power_cycle() {
  local host=$1 driver=${2:-}
  driver="${driver:-$(bmc_primary_driver "$host")}"
  case "$driver" in
    vbmc)  ipmi_run "$host" chassis power cycle ;;
    sushy) redfish_reset "$host" PowerCycle ;;
    virsh) "$VIRSH_BIN" --connect "$VIRSH_URI" destroy "$host" >/dev/null 2>&1 || true
           "$VIRSH_BIN" --connect "$VIRSH_URI" start "$host" ;;
    *) log_error "unsupported power driver: $driver"; return 1 ;;
  esac
  log_event "[BMC] power CYCLE $host via $driver"
}

bmc_boot_dev() {
  local host=$1 device=$2 driver=${3:-}
  driver="${driver:-$(bmc_primary_driver "$host")}"
  case "$device" in disk|pxe|cdrom) ;; *) log_error "boot device must be disk|pxe|cdrom"; return 1 ;; esac
  case "$driver" in
    vbmc)
      ipmi_run "$host" chassis bootdev "$device" ;;
    sushy)
      local target
      case "$device" in disk) target="Hdd" ;; pxe) target="Pxe" ;; cdrom) target="Cd" ;; esac
      redfish_boot_dev "$host" "$target" ;;
    *) log_error "boot-dev supports vbmc or sushy, not: $driver"; return 1 ;;
  esac
  log_event "[BMC] next boot=$device on $host via $driver"
}

# ------------------------------- Lifecycle ----------------------------------
bmc_register() {
  local target=${1:-all} host driver
  for host in $(bmc_targets "$target"); do
    for driver in $(bmc_driver_list "$host"); do
      if [[ "$driver" == "vbmc" ]]; then vbmc_add "$host"; fi
    done
  done
}

bmc_start() {
  local target=${1:-all} host driver need_sushy=false
  for host in $(bmc_targets "$target"); do
    for driver in $(bmc_driver_list "$host"); do
      case "$driver" in
        vbmc) vbmc_start "$host" ;;
        sushy) need_sushy=true ;;
      esac
    done
  done
  if [[ "$need_sushy" == "true" ]]; then sushy_start; fi
}

bmc_stop() {
  local target=${1:-all} host
  for host in $(bmc_targets "$target"); do
    vbmc_stop "$host"
  done
  if [[ "$target" == "all" ]]; then
    sushy_stop
  else
    log_info "sushy-emulator is shared; stop it with 'bmc_stop all'"
  fi
}

bmc_unregister() {
  local target=${1:-all} host
  for host in $(bmc_targets "$target"); do
    vbmc_delete "$host"
  done
  if [[ "$target" == "all" ]]; then sushy_stop; fi
}

bmc_status() {
  vbmc_status
  sushy_status
}

bmc_doctor() {
  local rc=0 host driver port info actual_port status other oport
  local need_vbmc=false need_sushy=false
  local -A packages=()
  local -a cmds=(curl jq "$VIRSH_BIN")

  for host in "${VM_LIST[@]}"; do
    while IFS= read -r driver; do
      case "$driver" in
        vbmc) need_vbmc=true ;;
        sushy) need_sushy=true ;;
      esac
    done < <(bmc_driver_list "$host")
  done
  [[ "$need_vbmc" == "true" ]] && cmds+=(ipmitool vbmc)
  [[ "$need_sushy" == "true" ]] && cmds+=(sushy-emulator)

  for cmd in "${cmds[@]}"; do
    if command -v "$cmd" >/dev/null 2>&1; then
      printf '  %-6s %s\n' "PASS" "$cmd"
    else
      printf '  %-6s %s\n' "FAIL" "$cmd"
      rc=1
      if [[ "$cmd" == "sushy-emulator" ]]; then
        log_info "remediation: sudo pipx install sushy-tools (and ensure root's PATH includes its bin directory)"
      else
        local pkg; pkg="$(apt_hint "$cmd" || true)"
        if [[ -n "$pkg" ]]; then packages["$pkg"]=1; fi
      fi
    fi
  done

  if [[ "$need_sushy" == "true" ]]; then
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import bcrypt' >/dev/null 2>&1; then
      printf '  %-6s python3-bcrypt\n' "PASS"
    else
      printf '  %-6s python3-bcrypt\n' "FAIL"
      rc=1
      packages["python3-bcrypt"]=1
    fi
  fi

  if [[ -n "${BMC_PASS_FILE:-}" ]]; then
    if [[ -r "$BMC_PASS_FILE" ]]; then
      printf '  %-6s BMC_PASS_FILE %s\n' "PASS" "$BMC_PASS_FILE"
      if [[ "$(stat -c '%a' "$BMC_PASS_FILE")" != "600" ]]; then
        log_warn "BMC_PASS_FILE should be chmod 600: $BMC_PASS_FILE"; rc=1
      fi
    else
      printf '  %-6s BMC_PASS_FILE %s\n' "FAIL" "$BMC_PASS_FILE"; rc=1
    fi
  fi

  # Detect stale vbmc entries that occupy a port assigned to a current host
  # (for example leftovers from a previous topology).
  if [[ "$need_vbmc" == "true" ]] && command -v vbmc >/dev/null 2>&1; then
    while IFS= read -r host; do
      bmc_driver_list "$host" | grep -qx vbmc || continue
      port="${BMC_IPMI_PORT[$host]}"
      info="$(vbmc show "$host" 2>/dev/null || true)"
      if [[ -z "$info" ]]; then
        log_warn "vbmc entry missing for $host (run build to register port $port)"
        continue
      fi
      actual_port="$(vbmc_field "$host" port)"
      status="$(vbmc_field "$host" status)"
      if [[ -n "$actual_port" && "$actual_port" != "$port" ]]; then
        log_error "vbmc port mismatch for $host: configured $port, registered $actual_port"
        log_info "remediation: sudo vbmc delete $host && sudo ./lab-manager.sh --host $host build"
        rc=1
      fi
      if [[ "$status" != "running" ]]; then
        log_warn "vbmc entry for $host is not running (status: ${status:-unknown})"
      fi
      while IFS=$'\t' read -r other oport; do
        if [[ "$other" != "$host" && "$oport" == "$port" ]]; then
          log_error "vbmc port $port for $host is also claimed by $other"
          log_info "remediation: sudo vbmc delete $other (stale entry)"
          rc=1
        fi
      done < <(vbmc list 2>/dev/null | awk -F'|' '
        /^\|/ {
          d=$2; p=$5
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", d)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", p)
          if (d != "" && d != "Domain name") print d "\t" p
        }')
    done < <(printf '%s\n' "${VM_LIST[@]}")
  fi

  if [[ "$need_sushy" == "true" ]] && command -v sushy-emulator >/dev/null 2>&1; then
    if sushy_running; then
      local code body count
      code="$(redfish_http_code all /redfish/v1/Systems)"
      if [[ "$code" == "200" ]]; then
        body="$(redfish_request all GET /redfish/v1/Systems 2>/dev/null || true)"
        count="$(printf '%s\n' "$body" | jq -r '."Members@odata.count" // 0' 2>/dev/null || printf '0')"
        if [[ "${count:-0}" -gt 0 ]]; then
          printf '  %-6s sushy /redfish/v1/Systems (%s visible)\n' "PASS" "$count"
        else
          printf '  %-6s sushy /redfish/v1/Systems (0 visible; UUID allow-list stale)\n' "FAIL"
          log_info "remediation: restart sushy with a fresh config (run build, or stop/start bmc)"
          rc=1
        fi
      else
        printf '  %-6s sushy /redfish/v1/Systems (HTTP %s)\n' "FAIL" "$code"
        rc=1
      fi
    else
      log_warn "sushy-emulator is not running (started by build)"
    fi
  fi

  if [[ ${#packages[@]} -gt 0 ]]; then
    log_info "install missing Debian packages with: sudo apt-get install -y ${!packages[*]}"
  fi
  return "$rc"
}
