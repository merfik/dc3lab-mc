#!/usr/bin/env bash
# Tier-3 profile provisioning (runs inside guest via SSH from lab-manager.sh).
# Supports MODE=render (stdout config fragments for tests) and MODE=apply (default).
set -euo pipefail

: "${HOST:?HOST is required}"
: "${ROLE:?ROLE is required}"
: "${IP:?IP is required}"
: "${PROFILE:?PROFILE is required}"
MODE="${MODE:-apply}"

export DEBIAN_FRONTEND=noninteractive
log() { printf '[provision:%s:%s] %s\n' "$PROFILE" "$HOST" "$*"; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

install_if_available() {
  local pkg
  for pkg in "$@"; do
    [[ -n "$pkg" ]] || continue
    if ! apt-cache show "$pkg" >/dev/null 2>&1; then
      log "package not available, skipping: $pkg"
      continue
    fi
    dpkg -s "$pkg" >/dev/null 2>&1 && continue
    log "installing $pkg"
    apt-get install -y --no-install-recommends "$pkg" || log "install failed for $pkg (offline?); continuing"
  done
}

enable_if_present() {
  local unit=$1
  systemctl cat "$unit" >/dev/null 2>&1 || { log "unit not present, skipping: $unit"; return 0; }
  systemctl enable "$unit" >/dev/null 2>&1 || log "could not enable $unit"
  systemctl restart "$unit" >/dev/null 2>&1 || systemctl start "$unit" >/dev/null 2>&1 || true
}

csv_to_lines() { local s=${1:-}; printf '%s' "$s" | tr ',' '\n' | sed '/^$/d'; }

node_group() { printf '%s' "${NODE_GROUP:-server}"; }

path_side() {
  printf '%s' "${PATH_SIDE:-none}"
}

local_asn() {
  case "$(node_group)" in
    mmr) printf '%s' "${FABRIC_ASN_MMR:-}" ;;
    fw) printf '%s' "${FABRIC_ASN_FW:-}" ;;
    spine|leaf) printf '%s' "${FABRIC_ASN_FABRIC:-${FABRIC_ASN_EVPN:-}}" ;;
    *) printf '' ;;
  esac
}

peer_asn() {
  local key="PEER_ASN_$1"
  key="${key^^}"; key="${key//-/_}"
  printf '%s' "${!key:-}"
}

asn_for_host() {
  if [[ "$1" == "$HOST" ]]; then
    local_asn
  else
    peer_asn "$1"
  fi
}

peer_records() { printf '%s\n' "${FABRIC_PEERS:-}" | tr ' ' '\n' | sed '/^$/d'; }

# Resolve peer IP from env map passed as PEER_<name>_<net>=ip (sanitized)
peer_ip_env_name() {
  local peer=$1 net=$2 key
  key="PEER_${peer}_${net}"
  key="${key^^}"; key="${key//-/_}"
  printf '%s' "$key"
}
peer_ip() {
  local peer=$1 net=$2 var
  var="$(peer_ip_env_name "$peer" "$net")"
  printf '%s' "${!var:-}"
}

is_rr_client() {
  [[ "$(node_group)" == "spine" ]] || return 1
  [[ "$(peer_asn "$1")" == "$(local_asn)" ]]
}

is_fabric_neighbor() {
  [[ -n "$(peer_asn "$1")" && "$(peer_asn "$1")" == "$(local_asn)" ]]
}

local_router_id() {
  local group; group="$(node_group)"
  if [[ "$group" == "leaf" ]]; then
    printf '%s' "${FABRIC_LOCAL_VTEP:-$IP}"
  else
    printf '%s' "${TRANSIT_IP:-$IP}"
  fi
}

