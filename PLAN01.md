# Tier-3 Data Center Lab Rebuild — `datacenter-L-III`

**Plan file:** /home/mike/.local/share/kilo/plans/1797024733444-tier3-dc-lab-rebuild-plan.md
**Repo:** `/opt/qemu/datacenter-L-III` (not a git repo) · **Host:** Debian, KVM available · **Date:** 2026-12-11

## 1. Goal

Rebuild the old 8-VM QEMU/TAP lab in `/opt/qemu/datacenter-L-III` into the Tier-3 data-center
emulation described in `SPEC.md` (vendor-equivalent core routers, HA firewall pair, spine-leaf
fabric with Path A/B air-gap, OOB management plane, BMS/OT simulation, coupled power-to-compute
logic), while fully satisfying the `AGENTS.md` contract (portability, config-driven topology,
relative qcow2 chains, scoped nftables, BMC fencing safety).

## 2. Decisions (user-confirmed)

1. **Scope:** Full Tier-3 rebuild of this repo; reuse the proven architecture from
   `/opt/qemu/copy lab/lab-copt1` (libvirt/virsh, `lib/` modules, profiles, dual-BMC) instead of
   patching the broken old scripts.
2. **Appliances:** Open-source core images (free downloads) + **vendor drop-in slots** in config
   so licensed qcow2s (CSR1000v, FortiGate-VM, vEOS, …) can replace nodes later with zero code
   changes.
3. **BMC plane:** `vbmc` (IPMI) + `sushy-emulator` (Redfish) — no OpenBMC guests. The
   power-to-compute daemon drives fencing via `ipmitool`/Redfish over the OOB net.

## 3. Current-state audit (facts the implementer must know)

- `config.sh:3` hardcodes `BASE_DIR="/opt/qemu/lab"` → violates portability mandate.
- `status.sh` is **corrupted**: a 2.4 MB Java JAR (Android update-binary), yet sourced as shell by
  `lab-manager.sh:5` → `show_status` is broken. Must be deleted and rewritten.
