# Architecture

This document describes the complete system: the **Lab** (KVM/QEMU + libvirt), the **DC3 Console** (read-only dashboard), and the **DC3 Control** (authenticated control plane).

---

## 1. Lab Design Principles

| Principle | Implementation |
|---|---|
| Configuration over constants | Paths, networks, addresses, bridge names, roster data live in `config.sh` and `profiles/<name>/profile.conf`. Operational scripts derive values from them. |
| Portability | `LAB_ROOT` resolved from each script's own location. VM disks = copy-on-write overlays with relative backing paths + metadata-only `qemu-img rebase -u` before start. |
| Scoped safety | Lab state in `inet dc3_lab` and `inet dc3_lab_fault`, on `dc3-*` libvirt networks, in lab-owned domains. No global firewall flushes. |
| Idempotent lifecycle | `build`, `start`, `provision`, `reset`, `destroy` are separate, repeatable. Destructive commands require confirmation (`-y` skips). |
| Dry-run first | `fault.sh --dry-run` prints planned mutations. `ot/power-daemon.py` dry-run by default, `--arm` for real BMC actions. |
| Static validation | `tests/run.sh` checks syntax, ShellCheck, config, addressing, air-gap, profile rendering, offline power policy — no VM boot needed. |

---

## 2. Lab Topology

Full `tier3-dc` profile = 12 VMs. `base` profile = 2 VMs.

```mermaid
flowchart TB
  OOB["OOB<br/>br-dc3-oob<br/>10.255.0.0/24"]
  TRN["Transit<br/>br-dc3-trn<br/>10.200.0.0/24"]
  PA["Path A<br/>br-dc3-pa<br/>10.30.0.0/24"]
  PB["Path B<br/>br-dc3-pb<br/>10.40.0.0/24"]
  WAN["WAN<br/>libvirt default NAT"]

  MMR["mmr-a / mmr-b"]
  FW["fw-a / fw-b"]
  SPINE["spine-a / spine-b"]
  LEAF_A["leaf-a1"]
  LEAF_B["leaf-b1"]
  SRV_MAIN["srv-main-01 / srv-main-02<br/>bms-node-01"]
  SRV_STBY["srv-standby-01"]

  MMR --> OOB
  MMR --> TRN
  MMR --> WAN
  FW --> OOB
  FW --> TRN
  FW --> PA
  FW --> PB
  SPINE --> OOB
  SPINE --> TRN
  SPINE --> PA
  SPINE --> PB
  LEAF_A --> OOB
  LEAF_A --> PA
  LEAF_B --> OOB
  LEAF_B --> PB
  SRV_MAIN --> OOB
  SRV_MAIN --> PA
  SRV_MAIN --> PB
  SRV_STBY --> OOB
  SRV_STBY --> PB

  AIRGAP["inet dc3_lab<br/>Path A / Path B forwarding DROP"]
  PA --- AIRGAP
  PB --- AIRGAP
```

| Node(s) | Role | Networks | Notes |
|---|---|---|---|
| `mmr-a`, `mmr-b` | `main` | `oob`, `transit`, `wan` | MMR border routers; ASN 65001 |
| `fw-a` | `main` | `oob`, `transit`, `path-a`, `path-b` | Primary firewall; ASN 65002 |
| `fw-b` | `standby` | `oob`, `transit`, `path-a`, `path-b` | Secondary firewall; ASN 65002 |
| `spine-a` | `main` | all four managed | Route reflector in fabric ASN 65100 |
| `spine-b` | `standby` | all four managed | Route reflector in fabric ASN 65100 |
| `leaf-a1` | `main` | `oob`, `path-a` | Path A leaf; VTEP 10.254.30.11 |
| `leaf-b1` | `standby` | `oob`, `path-b` | Path B leaf; VTEP 10.254.40.11 |
| `srv-main-01`, `srv-main-02` | `node` | `oob`, `path-a`, `path-b` | Dual-homed workload servers |
| `srv-standby-01` | `node` | `oob`, `path-b` | Single-homed standby server |
| `bms-node-01` | `node` | `oob`, `path-a`, `path-b` | BMS/OT node |

`VM_ROLE` (`main`, `standby`, `node`) labels intent; drives provisioning/health. HA via FRR, keepalived, `dc3-path-health`.

Authoritative NIC order & wiring: [Tier-3 cabling matrix](../profiles/tier3-dc/cabling.md).

### Networks

