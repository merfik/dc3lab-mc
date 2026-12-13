# Datacenter-L-III — Product Specification

This document covers the **Lab**, the **DC3 Console (read-only UI)**, and the **DC3 Control (authenticated control plane)**.

---

## 1. Lab — Tier-3 Data Center Simulation

### 1.1 Purpose

Portable KVM/QEMU + `virsh` testing lab simulating a Tier-3 data center layout:
- MMR core routing (2 nodes)
- HA firewall pair (2 nodes)
- Spine-leaf fabric with Path A / Path B air-gap (4 nodes)
- OOB management plane
- Dual-homed servers + standby + BMS/OT node (5 nodes)
- Coupled power-to-compute fencing via `ot/power-daemon.py`

### 1.2 Hardware Mapping (Target Equivalents)

| Data Centre Layer | Real Hardware Equivalent | QEMU / Virtual Image |
|---|---|---|
| Core Routers (MMR-A/B) | Cisco ASR / Juniper MX | Cisco CSR1000v / Catalyst 8000v or Juniper vMX |
| Perimeter Firewalls (HA) | Palo Alto PA-Series / FortiGate | Palo Alto VM-Series or FortiGate-VM (Active/Passive HA) |
| Spine-Leaf ToR Switches | Arista 7050X / Cisco Nexus 9000 | Arista vEOS-lab or Cisco Nexus 9000v (BGP EVPN, VXLAN, MLAG) |
| BMS / EPMS & PLC | Schneider EcoStruxure / Siemens S7 | OpenPLC Runtime (IEC 61131-3) + FUXA/ScadaBR HMI |
| Smart PDUs, UPS, Chillers | APC / Eaton / Vertiv | SNMP Simulator (snmpsim) or ModbusPal with vendor MIBs |
| Out-of-Band Management | Opengear Console Server + IPMI | Dedicated mgmt switch → OpenBMC VMs (simulating iDRAC/iLO) |

### 1.3 Wiring Rules

1. **Air-Gapped Path A & Path B** — Never cross-connect except at designated failover boundaries (firewall HA sync, MLAG peer-links, dual-homed server NICs).
2. **OOB Management Plane** — Separate 10.255.0.0/24 network connecting serial console to mgmt0 of every switch, firewall, PDU, server BMC.
3. **Hardware-Accurate Point-to-Point Links** — Explicit link mapping (Spine-A:Eth1 ↔ Leaf-A1:Eth49), LACP, BGP peering, LLDP matching real cabling matrix.
4. **Coupled Power-to-Compute** — Python daemon on BMS polls simulated UPS/PDU Modbus. If Path A breaker OPEN and Path B unavailable, sends IPMI power-off via OOB to OpenBMC of affected QEMU server VMs.

### 1.4 Power-to-Compute Policy Truth Table

Feed states: **CLOSED**, **OPEN**, **HEARTBEAT_LOST**, **UNKNOWN** (`HEARTBEAT_LOST` = heartbeat timeout expired, not silently `UNKNOWN`).

| Path A | Path B | Condition | Required Policy |
|---|---|---|---|
| CLOSED | CLOSED | NORMAL | No fencing; restoration evaluated only if targets were fenced |
| CLOSED | OPEN | DEGRADED_FEED | Single-feed OPEN; keep `srv-main-*` running (N+1); log `degraded-feed`; no fencing |
| CLOSED | HEARTBEAT_LOST | HOLD | Fail-safe hold; no fencing; no restoration |
| CLOSED | UNKNOWN | UNKNOWN | Fail-safe hold; strictly no action |
| OPEN | CLOSED | DEGRADED_FEED | Single-feed OPEN; keep `srv-main-*` running (N+1); log `degraded-feed`; no fencing |
| OPEN | OPEN | DUAL_FEED_LOSS | Fence `srv-main-*` only with `--arm`; default `--dry-run` logs only |
| OPEN | HEARTBEAT_LOST | DUAL_FEED_LOSS | Dual-feed loss; fence `srv-main-*` only with `--arm`; default `--dry-run` |
| OPEN | UNKNOWN | UNKNOWN | `UNKNOWN` overrides; fail-safe hold; strictly no action |
| HEARTBEAT_LOST | CLOSED | HOLD | Fail-safe hold; no fencing; no restoration |
| HEARTBEAT_LOST | OPEN | DUAL_FEED_LOSS | Dual-feed loss; fence `srv-main-*` only with `--arm`; default `--dry-run` |
| HEARTBEAT_LOST | HEARTBEAT_LOST | HOLD | Fail-safe hold unless policy extended; no fencing |
| HEARTBEAT_LOST | UNKNOWN | UNKNOWN | `UNKNOWN` overrides; fail-safe hold; strictly no action |
| UNKNOWN | CLOSED | UNKNOWN | Fail-safe hold; strictly no action |
| UNKNOWN | OPEN | UNKNOWN | Fail-safe hold; strictly no action |
| UNKNOWN | HEARTBEAT_LOST | UNKNOWN | Fail-safe hold; strictly no action |
| UNKNOWN | UNKNOWN | UNKNOWN | Fail-safe hold; strictly no action |