render_frr() {
  local asn group rid peer rec peer_host peer_net peer_asn
  asn="$(asn_for_host "$HOST")"
  [[ -n "$asn" ]] || return 0
  group="$(node_group)"
  rid="$(local_router_id)"

  cat <<FRR
frr defaults traditional
hostname ${HOST}
log syslog informational
service integrated-vtysh-config
!
ip prefix-list DC3_SERVER_A seq 5 permit ${FABRIC_SERVER_NET_A:?FABRIC_SERVER_NET_A required}
ip prefix-list DC3_SERVER_B seq 5 permit ${FABRIC_SERVER_NET_B:?FABRIC_SERVER_NET_B required}
ip prefix-list DC3_SERVER_NETS seq 5 permit ${FABRIC_SERVER_NET_A:?FABRIC_SERVER_NET_A required}
ip prefix-list DC3_SERVER_NETS seq 10 permit ${FABRIC_SERVER_NET_B:?FABRIC_SERVER_NET_B required}
ip prefix-list DC3_VTEP_A seq 5 permit ${FABRIC_VTEP_NET_A:?FABRIC_VTEP_NET_A required} le 32
ip prefix-list DC3_VTEP_B seq 5 permit ${FABRIC_VTEP_NET_B:?FABRIC_VTEP_NET_B required} le 32
ip prefix-list DC3_VTEPS seq 5 permit ${FABRIC_VTEP_NET_A:?FABRIC_VTEP_NET_A required} le 32
ip prefix-list DC3_VTEPS seq 10 permit ${FABRIC_VTEP_NET_B:?FABRIC_VTEP_NET_B required} le 32
!
route-map TO-SPINE permit 10
 match ip address prefix-list DC3_SERVER_NETS
!
route-map TO-SPINE permit 20
 match ip address prefix-list DC3_VTEPS
!
route-map TO-SPINE deny 100
!
route-map TO-FW permit 10
 match ip address prefix-list DC3_SERVER_NETS
!
route-map TO-FW deny 100
!
route-map FROM-LEAF permit 10
 set local-preference 200
!
route-map SPINE-TO-FW deny 10
 match ip address prefix-list DC3_SERVER_NETS
!
route-map SPINE-TO-FW deny 20
 match ip address prefix-list DC3_VTEPS
!
route-map SPINE-TO-FW permit 100
!
router bgp ${asn}
 bgp router-id ${rid}
 no bgp ebgp-requires-policy
 no bgp network import-check
 maximum-paths 4
FRR

  # neighbors
  while IFS= read -r rec; do
    [[ -n "$rec" ]] || continue
    peer_host="${rec%%:*}"; peer_net="${rec##*:}"
    peer_asn="$(asn_for_host "$peer_host")"
    local ipaddr; ipaddr="$(peer_ip "$peer_host" "$peer_net")"
    [[ -n "$ipaddr" && -n "$peer_asn" ]] || continue
    printf ' neighbor %s remote-as %s\n' "$ipaddr" "$peer_asn"
    printf ' neighbor %s description %s\n' "$ipaddr" "$peer_host"
    printf ' neighbor %s timers 3 9\n' "$ipaddr"
  done < <(peer_records)

  printf ' !\n address-family ipv4 unicast\n'
  if [[ "$group" == "leaf" ]]; then
    [[ -n "${FABRIC_LOCAL_VTEP:-}" ]] && printf '  network %s/32\n' "$FABRIC_LOCAL_VTEP"
    if [[ "${PATH_SIDE:-}" == "path-a" ]]; then
      printf '  network %s\n' "${FABRIC_SERVER_NET_A:?FABRIC_SERVER_NET_A required}"
    else
      printf '  network %s\n' "${FABRIC_SERVER_NET_B:?FABRIC_SERVER_NET_B required}"
    fi
  fi
  while IFS= read -r rec; do
    [[ -n "$rec" ]] || continue
    peer_host="${rec%%:*}"; peer_net="${rec##*:}"
    local ipaddr; ipaddr="$(peer_ip "$peer_host" "$peer_net")"
    [[ -n "$ipaddr" ]] || continue
    printf '  neighbor %s activate\n' "$ipaddr"
    if [[ "$group" == "spine" ]] && is_rr_client "$peer_host"; then
      printf '  neighbor %s route-reflector-client\n' "$ipaddr"
      # force: also rewrite the next hop of iBGP-reflected routes so leaves
      # resolve the remote VTEP via a spine on their own path, not via the
      # other path's address.
      printf '  neighbor %s next-hop-self force\n' "$ipaddr"
    fi
    if [[ "$group" == "spine" ]]; then
      case "$peer_host" in fw-*) printf '  neighbor %s route-map SPINE-TO-FW out\n' "$ipaddr" ;; esac
    elif [[ "$group" == "leaf" ]]; then
      case "$peer_host" in
        spine-*) printf '  neighbor %s route-map TO-SPINE out\n' "$ipaddr" ;;
        fw-*) printf '  neighbor %s route-map TO-FW out\n' "$ipaddr" ;;
      esac
    elif [[ "$group" == "fw" ]]; then
      case "$peer_host" in
        spine-*) printf '  neighbor %s route-map SPINE-TO-FW out\n' "$ipaddr" ;;
        leaf-*) printf '  neighbor %s route-map FROM-LEAF in\n' "$ipaddr" ;;
      esac
    fi
  done < <(peer_records)
  printf ' exit-address-family\n'

  # EVPN for fabric nodes
  if [[ "$group" == "leaf" || "$group" == "spine" ]]; then
    printf ' !\n address-family l2vpn evpn\n'
    while IFS= read -r rec; do
      [[ -n "$rec" ]] || continue
      peer_host="${rec%%:*}"; peer_net="${rec##*:}"
      local ipaddr; ipaddr="$(peer_ip "$peer_host" "$peer_net")"
      [[ -n "$ipaddr" ]] || continue
      is_fabric_neighbor "$peer_host" || continue
      printf '  neighbor %s activate\n' "$ipaddr"
      if [[ "$group" == "spine" ]] && is_rr_client "$peer_host"; then
        printf '  neighbor %s route-reflector-client\n' "$ipaddr"
      fi
    done < <(peer_records)
    if [[ "$group" == "leaf" ]]; then
      printf '  advertise-all-vni\n'
    fi
    printf ' exit-address-family\n'
  fi

  cat <<'FRR'
