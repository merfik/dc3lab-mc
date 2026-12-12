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
  'VM_ROLE[srv-main-01]="gateway"'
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


printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
