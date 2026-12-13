# Folder structure

This is the annotated repository layout. Paths shown as generated or gitignored are created at runtime and are not part of a normal commit.

```text
datacenter-L-III/
├── README.md                  # Front door: overview, quick start, usage, support
├── CONTRIBUTING.md            # Setup, bug reports, pull requests, review
├── AGENTS.md                  # Project rules: portability, safety, coding standards
├── .gitignore                 # Runtime state, secrets, and generated payload
├── SPEC.md                    # Tier-3 intent and power-to-compute truth table
├── PLAN.md                    # Live implementation checklist
├── PLAN01.md                  # Original design record
├── PLAN02.md                  # Handoff record
├── PLAN03.md                  # Status snapshot
├── PLAN-PHASE5-PLUS.md        # Phase 5+ fabric backlog and design notes
├── config.sh                  # Paths, networks, defaults, validation, derived values
├── config.local.sh.example    # Copy to config.local.sh for machine-local settings
├── lab-manager.sh             # Host/lab lifecycle CLI
├── fault.sh                   # Scoped fault-injection and drill CLI
├── lib/
│   ├── logging.sh             # Log levels, timestamps, event log helpers
│   ├── host.sh                # Host checks, doctor, capacity, ACL helpers
│   ├── ssh.sh                 # Per-host keys, SSH/SCP wrappers, probes
│   ├── qcow2.sh               # Base-image checks, overlays, rebase, NBD/chroot
│   ├── net.sh                 # libvirt networks, IPv4 helpers, air-gap, LLDP
│   ├── bmc.sh                 # vbmc/IPMI, sushy/Redfish, power and boot control
│   └── oob.sh                 # socat serial-console shim on the OOB plane
├── profiles/
│   ├── base/
│   │   ├── profile.conf       # Minimal two-node roster
│   │   ├── provision.sh       # Base guest provisioning
│   │   └── health.sh          # Base smoke-check health hook
│   └── tier3-dc/
│       ├── profile.conf       # 12-node roster, networks, ASNs, VLAN/VNI, VRRP
│       ├── provision.sh       # FRR, keepalived, VXLAN, SVI, path-health setup
│       ├── guest-fabric.sh    # Guest-side fabric helper
│       ├── path-health.sh     # Per-path default-route health logic
│       ├── health.sh          # BGP/EVPN/VXLAN/path health checks
│       ├── drills.sh          # Strict failover/data-plane drills
│       └── cabling.md         # Authoritative NIC order and addressing matrix
├── templates/
│   ├── domain.xml.tmpl        # libvirt domain template
│   ├── network.xml.tmpl       # libvirt network template
│   └── sushy.conf.tmpl        # sushy-emulator configuration template
├── tests/
│   ├── run.sh                 # Static test gate (no running lab required)
│   └── test-power-daemon.py   # Offline power-policy and safety tests
├── ot/
│   ├── README.md              # OT/power-daemon usage and safety
│   ├── power-daemon.py        # Coupled power-to-compute fencing daemon
│   ├── snmpsim/               # Scaffold directory; no agents are wired in
│   ├── openplc/               # Scaffold directory; no PLC runtime is wired in
│   └── fuxa/                  # Scaffold directory; no HMI is wired in
├── docs/
│   ├── README.md              # Documentation index and reading paths
│   ├── architecture.md        # Design, lifecycle, networks, faults, OT
│   ├── folder-structure.md    # This file
│   └── development-guide.md   # Test gate, changes, debugging, portability
├── master/                    # Gitignored: upstream base qcow2
├── images/                    # Gitignored: baked read-only base images
├── overlays/                  # Gitignored: per-VM qcow2 overlays
├── keys/                      # Gitignored: per-host SSH keys
├── logs/                      # Gitignored: runtime logs (for example power-events)
└── .state/                    # Gitignored: XML, seeds, console, BMC, checksums
```

## Entry points

