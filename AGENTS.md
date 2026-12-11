# AGENTS.md — Portable Tier-2 Virtual Lab & `nftmc` Infrastructure

## 1. Project Overview & Portability Mandate
- **Purpose:** Portable KVM/QEMU + `virsh` testing lab simulating a Tier-3 data center layout (multi-subnet routing, firewalling, HA replication, and out-of-band fencing)
- **Portability First:** The entire project MUST run self-contained from its root `lab/` directory and be transferable across external drives and host machines without manual path rewrites.
- **Topology & Subnets:** 12 VMs distributed across 4 Linux bridges mapped dynamically to roles (`main`, `standby`, `node`).

## 2. Core Coding Standards (Strict Enforcement)
1. **Zero Hardcoded Paths, IPs, or Hostnames:**
   - Every script MUST resolve its own location dynamically via.
   - Never hardcode `/opt/...`, `/home/...`, static IPs, MACs, bridge names, or VM hostnames inside operational scripts. 
   - All paths (`IMAGES_DIR`, `OVERLAYS_DIR`, `KEY_DIR`, `STAGING_DIR`, `XML_DIR`), network CIDRs, bridge names, and VM-to-role mappings MUST live in config file (with optional 
3. **SSH & Remote Execution:**
   - Authenticate strictly via `"$KEY_DIR/${HOST}_rsa"`.
   - Always pass `-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3` to prevent interactive hangs on rebuilt overlays.
4. **Idempotency & Cleanup:**
   - Network fault injectionsand temporary staging servers must trap `EXIT`/`INT`/`TERM` or provide explicit `reset` paths so host bridges/interfaces are never left degraded.
5. **Validation:**

## 3. Operational Guardrails & Boundaries
- **Immutable Base Image:** NEVER modify `$MASTER_IMAGE` (`master.qcow2`) directly during test runs. All VM boots must use copy-on-write `qcow2` backing overlays inside `$OVERLAYS_DIR` using relative or dynamically resolved backing paths so moving the. folder across drives doesn't break qcow2 backing chains.
- **Host Safety:** Never flush host-level `nftables`/`iptables` rules globally; scope all firewall/traffic-control (`tc`) rules strictly to bridges and `vnet*` interfaces defined in `config.sh`.
- **Fencing Safety:** Out-of-band power operations (`vbmc` / `ipmitool` or `sushy-emulator` / Redfish) must strictly target lab VM domains defined in `config.sh`.

## 4. Subagent & Verification Workflows
- **Explore Agent:** Audit all scripts first for hardcoded paths, static IPs, and machine-specific assumptions before proposing edits.
- **Verification Loop:** Any change to provisioning, networking, or fault injection must pass:
  1. Path portability check (moving/renaming `LAB_ROOT` requires zero code edits).
