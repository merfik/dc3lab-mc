# AGENTS.md — Datacenter-L-III: Lab + DC3 Console + DC3 Control

This file defines the project rules for the **Lab**, the **DC3 Console (read-only UI)**, and the **DC3 Control (authenticated control plane)**. All agents working on this repository must follow these rules.

---

## 0. Repository Structure & Access

```
/opt/qemu/datacenter-L-III/                    # Single repo root (read/write)
├── lab-manager.sh, fault.sh, lib/, profiles/  # Lab — mutable via CLI only
├── server/, public/                           # DC3 Console — read-only BFF + static UI
├── control/                                   # DC3 Control — authenticated control plane
├── fixtures/, schema/, tests/, docs/          # Shared test fixtures, schema, docs
└── (runtime: images/, overlays/, keys/, logs/, .state/, master/ — gitignored)
```

**Access rules:**
- Lab scripts (`lab-manager.sh`, `fault.sh`, `lib/*.sh`) are the **only** mutation authority.
- DC3 Console (`server/`, `public/`) is **read-only** — GET endpoints only, no write endpoints.
- DC3 Control (`control/`) is the **only** web mutation path — requires auth, CSRF, confirm, audit.
- Never write to lab state from UI code. Never copy lab tree into a separate UI project.

---

## 1. Project Overview & Portability Mandate

- **Purpose:** Portable KVM/QEMU + `virsh` testing lab simulating a Tier-3 data center (MMR routing, HA firewall pair, spine-leaf with Path A/B air-gap, OOB management, BMS/OT, coupled power-to-compute fencing).
- **Portability First:** Entire project runs self-contained from `$LAB_ROOT`. Every script resolves its own location via `${BASH_SOURCE[0]}` (shell) or `Path(__file__).resolve()` (Python). Transferable across drives/hosts without path rewrites.
- **Topology:** 12 VMs across 4 Linux bridges (`oob`, `transit`, `path-a`, `path-b`) mapped to roles (`main`, `standby`, `node`).
- **Zero Legacy Code:** `nftmc`, `nftc`, `replication.sh` purged. `grep -rnEi "nftmc|replication\.sh" --exclude-dir=.git .` must return zero operational matches.

---

## 2. Core Coding Standards (Strict Enforcement)

### 2.1 Shell Scripts
1. **Header & Safety:** Every `.sh` file MUST start with `#!/usr/bin/env bash` and `set -euo pipefail`.
2. **Zero Hardcoded Paths, IPs, Hostnames:**
   - Resolve location dynamically via `${BASH_SOURCE[0]}`.
   - Never hardcode `/opt/...`, `/home/...`, static IPs, MACs, bridge names, VM hostnames.
   - All paths (`IMAGES_DIR`, `OVERLAYS_DIR`, `KEY_DIR`, `STATE_DIR`, `XML_DIR`, `LOG_DIR`), CIDRs, bridge names, VM-to-role mappings live in `config.sh` (with optional `config.local.sh` host overrides and active `profiles/<name>/profile.conf`).
3. **SSH & Remote Execution:**
   - Authenticate via `"$KEY_DIR/${HOST}_rsa"`.
   - Always pass `-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3` (or `SSH_CONNECT_TIMEOUT`).
4. **Idempotency & Cleanup:**
   - Fault injections and staging servers must trap `EXIT`/`INT`/`TERM` or provide explicit `reset` so host bridges/interfaces are never left degraded.
   - All nftables mutations scoped to lab-owned tables (`inet dc3_lab`, `inet dc3_lab_fault`) and lab bridges only; never global flushes.
5. **Validation:**
   - Every modified `.sh` MUST pass `bash -n` and `shellcheck -x` with zero errors (`tests/run.sh` is the gate).
   - Config, address derivation, air-gap rules asserted by `tests/run.sh` without running lab.

### 2.2 Python (Server, Control, Tests)
- Python 3.10+ (PEP 604 union types).
- Standard library only — no `pip install` for runtime. `pipx` only for host tools (`sushy-tools`).
- No `shell=True`, no `os.system`, no user-supplied strings in subprocess.
- Fixed argv for all subprocess calls; validate/allowlist all parameters.
- Type hints preferred; `from __future__ import annotations`.