**Fencing scope & restoration:**
- Targets: lab-owned domains matching `srv-main-*` ∈ active `VM_LIST` ∈ `BMC_IPMI_PORT`. No `srv-standby-*`, infrastructure, siblings, wildcards, externals.
- Targets generated dynamically from `VM_LIST` + `BMC_IPMI_PORT`; `srv-main-*` only. No target file carries BMC credentials.
- Credentials from `BMC_USER` / `BMC_PASS` env vars only. Real actions require `--arm`. Default `--dry-run` = no BMC calls. `--once` = one cycle. Events → JSONL `--log-file` (`logs/power-events.log`); secrets never logged.
- `UNKNOWN` always fails safe: no fencing, no restoration.
- Restoration requires: previously fenced `srv-main-*`, **both feeds CLOSED**, explicit `--auto-restore`, hold-down `--hold-down-sec` elapsed, real action `--arm`. Without `--arm` → `restore-dry-run` only. Never immediate unguarded power-on. `UNKNOWN`/`OPEN`/`HEARTBEAT_LOST`/degraded reset hold-down.

---

## 2. DC3 Console — Read-Only Operations Dashboard

### 2.1 Summary

Read-only web interface for the Datacenter-LIII lab. Shows what exists, what is running, what is degraded, what is simulated. **Never changes lab state.** All mutations remain in `lab-manager.sh`, `fault.sh`, `ot/power-daemon.py`.

### 2.2 Stack

| Layer | Choice |
|---|---|
| Frontend | Plain HTML, CSS, JavaScript ES modules |
| Build | None |
| Package manager | None |
| Backend | Python 3 standard library (`http.server`) |
| Topology | Hand-written SVG |
| Tests | Python `unittest` + browser checklist |
| Optional compiled backend | Go `net/http`, same API |

No React, Vue, Svelte, Angular, npm, Vite, Webpack, Tailwind, Bootstrap, FUXA, or SCADA framework.

### 2.3 Goals

- One screen for the 12-node `tier3-dc` profile
- Make Path A, Path B, OOB plane, and host air-gap visible
- Show partial data honestly when a collector fails
- Work without a running lab using fixtures
- Keep lab values out of the UI; read from stable JSON contract
- Give UI developers a safe, read-only integration boundary

### 2.4 Non-Goals

- VM lifecycle control
- Fault injection or reset
- BMC power, boot-device, or console actions
- Embedded serial console
- Live BGP/EVPN route inspection
- FUXA, OpenPLC, or SCADA HMI screens
- Multi-user authentication or remote exposure
- Mobile-first layout

### 2.5 Screens

| Screen | Purpose | Key Content |
|---|---|---|
| **Overview** | "Is the lab healthy?" | Nodes running/total, Path A/B summary, active faults, power condition, last collection time, partial-data warning |
| **Topology** | Explain lab layout | Tier rows (MMR, FW, Spine, Leaf, Server, BMS), network buses (OOB, Transit, Path A, Path B, WAN), node-to-network attachments, OOB as separate lane, Path A/B distinct, air-gap barrier, node click → detail drawer |
| **Nodes** | Tabular roster | Columns: node, tier, role, state, OOB IP, BMC, console, fault indicator. Search, filter (tier/state), sort, keyboard nav |
| **Node Detail** | Per-node deep dive | Identity, NIC table (network, address, MAC, host iface, link), BMC (driver, address, port, state), console (port, state, copyable CLI), power (feeds, fenced), recent power events. **No action buttons.** |
| **Faults** | Observed faults only | Active fault cards (kind, scope, detail, source, confidence), raw nft/tc detail (collapsed), text-only recovery command (e.g. `./fault.sh --profile tier3-dc reset`). **No reset button.** |
| **Power & OT** | Power events timeline | Path A/B breaker states, policy condition (NORMAL/DEGRADED_FEED/DUAL_FEED_LOSS/HOLD/UNKNOWN), fenced targets, events from `logs/power-events.log`, "dry-run/not armed" indicator. **No breaker/fencing controls.** |
| **About** | Data sources & limits | Profile, repo commit, API schema version, read-only notice, data sources, known limitations, last collection errors |