| Logical | libvirt | Bridge | CIDR | Behavior |
|---|---|---|---|---|
| `oob` | `dc3-oob` | `br-dc3-oob` | `10.255.0.0/24` | NAT + DHCP with static per-MAC leases |
| `transit` | `dc3-trn` | `br-dc3-trn` | `10.200.0.0/24` | Static, no DHCP |
| `path-a` | `dc3-pa` | `br-dc3-pa` | `10.30.0.0/24` | Static, no DHCP |
| `path-b` | `dc3-pb` | `br-dc3-pb` | `10.40.0.0/24` | Static, no DHCP |
| `wan` | `default` | external | DHCP | Externally managed libvirt NAT |

### Air-Gap

`NET_ISOLATE=true` (default) → `lib/net.sh` renders `inet dc3_lab` table:
```
iifname "br-dc3-pa" oifname "br-dc3-pb" drop
iifname "br-dc3-pb" oifname "br-dc3-pa" drop
```
Scoped to lab table + two lab bridges. No host-global flush. Guest-local dual-homed paths + firewall HA still work.

---

## 3. Control Plane & Lifecycle

```mermaid
sequenceDiagram
  autonumber
  actor Operator
  participant LM as lab-manager.sh
  participant Host as Host / libvirt
  participant VMs as Lab VMs

  Operator->>LM: doctor
  LM->>Host: tool, KVM, libvirt, ACL, capacity, image checks
  Operator->>LM: build-image
  LM->>Host: NBD/chroot bake of base images
  Operator->>LM: build
  LM->>Host: networks, keys, overlays, seeds, domains, BMC
  Operator->>LM: start
  LM->>VMs: boot domains
  Operator->>LM: provision
  LM->>VMs: SSH + profile provision.sh
  Operator->>LM: smoke-check
  LM->>VMs: SSH, systemd, OOB, BMC, profile health
```

### Commands

| Command | Purpose |
|---|---|
| `doctor` | Host deps, KVM, libvirt, ACL, BMC, capacity, config, vendor slots, base images |
| `build-image` | Bake `master-debian.qcow2` + `master-net.qcow2` from `BUILD_IMAGE_SOURCE` |
| `build` | Runtime dirs, networks, SSH keys, overlays, seed ISOs, domains, BMC, console shim |
| `start` | Re-apply networks, start console shim, rebase overlays, start domains |
| `stop` | Graceful shutdown → force-off after timeout |
| `reboot` | Reboot running, start stopped |
| `provision` | Wait SSH, run profile `provision.sh` on each VM |
| `smoke-check` | Per-VM: SSH, systemd failed units, BMC, OOB, profile health |
| `status` | VM, network, BMC, console, active fault state |
| `status-json` | **Read-only JSON snapshot** for dashboards (never mutates) |
| `console <host>` | OOB serial console via socat shim |
| `net-reload` | Re-render libvirt networks (all VMs stopped) |
| `reset` | Recreate overlays, boot, provision, smoke-check (destructive) |
| `destroy` | Remove domains, BMC, overlays, keys, sockets, networks (destructive) |

---

## 4. Network Planes & Fabric Overlay

### Host Networking
`lib/net.sh` renders libvirt network for each managed network. OOB = static DHCP leases. Transit/Path A/Path B = DHCP-free (cloud-init writes static addresses/routes). WAN = external, never rendered/torn down.

### Fabric Overlay (tier3-dc)
FRR + keepalived + Linux bridges + kernel VXLAN:

| Item | Path A | Path B |
|---|---|---|
| Server VLAN / VNI | 110 / 10110 | 120 / 10120 |
| Server subnet | `10.130.0.0/24` | `10.140.0.0/24` |
| Leaf SVI | `10.130.0.1` on `leaf-a1` | `10.140.0.1` on `leaf-b1` |
| Remote leaf SVI | `10.130.0.2` on `leaf-b1` | `10.140.0.2` on `leaf-a1` |
| VTEP | `10.254.30.11` | `10.254.40.11` |
| Firewall VRRP VIP | `10.30.0.254` (VRID 52) | `10.40.0.254` (VRID 53) |

