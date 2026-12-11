#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/status.sh"
source "$SCRIPT_DIR/config.sh"
source "$SCRIPT_DIR/network.sh"
source "$SCRIPT_DIR/fault.sh"

provision_single_vm() {
  local i=$1
  local regen_key=${2:-true}
  IFS=':' read -r HOST BR IP GW MAC <<< "${VMS[$i]}"
  local DISK="$VM_DIR/${HOST}.qcow2"
  local KEY="$KEY_DIR/${HOST}_rsa"

  rm -f "$DISK"
  qemu-img create -f qcow2 -F qcow2 -b "$MASTER" "$DISK" 25G >/dev/null

  if [[ "$regen_key" == "true" || ! -f "$KEY" ]]; then
    rm -f "$KEY" "${KEY}.pub"
    ssh-keygen -t rsa -b 4096 -N "" -f "$KEY" -C "dev@$HOST" >/dev/null
  fi

  local NET_CFG
  NET_CFG=$(mktemp)
  cat <<EOF > "$NET_CFG"
auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address $IP
    gateway $GW
    dns-nameservers 1.1.1.1 8.8.8.8

# Backdoor / Recovery NIC (attached to br-mgmt 192.168.250.0/24)
# auto ens4
# iface ens4 inet static
#     address 192.168.250.1${MAC}/24
iface ens4 inet manual
EOF

  virt-customize -a "$DISK" \
    --hostname "$HOST" \
    --ssh-inject "dev:file:${KEY}.pub" \
    --copy-in "$NET_CFG:/etc/network/interfaces.d/" \
    --run-command "mv /etc/network/interfaces.d/$(basename "$NET_CFG") /etc/network/interfaces" \
    --run-command 'chown -R dev:dev /home/dev/.ssh && chmod 700 /home/dev/.ssh && chmod 600 /home/dev/.ssh/authorized_keys' >/dev/null

  rm -f "$NET_CFG"
}

build_vms() {
  for i in {1..8}; do
    IFS=':' read -r HOST BR IP _ <<< "${VMS[$i]}"
    echo "==> Building $HOST ($IP on $BR)..."
    provision_single_vm "$i" "true"
  done
  log_event "[BUILD] All 8 VMs provisioned in $VM_DIR/"
}

start_vm() {
  local i=$1
  IFS=':' read -r HOST BR IP GW MAC <<< "${VMS[$i]}"
  local PID_FILE="$PID_DIR/${HOST}.pid"
  local MON_SOCK="$PID_DIR/${HOST}.mon"

  if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
    echo "[$HOST] already running (PID $(cat "$PID_FILE"))."
    return
  fi

  create_vm_taps "$i"

  qemu-system-x86_64 \
    -name "$HOST" \
    -enable-kvm \
    -cpu host \
    -smp 1 \
    -m 2G \
    -drive file="$VM_DIR/${HOST}.qcow2",id=disk0,if=none,format=qcow2 \
    -device virtio-blk-pci,drive=disk0 \
    -netdev tap,id=net0,ifname="tap-vm${i}",script=no,downscript=no \
    -device virtio-net-pci,netdev=net0,mac="52:54:00:10:01:$MAC" \
    -netdev tap,id=net1,ifname="tap-mgmt${i}",script=no,downscript=no \
    -device virtio-net-pci,netdev=net1,mac="52:54:00:10:02:$MAC" \
    -monitor unix:"$MON_SOCK",server,nowait \
    -display none \
    -daemonize \
    -pidfile "$PID_FILE"

  log_event "[START] $HOST -> IP: ${IP%/*} | SSH: ssh -i $KEY_DIR/${HOST}_rsa dev@${IP%/*}"
}

stop_vm() {
  local i=$1
  IFS=':' read -r HOST _ <<< "${VMS[$i]}"
  local PID_FILE="$PID_DIR/${HOST}.pid"
  local MON_SOCK="$PID_DIR/${HOST}.mon"

  if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
    echo "[$HOST] sending ACPI poweroff..."
    echo "system_powerdown" | socat - UNIX-CONNECT:"$MON_SOCK" >/dev/null 2>&1 || kill "$(cat "$PID_FILE")" 2>/dev/null || true
  fi
}

force_kill_vm() {
  local i=$1
  IFS=':' read -r HOST _ <<< "${VMS[$i]}"
  local PID_FILE="$PID_DIR/${HOST}.pid"

  if [[ -f "$PID_FILE" ]]; then
    local PID
    PID=$(cat "$PID_FILE" 2>/dev/null || true)
    if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
      kill -9 "$PID" 2>/dev/null || true
    fi
  fi
  rm -f "$PID_FILE" "$PID_DIR/${HOST}.mon"
  delete_vm_taps "$i"
}

stop_all() {
  for i in {1..8}; do stop_vm "$i"; done
  echo "Waiting 8s for clean guest shutdown..."
  sleep 8
  for i in {1..8}; do
    force_kill_vm "$i"
  done
  net_down
  log_event "[STOP] All VMs stopped and network cleaned."
}

reset_vm() {
  local target=$1
  if [[ "$target" == "all" ]]; then
    stop_all
    for i in {1..8}; do
      IFS=':' read -r HOST _ <<< "${VMS[$i]}"
      echo "==> Resetting $HOST..."
      provision_single_vm "$i" "false"
    done
    log_event "[RESET] All 8 VMs reset to clean master snapshot."
  elif [[ -n "${VMS[$target]}" ]]; then
    IFS=':' read -r HOST _ <<< "${VMS[$target]}"
    stop_vm "$target"
    sleep 3
    force_kill_vm "$target"
    echo "==> Resetting $HOST..."
    provision_single_vm "$target" "false"
    log_event "[RESET] $HOST reset to clean master snapshot."
  else
    echo "Usage: sudo $0 reset <1..8 | all>" && exit 1
  fi
}

case "$1" in
  status)   show_status ;;
  build)    build_vms ;;
  reset)    reset_vm "$2" ;;
  fault)    inject_fault "$2" "$3" ;;
  chaos)    run_chaos "$2" "$3" ;;
  start)
    [[ -z "$2" ]] && echo "Usage: sudo $0 start <1..8>" && exit 1
    net_up
    start_vm "$2"
    ;;
  group)
    COUNT="$2"
    if [[ "$COUNT" != "4" && "$COUNT" != "6" && "$COUNT" != "8" ]]; then
      echo "Usage: sudo $0 group <4|6|8>" && exit 1
    fi
    trap 'echo ""; log_event "[GROUP] Interrupted — shutting down VMs and cleaning network..."; stop_all; exit 130' INT TERM
    net_up
    for i in $(seq 1 "$COUNT"); do start_vm "$i"; done
    echo ""
    read -rp "Group of $COUNT VMs running. Press [ENTER] to shut down and flush network..." || true
    trap - INT TERM
    stop_all
    ;;
  stop-all) stop_all ;;
  *)
    echo "Usage: sudo $0 {build|reset <1..8|all>|start <1..8>|group <4|6|8>|fault <1..8> <act>|chaos <scn> [sec]|stop-all}"
    exit 1 ;;
esac