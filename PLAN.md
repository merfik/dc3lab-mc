# PLAN.md — Tier-3 DC Lab Rebuild (live checklist)

Sources (reference): `PLAN01.md` (original design), `PLAN02.md` (handoff), `PLAN03.md` (status snapshot).
This file is the canonical live checklist. Each phase ends green (`bash -n` + `shellcheck -x` + `tests/run.sh`) before the next begins.

## Host-state deviations / safety notes (config-level only)
- lab-copt1 shares this host and is LIVE: `vbmcd` owns IPMI ports 6231–6238 for `dc-*`; libvirt networks `dc-oob/dc-fabric/dc-workload/dc-storage` own `br-dc-oob/br-dc-fab/br-dc-wrk/br-dc-str`; sushy default 8000.
- This lab uses `dc3-*` network names, `br-dc3-*` bridges, nft tables `inet dc3_lab` / `inet dc3_lab_fault`, vbmc ports 6251+, sushy port 8001. All values live in `config.sh`; no hardcoded operational paths/IPs/hostnames.
- Never touch non-`dc3-*` libvirt domains/networks, non-lab vbmc entries, or host-global firewall state.

## Phase 0 — Safety net & hygiene
- [x] `git init -b main`; pre-rebuild snapshot committed
- [x] Corrupted `status.sh` (JAR) deleted; evidence in `logs/rebuild-evidence.log` + commit
- [x] Host deps installed (`ser2net`; `vbmc`, `sushy-emulator`, `python3-bcrypt`, `jq`, `unzip` already present)
- [x] `master/master.qcow2` chmod 0444 (immutable)
- [x] `AGENTS.md` completed (truncation fixed, Tier-3 scope)
- [x] `PLAN.md` canonicalized (this file)

## Phase 1 — Foundation port (from lab-copt1)
- [x] `lib/{logging,host,ssh,qcow2,net,bmc}.sh` ported and adapted
- [x] `config.sh` rewritten: dynamic `LAB_ROOT`, `dc3-*` networks, VM/BMC schema, `config_validate`
- [x] `config.local.sh.example` written; `templates/*.tmpl` ported
- [x] `lab-manager.sh` rewritten with lab-copt1 CLI contract
- [x] `tests/run.sh` ported and green (`bash -n` + `shellcheck -x` + config assertions)

## Phase 2 — Network fabric & air-gap
- [x] `lib/net.sh`: render oob/transit/path-a/path-b; scoped `inet dc3_lab` air-gap (path-a<->path-b DROP)
- [x] `net-reload` refuses while lab domains run; drift detection on start
- [x] Bridge/CIDR + air-gap assertions in `tests/run.sh` (live `nft -f` apply/list/delete verified on host)

## Phase 3 — Images & vendor slots
- [x] `build-image`: offline NBD+chroot bake of `images/master-debian.qcow2` (cloud-init) + `images/master-net.qcow2` (frr/frr-pythontools/openvswitch-switch/lldpd; bgpd=yes)
- [x] Vendor slot warnings in `doctor`/`build` (warn + expected path, `VM_IMAGE_FALLBACK` honored)
- [ ] Relative backing verified for all overlays (checked at Phase 4 build/start)

## Phase 4 — Node roster & lifecycle
- [x] `profiles/tier3-dc/profile.conf`: 12-node roster (MMR/FW/spine/leaf/srv/bms)
- [x] `templates/domain.xml.tmpl`: 1-3 NICs, serial unix socket, per-node boot mode
- [x] vbmc (6251+) + sushy (8001) registration for roster
- [ ] `build && start && smoke-check` green for tier3-dc (SSH/OOB, systemd, IPMI + Redfish)

## Phase 5 — Fabric configuration (baseline complete at `4f793bf`; recovery fixes `1e37d6f`)
- [x] `provision.sh`: FRR eBGP underlay + spine-leaf mesh, EVPN readiness + minimal VXLAN, transit fw VRRP baseline
- [x] `health.sh`: BGP/EVPN summary + OVS VXLAN + feasible ping matrix; LLDP best-effort
- [x] `drills.sh`: spine-a drop → convergence via spine-b (verified `drill_rc=0`, full smoke green)

### Phase 5+ backlog (complete; see `PLAN-PHASE5-PLUS.md`)
- [x] Server SVIs on leaves + full EVPN/VXLAN dataplane (Linux bridge + kernel VXLAN, MTU 1450, EVPN Type-2/3)
- [x] Verified iBGP EVPN overlay: single fabric AS 65100 with spines as route reflectors (deviation from PLAN01 documented)
- [x] Full per-path fw-a/fw-b VRRP/HA beyond transit VIP (3 tracked keepalived instances, path VIPs `.254`)
- [x] LLDP: honest QEMU shared-bridge limitation documented; default off with MAC/bridge topology verification, scoped `group_fwd_mask` opt-in
- [x] Full MMR↔server ping matrix via Path A/B + server SVIs (strict drills: spine, FW, path-A access, FW path-A failovers)

## Phase 6 — OT/BMS layer & power-to-compute
- [x] `ot/power-daemon.py` offline policy: complete breaker truth table in `SPEC.md`; UNKNOWN fail-safe; single-feed N+1; dual-feed `srv-main-*` fencing
- [x] Safety: `srv-main-*` + active `VM_LIST` + `BMC_IPMI_PORT` allowlist; no srv-standby/sibling targets; env-only BMC credentials; no secret logs
- [x] CLI: `--once`, `--dry-run` (default), `--arm`, `--auto-restore`, `--hold-down-sec`, `--poll-interval`, `--log-file`; restoration requires hold-down + `--arm`
- [x] Injectable `BreakerReader` + `BMCRunner`; `SafeBMCRunner`; `IPMIBMCRunner`; offline unit tests + local fake smoke; no live `--arm`
- [ ] `ot/`: snmpsim agents (APC PowerNet PDU, UPS, chiller), OpenPLC/FUXA configs + compose/systemd
- [ ] Live gate (not run): breaker flip → servers power off; restore → power on; `logs/power-events.log`
- [ ] Live `--arm` test on srv-main-01 (explicitly paused pending separate authorization)

## Phase 7 — OOB console & fault engine
- [ ] `lib/oob.sh`: ser2net/socat console shim per node; `console <node>`; cleanup traps
- [ ] `fault.sh`: + `path-failure`, `fw-failover`, `power-loss` chaos scenarios
- [ ] `status` dashboard (VM state, IPs, qdiscs, fault rules, BMC, OT services)
- [ ] Every fault scenario + `fault.sh reset` baseline restore

## Phase 8 — Validation, docs, portability proof
- [ ] `tests/run.sh`: syntax, shellcheck, config_validate, addresses, air-gap, vendor warnings, tier3 profile sanity
- [ ] Portability: relocate repo → `reboot && smoke-check` zero edits
- [ ] Acceptance sweep: doctor, base + tier3-dc build/smoke/drills, `grep -rnEi "nftmc|replication\.sh" --exclude-dir=.git .` = 0
- [ ] `README.md` generated; final commit
