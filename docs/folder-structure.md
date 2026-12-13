# Folder Structure

This is the annotated repository layout. Paths shown as generated or gitignored are created at runtime and are not part of a normal commit.

```text
datacenter-L-III/
├── README.md                      # Front door: overview, quick start, unified commands
├── CONTRIBUTING.md                # Setup, bug reports, PRs, review, read-only boundary
├── AGENTS.md                      # Project rules: portability, safety, coding standards
├── SPEC.md                        # Product scope: Lab + DC3 Console + DC3 Control
├── PLAN.md                        # Live implementation checklist
├── PLAN01.md                      # Original design record
├── PLAN02.md                      # Handoff record
├── PLAN03.md                      # Status snapshot
├── PLAN-PHASE5-PLUS.md            # Phase 5+ fabric backlog and design notes
├── config.sh                      # Paths, networks, defaults, validation, derived values
├── config.local.sh.example        # Copy to config.local.sh for machine-local settings
├── run.sh                         # Unified entry: console | control | lab | fault
├── lab-manager.sh                 # Host/lab lifecycle CLI
├── fault.sh                       # Scoped fault-injection and drill CLI
├── lib/
│   ├── logging.sh                 # Log levels, timestamps, event log helpers
│   ├── host.sh                    # Host checks, doctor, capacity, ACL helpers
│   ├── ssh.sh                     # Per-host keys, SSH/SCP wrappers, probes
│   ├── qcow2.sh                   # Base-image checks, overlays, rebase, NBD/chroot
│   ├── net.sh                     # libvirt networks, IPv4 helpers, air-gap, LLDP
│   ├── bmc.sh                     # vbmc/IPMI, sushy/Redfish, power and boot control
│   ├── oob.sh                     # socat serial-console shim on the OOB plane
│   ├── status_export.sh           # Read-only record exporter (tab-separated)
│   └── status_json.py             # Snapshot JSON encoder + power-event reader
├── profiles/
│   ├── base/
│   │   ├── profile.conf           # Minimal two-node roster
│   │   ├── provision.sh           # Base guest provisioning
│   │   └── health.sh              # Base smoke-check health hook
│   └── tier3-dc/
│       ├── profile.conf           # 12-node roster, networks, ASNs, VLAN/VNI, VRRP
│       ├── provision.sh           # FRR, keepalived, VXLAN, SVI, path-health setup
│       ├── guest-fabric.sh        # Guest-side fabric helper
│       ├── path-health.sh         # Per-path default-route health logic
│       ├── health.sh              # BGP/EVPN/VXLAN/path health checks
│       ├── drills.sh              # Strict failover/data-plane drills
│       └── cabling.md             # Authoritative NIC order and addressing matrix
├── templates/
│   ├── domain.xml.tmpl            # libvirt domain template
│   ├── network.xml.tmpl           # libvirt network template
│   └── sushy.conf.tmpl            # sushy-emulator configuration template
├── tests/
│   ├── run.sh                     # Lab static gate (no running lab required)
│   ├── test-power-daemon.py       # Offline power-policy and safety tests
│   ├── test-status-json.py        # Lab status-json contract tests
│   ├── test_schema.py             # JSON Schema validation; secret scan
│   ├── test_server.py             # Read-only API contract; 405; path traversal
│   ├── test_frontend.py           # Static guardrails; no frameworks; no hardcoded values
│   ├── test_control_auth.py       # Auth, sessions, CSRF, rate limit
│   ├── test_control_actions.py    # Action registry, validation, argv building
│   ├── test_control_runner.py     # Fake mode, redaction, timeout, process-group kill
│   ├── test_control_server.py     # Integration: login, preview, execute, jobs, audit
│   └── browser-checklist.md       # Manual browser checks per screen and state
├── ot/
│   ├── README.md                  # OT/power-daemon usage and safety
│   ├── power-daemon.py            # Coupled power-to-compute fencing daemon
│   ├── snmpsim/                   # Scaffold; no agents wired in
│   ├── openplc/                   # Scaffold; no PLC runtime wired in
│   └── fuxa/                      # Scaffold; no HMI wired in
├── docs/
│   ├── README.md                  # Documentation index and reading paths
│   ├── api.md                     # DC3 Console read-only API reference
│   ├── control-api.md             # DC3 Control authenticated API reference
│   ├── fixtures.md                # Mock fixture scenarios & invariants
│   ├── testing.md                 # Test modules, smoke tests, browser checklist
│   ├── patch.md                   # Historical lab-side status-json patch notes
│   ├── architecture.md            # System architecture: lab + console + control
│   ├── folder-structure.md        # This file
│   └── development-guide.md       # Local setup, test gate, changes, debugging
├── public/                        # Static frontend (served by both Console & Control)
│   ├── index.html                 # DC3 Console app shell; screens; node detail drawer
│   ├── favicon.ico                # Site icon
│   ├── css/styles.css             # Dark/light theme, layout, typography, status tones
│   └── js/                        # ES modules (no bundler, no build step)
│       ├── app.js                 # Controller: polling, routing, drawer, fixture switching
│       ├── api.js                 # Fetch wrapper; schema-version guard
│       ├── format.js              # Status tones, time, fault/event helpers, secret redaction
│       ├── render.js              # Screen renderers (summary, topology, nodes, faults, power, about)
│       └── topology.js            # Hand-written SVG network attachment diagram
├── server/                        # DC3 Console — Read-only BFF
│   ├── dc3_ui.py                  # Read-only HTTP server; static files; JSON API (:8765)
│   └── lab_status.py              # Shared snapshot collection (fixtures + live)
├── control/                       # DC3 Control — Authenticated control plane
│   ├── __init__.py                # Package marker
│   ├── __main__.py                # python3 -m control entry point
│   ├── auth.py                    # scrypt passwords, sessions, CSRF, rate limit
│   ├── actions.py                 # Allowlisted action registry + validation
│   ├── audit.py                   # Append-only JSONL audit log
│   ├── jobs.py                    # Serialized mutation job queue (one at a time)
│   ├── runner.py                  # Safe execution: shell=False, timeout, redaction
│   ├── server.py                  # HTTP server, routing, auth, static files (:8766)
│   ├── manage_users.py            # Local CLI to create operator accounts
│   └── public/                    # Control plane assets
│       ├── login.html             # Sign-in page
│       ├── login.css / login.js   # Login styles & logic
│       ├── control.html           # Dashboard: Manage / Jobs / Audit tabs
│       ├── control.css / control.js # Dashboard styles & logic
├── fixtures/                      # Read-only sample snapshots (mock mode only)
│   ├── all-running.json           # Healthy baseline
│   ├── partial.json               # Stopped/paused/undefined + collector notices
│   ├── faults.json                # Active faults (partition, netem, link-down)
│   ├── power-loss.json            # Dual-feed loss, fenced servers, armed/dry-run off
│   └── empty.json                 # No nodes, unknown power, empty states
├── schema/                        # JSON Schema for the snapshot contract
│   └── snapshot.schema.json       # Version 1.0; air_gap, read_only, schema_version
├── patches/                       # Historical lab-side patches (archive)
│   ├── README.md                  # Patch series, apply/verify/rollback, safety notes
│   └── 0001-project-status-json.patch  # Read-only status-json command for the lab
└── (runtime — gitignored)
    ├── master/                    # Upstream base qcow2 (mode 0444)
    ├── images/                    # Baked read-only base images
    ├── overlays/                  # Per-VM qcow2 overlays (relative backing paths)
    ├── keys/                      # Per-host SSH private/public keys
    ├── logs/                      # Runtime logs (e.g., power-events.log)
    └── .state/                    # XML, seeds, console, BMC, checksums, control users/sessions/audit
```