### 2.6 API Contract (Read-Only)

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/api/v1/snapshot` | Full read-only snapshot |
| `GET` | `/api/v1/events?limit=100` | Recent power events (limit 1–500) |
| `GET` | `/api/v1/healthz` | API process health (not lab health); includes `mode`, mock `fixture` |
| `GET` | `/api/v1/schema` | JSON Schema for snapshot |

All other methods → `405` with `Allow: GET`.

**Snapshot semantics:** See §2.7 below. Missing data is never healthy — do not infer `ok` from empty `errors[]`.

### 2.7 Snapshot Field Semantics

| Field | Values | Rule |
|---|---|---|
| `node.state` | `running`, `stopped`, `paused`, `undefined`, `unknown` | Normalised from libvirt |
| `node.tier` | `mmr`, `fw`, `spine`, `leaf`, `server`, `bms`, `unknown` | From profile groups |
| `health.state` | `ok`, `degraded`, `failed`, `unknown` | v1 = `unknown` |
| `link` | `up`, `down`, `unknown` | Host interface state |
| `fault.confidence` | `confirmed`, `inferred` | `confirmed` only for direct `nft`/`tc`/`virsh` reads |
| `lab.air_gap.enabled` | boolean | From active profile's isolation setting |
| `lab.air_gap.between` | array of 2 network names | Isolated pair; not hardcoded in UI |
| `power.condition` | `NORMAL`, `DEGRADED_FEED`, `DUAL_FEED_LOSS`, `HOLD`, `UNKNOWN` | From latest power event |
| `summary.partial` | boolean | True if any collector reported an error |

### 2.8 UX Requirements

**Status colours** (colour alone never carries meaning):

| State | Colour | Must also show |
|---|---|---|
| healthy | green | text label + icon |
| warning / degraded | amber | text label + icon |
| failed / active fault | red | text label + icon |
| unknown / stopped | grey | text label + icon |
| informational | blue | text label |

**Freshness:** Show `Updated Ns ago`. Poll every 5s (visible tab). Pause when hidden. After 3 failed polls → stale banner, keep last good data. First load → skeleton, not empty topology.

**Layout:** Primary ≥1280px. Usable at 1024px (tables scroll horizontally). No mobile-first. Topology = SVG, not graph library. Stable layout over force-directed animation.

**Accessibility (WCAG 2.2 AA):** Visible focus ring. Table headers/captions. `aria-live="polite"` for freshness/errors. `Esc` closes drawers. Respect `prefers-reduced-motion`. Keyboard access to all filters & node selection.

### 2.9 Security & Privacy

- Bind API to `127.0.0.1` by default
- Expose GET only
- Never return `BMC_PASS`, `BMC_USER`, SSH keys, cloud-init seeds
- No secrets in frontend, fixtures, logs, screenshots
- No shell interpolation of HTTP input
- Fixed command + fixed args for `status-json`
- Validate & clamp `limit`
- Reject path traversal on static files
- CSP: `default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'`
- Remote access → authenticated TLS reverse proxy only

### 2.10 Performance

- Snapshot collection: <1s typical, <5s worst case
- Per-command timeout: 2s
- First contentful paint: <2s on lab host
- Poll interval: 5s
- Topology <500 SVG elements
- No build step — browser loads only local static files

---

## 3. DC3 Control — Authenticated Control Plane

### 3.1 Summary

Separate product from DC3 Console. Authenticated, authorised, audited control plane for lab mutations. Runs on `:8766` beside read-only `:8765`.

