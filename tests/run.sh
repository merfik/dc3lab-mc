#!/usr/bin/env bash
set -euo pipefail

# Static and rendering checks that do not require a running lab.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/dc3-lab-tests.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '[ ok ] %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '[FAIL] %s\n' "$1" >&2; }

load='source ./config.sh; source ./lib/logging.sh; source ./lib/host.sh; source ./lib/qcow2.sh; source ./lib/net.sh; source ./lib/ssh.sh; source ./lib/bmc.sh'

# 1. No corrupted binaries posing as shell scripts (status.sh regression).
if [[ -e status.sh ]]; then
  bad "status.sh must not exist (corrupted JAR was removed)"
else
  ok "no corrupted status.sh"
fi
for script in lab-manager.sh fault.sh config.sh; do
  if file "$script" | grep -qiE 'shell script| Bourne'; then
    ok "file(1): $script is a shell script"
  else
    bad "file(1): $script is not a shell script"
  fi
done

# 2. Syntax.
mapfile -t scripts < <(printf '%s\n' lab-manager.sh fault.sh config.sh lib/*.sh profiles/*/*.sh tests/run.sh)
for script in "${scripts[@]}"; do
  if bash -n "$script"; then ok "bash -n $script"; else bad "bash -n $script"; fi
done

# 3. ShellCheck when available.
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -x "${scripts[@]}"; then ok "shellcheck -x"; else bad "shellcheck -x"; fi
else
  printf '[skip] shellcheck not installed\n'
fi

# 4. Default configuration validates and derives expected addresses.
if bash -c "$load; config_validate" >/dev/null 2>&1; then
  ok "default config_validate"
else
  bad "default config_validate"
fi

addresses="$(bash -c "$load; vm_net_ip srv-main-01 oob; vm_net_ip srv-main-01 path-a; vm_net_ip srv-main-01 path-b; vm_net_ip srv-standby-01 path-b")"
if [[ "$addresses" == $'10.255.0.11\n10.30.0.21\n10.40.0.21\n10.40.0.22' ]]; then
  ok "derived tier addresses"
else
  bad "derived tier addresses (got: ${addresses//$'\n'/, })"
fi

if bash -c "$load; vm_net_ip srv-main-01 wan" >/dev/null 2>&1; then
  bad "wan must be externally managed (no derived address)"
else
  ok "wan is externally managed (DHCP only)"
fi

override="$(bash -c "$load; VM_NET_IP['srv-main-01,path-a']=10.30.0.31; config_validate >/dev/null; vm_net_ip srv-main-01 path-a")"
if [[ "$override" == "10.30.0.31" ]]; then
  ok "VM_NET_IP override"
else
  bad "VM_NET_IP override (got: $override)"
fi

# 5. Negative validation cases must be rejected.
negative_cases=(
  'VM_IP[srv-main-01]=10.99.0.5'
  'VM_IP[srv-main-01]=not-an-ip'
  'BMC_IPMI_PORT[srv-standby-01]=6251'
  'VM_NET_IP["srv-main-01,path-a"]=10.99.0.5'
  'VM_NET_IP["srv-standby-01,path-b"]=10.40.0.21'
  'NET_CIDR[path-a]=10.30.0.0/33'
  'VM_NETS[srv-main-01]="oob,path-a,bogus"'
  'VM_BOOT_MODE[srv-main-01]="floppy"'
  # "gateway" is valid since the unified role model (dc-fabric profile);
  # use a role that is invalid under both vocabularies.
  'VM_ROLE[srv-main-01]="bogus-role"'
)
for case_ in "${negative_cases[@]}"; do
  if bash -c "$load; $case_; config_validate" >/dev/null 2>&1; then
    bad "validation accepted: $case_"
  else
    ok "validation rejected: $case_"
  fi
done

# 6. Network XML is well-formed and contains the static OOB lease.
bash -c "$load; render_network_xml oob" > "$TMP/oob.xml"
if command -v xmllint >/dev/null 2>&1; then
  if xmllint --noout "$TMP/oob.xml"; then ok "OOB network XML well-formed"; else bad "OOB network XML"; fi
else
  printf '[skip] xmllint not installed\n'
fi
if grep -q "ip='10.255.0.11'" "$TMP/oob.xml"; then
  ok "OOB static DHCP lease rendered"
else
  bad "OOB static DHCP lease missing"
fi

# 7. Non-OOB networks stay DHCP-free in libvirt.
bash -c "$load; render_network_xml path-a" > "$TMP/path-a.xml"
if grep -q '<dhcp>' "$TMP/path-a.xml"; then
  bad "path-a network unexpectedly rendered DHCP"
