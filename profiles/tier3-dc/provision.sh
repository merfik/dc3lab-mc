#!/usr/bin/env bash
# Executed inside each guest by lab-manager.sh over SSH.
set -euo pipefail

: "${HOST:?HOST is required}"
: "${ROLE:?ROLE is required}"
: "${IP:?IP is required}"
: "${PROFILE:?PROFILE is required}"

export DEBIAN_FRONTEND=noninteractive
log() { printf '[provision:%s:%s] %s\n' "$PROFILE" "$HOST" "$*"; }

install_if_available() {
  local pkg
  for pkg in "$@"; do
    [[ -n "$pkg" ]] || continue
    if ! apt-cache show "$pkg" >/dev/null 2>&1; then
      log "package not available, skipping: $pkg"
      continue
    fi
    if dpkg -s "$pkg" >/dev/null 2>&1; then
      continue
    fi
    log "installing $pkg"
    apt-get install -y --no-install-recommends "$pkg" || log "install failed for $pkg (offline?); continuing"
  done
}

enable_if_present() {
  local unit=$1
  if systemctl cat "$unit" >/dev/null 2>&1; then
    systemctl enable "$unit" >/dev/null 2>&1 || log "could not enable $unit"
    systemctl restart "$unit" >/dev/null 2>&1 || systemctl start "$unit" >/dev/null 2>&1 || true
  else
    log "unit not present, skipping: $unit"
  fi
}

apt-get update -qq || log "apt-get update failed (offline?)"
if [[ -n "${PROFILE_PACKAGES:-}" ]]; then
  read -r -a _packages <<< "$PROFILE_PACKAGES"
  install_if_available "${_packages[@]}"
fi

if [[ "$(hostname)" != "$HOST" ]]; then
  hostnamectl set-hostname "$HOST" 2>/dev/null || printf '%s\n' "$HOST" > /etc/hostname
fi
if ! grep -qE "^[^#]*[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts; then
  printf '127.0.1.1 %s\n' "$HOST" >> /etc/hosts
fi

mkdir -p /etc/dc3-lab /etc/frr

case "$ROLE" in
  main|standby)
    install_if_available frr frr-pythontools openvswitch-switch lldpd keepalived tcpdump iproute2
    printf 'net.ipv4.ip_forward=1\nnet.ipv6.conf.all.disable_ipv6=1\nnet.ipv4.conf.all.rp_filter=0\nnet.ipv4.conf.default.rp_filter=0\n' > /etc/sysctl.d/90-dc3-lab.conf
    sysctl -q -p /etc/sysctl.d/90-dc3-lab.conf || true
    if [[ -f /etc/frr/daemons ]]; then
      sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons
      sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
      sed -i 's/^zebra=no/zebra=yes/' /etc/frr/daemons
      sed -i 's/^bfdd=no/bfdd=no/' /etc/frr/daemons
    fi
    ;;
  node)
    install_if_available lldpd tcpdump iproute2
    ;;
esac

asn=""
case "$HOST" in
  mmr-*) asn="${FABRIC_ASN_MMR:-65001}" ;;
  fw-*) asn="${FABRIC_ASN_FW:-65002}" ;;
  spine-*) asn="${FABRIC_ASN_SPINE:-65003}" ;;
  leaf-*) asn="${FABRIC_ASN_EVPN:-65100}" ;;
  *) asn="" ;;
esac
rid="$IP"

add_neighbor() {
  local ip=$1 peer_asn=$2 desc=$3
  [[ -n "$ip" && -n "$peer_asn" ]] || return 0
  cat <<EOF
 neighbor ${ip} remote-as ${peer_asn}
 neighbor ${ip} description ${desc}
 neighbor ${ip} timers 3 9
EOF
}

add_evpn_neighbor() {
  local ip=$1 peer_asn=$2
  [[ -n "$ip" && -n "$peer_asn" ]] || return 0
  cat <<EOF
  neighbor ${ip} activate
EOF
}