---

## Entry Points

| Path | Role |
|---|---|
| `run.sh console` | DC3 Console read-only UI (:8765) |
| `run.sh control` | DC3 Control authenticated UI (:8766) |
| `run.sh lab <args>` | Passthrough to `lab-manager.sh` |
| `run.sh fault <args>` | Passthrough to `fault.sh` |
| `lab-manager.sh` | `doctor`, `build-image`, `build`, `start`, `stop`, `reboot`, `provision`, `smoke-check`, `status`, `status-json`, `console`, `net-reload`, `reset`, `destroy` |
| `fault.sh` | Network, link, storage, power/BMC faults + composite drills |
| `config.sh` | Configuration schema, derived values, validation |
| `tests/run.sh` | Lab static gate; run before/after changes |
| `ot/power-daemon.py` | Power-to-compute policy daemon |
| `profiles/<name>/provision.sh` | Guest configuration for active profile |
| `profiles/<name>/health.sh` | Per-profile health check for `smoke-check` |
| `profiles/tier3-dc/drills.sh` | End-to-end failover drills |

---

## Libraries

| Library | Responsibility |
|---|---|
| `lib/logging.sh` | Consistent log prefixes, levels, event logging |
| `lib/host.sh` | Debian/host checks, `doctor`, capacity, directory ACLs |
| `lib/ssh.sh` | Key generation, SSH/SCP non-interactive, probes |
| `lib/qcow2.sh` | Base image checks, overlay creation, relative rebase, NBD/chroot |
| `lib/net.sh` | libvirt network rendering, IPv4 helpers, air-gap, LLDP masks |
| `lib/bmc.sh` | vbmc/sushy lifecycle, IPMI/Redfish power & boot control |
| `lib/oob.sh` | OOB serial-console TCP shim & status |
| `lib/status_export.sh` | Read-only record exporter (tab-separated) |
| `lib/status_json.py` | Snapshot JSON encoder + power-event reader |

