# AGENTS.md — Portable Tier-3 Data Center Virtual Lab

## 1. Project Overview & Portability Mandate
- **Purpose:** Portable KVM/QEMU + `virsh` testing lab simulating a Tier-3 data center layout (MMR core routing, HA firewall pair, spine-leaf fabric with Path A/B air-gap, OOB management plane, BMS/OT simulation, and coupled power-to-compute fencing).
- **Portability First:** The entire project MUST run self-contained from its root directory (`$LAB_ROOT`) and be transferable across external drives and host machines without manual path rewrites. Every script resolves its own location dynamically via `${BASH_SOURCE[0]}`.
- **Topology & Subnets:** 12 VMs distributed across 4 Linux bridges (`oob`, `transit`, `path-a`, `path-b`) mapped dynamically to roles (`main`, `standby`, `node`).
- **Zero Legacy Work Code:** All `nftmc`, `nftc`, and `replication.sh` artifacts are deprecated and MUST be completely purged from operational code (`grep -rnEi "nftmc|replication\.sh" --exclude-dir=.git .` must return zero operational matches).

## 2. Core Coding Standards (Strict Enforcement)
1. **Header & Safety:** Every `.sh` file MUST start with `#!/usr/bin/env bash` and `set -euo pipefail`.
2. **Zero Hardcoded Paths, IPs, or Hostnames:**
   - Every script MUST resolve its own location dynamically via `${BASH_SOURCE[0]}`.
   - Never hardcode `/opt/...`, `/home/...`, static IPs, MACs, bridge names, or VM hostnames inside operational scripts.
   - All paths (`IMAGES_DIR`, `OVERLAYS_DIR`, `KEY_DIR`, `STATE_DIR`, `XML_DIR`, `LOG_DIR`), network CIDRs, bridge names, and VM-to-role mappings MUST live in `config.sh` (with optional `config.local.sh` host overrides and the active `profiles/<name>/profile.conf`).
3. **SSH & Remote Execution:**
   - Authenticate strictly via `"$KEY_DIR/${HOST}_rsa"`.
   - Always pass `-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3` (or the configured `SSH_CONNECT_TIMEOUT`) to prevent interactive hangs on rebuilt overlays.
4. **Idempotency & Cleanup:**
   - Network fault injections and temporary staging servers must trap `EXIT`/`INT`/`TERM` or provide explicit `reset` paths so host bridges/interfaces are never left degraded.
   - All nftables mutations are scoped to the lab-owned tables (`inet dc3_lab`, `inet dc3_lab_fault`) and lab bridges only; never global flushes.
5. **Validation:**
   - Every modified `.sh` file MUST pass `bash -n` and `shellcheck -x` with zero errors before marking a task complete (`tests/run.sh` is the gate).
   - Config, address derivation, and air-gap rules are asserted by `tests/run.sh` without needing a running lab.

## 3. Operational Guardrails & Boundaries
- **Immutable Base Image:** NEVER modify `$MASTER_IMAGE` (`master/master.qcow2`) directly during test runs. All VM boots must use copy-on-write `qcow2` backing overlays inside `$OVERLAYS_DIR` using relative backing paths (plus metadata-only `qemu-img rebase -u` before start) so moving the repo across drives never breaks qcow2 backing chains.
- **Host Safety:** Never flush host-level `nftables`/`iptables` rules globally; scope all firewall/traffic-control (`tc`) rules strictly to bridges and `vnet*` interfaces defined in `config.sh`.
- **Fencing Safety:** Out-of-band power operations (`vbmc` / `ipmitool` or `sushy-emulator` / Redfish) must strictly target lab VM domains defined in the active profile's roster. Never touch libvirt domains outside `$VM_LIST` (other labs may share the host: distinct vbmc ports, sushy port, bridge names, and nft tables are mandatory).
- **Sibling Isolation:** `datacentre-layout2`, `copy lab/*`, and `/opt/qemu/lab` are out of scope; never modify them.

## 4. Subagent & Verification Workflows
- **Explore Agent:** Audit all scripts first for hardcoded paths, static IPs, and machine-specific assumptions before proposing edits.
- **Verification Loop:** Any change to provisioning, networking, or fault injection must pass:
  1. Path portability check (moving/renaming `LAB_ROOT` requires zero code edits; relative backing + dynamic rebase verified by `smoke-check` after relocation).
  2. `bash -n` + `shellcheck -x` zero errors (`tests/run.sh`).
  3. `config_validate` green; air-gap rule present in `inet dc3_lab`.
  4. Fault scenarios execute then `fault.sh reset` restores baseline.
- **Plan Agent:** maintains `PLAN.md` as the live checklist; **Build Agent:** executes phases in order, checks off items, and generates `README.md` at completion.
