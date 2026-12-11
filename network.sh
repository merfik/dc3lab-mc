#!/bin/bash

net_up() {
  local WAN_IF
  WAN_IF=$(ip route | awk '/default/ {print $5; exit}')

  for br in "${!BRIDGES[@]}"; do
    if ! ip link show "$br" &>/dev/null; then
      ip link add name "$br" type bridge
      ip addr add "${BRIDGES[$br]}" dev "$br"
      ip link set "$br" up
    fi
  done

  sysctl -w net.ipv4.ip_forward=1 >/dev/null

  iptables -N LAB_FWD 2>/dev/null || iptables -F LAB_FWD
  iptables -t nat -N LAB_NAT 2>/dev/null || iptables -t nat -F LAB_NAT

  iptables -C FORWARD -j LAB_FWD 2>/dev/null || iptables -I FORWARD 1 -j LAB_FWD
  iptables -t nat -C POSTROUTING -j LAB_NAT 2>/dev/null || iptables -t nat -I POSTROUTING 1 -j LAB_NAT

  # Block inter-VLAN routing & isolate br-mgmt
  iptables -A LAB_FWD -i br-lab+ -o br-lab+ -j DROP
  iptables -A LAB_FWD -i br-mgmt -j DROP
  iptables -A LAB_FWD -o br-mgmt -j DROP

  # Allow WAN access via NAT for all br-lab* subnets (10.10.0.0/24, 10.15.0.0/24, 10.16.0.0/24)
  if [[ -n "$WAN_IF" ]]; then
    iptables -A LAB_FWD -i br-lab+ -o "$WAN_IF" -j ACCEPT
    iptables -A LAB_FWD -i "$WAN_IF" -o br-lab+ -m state --state RELATED,ESTABLISHED -j ACCEPT
    iptables -t nat -A LAB_NAT -s 10.0.0.0/8 -o "$WAN_IF" -j MASQUERADE
  fi

  log_event "[NET] Bridges & temporary isolated iptables rules active."
}

net_down() {
  iptables -D FORWARD -j LAB_FWD 2>/dev/null || true
  iptables -F LAB_FWD 2>/dev/null || true
  iptables -X LAB_FWD 2>/dev/null || true

  iptables -t nat -D POSTROUTING -j LAB_NAT 2>/dev/null || true
  iptables -t nat -F LAB_NAT 2>/dev/null || true
  iptables -t nat -X LAB_NAT 2>/dev/null || true

  for i in {1..8}; do
    delete_vm_taps "$i"
  done

  for br in "${!BRIDGES[@]}"; do
    if ip link show "$br" &>/dev/null; then
      ip link set "$br" down
      ip link delete "$br" type bridge
    fi
  done

  log_event "[NET] All TAP interfaces, bridges, and iptables rules cleaned up."
}

create_vm_taps() {
  local i=$1
  IFS=':' read -r _ BR _ _ _ <<< "${VMS[$i]}"

  for tap_info in "tap-vm${i}:$BR" "tap-mgmt${i}:br-mgmt"; do
    IFS=':' read -r TAP TARGET_BR <<< "$tap_info"
    if ! ip link show "$TAP" &>/dev/null; then
      ip tuntap add dev "$TAP" mode tap user root
      ip link set "$TAP" master "$TARGET_BR"
      ip link set "$TAP" up
    fi
  done
}

delete_vm_taps() {
  local i=$1
  ip link del "tap-vm${i}" 2>/dev/null || true
  ip link del "tap-mgmt${i}" 2>/dev/null || true
}