write_frr() {
  [[ -n "$asn" && -f /etc/frr/daemons ]] || return 0
  {
    cat <<FRR
frr defaults traditional
hostname ${HOST}
log syslog informational
service integrated-vtysh-config
!
router bgp ${asn}
 bgp router-id ${rid}
 no bgp ebgp-requires-policy
 no bgp network import-check
FRR
    case "$HOST" in
      mmr-a|mmr-b)
        add_neighbor "${FW_A_TRANSIT:-}" "${FABRIC_ASN_FW:-65002}" fw-a
        add_neighbor "${FW_B_TRANSIT:-}" "${FABRIC_ASN_FW:-65002}" fw-b
        ;;
      fw-a|fw-b)
        add_neighbor "${MMR_A_TRANSIT:-}" "${FABRIC_ASN_MMR:-65001}" mmr-a
        add_neighbor "${MMR_B_TRANSIT:-}" "${FABRIC_ASN_MMR:-65001}" mmr-b
        add_neighbor "${SPINE_A_TRANSIT:-}" "${FABRIC_ASN_SPINE:-65003}" spine-a
        add_neighbor "${SPINE_B_TRANSIT:-}" "${FABRIC_ASN_SPINE:-65003}" spine-b
        ;;
      spine-a)
        add_neighbor "${FW_A_TRANSIT:-}" "${FABRIC_ASN_FW:-65002}" fw-a
        add_neighbor "${FW_B_TRANSIT:-}" "${FABRIC_ASN_FW:-65002}" fw-b
        add_neighbor "${LEAF_A1_PATH_A:-}" "${FABRIC_ASN_EVPN:-65100}" leaf-a1-path-a
        add_neighbor "${LEAF_B1_PATH_B:-}" "${FABRIC_ASN_EVPN:-65100}" leaf-b1-path-b
        if [[ -n "${LEAF_A1_PATH_A:-}${LEAF_B1_PATH_B:-}" ]]; then
          printf ' !\n address-family l2vpn evpn\n'
          [[ -n "${LEAF_A1_PATH_A:-}" ]] && printf '  neighbor %s activate\n' "${LEAF_A1_PATH_A}"
          [[ -n "${LEAF_B1_PATH_B:-}" ]] && printf '  neighbor %s activate\n' "${LEAF_B1_PATH_B}"
          printf ' exit-address-family\n'
        fi
        ;;
      spine-b)
        add_neighbor "${FW_A_TRANSIT:-}" "${FABRIC_ASN_FW:-65002}" fw-a
        add_neighbor "${FW_B_TRANSIT:-}" "${FABRIC_ASN_FW:-65002}" fw-b
        add_neighbor "${LEAF_A1_PATH_A:-}" "${FABRIC_ASN_EVPN:-65100}" leaf-a1-path-a
        add_neighbor "${LEAF_B1_PATH_B:-}" "${FABRIC_ASN_EVPN:-65100}" leaf-b1-path-b
        if [[ -n "${LEAF_A1_PATH_A:-}${LEAF_B1_PATH_B:-}" ]]; then
          printf ' !\n address-family l2vpn evpn\n'
          [[ -n "${LEAF_A1_PATH_A:-}" ]] && printf '  neighbor %s activate\n' "${LEAF_A1_PATH_A}"
          [[ -n "${LEAF_B1_PATH_B:-}" ]] && printf '  neighbor %s activate\n' "${LEAF_B1_PATH_B}"
          printf ' exit-address-family\n'
        fi
        ;;
      leaf-a1)
        add_neighbor "${SPINE_A_PATH_A:-}" "${FABRIC_ASN_SPINE:-65003}" spine-a
        add_neighbor "${SPINE_B_PATH_A:-}" "${FABRIC_ASN_SPINE:-65003}" spine-b
        if [[ -n "${SPINE_A_PATH_A:-}${SPINE_B_PATH_A:-}" ]]; then
          printf ' !\n address-family l2vpn evpn\n'
          [[ -n "${SPINE_A_PATH_A:-}" ]] && printf '  neighbor %s activate\n' "${SPINE_A_PATH_A}"
          [[ -n "${SPINE_B_PATH_A:-}" ]] && printf '  neighbor %s activate\n' "${SPINE_B_PATH_A}"
          printf '  advertise-all-vni\n exit-address-family\n'
        fi
        ;;
      leaf-b1)
        add_neighbor "${SPINE_A_PATH_B:-}" "${FABRIC_ASN_SPINE:-65003}" spine-a
        add_neighbor "${SPINE_B_PATH_B:-}" "${FABRIC_ASN_SPINE:-65003}" spine-b
        if [[ -n "${SPINE_A_PATH_B:-}${SPINE_B_PATH_B:-}" ]]; then
          printf ' !\n address-family l2vpn evpn\n'
          [[ -n "${SPINE_A_PATH_B:-}" ]] && printf '  neighbor %s activate\n' "${SPINE_A_PATH_B}"
          [[ -n "${SPINE_B_PATH_B:-}" ]] && printf '  neighbor %s activate\n' "${SPINE_B_PATH_B}"
          printf '  advertise-all-vni\n exit-address-family\n'
        fi
        ;;
    esac
    cat <<'FRR'