- Spines/leaves: iBGP ASN 65100; spines = route reflectors
- MMR: ASN 65001; Firewalls: ASN 65002
- Leaves: Linux bridge SVIs + kernel VXLAN (`vxlan-a`, `vxlan-b`) with MTU 1450 + EVPN
- Firewalls: 3 keepalived instances (transit VIP 10.200.0.254 VRID 51, Path A, Path B). Path instances bound to path interface, track transit.
- Servers: Path A metric 100, Path B metric 200. OOB DHCP default re-metriced to 1000. `dc3-path-health` withdraws path default when leaf SVI unreachable.
- OVS present in net image but current dataplane = Linux bridge + kernel VXLAN. `FABRIC_LEGACY_OVS_BRIDGE` retained for one-time cleanup.

LLDP off by default (shared QEMU bridge proves segment membership, not point-to-point). Opt-in: `NET_LLDP_FORWARD=true` in `config.local.sh`.

---

## 5. OOB, BMC, Serial Consoles

- **VirtualBMC** → IPMI on `BMC_IPMI_ADDRESS` ports `6251+` (base 6250 + 1-based VM index)
- **sushy-emulator** → Redfish at `http://127.0.0.1:8001` (allow-list = active `VM_LIST`)
- **Credentials** → `BMC_USER` / `BMC_PASS` or `BMC_PASS_FILE` (power daemon reads env, never logs password)
- **Serial** → Unix sockets under `.state/console/`, `socat` shim on OOB gateway at `5000 + VM_INDEX` (first = 5001)
- `./lab-manager.sh console <host>` → connects through shim
- `status` → VM state, network state, BMC state, console state, active fault table
- Emulated BMC only sees domains in active profile. Fencing/BMC commands don't touch unrelated libvirt guests.

---

## 6. Fault Engine

`fault.sh` loads same config as `lab-manager.sh`, validates targets, applies scoped mutations.

| Family | Commands | Mechanism & Scope |
|---|---|---|
| Delay/Loss | `net-lag`, `net-loss`, `net-drop` | `tc netem` on host side of lab tap interface |
| Link state | `link-down`, `link-up` | `virsh domif-setlink` by derived MAC |
| Partition | `partition` | nftables drop between lab bridges in `inet dc3_lab_fault` |
| Storage | `disk-slow` | `virsh blkdeviotune` on VM disk |
| Power/BMC | `power-cut`, `bmc-reset`, `boot-dev` | vbmc/IPMI, sushy/Redfish, or `virsh` for power-cut |
| Drills | `path-failure`, `fw-failover`, `power-loss` | Composite over primitives above |
| State | `status`, `reset` | Inspect or remove injected state |

```bash
./fault.sh --profile tier3-dc --dry-run path-failure a
./fault.sh --profile tier3-dc path-failure a
./fault.sh --profile tier3-dc fw-failover
./fault.sh --profile tier3-dc power-loss b
./fault.sh --profile tier3-dc status
./fault.sh --profile tier3-dc reset
```

`--dry-run` global (before command). `net-lag`/`net-loss`/`net-drop` shape host→guest egress only. `net-drop` refuses OOB unless `--net oob`. `path-failure` = link-down selected leaf's path NIC. `fw-failover` = power-cut primary firewall. `power-loss` = iterate node-role VMs attached only to selected path. All mutations restricted to lab-owned tables, lab VM tap interfaces, lab domains. `reset` = cleanup (doesn't power VMs on; use `lab-manager.sh start`/`reset`).

---

## 7. OT & Power-to-Compute

