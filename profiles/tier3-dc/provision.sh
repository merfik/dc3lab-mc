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
    systemctl restart "$unit" >/dev/null 2>&1 || true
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
    install_if_available frr frr-pythontools openvswitch-switch lldpd keepalived tcpdump
    printf 'net.ipv4.ip_forward=1\nnet.ipv6.conf.all.disable_ipv6=1\n' > /etc/sysctl.d/90-dc3-lab.conf
    sysctl -q -p /etc/sysctl.d/90-dc3-lab.conf || true
    if [[ -f /etc/frr/daemons ]]; then
      sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons
      sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
      sed -i 's/^zebra=no/zebra=yes/' /etc/frr/daemons
    fi
    ;;
  node)
    install_if_available lldpd tcpdump
    ;;
esac

# Basic FRR identity/underlay config (idempotent, conservative). Full EVPN/VXLAN
# fabric is layered by drills/ops as topology matures.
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
EOF
}

if [[ -n "$asn" && -f /etc/frr/daemons ]]; then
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
        ;;
      spine-b)
        add_neighbor "${FW_A_TRANSIT:-}" "${FABRIC_ASN_FW:-65002}" fw-a
        add_neighbor "${FW_B_TRANSIT:-}" "${FABRIC_ASN_FW:-65002}" fw-b
        add_neighbor "${LEAF_B1_PATH_B:-}" "${FABRIC_ASN_EVPN:-65100}" leaf-b1-path-b
        ;;
      leaf-a1)
        add_neighbor "${SPINE_A_PATH_A:-}" "${FABRIC_ASN_SPINE:-65003}" spine-a
        add_neighbor "${SPINE_B_PATH_A:-}" "${FABRIC_ASN_SPINE:-65003}" spine-b
        ;;
      leaf-b1)
        add_neighbor "${SPINE_A_PATH_B:-}" "${FABRIC_ASN_SPINE:-65003}" spine-a
        add_neighbor "${SPINE_B_PATH_B:-}" "${FABRIC_ASN_SPINE:-65003}" spine-b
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
fi

case "$ROLE" in
  main|standby)
    enable_if_present frr
    enable_if_present openvswitch-switch
    enable_if_present lldpd
    enable_if_present keepalived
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