| Path | Role |
|---|---|
| `lab-manager.sh` | `doctor`, `build-image`, `build`, `start`, `stop`, `reboot`, `provision`, `smoke-check`, `status`, `console`, `net-reload`, `reset`, `destroy` |
| `fault.sh` | Network, link, storage, power/BMC faults and composite drills |
| `config.sh` | Configuration schema, derived values, and validation |
| `tests/run.sh` | Static gate; run before and after changes |
| `ot/power-daemon.py` | Power-to-compute policy daemon |
| `profiles/<name>/provision.sh` | Guest configuration for the active profile |
| `profiles/<name>/health.sh` | Per-profile health check used by `smoke-check` |
| `profiles/tier3-dc/drills.sh` | End-to-end failover drills |

## Libraries

| Library | Responsibility |
|---|---|
| `lib/logging.sh` | Consistent log prefixes, levels, and event logging |
| `lib/host.sh` | Debian/host checks, `doctor`, capacity, directory ACLs |
| `lib/ssh.sh` | Key generation, SSH/SCP with non-interactive options, probes |
| `lib/qcow2.sh` | Base image checks, overlay creation, relative rebase, NBD/chroot |
| `lib/net.sh` | libvirt network rendering, IPv4 helpers, air-gap, LLDP masks |
| `lib/bmc.sh` | vbmc and sushy lifecycle, IPMI/Redfish power and boot control |
| `lib/oob.sh` | OOB serial-console TCP shim and status |

## Profiles

| Profile | Roster | Use |
|---|---|---|
| `base` | `srv-main-01`, `srv-standby-01` | Minimal two-node verification |
| `tier3-dc` | 12 VMs: MMR, firewall, spine/leaf, servers, BMS | Full Tier-3-style topology |

`config.sh` defaults `ACTIVE_PROFILE` to `base`. Select the full topology with `--profile tier3-dc` or `ACTIVE_PROFILE=tier3-dc`.

## Generated and gitignored state

| Path | Contents |
|---|---|
| `master/*.qcow2` | Upstream Debian base image, expected to be mode `0444` |
| `images/*.qcow2` | `master-debian.qcow2` and `master-net.qcow2`, baked by `build-image` |
| `overlays/*.qcow2` | Per-VM copy-on-write disks with relative backing paths |
| `keys/*` | Per-host SSH private/public keys |
| `logs/*.log` | Runtime logs; `logs/power-events.log` is the default power log |
| `.state/xml/` | Rendered domain XML |
| `.state/seeds/` | Per-host cloud-init seed ISOs |
| `.state/console/` | Per-host serial unix sockets |
| `.state/checksums/` | Base-image checksums |
| `.state/logs/` | OOB console and sushy logs |
| `.state/sushy.*` | sushy config, auth file, and pid file |
| `config.local.sh` | Machine-local overrides; never commit |
| `.env` | Local secrets; never commit |

`ot/`, `profiles/`, `templates/`, `tests/`, and `docs/` are source. `images/`, `overlays/`, `keys/`, `logs/`, `.state/`, `master/*.qcow2`, and `config.local.sh` are runtime state.

## Where to make a change

| Change | Location |
|---|---|
| Global default path, network, or limit | `config.sh` |
| Roster, addresses, ASNs, VLAN/VNI, VRRP, fabric peers | `profiles/tier3-dc/profile.conf` |
| Machine-local value that the profile does not set | `config.local.sh` |
| Profile-specific behavior | `profiles/<name>/` scripts |
| Lifecycle or CLI behavior | `lab-manager.sh` and `lib/` |
| Fault action or drill | `fault.sh` and, for a profile drill, `profiles/<name>/drills.sh` |
| Domain, network, or sushy rendering | `templates/` and the corresponding `lib/` renderer |
| Test coverage | `tests/run.sh` and `tests/test-power-daemon.py` |
| User-facing documentation | `README.md`, `CONTRIBUTING.md`, and `docs/` |

`config.local.sh` is sourced before the active `profile.conf`, so the profile can override values set there. To change a value that the profile declares, use a copy of the profile or a custom profile rather than relying on a local override.

## Naming and isolation

- libvirt networks use `dc3-*`; bridges use `br-dc3-*`.
- nftables tables are `inet dc3_lab` for the air-gap and `inet dc3_lab_fault` for injected faults.
- vbmc ports start at `6251`; sushy uses `8001`; console ports start at `5001`.
- The `dc3` prefix keeps this lab distinct from sibling labs that may share the host.

See [Architecture](architecture.md) for how these pieces interact and [Development guide](development-guide.md) for the change workflow.
