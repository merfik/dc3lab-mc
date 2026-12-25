#!/usr/bin/env bash
set -euo pipefail

# Unified entry point for Datacenter-L-III
# Subcommands: console | control | lab | fault

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    cat <<'EOF'
Datacenter-L-III — unified entry point

Usage:
  ./run.sh console [options]        # DC3 Console (read-only UI) on :8765
  ./run.sh control [options]        # DC3 Control (authenticated) on :8766
  ./run.sh lab <lab-manager-args>   # Passthrough to lab-manager.sh
  ./run.sh fault <fault-args>       # Passthrough to fault.sh

Console options:
  --mock                     Serve fixtures (default)
  --live                     Serve live lab status
  --fixture NAME             Mock fixture (default: all-running)
  --lab-root PATH            Lab project root (default: DC3_LAB_ROOT or .)
  --profile NAME             Active profile (default: tier3-dc)
  --bind ADDR                Bind address (default: 127.0.0.1)
  --port PORT                Port (default: 8765)
  --timeout SEC              Collector timeout (default: 10)

Control options:
  --mock                     Serve fixtures (default)
  --live                     Serve live lab status
  --fixture NAME             Mock fixture (default: all-running)
  --lab-root PATH            Lab project root (default: DC3_LAB_ROOT or .)
  --profile NAME             Active profile (default: tier3-dc)
  --bind ADDR                Bind address (default: 127.0.0.1)
  --port PORT                Port (default: 8766)
  --timeout SEC              Collector timeout (default: 10)
  --enable-mutations         Allow real lab writes (default: disabled/fake)

Lab passthrough:
  ./run.sh lab --profile tier3-dc doctor
  ./run.sh lab --profile tier3-dc build
  ./run.sh lab --profile tier3-dc start
  ./run.sh lab --profile tier3-dc provision
  ./run.sh lab --profile tier3-dc smoke-check
  ./run.sh lab --profile tier3-dc status
  ./run.sh lab --profile tier3-dc status-json
  ./run.sh lab --profile tier3-dc console mmr-a
  # ... any lab-manager.sh command

Fault passthrough:
  ./run.sh fault --profile tier3-dc status
  ./run.sh fault --profile tier3-dc link-down srv-main-01 --net path-a
  ./run.sh fault --profile tier3-dc reset
  # ... any fault.sh command

Examples:
  ./run.sh console --mock
  ./run.sh console --live --profile tier3-dc
  ./run.sh control --mock
  ./run.sh control --live --profile tier3-dc --enable-mutations
  ./run.sh lab --profile tier3-dc doctor
  ./run.sh lab --profile tier3-dc build
  ./run.sh fault --profile tier3-dc status
EOF
}

if [[ $# -eq 0 ]]; then
    usage
    exit 0
fi

SUBCMD="${1:-}"
shift || true

case "${SUBCMD}" in
    console)
        exec python3 "${ROOT}/server/dc3_ui.py" "$@"
        ;;
    control)
        # -m needs the repo root importable regardless of the caller's cwd.
        PYTHONPATH="${ROOT}${PYTHONPATH:+:${PYTHONPATH}}" exec python3 -m control "$@"
        ;;
    lab)
        exec "${ROOT}/lab-manager.sh" "$@"
        ;;
    fault)
        exec "${ROOT}/fault.sh" "$@"
        ;;
    -h|--help|help)
        usage
        exit 0
        ;;
    *)
        echo "ERROR: unknown subcommand: ${SUBCMD}" >&2
        usage
        exit 1
        ;;
esac