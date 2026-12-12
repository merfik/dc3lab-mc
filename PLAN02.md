# datacenter-L-III Rebuild — Continuation Plan (handoff)

**Repo:** `/opt/qemu/datacenter-L-III` · **Source plan:** `/home/mike/.local/share/kilo/plans/1797024733444-tier3-dc-lab-rebuild-plan.md` · **Live checklist:** `PLAN.md` in repo root.

## Where things stand (verified on disk 2026-12-12)

### Done & committed (git, branch `main`, 7 commits)
1. **Phase 0** — `git init`, pre-rebuild snapshot, corrupted `status.sh` (a JAR) deleted with evidence in `logs/rebuild-evidence.log`, `ser2net` apt-installed (systemd unit disabled; lab manages its own instance), `AGENTS.md` truncation completed, `master/master.qcow2` chmod 0444, obsolete raw-QEMU scripts deleted.
2. **Phase 1** — foundation ported from `/opt/qemu/copy lab/lab-copt1`: `lib/{logging,host,ssh,qcow2,net,bmc}.sh`, rewritten `config.sh` (dynamic `LAB_ROOT`, `dc3-*` isolation naming, minimal 2-VM base roster, vendor-slot fallback map, capacity gates, `config_validate`), `lab-manager.sh` (doctor/build/start/stop/reboot/provision/smoke-check/build-image/net-reload/reset/destroy; `--profile/--host/--boot-mode/-y`), `fault.sh`, templates, `profiles/base/`, `config.local.sh.example`, `tests/run.sh` (41 assertions green at last run).
3. **Phase 2** — `lib/net.sh` renders oob/transit/path-a/path-b + external `wan` (libvirt `default`); scoped `inet dc3_lab` with Path A↔B air-gap DROP verified live on host (`nft -f` apply/list/delete); `net-reload` refuses while domains run; nft/tc mutations wrapped in `run_root`.
4. **Phase 3** — `build-image` = offline NBD+chroot bake (no guest boot). Produces `images/master-debian.qcow2` (cloud-init + curl/jq/lldpd/tcpdump/keepalived) and `images/master-net.qcow2` (+ frr/frr-pythontools/openvswitch-switch, bgpd=yes). **Key discovery:** the upstream base has NO cloud-init and a dangling `/etc/resolv.conf` symlink (`../run/...`), so the originally planned throwaway-boot bake could not work; the chroot bake replaces resolv.conf with a real file (host nameservers 1.1.1.1), enables cloud-init.target, pins `datasource_list: [NoCloud, None]`. Also fixed en route: NBD `EXIT`-trap scoping in `with_nbd_mount`, `if ! cmd; then rc=$?` negation bug, error propagation in `chroot_run`. Vendor slots warn + fall back (`VM_IMAGE_FALLBACK`), never fail.

### Done in working tree (NOT yet committed)
- `profiles/tier3-dc/` (new dir): `profile.conf` — 12-node roster (mmr-a/b, fw-a/b drone-slot `fw-opnsense.qcow2` + fallback `master-debian.qcow2`, spine-a/b, leaf-a1/b1, srv-main-01/02, srv-standby-01, bms-node-01; OOB 10.255.0.11–22, MACs `52:54:00:dc:30:1x`, 512 MB net nodes / 1024 MB fw+servers); `provision.sh` (Phase 4 scope, non-fatal offline installs); `health.sh` (identity + vtysh presence).
- `lab-manager.sh`: `build-image` invalidates stale checksum files after a bake; debian bake adds curl/jq/lldpd/tcpdump/keepalived.
- `lib/qcow2.sh`: vendor-fallback warnings deduped per host per invocation.
- `profiles/tier3-dc/provision.sh`: package installs non-fatal (guests other than mmr-a/b have no WAN).

