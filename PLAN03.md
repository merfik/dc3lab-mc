# PLAN.md — Tier-3 DC Lab Rebuild (live checklist)

Source of truth: `/home/mike/.local/share/kilo/plans/1797024733444-tier3-dc-lab-rebuild-plan.md`.
Each phase ends green (`bash -n` + `shellcheck -x` + `tests/run.sh`) before the next begins.

## Host-state deviations from the plan (config-level only)
- lab-copt1 shares this host and is LIVE: `vbmcd` occupies IPMI ports 6231–6238 with domains
  `dc-*`; libvirt networks `dc-oob/dc-fabric/dc-workload/dc-storage` own bridges
  `br-dc-oob/br-dc-fab/br-dc-wrk/br-dc-str`; sushy default 8000.
- Therefore this lab uses `dc3-*` network names, `br-dc3-*` bridges, nft tables
  `inet dc3_lab` / `inet dc3_lab_fault`, vbmc ports 6251–6262, sushy port 8001.
  All values live in `config.sh`; nothing is hardcoded in operational scripts.

## Phase 0 — Safety net & hygiene
- [x] `git init -b main`; pre-rebuild snapshot committed
- [x] Corrupted `status.sh` (JAR) deleted; evidence in `logs/rebuild-evidence.log` + commit
- [x] Host deps installed (`ser2net`; `vbmc`, `sushy-emulator`, `python3-bcrypt`, `jq`, `unzip` already present)
- [x] `master/master.qcow2` chmod 0444 (immutable, per doctor check)
- [x] `AGENTS.md` completed (truncation fixed from lab-copt1 reference, Tier-3 scope)
- [x] `PLAN.md` updated (this file)

## Phase 1 — Foundation port (from lab-copt1)
- [ ] `lib/{logging,host,ssh,qcow2,net,bmc,oob}.sh` ported and adapted
- [ ] `config.sh` rewritten: dynamic `LAB_ROOT`, `dc3-*` networks, 12-VM schema, `config_validate`
- [ ] `config.local.sh.example` written; `templates/*.tmpl` ported
- [ ] `lab-manager.sh` rewritten with lab-copt1 CLI contract
- [ ] `tests/run.sh` ported and green (bash -n + shellcheck -x + config assertions)

## Phase 2 — Network fabric & air-gap
- [x] `lib/net.sh`: render oob/transit/path-a/path-b; scoped `inet dc3_lab` air-gap (path-a↔path-b DROP)
- [x] `net-reload` refuses while lab domains run; drift detection on start
- [x] Bridge/CIDR + air-gap assertions in `tests/run.sh` (live `nft -f` apply/list/delete verified on host)

## Phase 3 — Images & vendor slots
- [x] `build-image`: offline NBD+chroot bake of `images/master-debian.qcow2` (cloud-init) + `images/master-net.qcow2` (frr/frr-pythontools/openvswitch-switch/lldpd; bgpd=yes). Base image ships NO cloud-init and a dangling resolv.conf symlink, so the planned throwaway boot cannot work; the bake replaces `/etc/resolv.conf` and enables cloud-init.target, verified inside the baked image
- [x] Vendor slot warnings in `doctor`/`build` (warn + expected path, `VM_IMAGE_FALLBACK` honored)
- [ ] Relative backing verified for all overlays (checked at Phase 4 build/start)

## Phase 4 — Node roster & lifecycle
- [ ] `profiles/tier3-dc/profile.conf`: 12-node roster (§4.3 of plan)
- [ ] `templates/domain.xml.tmpl` extended: 1–3 NICs, serial unix socket, per-node boot mode
- [ ] vbmc (6251+) + sushy (8001) registration for all 12 nodes
- [ ] `build && start && smoke-check` green for tier3-dc (SSH/OOB, systemd, IPMI + Redfish)

## Phase 5 — Fabric configuration
- [ ] `provision.sh`: FRR eBGP underlay (MMR↔FW↔spine), iBGP EVPN spine↔leaf, VXLAN, server SVIs, fw VRRP/HA
- [ ] `health.sh`: ping matrix, BGP EVPN summary, OVS VXLAN sanity, LLDP matrix vs `cabling.md`
- [ ] `drills.sh`: spine-a drop → convergence via spine-b

## Phase 6 — OT/BMS layer & power-to-compute
- [ ] `ot/`: snmpsim agents (APC PowerNet PDU, UPS, chiller), OpenPLC/FUXA configs + compose/systemd
- [ ] `ot/power-daemon.py`: breaker poll → OOB fencing of srv-main-* (dry-run default, `--arm` required)
- [ ] Gate: breaker flip → servers power off; restore → power on; `logs/power-events.log`

## Phase 7 — OOB console & fault engine
- [ ] `lib/oob.sh`: ser2net/socat console shim per node; `console <node>`; cleanup traps
- [ ] `fault.sh`: + `path-failure`, `fw-failover`, `power-loss` chaos scenarios
- [ ] `status` dashboard (VM state, IPs, qdiscs, fault rules, BMC, OT services)
- [ ] Every fault scenario + `fault.sh reset` baseline restore

## Phase 8 — Validation, docs, portability proof
- [ ] `tests/run.sh`: syntax, shellcheck, config_validate, addresses, air-gap, vendor warnings, status.sh-is-shell assertion
- [ ] Portability: relocate repo → `reboot && smoke-check` zero edits
- [ ] Acceptance sweep: doctor, base + tier3-dc build/smoke/drills, `grep -rnEi "nftmc|replication\.sh"` = 0
- [ ] `README.md` generated; final commit