!
line vty
!
FRR
  } > /etc/frr/frr.conf
  chown frr:frr /etc/frr/frr.conf 2>/dev/null || true
  chmod 640 /etc/frr/frr.conf || true
}

write_keepalived() {
  local vip="" iface="" prio=100 state=BACKUP src=""
  case "$HOST" in
    fw-a) vip="${FW_VRRP_TRANSIT_VIP:-10.200.0.254}"; iface="ens4"; prio=120; state=MASTER; src="${TRANSIT_IP:-}" ;;
    fw-b) vip="${FW_VRRP_TRANSIT_VIP:-10.200.0.254}"; iface="ens4"; prio=110; state=BACKUP; src="${TRANSIT_IP:-}" ;;
    *) return 0 ;;
  esac
  [[ -n "$vip" && -n "$src" ]] || return 0
  mkdir -p /etc/keepalived
  cat > /etc/keepalived/keepalived.conf <<CONF
vrrp_instance VI_TRANSIT {
  state ${state}
  interface ${iface}
  virtual_router_id 51
  priority ${prio}
  advert_int 1
  authentication {
    auth_type PASS
    auth_pass dc3lab
  }
  virtual_ipaddress {
    ${vip}/24 dev ${iface}
  }
  unicast_src_ip ${src}
}
CONF
}

write_ovs() {
  command -v ovs-vsctl >/dev/null 2>&1 || return 0
  case "$HOST" in
    leaf-a1|leaf-b1|spine-a|spine-b)
      ovs-vsctl --may-exist add-br br-dc3 || true
      ;;
  esac
  # Minimal VXLAN presence/config (not a full EVPN dataplane): local VTEPs only.
  # Keep key/remote derived from config/env; do not hardcode host-specific IPs.
  case "$HOST" in
    leaf-a1)
      [[ -n "${PATH_A_IP:-}" && -n "${SPINE_A_PATH_A:-}" ]] || return 0
      ovs-vsctl --may-exist add-port br-dc3 vx-srv -- set interface vx-srv type=vxlan options:local_ip="${PATH_A_IP}" options:remote_ip="${SPINE_A_PATH_A}" options:key="${FABRIC_VNI_SERVER:-10100}" options:dst_port=4789 || true
      ;;
    leaf-b1)
      [[ -n "${PATH_B_IP:-}" && -n "${SPINE_B_PATH_B:-}" ]] || return 0
      ovs-vsctl --may-exist add-port br-dc3 vx-srv -- set interface vx-srv type=vxlan options:local_ip="${PATH_B_IP}" options:remote_ip="${SPINE_B_PATH_B}" options:key="${FABRIC_VNI_SERVER:-10100}" options:dst_port=4789 || true
      ;;
  esac
}

write_frr
write_keepalived

case "$ROLE" in
  main|standby)
    enable_if_present frr
    enable_if_present openvswitch-switch
    enable_if_present lldpd
    enable_if_present keepalived
    write_ovs || true
    ;;
  node)
    enable_if_present lldpd
    ;;
esac

{
  printf 'host=%s\n' "$HOST"
  printf 'role=%s\n' "$ROLE"
  printf 'ip=%s\n' "$IP"
  printf 'nets=%s\n' "${NETS:-}"
  printf 'profile=%s\n' "$PROFILE"
  printf 'transit_ip=%s\n' "${TRANSIT_IP:-}"
  printf 'path_a_ip=%s\n' "${PATH_A_IP:-}"
  printf 'path_b_ip=%s\n' "${PATH_B_IP:-}"
} > /etc/dc3-lab/identity

log "tier3-dc provisioning complete"