- `AGENTS.md` is truncated mid-sentence (§2 items 2/5, §4 cut off). Complete it from the intact
  reference at `/opt/qemu/copy lab/lab-copt1/AGENTS.md` (adapted to this repo's Tier-3 scope).
- Old scripts use raw QEMU taps + iptables; guest provisioning needs `virt-customize`
  (**missing on host**). New design uses libvirt + cloud-init instead (no libguestfs needed).
- Host tools present: `qemu-system-x86_64`, `qemu-img`, `virsh`, `ipmitool`, `socat`,
  `tc`/`iptables`/`nft` (in `/usr/sbin`), `python3`, `shellcheck`, `unzip`.
  Missing (install in Phase 0): `vbmc` (python3-virtualbmc), `sushy-emulator` (python3-sushy-tools
  + python3-bcrypt), `jq`, `frr`/`frr-tools` guest-side only, `snmpsim` (pip), `ser2net`.
- `master/master.qcow2` (~950 MB, Debian 13 amd64 cloud base) is reusable as the server base.
  Must never be mutated; overlays only.
- Sibling duplicates exist (`/opt/qemu/datacentre-layout2` is a file-identical copy; `copy lab/*`
  are prior iterations). Do not modify them; treat `lab-copt1` as read-only reference.
- Old runtime state at `/opt/qemu/lab/.state` contains root-owned junk mount dirs
  (`mnt-dc-*.qcow2`) — unrelated to this repo; leave alone.

## 4. Target architecture

### 4.1 Repository layout (adopted from lab-copt1, extended for Tier-3)

```
datacenter-L-III/
├── AGENTS.md  SPEC.md  PLAN.md  README.md     # AGENTS.md completed; README generated last
├── config.sh                # LAB_ROOT dynamic; NET_*/VM_* schema; zero hardcoded paths
├── config.local.sh.example  # gitignored host overrides
├── lab-manager.sh           # doctor|build|start|stop|reboot|provision|smoke-check|status|net-reload|reset|destroy
├── fault.sh                 # net-lag|net-loss|net-drop|partition|disk-slow|power-cut|bmc-reset|boot-dev|chaos|status|reset
├── lib/                     # logging.sh host.sh ssh.sh qcow2.sh net.sh bmc.sh oob.sh (ported from lab-copt1, then extended)
├── templates/               # domain.xml.tmpl network.xml.tmpl sushy.conf.tmpl cloud-init seeds per role
├── profiles/
│   ├── base/                # minimal verification profile (from lab-copt1)
│   └── tier3-dc/            # full SPEC topology: profile.conf provision.sh health.sh drills.sh
├── ot/                      # BMS/OT layer (Phase 6)
│   ├── power-daemon.py      # Modbus poll → OOB fencing
│   ├── snmpsim/             # APC PowerNet MIB / PDU-UPS-Chiller agent data
│   └── openplc/ fuxa/       # configs + compose files
├── images/ overlays/ keys/ .state/ logs/ tests/
└── master/                  # existing master.qcow2 (immutable base)
```

### 4.2 Network schema (config-driven, `NET_*` arrays)

| Logical net | Bridge | CIDR | Purpose | NAT |
|---|---|---|---|---|
| `oob` | `br-dc-oob` | 10.255.0.0/24 | OOB mgmt: mgmt0 of every node, BMC endpoints, console shim | false |
| `transit` | `br-dc-trn` | 10.200.0.0/24 | MMR↔FW↔spine point-to-point routing (VLAN-per-link or /30s) | false |
| `path-a` | `br-dc-pa` | 10.30.0.0/24 | Path A leaf/underlay + A-side server NICs | false |
| `path-b` | `br-dc-pb` | 10.40.0.0/24 | Path B leaf/underlay + B-side server NICs | false |
| `wan` | libvirt default NAT | — | upstream/softwire access for images & apt | true |

- **Air-gap rule (SPEC §wiring-1):** nftables forward rules DROP path-a↔path-b except explicit
  failover allowances (fw HA sync, dual-homed server NICs are guest-local so unaffected).
- **Host safety:** all rules scoped to table `inet dc_lab` / `inet dc_lab_fault` and lab bridges
  only; never global flushes. Every mutation traps `EXIT INT TERM`.

### 4.3 Default 12-node roster (`profiles/tier3-dc/profile.conf`, all override-able)

| Node | Role map (AGENTS.md) | Image default | Nets (NIC order) |
|---|---|---|---|
| `mmr-a` / `mmr-b` | main | `master-net.qcow2` (Debian+FRR) | transit, wan |
| `fw-a` / `fw-b` | main / standby | vendor slot: `fw-opnsense.qcow2` | transit, path-a, path-b (+HA1/HA2 via oob-side VLAN) |
| `spine-a` / `spine-b` | main / standby | `master-net.qcow2` (FRR+OVS) | transit, path-a, path-b |
| `leaf-a1`, `leaf-a2` | main | `master-net.qcow2` (FRR+OVS) | path-a + server-facing trunks |
| `leaf-b1`, `leaf-b2` | standby | `master-net.qcow2` (FRR+OVS) | path-b + server-facing trunks |
| `srv-main-01`, `srv-main-02` | node | `master/master.qcow2` | path-a, path-b (dual-homed), oob(mgmt0) |
| `srv-standby-01` | node | `master/master.qcow2` | path-b, oob |
| `bms-node-01` | node | `master/master.qcow2` | path-a, path-b, oob (runs OT stack) |

- **Base images (Phase 3):** `master-debian.qcow2` (exists, servers) and a new `master-net.qcow2`
  built once by `build-image` from the same Debian base + `frr`, `frr-pythontools`,
  `openvswitch-switch` pre-installed (offline bake via cloud-init+virt-install, never touching
  `master/master.qcow2`).
- **Vendor slots:** `VM_IMAGE[node]` already points at a file in `IMAGES_DIR`; `doctor` warns
  (never fails) when a slot names a vendor image that is absent, and prints the expected path.
  BGP EVPN/VXLAN config templates ship in `profiles/tier3-dc/configs/` for both FRR and a
  commented `vendor/` variant.
- **LLDP cabling matrix:** every NIC mapping documented in
  `profiles/tier3-dc/cabling.md` (Spine-A:eth1↔Leaf-A1:eth49 style) and validated by a
  `health.sh` check that parses `lldpctl` output guest-side.

### 4.4 OOB plane & console

- Every guest gets `mgmt0` on `br-dc-oob` (10.255.0.11+.11 static) — survives Path A+B failure.
- `lib/oob.sh`: host-side `ser2net`/`socat` shim binding each guest's QEMU serial socket to
  `telnet://10.255.0.1:<5000+index>` on the OOB bridge IP (Opengear-equivalent console server,
  no extra guest). Traps clean up listeners.

## 5. Implementation phases (ordered, each ends green before next)

### Phase 0 — Safety net & hygiene
1. `git init -b main`; initial commit of current tree (pre-rebuild snapshot).
2. Delete corrupted `status.sh` (JAR); commit evidence (`file status.sh` output in log).
3. Install host deps: `python3-virtualbmc python3-sushy-tools python3-bcrypt jq ser2net unzip`
   (apt names verified in `doctor`).
4. Complete `AGENTS.md` (fix truncation using lab-copt1 AGENTS.md §3 standards: `set -euo pipefail`,
   `#!/usr/bin/env bash`, nftables-native, shellcheck gate, purge rule: zero matches for
   `nftmc|replication.sh` in operational code).
5. Update `PLAN.md` from this plan; keep it as the live checklist during implementation.

### Phase 1 — Foundation port (from lab-copt1)
1. Copy `lib/{logging,host,ssh,qcow2,net,bmc}.sh`, `tests/run.sh`, `templates/*.tmpl`,
   `profiles/base/` from lab-copt1; adapt names/paths; keep behaviors.
2. Rewrite `config.sh`: dynamic `LAB_ROOT` via `${BASH_SOURCE[0]}`; `IMAGES_DIR/OVERLAYS_DIR/
   KEY_DIR/STATE_DIR/LOG_DIR/PROFILES_DIR`; `NET_*` arrays per §4.2; auto-source
   `config.local.sh` + active `profile.conf`; `config_validate`.
3. Rewrite `lab-manager.sh` with lab-copt1's CLI contract (doctor, build, start/stop/reboot,
   provision, smoke-check, status, net-reload, reset, destroy; global `--profile/--host/-y`).