### 2.3 Frontend (JavaScript ES Modules)
- ES2022 modules; `const`/`let`; no globals.
- `textContent` for untrusted strings; **never** `innerHTML` with API data.
- No `eval`, `new Function`, inline event handlers.
- Semantic HTML first; ARIA only where needed.
- CSS custom properties; plain CSS; no framework.
- No hardcoded lab values (hostnames, IPs, bridges, profiles) — all from snapshot.
- `fetch` with `AbortController` + timeout.
- Central loading, empty, stale, error, partial states.
- All colours paired with text/icons.
- Keyboard access for every interactive element.
- No secrets in code, fixtures, tests, logs, screenshots.

---

## 3. Operational Guardrails & Boundaries

| Boundary | Rule |
|---|---|
| **Immutable Base Image** | NEVER modify `master/master.qcow2` (mode 0444). VMs boot from copy-on-write overlays in `$OVERLAYS_DIR` with relative backing paths + metadata-only `qemu-img rebase -u` before start. |
| **Host Safety** | Never flush host-level `nftables`/`iptables`. Scope all firewall/`tc` rules to lab bridges and `vnet*` interfaces from `config.sh`. |
| **Fencing Safety** | OOB power ops (`vbmc`/`ipmitool`, `sushy`/Redfish) target ONLY lab VM domains in active `VM_LIST`. Never touch domains outside `$VM_LIST` (other labs may share host: distinct vbmc/sushy ports, bridges, nft tables). |
| **Sibling Isolation** | `datacentre-layout2`, `copy lab/*`, `/opt/qemu/lab` out of scope; never modify. |
| **Read-Only Console** | DC3 Console (`:8765`) has **no write endpoints**. GET only. Fixed `lab-manager.sh --profile <x> status-json` command. |
| **Control Plane** | DC3 Control (`:8766`) requires auth, CSRF, confirm tokens, audit log. Mutations disabled by default (`--enable-mutations`). No user string reaches shell. |
| **Secrets** | Never read, copy, print, log, or commit: `keys/`, `config.local.sh`, `.state/seeds/`, `.state/sushy.htpasswd`, `BMC_PASS_FILE`, `BMC_PASS`, `BMC_USER`, live snapshots with real hostnames/IPs/user data. |

---

## 4. Product Scope

### 4.1 Lab (CLI)
- `lab-manager.sh`: `doctor`, `build-image`, `build`, `start`, `stop`, `reboot`, `provision`, `smoke-check`, `status`, `status-json`, `console`, `net-reload`, `reset`, `destroy`
- `fault.sh`: network/link/disk/power/BMC faults + drills (`path-failure`, `fw-failover`, `power-loss`), `status`, `reset`
- `ot/power-daemon.py`: coupled power-to-compute fencing (dry-run default, `--arm` for real)

### 4.2 DC3 Console (Read-Only UI, `:8765`)
**Screens:** Overview, Topology, Nodes, Node Detail, Faults, Power & OT, About
**API:** `GET /api/v1/snapshot`, `GET /api/v1/events`, `GET /api/v1/healthz`, `GET /api/v1/schema`
**Non-goals:** VM lifecycle, fault injection, BMC actions, embedded console, BGP/EVPN deep inspection, FUXA/OpenPLC, multi-user auth, mobile-first.

### 4.3 DC3 Control (Authenticated Control Plane, `:8766`)
**Phase 1 (current):** VM lifecycle (`start`/`stop`/`reboot` per node) + safe faults (`link-down/up`, `net-loss`, `net-lag`, `partition`, `reset`) with preview/confirm/execute/audit.
**Phase 2+:** Lab lifecycle (`build-image`, `build`, `start all`, `stop all`, `provision`, `net-reload`, `reset`, `destroy`) behind admin role.
**Auth:** Single local operator initially; scrypt + sessions + CSRF + rate limit. Roles: `viewer` < `operator` < `admin`.

---

## 5. Runtime Architecture