!
line vty
!
FRR
}

render_keepalived() {
  local group; group="$(node_group)"
  [[ "$group" == "fw" ]] || return 0
  local state="BACKUP" prio="${FW_VRRP_PRIORITY_BACKUP:-110}"
  if [[ "$HOST" == "${FABRIC_FW_PRIMARY:-}" ]]; then state="MASTER"; prio="${FW_VRRP_PRIORITY_MASTER:-120}"; fi
  local peer
  if [[ "$HOST" == "${FABRIC_FW_PRIMARY:-}" ]]; then peer="${FABRIC_FW_SECONDARY:-}"; else peer="${FABRIC_FW_PRIMARY:-}"; fi

  local transit_src="${TRANSIT_IP:-}" path_a_src="${PATH_A_IP:-}" path_b_src="${PATH_B_IP:-}"
  local transit_peer path_a_peer path_b_peer
  transit_peer="$(peer_ip "$peer" transit)"
  path_a_peer="$(peer_ip "$peer" path-a)"
  path_b_peer="$(peer_ip "$peer" path-b)"
  local transit_if="${TRANSIT_IFACE:-ens4}" path_a_if="${PATH_A_IFACE:-ens5}" path_b_if="${PATH_B_IFACE:-ens6}"

  cat <<CONF
vrrp_instance VI_TRANSIT {
  state ${state}
  interface ${transit_if}
  virtual_router_id ${FW_VRRP_ID_TRANSIT:-51}
  priority ${prio}
  advert_int 1
  authentication {
    auth_type PASS
    auth_pass ${FW_VRRP_AUTH:-dc3lab}
  }
  unicast_src_ip ${transit_src}
  unicast_peer {
    ${transit_peer}
  }
  virtual_ipaddress {
    ${FW_VRRP_TRANSIT_VIP:?FW_VRRP_TRANSIT_VIP required}/24 dev ${transit_if}
  }
}
vrrp_instance VI_PATH_A {
  state ${state}
  interface ${path_a_if}
  virtual_router_id ${FW_VRRP_ID_PATH_A:-52}
  priority ${prio}
  advert_int 1
  authentication {
    auth_type PASS
    auth_pass ${FW_VRRP_AUTH:-dc3lab}
  }
  unicast_src_ip ${path_a_src}
  unicast_peer {
    ${path_a_peer}
  }
  track_interface {
    ${transit_if}
  }
  virtual_ipaddress {
    ${FW_VIP_PATH_A:?FW_VIP_PATH_A required}/24 dev ${path_a_if}
  }
}
vrrp_instance VI_PATH_B {
  state ${state}
  interface ${path_b_if}
  virtual_router_id ${FW_VRRP_ID_PATH_B:-53}
  priority ${prio}
  advert_int 1
  authentication {
    auth_type PASS
    auth_pass ${FW_VRRP_AUTH:-dc3lab}
  }
  unicast_src_ip ${path_b_src}
  unicast_peer {
    ${path_b_peer}
  }
  track_interface {
    ${transit_if}
  }
  virtual_ipaddress {
    ${FW_VIP_PATH_B:?FW_VIP_PATH_B required}/24 dev ${path_b_if}
  }
}
CONF
}