4. Gate: `bash -n` + `shellcheck -x` zero errors; `tests/run.sh` passes.

### Phase 2 — Network fabric & air-gap
1. `lib/net.sh`: render libvirt networks from `NET_*` (oob, transit, path-a, path-b), scoped
   nftables `inet dc_lab`: inter-bridge policy, **path-a↔path-b DROP**, OOB reachable from host
   only; NAT only on wan.
2. `net-reload` refuses while any lab domain runs; drift detection on start.
3. Gate: bridge/CIDR assertions in `tests/run.sh`; manual `nft list table inet dc_lab` review.

### Phase 3 — Images & vendor slots
1. `lab-manager.sh build-image`: produce `images/master-net.qcow2` from
   `master/master.qcow2` via throwaway cloud-init boot (install frr, frr-pythontools,
   openvswitch-switch, lldpd; cloud-init cleanup; `qemu-img convert` → new master).
2. Vendor slot handling in `doctor`/`build` (warn+skip with exact expected path, per §4.3).
3. Gate: `qemu-img info --backing-chain` shows relative backing for all overlays.

### Phase 4 — Node roster & lifecycle
1. `profiles/tier3-dc/profile.conf` with the §4.3 roster; per-role cloud-init seeds (FRR underlay
   for net nodes, static dual-NIC for servers, mgmt0 everywhere).
2. `templates/domain.xml.tmpl` extended: 1–3 virtio NICs per node, serial socket per node
   (`<serial type="unix">`) for the OOB shim, boot mode per node.
3. `build/start/stop/reboot/reset/destroy` against the roster; `lib/bmc.sh` registers every node
   with vbmc (UDP 6231–6242 on 127.0.0.1) + sushy instance; BMC_* creds in config.
4. Gate: `build && start && smoke-check` green for tier3-dc: SSH on OOB IPs, systemd clean,
   BMC power status via IPMI **and** Redfish.

### Phase 5 — Fabric configuration (real routing)
1. `profiles/tier3-dc/provision.sh`: pushes FRR configs (eBGP underlay MMR↔FW↔spine; iBGP EVPN
   spine↔leaf; VXLAN overlays; server SVIs on leaves; fw-a/fw-b VRRP/HA on HA1) idempotently over
   OOB SSH.