`ot/power-daemon.py` polls two breaker feeds → applies policy from [SPEC.md](../SPEC.md#14-power-to-compute-policy-truth-table). Feed states: `CLOSED`, `OPEN`, `HEARTBEAT_LOST`, `UNKNOWN`.

```mermaid
flowchart TD
  START["Read Path A and Path B feeds"] --> UNKNOWN{"Any UNKNOWN?"}
  UNKNOWN -- yes --> HOLD["Fail-safe hold<br/>no fence, no restore"]
  UNKNOWN -- no --> CLOSED{"Both CLOSED?"}
  CLOSED -- yes --> NORMAL["Normal<br/>no fence; evaluate restoration"]
  CLOSED -- no --> SINGLE{"Exactly one OPEN and other CLOSED?"}
  SINGLE -- yes --> DEGRADED["Degraded feed<br/>keep srv-main running"]
  SINGLE -- no --> DUAL{"One OPEN and other OPEN or HEARTBEAT_LOST?"}
  DUAL -- yes --> FENCE["Dual feed loss<br/>fence srv-main only with --arm"]
  DUAL -- no --> HOLD2["Hold<br/>fail-safe, no fence"]
  NORMAL --> RESTORE{"Previously fenced and --auto-restore?"}
  RESTORE -- no --> NORMAL
  RESTORE -- yes --> WAIT["Wait for hold-down"]
  WAIT --> ARMED{"--arm?"}
  ARMED -- yes --> POWERON["IPMI power on srv-main"]
  ARMED -- no --> DRYRUN["Log restore-dry-run"]
```

**Safety properties:**
- Targets from active `VM_LIST` + `BMC_IPMI_PORT` → restricted to `srv-main-*`. No `srv-standby-*`, infrastructure, siblings, wildcards, externals.
- Real actions require `--arm`. Default `--dry-run` = logs only.
- Restoration: previously fenced + both feeds `CLOSED` + `--auto-restore` + hold-down elapsed + `--arm` for real power-on.
- `UNKNOWN` always fails safe: no fencing, no restoration.
- Credentials from `BMC_USER`/`BMC_PASS` env; never from target files, never logged.

Daemon needs Modbus endpoints for polling cycle (even dry-run): `OT_MODBUS_A_HOST`, `OT_MODBUS_B_HOST`. `ot/snmpsim`, `ot/openplc`, `ot/fuxa` = scaffolds; only power daemon + offline tests implemented.

---

## 8. DC3 Console — Read-Only Dashboard (:8765)

### Runtime Architecture

```text
Browser
  plain HTML/CSS/JS (ES modules)
         |
         |  GET /api/v1/snapshot
         |  GET /api/v1/events?limit=N
         |  GET /api/v1/healthz
         |  GET /api/v1/schema
         v
Python stdlib BFF  (127.0.0.1:8765, server/dc3_ui.py)
         |
         +-- lab-manager.sh --profile <profile> status-json  (read-only, fixed command)
         +-- logs/power-events.log                            (read-only JSONL)
```

### Components

| Component | Responsibility |
|---|---|
| `public/index.html` | App shell; all screen containers + node detail drawer |
| `public/css/styles.css` | Dark/light theme, layout, typography, status tones |
| `public/js/api.js` | Fetch wrapper + timeout + AbortController + schema-version guard |
| `public/js/format.js` | Status tones, time formatting, fault/event helpers, secret redaction |
| `public/js/render.js` | All screen renderers (summary, topology, nodes, faults, power, about) |
| `public/js/topology.js` | Hand-written SVG network attachment diagram |
| `public/js/app.js` | Controller: polling, routing, drawer, fixture switching |
| `server/dc3_ui.py` | Read-only HTTP server; static files; JSON API endpoints |
| `schema/snapshot.schema.json` | JSON Schema for snapshot contract (v1.0) |
| `fixtures/*.json` | Read-only sample snapshots (dev without lab) |
| `tests/` | Python unittest + browser checklist |

### Data Flow

1. Browser polls `GET /api/v1/snapshot` every 5s (visible tab only).
2. **Mock mode** → deep copy of selected fixture, `generated_at` refreshed.
3. **Live mode** → runs exactly one fixed command:
   ```
   <lab-root>/lab-manager.sh --profile <profile> status-json
   ```
   Returns stdout as snapshot.
4. `GET /api/v1/events?limit=N` → fixture `power.events` (mock) or `logs/power-events.log` (live).
5. `GET /api/v1/healthz` → API process health (not lab health).
6. `GET /api/v1/schema` → JSON Schema document.

### Security Boundaries

- All API endpoints `GET`/`HEAD` only; others → `405 Allow: GET`
- Server never runs user-supplied command; live command + args fixed
- Static files only from `public/`; encoded path traversal rejected
- Default bind `127.0.0.1`
- CSP: `default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'`
- No `BMC_PASS`, `BMC_USER`, SSH keys, cloud-init seeds ever returned
- Lab project never written to

---

## 9. DC3 Control — Authenticated Control Plane (:8766)

### Runtime Architecture

```text
Browser (Control)
  plain HTML/CSS/JS (ES modules)
         |
         |  POST /api/v1/auth/login
         |  POST /api/v1/control/preview
         |  POST /api/v1/control/execute
         |  GET  /api/v1/control/jobs
         |  GET  /api/v1/control/audit
         v
Python Control  (127.0.0.1:8766, control/server.py)
         |
         +-- auth.py          # scrypt, sessions, CSRF, rate limit
         +-- actions.py       # Allowlisted action registry + validation
         +-- runner.py        # shell=False, fixed argv, timeout, redaction
         +-- jobs.py          # Serialized job queue (one at a time)
         +-- audit.py         # Append-only JSONL audit log
         |
         +-- lab-manager.sh / fault.sh  (fixed argv, --dry-run for preview)
```

### Components

| Component | Responsibility |
|---|---|
| `control/server.py` | HTTP server, routing, auth enforcement, static files |
| `control/auth.py` | scrypt passwords, HttpOnly sessions, CSRF, login rate limit |
| `control/actions.py` | Allowlisted action registry, typed validation, argv builder |
| `control/runner.py` | Safe execution: `shell=False`, sanitized env, timeout, redaction |
| `control/jobs.py` | Serialized mutation job queue (one at a time) |
| `control/audit.py` | Append-only JSONL audit log with secret redaction |
| `control/manage_users.py` | Local CLI to create operator accounts |
| `control/public/` | Login page + dashboard (Manage, Jobs, Audit tabs) |

### Action Execution Flow

```
Preview (POST /preview)  → validate against snapshot → native --dry-run or simulated argv
                              → return preview + one-time confirm token (5 min TTL)

Confirm (UI modal)       → exact targets, effect, argv; destructive = type target name

Execute (POST /execute)  → verify token, revalidate → enqueue job (202 + job ID)
                              → worker: fixed argv, shell=False, stdin=DEVNULL,
                                 sanitized env, timeout + process-group kill
                              → append audit entry

Refresh                  → poll job status → poll snapshot → show partial/interrupted honestly
```

**Concurrency:** One mutating job at a time. Lab's `.state/lab.lock` = authoritative guard.

### Security Baseline

- Bind `127.0.0.1:8766`; remote only via authenticated TLS reverse proxy
- Single local operator initially; scrypt hash in `.state/control/users.json` (0600); no default password
- Server-side sessions: `HttpOnly`, `SameSite=Strict`, idle/absolute timeout
- CSRF token header on every POST; Origin check; strict JSON schema; body-size limit; login rate limit
- Role checks server-side (`viewer` < `operator` < `admin`)
- No CORS, no arbitrary commands, no user-supplied paths/flags
- BMC credentials never enter UI, API, argv, or audit
- Audit log append-only, redacted; no `BMC_PASS`, keys, seeds

---

## 10. State, Portability & Safety

| Path | Purpose |
|---|---|
| `images/` | Baked read-only base images |
| `overlays/` | Per-VM qcow2 overlays (relative backing paths) |
| `keys/` | Per-host SSH keys |
| `logs/` | Runtime logs (e.g., `power-events.log`) |
| `.state/` | XML, seeds, console sockets, checksums, BMC/console state, control users/sessions/audit |
| `master/` | Upstream base qcow2 (gitignored, mode 0444) |

**Portability relies on:**
1. Every script resolves `LAB_ROOT` from its own path (not hardcoded install dir)
2. Overlay backing paths computed relative to `OVERLAYS_DIR` (move repo → no qcow2 chain break)
3. Before VM start, `qemu-img rebase -u` updates backing-file metadata to current relative path

Base image = immutable. `doctor` rejects writable base images. `build` records checksums under `.state/checksums/` and refuses if base image changes unexpectedly. Overlays = disposable.

---

## 11. Known Limitations

- LLDP cannot prove point-to-point cabling on shared QEMU Linux bridge; opt-in, disabled by default.
- `net-lag`/`net-loss`/`net-drop` shape host→guest egress only.
- `net-reload` refuses while lab VMs running. With `NET_ISOLATE=true`, also refuses (scoped `inet dc3_lab` table recreated in-place not supported; use rebuild path).
- OT device simulators = scaffolds; only power daemon + offline policy tests implemented.
- BMC endpoints, firewall appliances, network OS = emulated. Vendor image slots fall back to Debian-based images when vendor qcow2 absent.
- `tests/run.sh` = static. Live behaviour depends on host; validate with `doctor`, `start`, `provision`, `smoke-check`.

---

## 12. References

- [Tier-3 cabling matrix](../profiles/tier3-dc/cabling.md)
- [Power-to-compute policy](../SPEC.md#14-power-to-compute-policy-truth-table)
- [OT README](../ot/README.md)
- [Configuration defaults](../config.sh)
- [Tier-3 profile](../profiles/tier3-dc/profile.conf)
- [Test gate](../tests/run.sh)