else
  ok "path-a network has no libvirt DHCP"
fi

# 8. Externally managed networks are never rendered.
if bash -c "$load; render_network_xml wan" >/dev/null 2>&1; then
  bad "externally managed wan network was rendered"
else
  ok "externally managed wan network is never rendered"
fi

# 9. Tier-3 air-gap: host-routed Path A <-> Path B forwarding must be dropped.
rules="$(bash -c "$load; isolation_rules_text")"
if printf '%s\n' "$rules" | grep -Fq 'iifname "br-dc3-pa" oifname "br-dc3-pb" drop' \
   && printf '%s\n' "$rules" | grep -Fq 'iifname "br-dc3-pb" oifname "br-dc3-pa" drop'; then
  ok "air-gap rules present (path-a <-> path-b drop)"
else
  bad "air-gap rules missing from isolation_rules_text"
fi
if printf '%s\n' "$rules" | grep -Fq "table inet ${NFT_TABLE:-dc3_lab}"; then
  ok "isolation rules scoped to inet ${NFT_TABLE:-dc3_lab}"
else
  bad "isolation rules not scoped to inet ${NFT_TABLE:-dc3_lab}"
fi

# 10. IPv4 helpers.
if bash -c "$load; is_ipv4 10.30.0.21 && ipv4_in_cidr 10.30.0.21 10.30.0.0/24 && ! ipv4_in_cidr 10.30.1.21 10.30.0.0/24 && [[ \$(cidr_broadcast 10.30.0.0/24) == 10.30.0.255 ]]"; then
  ok "IPv4/CIDR helpers"
else
  bad "IPv4/CIDR helpers"
fi

# 11. Vendor slot resolution warns and falls back without failing.
slot="$(bash -c "$load; VM_IMAGE[srv-main-01]=fw-csr1000v.qcow2; VM_IMAGE_FALLBACK[srv-main-01]=master/master.qcow2; master_image_path srv-main-01" 2>/dev/null)"
if [[ "$slot" == "$ROOT/master/master.qcow2" ]]; then
  ok "vendor slot falls back to configured base"
else
  bad "vendor slot fallback (got: $slot)"
fi
if bash -c "$load; VM_IMAGE[srv-main-01]=fw-csr1000v.qcow2; image_slot_missing srv-main-01" >/dev/null 2>&1; then
  ok "vendor slot absence detected"
else
  bad "vendor slot absence not detected"
fi

# 12. Offline power-to-compute policy, safety, CLI, and fake-double tests.
if python3 tests/test-power-daemon.py; then
  ok "power-daemon offline tests"
else
  bad "power-daemon offline tests"
fi

# 13. tier3-dc profile loads and validates.
if bash -c "set -euo pipefail; ACTIVE_PROFILE=tier3-dc; $load; config_validate" >/dev/null 2>&1; then
  ok "tier3-dc profile validates"
else
  bad "tier3-dc profile validates"
fi
count="$(bash -c "set -euo pipefail; ACTIVE_PROFILE=tier3-dc; $load; printf '%s' \"\${#VM_LIST[@]}\"")"
if [[ "$count" == "12" ]]; then ok "tier3-dc roster size = 12"; else bad "tier3-dc roster size (got $count)"; fi

# 13b. dc-fabric profile loads and validates (unified role model: the
# gateway/ctrl-*/compute/storage vocabulary must pass alongside main|standby|node).
if bash -c "set -euo pipefail; ACTIVE_PROFILE=dc-fabric; $load; config_validate" >/dev/null 2>&1; then
  ok "dc-fabric profile validates"
else
  bad "dc-fabric profile validates"
fi
count="$(bash -c "set -euo pipefail; ACTIVE_PROFILE=dc-fabric; $load; printf '%s' \"\${#VM_LIST[@]}\"")"
if [[ "$count" == "8" ]]; then ok "dc-fabric roster size = 8"; else bad "dc-fabric roster size (got $count)"; fi
if bash -c "set -euo pipefail; ACTIVE_PROFILE=dc-fabric; $load; config_validate" 2>&1 | grep -q 'invalid role'; then
  bad "dc-fabric roles rejected by validation"
else
  ok "dc-fabric roles accepted (unified model)"
fi
# topology replacement: dc-fabric networks must not leak tier3 bridges
if bash -c "set -euo pipefail; ACTIVE_PROFILE=dc-fabric; $load; printf '%s' \"\${NET_BRIDGE[fabric]:-}\"" | grep -q '^br-dc-fab$'; then
  ok "dc-fabric topology replaces tier3 defaults"
else
  bad "dc-fabric topology replacement"