**Design principles:**
- Every mutation is an allowlisted action with typed, validated parameters
- Preview → Confirm (one-time token) → Execute (serialized job queue) → Audit
- No user-supplied string ever reaches a shell (`shell=False`, fixed argv)
- Role-based access control: `viewer` < `operator` < `admin`
- Mutations disabled by default (`--enable-mutations` required for real writes)

### 3.2 Action Registry (Phase 1 Scope)

| Action ID | Label | Description | Risk | Role | Confirm |
|---|---|---|---|---|---|
| `vm.start` | Start node | Start a stopped lab VM | medium | operator | yes |
| `vm.stop` | Stop node | Gracefully stop a running lab VM | medium | operator | yes |
| `vm.reboot` | Reboot node | Reboot running; start stopped | medium | operator | yes |
| `fault.link-down` | Link down | Force guest NIC link down | low | operator | yes |
| `fault.link-up` | Link up | Restore guest NIC link | low | operator | yes |
| `fault.net-loss` | Packet loss | Add netem packet loss | low | operator | yes |
| `fault.net-lag` | Network delay | Add netem delay | low | operator | yes |
| `fault.partition` | Path partition | Drop traffic between two bridges | medium | operator | yes |
| `fault.reset` | Reset faults | Remove all injected faults/limits | high | operator | type `RESET` |

**Lab lifecycle actions (Phase 2+ scope):**

| Action ID | Label | Description | Risk | Role | Confirm |
|---|---|---|---|---|---|
| `lab.build-image` | Build base images | Bake master-debian/net qcow2 | high | admin | type `BUILD` |
| `lab.build` | Build lab | Create networks, keys, overlays, domains, BMC | high | admin | type `BUILD` |
| `lab.start` | Start all | Start all VMs in profile | medium | operator | yes |
| `lab.stop` | Stop all | Graceful shutdown all VMs | medium | operator | yes |
| `lab.reboot` | Reboot all | Reboot running, start stopped | medium | operator | yes |
| `lab.provision` | Provision all | Run profile provision.sh on all | high | admin | type `PROVISION` |
| `lab.smoke-check` | Smoke check | SSH, systemd, OOB, BMC, health | low | operator | no |
| `lab.net-reload` | Reload networks | Re-render libvirt networks | high | admin | type `NET-RELOAD` |
| `lab.reset` | Full reset | Recreate overlays, boot, provision, check | destructive | admin | type `RESET` |
| `lab.destroy` | Destroy lab | Remove domains, BMC, overlays, keys, nets | destructive | admin | type `DESTROY` |

### 3.3 Execution Flow

1. **Preview** — Validate targets/params against live snapshot. For fault actions: run native `--dry-run`. For lifecycle: show simulated argv + state diff. Return preview + one-time confirm token (5 min TTL).
2. **Confirm** — Modal with exact targets, effect, argv. Destructive actions require typing target name.
3. **Execute** — Enqueue job (202 + job ID). Worker runs fixed argv, `shell=False`, `stdin=DEVNULL`, sanitized env, timeout + process-group kill.
4. **Audit** — Append JSONL: actor, action, params, mode, argv (redacted), exit code, duration, output tail, request ID, result. Denials logged too.
5. **Refresh** — Poll snapshot after completion; show partial/interrupted state honestly.

**Concurrency:** One mutating job at a time. Lab's `.state/lab.lock` remains authoritative guard.

### 3.4 Security Baseline

- Bind `127.0.0.1:8766`; remote only via authenticated TLS reverse proxy
- Single local operator initially; scrypt password hash in `.state/control/users.json` (0600); no default password
- Server-side sessions: `HttpOnly`, `SameSite=Strict`, idle/absolute timeout
- CSRF token header on every POST; Origin check; strict JSON schema; body-size limit; login rate limit
- Role checks server-side, not hidden buttons
- No CORS, no arbitrary commands, no user-supplied paths/flags
- BMC credentials never enter UI, API, argv, or audit
- Audit log append-only, redacted; no `BMC_PASS`, keys, seeds

### 3.5 API Contract (Control)