2. `health.sh`: ping matrix (mmr↔srv via A, via B), `vtysh -c "show bgp evpn summary"`,
   `ovs-vsctl` VXLAN sanity, LLDP cabling matrix matches `cabling.md`, failover drill: drop
   spine-a → traffic converges via B (drills.sh).
3. Gate: drills.sh pass; `smoke-check` still green.

### Phase 6 — OT/BMS layer & power-to-compute
1. `ot/`: snmpsim agents exposing APC PowerNet MIB (PDU voltage/breaker/inlet-temp), UPS and
   chiller MIBs; OpenPLC runtime with a ladder program reading breaker registers; FUXA dashboard
   binding Modbus tags. Run host-side (systemd units or docker-compose — decide by `doctor`
   detection; docker optional, systemd default) bound to path-a/path-b OOB addresses.
2. `ot/power-daemon.py`: polls UPS/PDU Modbus registers; when Path A breaker = OPEN and Path B
   unavailable (heartbeat loss), issues `ipmitool -I lanplus -H 127.0.0.1 -p 623x chassis power
   off` for srv-main-* BMCs; restored breaker → power on. Dry-run mode + explicit
   `--arm` flag (fencing safety: targets only domains from active profile).
3. Gate: flip breaker in FUXA/CLI → affected server powers off via OOB; restore → powers on;
   logs in `logs/power-events.log`.

### Phase 7 — OOB console & fault engine completion
1. `lib/oob.sh`: ser2net config generation mapping every node serial socket to OOB telnet port;
   `console <node>` command; cleanup traps.
2. Extend `fault.sh` (port lab-copt1 semantics): `partition path-a path-b` via
   `inet dc_lab_fault`; `power-cut/bmc-reset/boot-dev` via BMC drivers; new chaos scenarios
   `path-failure` (kill Path A, verify B + OOB), `fw-failover`, `power-loss` (breaker→daemon).
3. `status`: real shell dashboard (VM state, IPs, qdiscs, fault rules, BMC daemons, OT services).
4. Gate: every fault scenario executes then `fault.sh reset` restores baseline.

### Phase 8 — Validation, docs, portability proof
1. Extend `tests/run.sh`: syntax+shellcheck, config_validate, derived addresses, air-gap rule
   presence, vendor-slot warning behavior.
2. **Portability check (AGENTS.md §4.1):** `mv` repo to a different path/drive, run
   `reboot && smoke-check` — zero edits, zero path errors (relative backing + dynamic rebase).
3. Acceptance sweep: doctor clean; base profile build+smoke; tier3-dc build+smoke+drills;
   `grep -rnEi "nftmc|replication\.sh" --exclude-dir=.git .` = 0 operational matches.
4. Generate `README.md` (quickstart, apt deps, topology diagram, cabling matrix, CLI + OT
   walkthrough); final commit.

## 6. Risks & mitigations

- **Host capacity unknown** (12 guests + fabric): `doctor` reports CPU/RAM and refuses tier3-dc
  build under threshold with a `--profile base` suggestion; net nodes sized 1 vCPU/512 MB,
  servers 1 vCPU/1 GB initially.
- **OPNsense unattended install is fiddly**: fw vendor slot defaults to OPNsense ISO install
  recipe in `profiles/tier3-dc/README-fw.md`; if blocked, interim fallback = Debian+FRR+keepalived
  gateway pair (still exercises HA1/HA2 + VRRP failover semantics).
- **vbmc/sushy are Python services on host**: managed via `STATE_DIR` pidfiles, started/stopped by
  `build`/`destroy`; port-collision check in `doctor`.
- **OT services host-side can collide with host networking**: bound strictly to lab bridge IPs;
  documented ports; `destroy` stops them.
- **Corrupted-file recurrence**: `tests/run.sh` asserts `file status.sh` is a shell script.

## 7. Out of scope

- Purchasing/licensing vendor images; Redfish conformance beyond sushy's model; OpenBMC guests;
  IPv6; multi-host distribution; modifying sibling dirs (`datacentre-layout2`, `copy lab/*`,
  `/opt/qemu/lab`).