render_fabric_env() {
  local group; group="$(node_group)"
  cat <<ENV
HOST=${HOST}
ROLE=${ROLE}
NODE_GROUP=${group}
PATH_SIDE=$(path_side)
FABRIC_ENV_FILE=/etc/dc3-lab/fabric.env
FABRIC_VLAN_SERVER_A=${FABRIC_VLAN_SERVER_A:-110}
FABRIC_VLAN_SERVER_B=${FABRIC_VLAN_SERVER_B:-120}
FABRIC_VNI_SERVER_A=${FABRIC_VNI_SERVER_A:-10110}
FABRIC_VNI_SERVER_B=${FABRIC_VNI_SERVER_B:-10120}
FABRIC_SERVER_NET_A=${FABRIC_SERVER_NET_A:?FABRIC_SERVER_NET_A required}
FABRIC_SERVER_NET_B=${FABRIC_SERVER_NET_B:?FABRIC_SERVER_NET_B required}
FABRIC_SVI_BRIDGE_A=${FABRIC_SVI_BRIDGE_A:-br-svi-a}
FABRIC_SVI_BRIDGE_B=${FABRIC_SVI_BRIDGE_B:-br-svi-b}
FABRIC_VXLAN_IF_A=${FABRIC_VXLAN_IF_A:-vxlan-a}
FABRIC_VXLAN_IF_B=${FABRIC_VXLAN_IF_B:-vxlan-b}
FABRIC_VTEP_IF=${FABRIC_VTEP_IF:-dc3-vtep}
FABRIC_VXLAN_MTU=${FABRIC_VXLAN_MTU:-1450}
FABRIC_VXLAN_PORT=${FABRIC_VXLAN_PORT:-4789}
FABRIC_LEGACY_OVS_BRIDGE=${FABRIC_LEGACY_OVS_BRIDGE:-br-dc3}
FABRIC_LOCAL_VTEP=${FABRIC_LOCAL_VTEP:-}
FABRIC_REMOTE_VTEP=${FABRIC_REMOTE_VTEP:-}
FABRIC_LOCAL_SVI_A=${FABRIC_LOCAL_SVI_A:-}
FABRIC_LOCAL_SVI_B=${FABRIC_LOCAL_SVI_B:-}
FABRIC_PATH_IP=${FABRIC_PATH_IP:-}
FABRIC_PATH_VIP=${FABRIC_PATH_VIP:-}
FABRIC_SERVER_IP_A=${FABRIC_SERVER_IP_A:-}
FABRIC_SERVER_IP_B=${FABRIC_SERVER_IP_B:-}
FABRIC_SERVER_GW_A=${FABRIC_SERVER_GW_A:-}
FABRIC_SERVER_GW_B=${FABRIC_SERVER_GW_B:-}
FABRIC_PATH_A_IP=${PATH_A_IP:-}
FABRIC_PATH_B_IP=${PATH_B_IP:-}
FABRIC_SERVER_DEFAULT_METRIC_A=${FABRIC_SERVER_DEFAULT_METRIC_A:-100}
FABRIC_SERVER_DEFAULT_METRIC_B=${FABRIC_SERVER_DEFAULT_METRIC_B:-200}
FABRIC_OOB_DEFAULT_METRIC=${FABRIC_OOB_DEFAULT_METRIC:-1000}
FABRIC_SERVER_HEALTH_POLL_SEC=${FABRIC_SERVER_HEALTH_POLL_SEC:-2}
FABRIC_SERVER_HEALTH_FAILS=${FABRIC_SERVER_HEALTH_FAILS:-3}
FABRIC_SERVER_HEALTH_RECOVERS=${FABRIC_SERVER_HEALTH_RECOVERS:-3}
TRANSIT_IP=${TRANSIT_IP:-}
PATH_A_IP=${PATH_A_IP:-}
PATH_B_IP=${PATH_B_IP:-}
PATH_A_IFACE=${PATH_A_IFACE:-}
PATH_B_IFACE=${PATH_B_IFACE:-}
OOB_IFACE=${OOB_IFACE:-}
ENV
}