```
Browser (Console)          Browser (Control)
   plain HTML/CSS/JS            plain HTML/CSS/JS
        |                              |
        | GET /api/v1/snapshot         | POST /api/v1/control/preview
        | GET /api/v1/events           | POST /api/v1/control/execute
        v                              v
Python BFF (:8765)           Python Control (:8766)
   read-only                       auth + allowlist + jobs + audit
        |                              |
        | lab-manager.sh               | lab-manager.sh / fault.sh
        |    --profile <x>             |    --profile <x>
        |    status-json               |    <action> [--dry-run]
        v                              v
                              Lab State (mutations)
```

**Rules:**
- Browser talks only to local BFF/Control on same origin.
- BFF runs ONE fixed read-only command with fixed args.
- Control runs allowlisted actions with fixed argv, `shell=False`.
- No arbitrary shell execution from HTTP input.
- Mock mode default for development; live mode opt-in.
- Partial data is valid data; show what failed.

---

## 6. Project Layout (Current)

```
datacenter-L-III/
├── AGENTS.md                    # This file
├── SPEC.md                      # Product scope, screens, API, acceptance
├── README.md                    # Front door: quick start, commands, layout
├── CONTRIBUTING.md              # Setup, bugs, PRs, review, read-only boundary
├── run.sh                       # Unified entry: console | control | lab | fault
├── config.sh                    # Lab config schema, defaults, validation
├── config.local.sh.example      # Machine-local overrides template
├── lab-manager.sh               # Lab lifecycle CLI
├── fault.sh                     # Fault injection CLI
├── lib/                         # Lab libraries + status exporters
│   ├── logging.sh
│   ├── host.sh
│   ├── ssh.sh
│   ├── qcow2.sh
│   ├── net.sh
│   ├── bmc.sh
│   ├── oob.sh
│   ├── status_export.sh
│   └── status_json.py
├── profiles/
│   ├── base/                    # 2-node minimal
│   └── tier3-dc/                # 12-node full
├── templates/                   # Domain, network, sushy templates
├── ot/                          # OT/BMS simulation
├── docs/                        # Unified documentation
├── public/                      # Static frontend (shared)
├── server/                      # DC3 Console read-only BFF
├── control/                     # DC3 Control plane
├── fixtures/                    # Mock snapshots
├── schema/                      # JSON Schema (v1.0)
├── tests/                       # Lab gate + UI/Control unit/integration
├── patches/                     # Historical lab patches (archive)
└── (runtime: images/, overlays/, keys/, logs/, .state/, master/ — gitignored)
```

---

## 7. API Contracts

### 7.1 DC3 Console (Read-Only) — `:8765`
| Method | Path | Purpose |
|---|---|---|
| `GET` | `/api/v1/snapshot` | Full snapshot |
| `GET` | `/api/v1/events?limit=100` | Power events (1–500) |
| `GET` | `/api/v1/healthz` | Process health + mode/fixture |
| `GET` | `/api/v1/schema` | JSON Schema |
| * | * | `405 Allow: GET` |

### 7.2 DC3 Control — `:8766`
| Method | Path | Purpose |
|---|---|---|
| `POST` | `/api/v1/auth/login` | Session + CSRF cookies |
| `POST` | `/api/v1/auth/logout` | Destroy session |
| `GET` | `/api/v1/auth/session` | Current session |
| `GET` | `/api/v1/control/snapshot` | Live snapshot (auth) |
| `GET` | `/api/v1/control/actions` | Allowlisted actions |
| `POST` | `/api/v1/control/preview` | Preview → confirm token |
| `POST` | `/api/v1/control/execute` | Execute confirmed (job ID) |
| `GET` | `/api/v1/control/jobs` | Job queue |
| `GET` | `/api/v1/control/jobs/<id>` | Job status/result |
| `GET` | `/api/v1/control/audit` | Audit log |
| `GET` | `/api/v1/control/healthz` | Control health |

### 7.3 Snapshot Semantics (Shared)