### Current live state (post-abort)
- `images/master-debian.qcow2` + `images/master-net.qcow2` exist (re-baked with extra packages, chmod 0444).
- Lab was `destroy`ed after the first successful build, so: no dc3 libvirt networks (torn down incl. `inet dc3_lab` table), no tier3 domains, vbmc entries for tier3 unregistered (lab-copt1's `dc-*` on 6231–6238 untouched).
- `.state/checksums/master-*.sha256*` deleted (next build re-records).
- One leftover: `overlays/mmr-a.qcow2` from an aborted rebuild. Build is idempotent — re-running `build` reuses/rebases it; no manual cleanup needed.
- Nothing is running; no lab-manager process active.

### Known stale bits (cosmetic)
- `PLAN.md` Phase 1 checkboxes were never ticked though the work is done+committed. Tick them when committing the Phase 4 working-tree changes.
- `lib/oob.sh` does not exist yet (Phase 7); domain template already reserves the unix serial socket path.

## Remaining work (in order)

### Finish Phase 4 — roster lifecycle gate
1. Commit working tree (tier3 profile + lab-manager/qcow2 tweaks) after `tests/run.sh` green.
2. `./lab-manager.sh --profile tier3-dc doctor` — expect vendor-slot warnings for fw-a/fw-b only.
3. `./lab-manager.sh --profile tier3-dc build` — networks, 12 overlays (relative backing), seeds, domains, vbmc 6251–6262, sushy 8001.
4. `./lab-manager.sh --profile tier3-dc start` — 12 guests boot (~2–4 min); cloud-init applies seeds.
5. `./lab-manager.sh --profile tier3-dc provision` then `smoke-check` — gate: SSH on OOB IPs, systemd clean, BMC answers via IPMI **and** Redfish, relative backing verified on all overlays (`qemu-img info --backing-chain`).

### Phase 5 — fabric configuration
- Extend `profiles/tier3-dc/provision.sh`: FRR eBGP underlay on transit (ASNs in profile.conf: MMR 65001, FW 65002, spine 65003), iBGP EVPN spine↔leaf (AS 65100, spines as RR), VXLAN VNI 1010 for server VLAN 10, fw VRRP on transit/path-a/path-b VIPs (keepalived on fallback nodes), LLDP enabled everywhere.
- Write `profiles/tier3-dc/cabling.md` (explicit NIC↔NIC matrix) and `configs/frr/` templates (host-side files pushed by provision).
- Extend `health.sh`: ping matrix, `vtysh -c "show bgp evpn summary"`, `ovs-vsctl` VXLAN sanity, LLDP vs cabling.md.
- `profiles/tier3-dc/drills.sh`: drop spine-a (power-cut) → traffic converges via spine-b/path-b.

### Phase 6 — OT/BMS layer
- `ot/snmpsim/` agents (APC PowerNet PDU, UPS, chiller MIB data; snmpsim via pip), Modbus TCP simulator for breaker registers (bind path-a/path-b gateway IPs, ports from config), OpenPLC + FUXA configs/compose stubs (host-side, decision via `doctor` docker detection; systemd default).
- `ot/power-daemon.py`: poll breaker registers; Path A breaker OPEN + Path B heartbeat lost → `ipmitool chassis power off` srv-main-01/02 via vbmc ports 6259/6260; restore → power on. Dry-run default, `--arm` required. Logs to `logs/power-events.log`.
- Gate: flip breaker via CLI/HMI → servers off; restore → on.

### Phase 7 — OOB console & fault engine
- `lib/oob.sh`: ser2net (fallback socat) generation per node, console ports 5001+index on OOB bridge IP (10.255.0.1), pidfile in STATE_DIR, cleanup traps; `console <node>` command in lab-manager.
- Extend `fault.sh`: `path-failure`, `fw-failover`, `power-loss` chaos scenarios (existing port already has net-lag/loss/drop, partition, disk-slow, power-cut, bmc-reset, boot-dev, status, reset).
- `status` dashboard: VM state, IPs, qdiscs, fault rules, BMC daemons, OT services.
- Gate: every fault scenario executes, then `fault.sh reset` restores baseline.

### Phase 8 — validation, portability, docs
- Extend `tests/run.sh` (already has: syntax, shellcheck, config_validate, derived addresses, air-gap text, vendor fallback, status.sh-is-shell). Add: tier3-dc profile loads + validates (ACTIVE_PROFILE=tier3-dc config_validate), 12-node render sanity.
- Portability proof: `mv` repo to a different path → `reboot && smoke-check` with zero edits (relative backing + dynamic rebase).
- Acceptance sweep: doctor clean (except expected vendor warnings), base profile build+smoke, tier3 build+smoke+drills, `grep -rnEi "nftmc|replication\.sh" --exclude-dir=.git .` = 0 operational matches.
- Generate `README.md` (quickstart, apt deps, topology, cabling matrix, CLI + OT walkthrough); tick PLAN.md; final commit.

## Constraints to keep (from AGENTS.md)
- No hardcoded paths/IPs/hostnames in operational scripts — everything in `config.sh` / `config.local.sh` / profile.conf. `dc3-*` naming, vbmc 6251+, sushy 8001 isolate this lab from the LIVE lab-copt1 on the same host (never touch its domains/networks/ports).
- Every `.sh`: `#!/usr/bin/env bash` + `set -euo pipefail`; `bash -n` + `shellcheck -x` zero errors (`tests/run.sh` gate) before any commit.
- nft mutations only in `inet dc3_lab` / `inet dc3_lab_fault`; tc only on lab veths. Power operations only against domains in the active profile's `VM_LIST`.
- `master/master.qcow2` immutable (0444); baked bases also 0444; overlays use relative backing + metadata-only rebase before start.