write_file_atomic() {
  local path=$1 mode=${2:-0644}
  local tmp
  tmp="$(mktemp "${path}.tmp.XXXXXX")"
  cat > "$tmp"
  chmod "$mode" "$tmp"
  mv "$tmp" "$path"
}

install_unit() {
  local name=$1 content=$2
  printf '%s\n' "$content" | write_file_atomic "/etc/systemd/system/$name" 0644
  systemctl daemon-reload
  systemctl enable "$name" >/dev/null 2>&1 || true
}

apply_guest_fabric() {
  local group; group="$(node_group)"
  [[ "$group" == "leaf" || "$group" == "server" ]] || return 0
  mkdir -p /etc/dc3-lab /usr/local/lib/dc3-lab
  render_fabric_env | write_file_atomic /etc/dc3-lab/fabric.env 0644
  if [[ -f "${DC3_FABRIC_HELPER_SRC:-}" ]]; then
    install -m 0755 "${DC3_FABRIC_HELPER_SRC}" /usr/local/lib/dc3-lab/guest-fabric.sh
  fi
  install_unit dc3-fabric-net.service "[Unit]
Description=DC3 lab guest fabric
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/dc3-lab/guest-fabric.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target"
  systemctl restart dc3-fabric-net.service || systemctl start dc3-fabric-net.service || true

  if [[ "$group" == "server" ]]; then
    if [[ -f "${DC3_PATH_HEALTH_SRC:-}" ]]; then
      install -m 0755 "${DC3_PATH_HEALTH_SRC}" /usr/local/lib/dc3-lab/path-health.sh
    fi
    install_unit dc3-path-health.service "[Unit]
Description=DC3 server path health
After=dc3-fabric-net.service
Wants=dc3-fabric-net.service

[Service]
Type=simple
ExecStart=/usr/local/lib/dc3-lab/path-health.sh
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target"
    systemctl restart dc3-path-health.service || systemctl start dc3-path-health.service || true
  fi
}