| Field | Values | Rule |
|---|---|---|
| `node.state` | `running`, `stopped`, `paused`, `undefined`, `unknown` | From libvirt |
| `node.tier` | `mmr`, `fw`, `spine`, `leaf`, `server`, `bms`, `unknown` | Profile groups |
| `health.state` | `ok`, `degraded`, `failed`, `unknown` | v1 = `unknown` |
| `link` | `up`, `down`, `unknown` | Host interface |
| `fault.confidence` | `confirmed`, `inferred` | Direct read only |
| `lab.air_gap.enabled` | boolean | Profile isolation setting |
| `lab.air_gap.between` | [netA, netB] | Not hardcoded in UI |
| `power.condition` | `NORMAL`, `DEGRADED_FEED`, `DUAL_FEED_LOSS`, `HOLD`, `UNKNOWN` | Latest power event |
| `summary.partial` | boolean | True if any collector error |

**Missing data is never healthy.** Do not infer `ok` from empty `errors[]`.

---

## 8. Development Workflow

```bash
cd /opt/qemu/datacenter-L-III

# Lab static gate (no VMs)
bash tests/run.sh
python3 tests/test-power-daemon.py

# UI + Control tests
python3 -m unittest discover -s tests -v
python3 -m compileall -q server control tests
bash -n run.sh lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
shellcheck -x run.sh lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh

# Run servers
./run.sh console --mock          # :8765 read-only
./run.sh control --mock          # :8766 control (fake)
./run.sh control --live --enable-mutations  # :8766 real mutations

# Lab CLI passthrough
./run.sh lab --profile tier3-dc doctor
./run.sh lab --profile tier3-dc build
./run.sh lab --profile tier3-dc start
./run.sh fault --profile tier3-dc status
```

---

## 9. Patch Protocol (Historical)

The read-only `status-json` lab patch is **already applied and committed** in this repo:
- `lib/status_export.sh`, `lib/status_json.py`, `lab-manager.sh` dispatch
- `profiles/tier3-dc/profile.conf` (`VM_TIER` metadata)
- `tests/test-status-json.py`, `docs/ui-api.md`

No further lab patches required for DC3 Console or DC3 Control Phase 1–3.
Historical patch archived in `patches/0001-project-status-json.patch`.

---

## 10. Testing Requirements

### Lab Static Gate (`bash tests/run.sh`)
- Syntax (`bash -n`) + ShellCheck (`shellcheck -x`) for all `.sh`
- Config validation, addressing, air-gap rules
- Profile rendering, offline power policy
- No hardcoded VM hostnames/IPs/bridges in operational scripts

### UI + Control Tests (`python3 -m unittest discover -s tests`)
- **Schema tests:** Every fixture validates; summary/relationship consistency; secret scan
- **Server tests:** GET only, 405 for writes, no secrets, no path traversal, live-mode failure
- **Frontend tests:** No `innerHTML`/frameworks/build artifacts/hardcoded lab values/secrets
- **Control tests:** Auth, CSRF, rate limit, actions registry, runner, jobs, audit, preview/execute flow
- **Browser checklist:** Every screen/state, keyboard, focus, contrast, reduced motion, 1024/1280px

### No Live Lab in CI
CI uses fixtures only. Live mode is manual local check.

---

## 11. Definition of Done

A change is done when:
- [ ] Inside `/opt/qemu/datacenter-L-III/` (or delivered as lab patch — historical only)
- [ ] All screens render with fixtures and partial snapshot
- [ ] Lab static gate passes (`bash tests/run.sh`)
- [ ] Power daemon tests pass (`python3 tests/test-power-daemon.py`)
- [ ] UI + Control tests pass (`python3 -m unittest discover -s tests`)
- [ ] `bash -n` + `shellcheck -x` pass for all modified shell scripts
- [ ] `python3 -m compileall -q server control tests` passes
- [ ] Read-only boundary not crossed (Console), auth/confirm/audit enforced (Control)
- [ ] No secret or hardcoded lab value in code, fixtures, tests, logs, screenshots
- [ ] Docs, fixtures, schema updated
- [ ] Lab patch notes state base commit + test evidence (historical)

---

## 12. Escalation

- **Missing data:** Render `unknown` + add concrete TODO. Do not invent values.
- **Needed write action in Console:** Stop. Write proposal for Control plane. Do not add endpoint.
- **API change:** Update schema, fixtures, tests, `SPEC.md` in one change.
- **Ambiguous lab behaviour:** Cite script/config file. Do not guess.
- **Blocked by hardware/host:** Document in PR, test on clean Debian host, verify portability.