---

## Profiles

| Profile | Roster | Use |
|---|---|---|
| `base` | `srv-main-01`, `srv-standby-01` | Minimal two-node verification |
| `tier3-dc` | 12 VMs: MMR, firewall, spine/leaf, servers, BMS | Full Tier-3-style topology |

`config.sh` defaults `ACTIVE_PROFILE` to `base`. Select full topology with `--profile tier3-dc` or `ACTIVE_PROFILE=tier3-dc`.

---

## Generated & Gitignored State

| Path | Contents |
|---|---|
| `master/*.qcow2` | Upstream Debian base image, expected mode `0444` |
| `images/*.qcow2` | `master-debian.qcow2` + `master-net.qcow2` (baked by `build-image`) |
| `overlays/*.qcow2` | Per-VM copy-on-write disks with relative backing paths |
| `keys/*` | Per-host SSH private/public keys |
| `logs/*.log` | Runtime logs; `logs/power-events.log` = default power log |
| `.state/xml/` | Rendered domain XML |
| `.state/seeds/` | Per-host cloud-init seed ISOs |
| `.state/console/` | Per-host serial unix sockets |
| `.state/checksums/` | Base-image checksums |
| `.state/logs/` | OOB console + sushy logs |
| `.state/sushy.*` | sushy config, auth file, pid file |
| `.state/control/` | Control plane users, sessions, audit log |
| `config.local.sh` | Machine-local overrides; **never commit** |
| `.env` | Local secrets; **never commit** |

`ot/`, `profiles/`, `templates/`, `tests/`, `docs/`, `public/`, `server/`, `control/`, `fixtures/`, `schema/`, `patches/` = source. `images/`, `overlays/`, `keys/`, `logs/`, `.state/`, `master/*.qcow2`, `config.local.sh` = runtime state.

---

## Where to Make a Change

| Change | Location |
|---|---|
| Global default path, network, or limit | `config.sh` |
| Roster, addresses, ASNs, VLAN/VNI, VRRP, fabric peers | `profiles/tier3-dc/profile.conf` |
| Machine-local value profile doesn't set | `config.local.sh` |
| Profile-specific behavior | `profiles/<name>/` scripts |
| Lifecycle or CLI behavior | `lab-manager.sh` and `lib/` |
| Fault action or drill | `fault.sh` and `profiles/<name>/drills.sh` |
| Domain, network, or sushy rendering | `templates/` and corresponding `lib/` renderer |
| Test coverage (lab) | `tests/run.sh`, `tests/test-power-daemon.py` |
| Test coverage (UI/Control) | `tests/test_*.py` |
| User-facing documentation | `README.md`, `CONTRIBUTING.md`, `docs/` |
| Read-only API contract | `docs/api.md`, `SPEC.md`, `schema/snapshot.schema.json` |
| Control API contract | `docs/control-api.md`, `SPEC.md`, `control/actions.py` |

`config.local.sh` sourced before active `profile.conf`; profile can override. To change a profile-declared value, use a profile copy or custom profile — not `config.local.sh`.

---

## Naming & Isolation

- libvirt networks: `dc3-*`; bridges: `br-dc3-*`
- nftables tables: `inet dc3_lab` (air-gap), `inet dc3_lab_fault` (injected faults)
- vbmc ports: `6251+`; sushy: `8001`; console: `5001+`
- `dc3` prefix keeps lab distinct from sibling labs sharing host

See [Architecture](architecture.md) for interactions and [Development guide](development-guide.md) for workflow.