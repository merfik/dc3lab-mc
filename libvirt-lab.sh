#!/bin/bash
# Libvirt mirror of the raw-QEMU lab.
# Defines lab-vm1..lab-vm8 using the same qcow2 disks, MACs and bridges.
# Do not run a VM through both this script and lab-manager.sh at once.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/config.sh"

xml_for() {
  local i=$1
  IFS=':' read -r HOST BR IP GW MAC <<< "${VMS[$i]}"
  local DISK="$VM_DIR/${HOST}.qcow2"
  cat <<EOF
<domain type='kvm'>
  <name>lab-vm${i}</name>
  <memory unit='GiB'>2</memory>
  <currentMemory unit='GiB'>2</currentMemory>
  <vcpu placement='static'>1</vcpu>
  <os>
    <type arch='x86_64' machine='pc'>hvm</type>
    <boot dev='hd'/>
  </os>
  <features><acpi/><apic/></features>
  <cpu mode='host-passthrough' check='none'/>
  <clock offset='utc'/>
  <on_poweroff>destroy</on_poweroff>
  <on_reboot>restart</on_reboot>
  <on_crash>destroy</on_crash>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2'/>
      <source file='${DISK}'/>
      <target dev='vda' bus='virtio'/>
    </disk>
    <interface type='bridge'>
      <mac address='52:54:00:10:01:${MAC}'/>
      <source bridge='${BR}'/>
      <model type='virtio'/>
    </interface>
    <interface type='bridge'>
      <mac address='52:54:00:10:02:${MAC}'/>
      <source bridge='br-mgmt'/>
      <model type='virtio'/>
    </interface>
    <console type='pty'><target type='serial' port='0'/></console>
    <graphics type='vnc' autoport='yes' listen='127.0.0.1'/>
  </devices>
</domain>
EOF
}

case "${1:-}" in
  define)
    for i in {1..8}; do
      xml_for "$i" > "/tmp/lab-vm${i}.xml"
      virsh define "/tmp/lab-vm${i}.xml"
      rm -f "/tmp/lab-vm${i}.xml"
    done
    ;;
  start)
    source "$SCRIPT_DIR/network.sh"
    net_up
    virsh start "lab-vm${2:?vm id}"
    ;;
  shutdown) virsh shutdown "lab-vm${2:?vm id}" ;;
  destroy)  virsh destroy "lab-vm${2:?vm id}" 2>/dev/null || true ;;
  status)   virsh list --all | grep -E "lab-vm|Name" || true ;;
  undefine)
    for i in {1..8}; do
      virsh destroy "lab-vm${i}" >/dev/null 2>&1 || true
      virsh undefine "lab-vm${i}" >/dev/null 2>&1 || true
    done
    ;;
  *)
    echo "Usage: $0 {define|start N|shutdown N|destroy N|status|undefine}"
    exit 1
    ;;
esac