| Method | Path | Purpose |
|---|---|---|
| `POST` | `/api/v1/auth/login` | Username/password → session + CSRF cookies |
| `POST` | `/api/v1/auth/logout` | Destroy session |
| `GET` | `/api/v1/auth/session` | Current session info |
| `GET` | `/api/v1/control/snapshot` | Live snapshot (auth required) |
| `GET` | `/api/v1/control/actions` | List allowlisted actions |
| `POST` | `/api/v1/control/preview` | Preview action (returns confirm token) |
| `POST` | `/api/v1/control/execute` | Execute confirmed action (returns job ID) |
| `GET` | `/api/v1/control/jobs` | List jobs |
| `GET` | `/api/v1/control/jobs/<id>` | Job status/result |
| `GET` | `/api/v1/control/audit` | Audit log entries |
| `GET` | `/api/v1/control/healthz` | Control process health |

---

## 4. Acceptance Criteria (Combined)

### Lab
- [ ] `bash tests/run.sh` passes (static gate)
- [ ] `python3 tests/test-power-daemon.py` passes
- [ ] `./lab-manager.sh --profile tier3-dc doctor` passes on clean Debian host
- [ ] Full lifecycle: build-image → build → start → provision → smoke-check → status
- [ ] Fault injection → `fault.sh reset` restores baseline

### DC3 Console (Read-Only)
- [ ] All 7 screens render (Overview, Topology, Nodes, Node Detail, Faults, Power/OT, About)
- [ ] Every screen has loading, empty, stale, partial states
- [ ] Topology derived from snapshot; no hardcoded hostnames
- [ ] Path A/B visually distinct; air-gap visible
- [ ] `unknown` rendered as unknown, never healthy
- [ ] No mutating command in code, tests, network panel
- [ ] No secret in API, fixtures, bundle, logs
- [ ] Python tests pass (39 tests)
- [ ] Contract tests pass against schema
- [ ] Partial snapshot → visible warning

### DC3 Control (Control Plane)
- [ ] Login, session, CSRF, logout work
- [ ] Role enforcement: viewer < operator < admin
- [ ] All 9 Phase 1 actions preview → confirm → execute → audit
- [ ] Mutations disabled by default; `--enable-mutations` enables real writes
- [ ] Fake mode (default) simulates success without touching lab
- [ ] Serialized job queue (one at a time)
- [ ] Audit log captures previews, executions, denials, logins
- [ ] 31 control tests pass
- [ ] Browser checklist: keyboard, focus, contrast, reduced motion

### Combined
- [ ] Single repo at `/opt/qemu/datacenter-L-III`
- [ ] `./run.sh console --mock` → :8765 read-only
- [ ] `./run.sh control --mock` → :8766 control (fake)
- [ ] `./run.sh control --live --enable-mutations` → :8766 control (real)
- [ ] All tests pass: `bash tests/run.sh` + `python3 -m unittest discover -s tests`

---

## 5. Roadmap

| Milestone | Deliverable |
|---|---|
| M1 | Lab static gate, fixtures, schema, shell layout, Overview + Nodes |
| M2 | Topology + Node detail |
| M3 | Faults + Power/OT |
| M4 | Accessibility, performance, stale/partial states |
| M5 | Live `status-json` integration + docs |
| M6 | **DC3 Control** Phase 1: auth, preview/confirm/execute, jobs, audit, 9 actions (fake mode) |
| M7 | **DC3 Control** Phase 2: enable lifecycle actions (start/stop/reboot) with real mutations |
| M8 | **DC3 Control** Phase 3: enable safe faults with native dry-run |
| M9 | **DC3 Control** Phase 4: lab lifecycle actions (build, provision, reset, destroy) behind admin |
| M10 | Hardening: progress streaming, WebSocket/SSE, audit integrity, full browser checklist |

Future work (separate specs):
- Embedded console over WebSocket-to-TCP
- Deep BGP/EVPN health inspection
- FUXA/OpenPLC HMI integration
- SCADA dashboard coupling

---

## 6. Lab Patch Status

The read-only `status-json` patch is **applied and committed** in this repository:

- `lib/status_export.sh` — shell record exporter
- `lib/status_json.py` — JSON encoder + event reader
- `lab-manager.sh` — `status-json` command dispatch
- `profiles/tier3-dc/profile.conf` — `VM_TIER` metadata
- `tests/test-status-json.py` — contract tests
- `docs/ui-api.md` — API contract documentation

No further lab patches required for DC3 Console or DC3 Control Phase 1–3.