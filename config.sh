#!/bin/bash

BASE_DIR="/opt/qemu/lab"
MASTER="$BASE_DIR/master/master.qcow2"
VM_DIR="$BASE_DIR/vms"
KEY_DIR="$BASE_DIR/keys"
PID_DIR="$BASE_DIR/pids"
LOG_DIR="$BASE_DIR/logs"

mkdir -p "$VM_DIR" "$KEY_DIR" "$PID_DIR" "$LOG_DIR"

# [ID]="HOSTNAME:BRIDGE1:IP1:GW1:MAC_SUFFIX"
declare -A VMS=(
  [1]="vm1:br-lab10:10.10.0.11/24:10.10.0.1:01"
  [2]="vm2:br-lab10:10.10.0.12/24:10.10.0.1:02"
  [3]="vm3:br-lab10:10.10.0.13/24:10.10.0.1:03"
  [4]="vm4:br-lab10:10.10.0.14/24:10.10.0.1:04"
  [5]="vm5:br-lab15:10.15.0.15/24:10.15.0.1:05"
  [6]="vm6:br-lab15:10.15.0.16/24:10.15.0.1:06"
  [7]="vm7:br-lab16:10.16.0.17/24:10.16.0.1:07"
  [8]="vm8:br-lab16:10.16.0.18/24:10.16.0.1:08"
)

declare -A BRIDGES=(
  ["br-lab10"]="10.10.0.1/24"
  ["br-lab15"]="10.15.0.1/24"
  ["br-lab16"]="10.16.0.1/24"
  ["br-mgmt"]="192.168.250.1/24"
)

log_event() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
  echo "$msg" | tee -a "$LOG_DIR/fault-events.log"
}