apply_frr() {
  local asn; asn="$(asn_for_host "$HOST")"
  [[ -n "$asn" && -d /etc/frr ]] || return 0
  if [[ -f /etc/frr/daemons ]]; then
    sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons
    sed -i 's/^zebra=no/zebra=yes/' /etc/frr/daemons
  fi
  if [[ -f /etc/frr/frr.conf ]]; then
    cp -a /etc/frr/frr.conf "/etc/frr/frr.conf.bak.$(date +%s)" || true
  fi
  render_frr | write_file_atomic /etc/frr/frr.conf 0640
  chown frr:frr /etc/frr/frr.conf 2>/dev/null || true
  # FRR drop-in for leaves: wait for fabric interfaces.
  if [[ "$(node_group)" == "leaf" ]]; then
    mkdir -p /etc/systemd/system/frr.service.d
    # After every FRR (re)start, restore the all-zero VXLAN flood entries that
    # zebra flushes when it takes ownership of the FDB.
    cat <<'DROPIN' | write_file_atomic /etc/systemd/system/frr.service.d/10-dc3-fabric.conf 0644
[Unit]
After=dc3-fabric-net.service
Wants=dc3-fabric-net.service

[Service]
ExecStartPost=/bin/sh -c 'BUM_ONLY=1 /usr/local/lib/dc3-lab/guest-fabric.sh'
DROPIN
    systemctl daemon-reload
  fi
  systemctl enable frr >/dev/null 2>&1 || true
  systemctl restart frr || systemctl start frr || true
}

apply_keepalived() {
  local group; group="$(node_group)"
  [[ "$group" == "fw" ]] || return 0
  install_if_available keepalived
  mkdir -p /etc/keepalived
  if [[ -f /etc/keepalived/keepalived.conf ]]; then
    cp -a /etc/keepalived/keepalived.conf "/etc/keepalived/keepalived.conf.bak.$(date +%s)" || true
  fi
  render_keepalived | write_file_atomic /etc/keepalived/keepalived.conf 0644
  if have_cmd keepalived; then
    keepalived -t -f /etc/keepalived/keepalived.conf || true
  fi
  systemctl enable keepalived >/dev/null 2>&1 || true
  systemctl restart keepalived || systemctl start keepalived || true
}

render_mode() {
  echo "### FABRIC_ENV"
  render_fabric_env
  echo "### FRR"
  render_frr || true
  echo "### KEEPALIVED"
  render_keepalived || true
}

apply_mode() {
  apt-get update -qq || log "apt-get update failed (offline?)"
  if [[ -n "${PROFILE_PACKAGES:-}" ]]; then
    read -r -a _packages <<< "$PROFILE_PACKAGES"
    install_if_available "${_packages[@]}"
  fi

  case "$(node_group)" in
    mmr|fw|spine|leaf)
      install_if_available frr frr-pythontools openvswitch-switch lldpd tcpdump iproute2 iputils-ping bridge-utils
      printf 'net.ipv4.ip_forward=1\nnet.ipv6.conf.all.disable_ipv6=1\nnet.ipv4.conf.all.rp_filter=0\nnet.ipv4.conf.default.rp_filter=0\n' > /etc/sysctl.d/90-dc3-lab.conf
      sysctl -q -p /etc/sysctl.d/90-dc3-lab.conf || true
      ;;
    server)
      install_if_available lldpd tcpdump iproute2 iputils-ping
      printf 'net.ipv4.conf.all.rp_filter=0\nnet.ipv4.conf.default.rp_filter=0\n' > /etc/sysctl.d/90-dc3-lab.conf
      sysctl -q -p /etc/sysctl.d/90-dc3-lab.conf || true
      ;;
  esac

  if [[ "$(hostname)" != "$HOST" ]]; then
    hostnamectl set-hostname "$HOST" 2>/dev/null || printf '%s\n' "$HOST" > /etc/hostname
  fi
  if ! grep -qE "^[^#]*[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts; then
    printf '127.0.1.1 %s\n' "$HOST" >> /etc/hosts
  fi

  mkdir -p /etc/dc3-lab
  apply_guest_fabric
  apply_frr
  apply_keepalived
  enable_if_present lldpd

  {
    printf 'host=%s\n' "$HOST"
    printf 'role=%s\n' "$ROLE"
    printf 'ip=%s\n' "$IP"
    printf 'nets=%s\n' "${NETS:-}"
    printf 'profile=%s\n' "$PROFILE"
    printf 'node_group=%s\n' "$(node_group)"
  } > /etc/dc3-lab/identity
  log "tier3-dc provisioning complete"
}

case "$MODE" in
  render) render_mode ;;
  apply) apply_mode ;;
  *) echo "unknown MODE=$MODE" >&2; exit 2 ;;
esac