fi

# 14. Operational scripts contain no literal lab hostnames or IPs; values live
# in config.sh / the active profile. Comments, docs, and tests are excluded.
mapfile -t op_scripts < <(printf '%s\n' lab-manager.sh fault.sh lib/*.sh profiles/tier3-dc/provision.sh \
  profiles/tier3-dc/guest-fabric.sh profiles/tier3-dc/path-health.sh \
  profiles/tier3-dc/health.sh profiles/tier3-dc/drills.sh)
hostnames_re="$(bash -c "ACTIVE_PROFILE=tier3-dc; $load; printf '%s' \"\${VM_LIST[*]}\"" | tr ' ' '|')"
literal_hits=""
for script in "${op_scripts[@]}"; do
  hits="$(grep -nE "\\b(${hostnames_re})\\b" "$script" | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
  [[ -n "$hits" ]] && literal_hits+="${script}: ${hits}"$'\n'
done
if [[ -z "$literal_hits" ]]; then
  ok "no literal VM hostnames in operational scripts"
else
  printf '%s' "$literal_hits" >&2
  bad "literal VM hostnames in operational scripts"
fi

ip_literal_re='([0-9]{1,3}\.){3}[0-9]{1,3}'
ip_hits=""
for script in profiles/tier3-dc/provision.sh profiles/tier3-dc/guest-fabric.sh \
  profiles/tier3-dc/path-health.sh profiles/tier3-dc/health.sh profiles/tier3-dc/drills.sh; do
  hits="$(grep -nE "$ip_literal_re" "$script" | grep -vE '^[0-9]+:[[:space:]]*#' | grep -vE '127\.[0-9]+\.[0-9]+\.[0-9]+' || true)"
  [[ -n "$hits" ]] && ip_hits+="${script}: ${hits}"$'\n'
done
if [[ -z "$ip_hits" ]]; then
  ok "no literal IPs in fabric/tier3 scripts"
else
  printf '%s' "$ip_hits" >&2
  bad "literal IPs in fabric/tier3 scripts"
fi

# 15. Read-only status-json contract (stdout JSON, no lab mutation).
if python3 tests/test-status-json.py >/dev/null; then
  ok "status-json contract tests"
else
  bad "status-json contract tests"
fi

# 16. LLDP plan touches only lab-managed bridges.
lldp_plan="$(bash -c "ACTIVE_PROFILE=tier3-dc; $load; net_lldp_mask_planned" | sort -u)"
managed="$(bash -c "ACTIVE_PROFILE=tier3-dc; $load; for n in \"\${NET_LIST[@]}\"; do net_is_managed \"\$n\" && printf '%s\\n' \"\${NET_BRIDGE[\$n]}\"; done" | sort -u)"
if [[ -n "$lldp_plan" && "$lldp_plan" == "$managed" ]]; then
  ok "LLDP mask plan names only managed bridges"
else
  bad "LLDP mask plan mismatch (plan: ${lldp_plan//$'\n'/, } managed: ${managed//$'\n'/, })"
fi

# 17. Provision render mode is variable-driven and idempotent.
render_leaf="$(MODE=render HOST=leaf-a1 ROLE=main IP=10.255.0.17 PROFILE=tier3-dc NETS=oob,path-a \
  PATH_SIDE=path-a NODE_GROUP=leaf FABRIC_PEERS="spine-a:path-a spine-b:path-a" \
  FABRIC_ASN_MMR=65001 FABRIC_ASN_FW=65002 FABRIC_ASN_FABRIC=65100 FABRIC_ASN_EVPN=65100 \
  FABRIC_VLAN_SERVER_A=110 FABRIC_VLAN_SERVER_B=120 FABRIC_VNI_SERVER_A=10110 FABRIC_VNI_SERVER_B=10120 \
  FABRIC_SERVER_NET_A=10.130.0.0/24 FABRIC_SERVER_NET_B=10.140.0.0/24 \
  FABRIC_VTEP_NET_A=10.254.30.0/24 FABRIC_VTEP_NET_B=10.254.40.0/24 \
  FABRIC_LOCAL_VTEP=10.254.30.11 FABRIC_REMOTE_VTEP=10.254.40.11 \
  PEER_SPINE_A_PATH_A=10.30.0.25 PEER_SPINE_B_PATH_A=10.30.0.26 \
  FW_VIP_PATH_A=10.30.0.254 FW_VIP_PATH_B=10.40.0.254 FW_VRRP_TRANSIT_VIP=10.200.0.254 \
  bash profiles/tier3-dc/provision.sh 2>/dev/null)"
for needle in 'router bgp 65100' 'neighbor 10.30.0.25 remote-as 65100' 'advertise-all-vni' 'network 10.130.0.0/24' 'network 10.254.30.11/32'; do
  if printf '%s\n' "$render_leaf" | grep -Fq "$needle"; then
    ok "leaf render: $needle"
  else
    bad "leaf render missing: $needle"
  fi
done
if printf '%s\n' "$render_leaf" | grep -Fq 'route-reflector-client'; then
  bad "leaf render must not be a route reflector"
else
  ok "leaf render has no route-reflector-client"
fi

render_spine="$(MODE=render HOST=spine-a ROLE=main IP=10.255.0.15 PROFILE=tier3-dc NETS=oob,transit,path-a,path-b \
  PATH_SIDE=path-a NODE_GROUP=spine FABRIC_PEERS="fw-a:transit fw-b:transit leaf-a1:path-a leaf-b1:path-b" \
  FABRIC_ASN_MMR=65001 FABRIC_ASN_FW=65002 FABRIC_ASN_FABRIC=65100 FABRIC_ASN_EVPN=65100 \
  FABRIC_SERVER_NET_A=10.130.0.0/24 FABRIC_SERVER_NET_B=10.140.0.0/24 \
  FABRIC_VTEP_NET_A=10.254.30.0/24 FABRIC_VTEP_NET_B=10.254.40.0/24 \
  FW_VIP_PATH_A=10.30.0.254 FW_VIP_PATH_B=10.40.0.254 FW_VRRP_TRANSIT_VIP=10.200.0.254 \
  PEER_FW_A_TRANSIT=10.200.0.23 PEER_FW_B_TRANSIT=10.200.0.24 PEER_LEAF_A1_PATH_A=10.30.0.27 PEER_LEAF_B1_PATH_B=10.40.0.28 \
  bash profiles/tier3-dc/provision.sh 2>/dev/null)"
if printf '%s\n' "$render_spine" | grep -Fq 'route-reflector-client'; then
  ok "spine render: route-reflector-client"
else
  bad "spine render missing route-reflector-client"
fi
if printf '%s\n' "$render_spine" | grep -Fq 'next-hop-self force'; then
  ok "spine render: next-hop-self force"
else
  bad "spine render missing next-hop-self force"
fi

render_fw="$(MODE=render HOST=fw-a ROLE=main IP=10.255.0.13 PROFILE=tier3-dc NETS=oob,transit,path-a,path-b \
  NODE_GROUP=fw PATH_SIDE=none FABRIC_PEERS="mmr-a:transit mmr-b:transit spine-a:transit spine-b:transit leaf-a1:path-a leaf-b1:path-b" \
  FABRIC_ASN_MMR=65001 FABRIC_ASN_FW=65002 FABRIC_ASN_FABRIC=65100 FABRIC_ASN_EVPN=65100 \
  FABRIC_SERVER_NET_A=10.130.0.0/24 FABRIC_SERVER_NET_B=10.140.0.0/24 \
  FABRIC_VTEP_NET_A=10.254.30.0/24 FABRIC_VTEP_NET_B=10.254.40.0/24 \
  FW_VIP_PATH_A=10.30.0.254 FW_VIP_PATH_B=10.40.0.254 FW_VRRP_TRANSIT_VIP=10.200.0.254 \
  FW_VRRP_ID_TRANSIT=51 FW_VRRP_ID_PATH_A=52 FW_VRRP_ID_PATH_B=53 FW_VRRP_AUTH=dc3lab \
  FW_VRRP_PRIORITY_MASTER=120 FW_VRRP_PRIORITY_BACKUP=110 FABRIC_FW_PRIMARY=fw-a FABRIC_FW_SECONDARY=fw-b \
  TRANSIT_IP=10.200.0.23 PATH_A_IP=10.30.0.23 PATH_B_IP=10.40.0.23 \
  TRANSIT_IFACE=ens4 PATH_A_IFACE=ens5 PATH_B_IFACE=ens6 \
  PEER_FW_B_TRANSIT=10.200.0.24 PEER_FW_B_PATH_A=10.30.0.24 PEER_FW_B_PATH_B=10.40.0.24 \
  bash profiles/tier3-dc/provision.sh 2>/dev/null)"
for needle in 'vrrp_instance VI_TRANSIT' 'vrrp_instance VI_PATH_A' 'vrrp_instance VI_PATH_B' 'virtual_router_id 52' '10.30.0.254/24'; do
  if printf '%s\n' "$render_fw" | grep -Fq "$needle"; then
    ok "fw render: $needle"
  else
    bad "fw render missing: $needle"
  fi
done


printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
