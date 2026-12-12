#!/usr/bin/env bash
set -euo pipefail

# Structured logging, error reporting, and shared text helpers.

LOG_LEVEL="${LOG_LEVEL:-info}"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_RESET=$'\033[0m'; C_DIM=$'\033[2m'; C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
  C_RESET=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

log_debug() {
  [[ "${LOG_LEVEL:-info}" == "debug" ]] || return 0
  printf '%s[debug]%s %s\n' "$C_DIM" "$C_RESET" "$*"
}
log_info()    { printf '%s[info]%s %s\n'  "$C_BLUE"   "$C_RESET" "$*"; }
log_success() { printf '%s[ ok ]%s %s\n'  "$C_GREEN"  "$C_RESET" "$*"; }
log_warn()    { printf '%s[warn]%s %s\n'  "$C_YELLOW" "$C_RESET" "$*" >&2; }
log_error()   { printf '%s[error]%s %s\n' "$C_RED"    "$C_RESET" "$*" >&2; }

die() {
  log_error "$*"
  exit 1
}

# Trap helper: install with `trap 'on_error $? $LINENO' ERR`.
on_error() {
  local rc=${1:-1} line=${2:-?}
  log_error "command failed (rc=$rc) at ${BASH_SOURCE[1]:-?}:${line}: ${BASH_COMMAND:-unknown}"
  return "$rc"
}

# Append an event to the persistent lab log. Logging must never turn a
# completed action into a reported failure.
log_event() {
  local msg
  msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  printf '%s\n' "$msg"
  [[ -n "${STATE_DIR:-}" ]] || return 0
  if ! mkdir -p "$STATE_DIR" 2>/dev/null; then
    log_warn "could not create state directory: $STATE_DIR"
    return 0
  fi
  if ! printf '%s\n' "$msg" >> "$STATE_DIR/events.log" 2>/dev/null; then
    log_warn "could not append event log: $STATE_DIR/events.log"
  fi
  return 0
}

shell_quote() {
  local quoted
  printf -v quoted '%q' "$1"
  printf '%s\n' "$quoted"
}

xml_escape() {
  local value=$1
  value=${value//&/\&amp;}
  value=${value//</\&lt;}
  value=${value//>/\&gt;}
  value=${value//\"/\&quot;}
  value=${value//\'/\&apos;}
  printf '%s\n' "$value"
}

# Literal template substitution: @KEY@ -> value. No eval, no expansion.
render_template() {
  local template=$1
  shift
  local line key value assignment
  local -a replacements=("$@")
  [[ -r "$template" ]] || { log_error "template not readable: $template"; return 1; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    for assignment in "${replacements[@]}"; do
      key=${assignment%%=*}
      value=${assignment#*=}
      # Bash replacement treats '&' as the matched text; escape literals.
      value=${value//&/\\&}
      line=${line//@${key}@/$value}
    done
    printf '%s\n' "$line"
  done < "$template"
}

# Remove secrets from text before logging.
redact() {
  local text=$1 secret
  for secret in "${BMC_PASS:-}" "${BMC_PASS_FILE:-}"; do
    [[ -n "$secret" ]] || continue
    text=${text//"$secret"/'***'}
  done
  printf '%s\n' "$text"
}
