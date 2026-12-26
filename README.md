# Datacenter-L-III

Portable KVM/QEMU + libvirt lab that simulates a Tier-3-style data center: MMR border routers, an HA firewall pair, a spine/leaf fabric with separate Path A and Path B planes, dual-homed servers, an out-of-band management plane, scoped fault injection, and a power-to-compute OT daemon.

The lab runs from its own directory (`$LAB_ROOT`) with no hardcoded host paths in operational scripts. It is a simulation for testing routing, failover, and operations workflows, not a certified Tier III facility or production infrastructure.

---

## What it simulates

- A 12-node `tier3-dc` roster: `mmr-a/b`, `fw-a/b`, `spine-a/b`, `leaf-a1`, `leaf-b1`, `srv-main-01/02`, `srv-standby-01`, and `bms-node-01`.
- Four lab-owned libvirt networks (`oob`, `transit`, `path-a`, `path-b`) plus an externally managed WAN.
- FRR BGP/EVPN with kernel VXLAN, keepalived VRRP, per-path server routing, and a host-enforced Path A / Path B air-gap.
- Emulated BMCs through vbmc/IPMI and sushy/Redfish, plus serial consoles on the OOB plane.
- Network, link, storage, power, and composite failover faults.
- A dry-run-first power-to-compute daemon that fences only lab-owned `srv-main-*` domains.

---

## Quick start — Lab CLI

```bash
# Static checks; no VMs required.
bash tests/run.sh

# Host preflight. Baked images may be reported missing until the next step.
./lab-manager.sh --profile tier3-dc doctor

# Provide a Debian amd64 cloud qcow2 at master/master.qcow2, then bake
# images/master-debian.qcow2 and images/master-net.qcow2.
./lab-manager.sh build-image

# Re-check, then build, boot, configure, and verify.
./lab-manager.sh --profile tier3-dc doctor
./lab-manager.sh --profile tier3-dc build
./lab-manager.sh --profile tier3-dc start
./lab-manager.sh --profile tier3-dc provision
./lab-manager.sh --profile tier3-dc smoke-check
./lab-manager.sh --profile tier3-dc status
./lab-manager.sh --profile tier3-dc status-json
```

`build-image` uses `BUILD_IMAGE_SOURCE` (default `master/master.qcow2`) and writes read-only images under `images/`. The upstream image and the baked images are not edited by normal lab runs; VM changes live in disposable overlays.

To open a console after the lab is running:

```bash
./lab-manager.sh --profile tier3-dc console mmr-a
```

---

## Quick start — DC3 Console (Read-only UI)

```bash
# Mock mode (no lab required)
./run.sh console --mock
# Open http://127.0.0.1:8765
```

```bash
# Live mode (requires lab with status-json patch)
./run.sh console --live --profile tier3-dc
# Open http://127.0.0.1:8765
```

Use the **Scenario** selector in the header to preview `all-running`, `partial`, `faults`, `power-loss`, and `empty` states.

---

## Quick start — DC3 Control (Authenticated Control Plane)

```bash
# Create an operator account (required once)
python3 -m control.manage_users alice --role operator

# Mock mode (fake mutations, safe for development)
./run.sh control --mock
# Open http://127.0.0.1:8766
```

```bash
# Live mode with real mutations (requires lab)
./run.sh control --live --profile tier3-dc --enable-mutations
# Open http://127.0.0.1:8766
```

**Roles:** `viewer` (read-only), `operator` (VM lifecycle + faults), `admin` (full lab lifecycle).

---

## Unified Command Reference

### `./run.sh` — Main entry point

```bash
./run.sh console [--mock|--live] [--fixture NAME] [--lab-root PATH] [--profile NAME] [--bind ADDR] [--port PORT] [--timeout SEC]
./run.sh control [--mock|--live] [--fixture NAME] [--lab-root PATH] [--profile NAME] [--bind ADDR] [--port PORT] [--timeout SEC] [--enable-mutations]
./run.sh lab <lab-manager-args...>          # Passthrough to lab-manager.sh
./run.sh fault <fault-args...>              # Passthrough to fault.sh
```

### Lab lifecycle (`./run.sh lab ...`)

| Command | Description |
|---------|-------------|
| `doctor` | Check host dependencies, KVM, libvirt, ACLs, BMC, capacity, config, images |
| `build-image` | Bake `master-debian.qcow2` and `master-net.qcow2` from base image |
| `build` | Create networks, keys, overlays, seed ISOs, domains, BMC entries, console shim |
| `start` | Re-apply networks, rebase overlays, start domains |
| `stop` | Graceful shutdown, force-off after timeout |
| `reboot` | Reboot running, start stopped |
| `provision` | Run profile provision.sh on all VMs via SSH |
| `smoke-check` | SSH, systemd, OOB IP, BMC, profile health per VM |
| `status` | Human-readable VM, network, BMC, console, fault state |
| `status-json` | Read-only JSON snapshot for dashboards |
| `console <host>` | Connect to OOB serial console |
| `net-reload` | Re-render libvirt networks (all VMs stopped) |
| `reset` | Recreate overlays, boot, provision, smoke-check (destructive) |
| `destroy` | Remove domains, BMC, overlays, keys, sockets, networks (destructive) |

Global flags: `--profile <name>`, `--host <vm>`, `--boot-mode <bios|uefi|pxe>`, `-y` (skip confirmations)

### Fault injection (`./run.sh fault ...`)

| Command | Description |
|---------|-------------|
| `net-lag <host> <ms> [jitter] [--net <net>]` | Add netem delay |
| `net-loss <host> <percent> [--net <net>]` | Add packet loss |
| `net-drop <host> [--net <net>]` | Drop 100% (default: fabric/workload) |
| `link-down <host> [--net <net>]` | Force guest NIC link down |
| `link-up <host> [--net <net>]` | Restore guest NIC link |
| `partition <netA> <netB>` | Drop traffic between two bridges |
| `disk-slow <host> <read_iops> <write_iops>` | Throttle VM disk |
| `power-cut <host> [--driver vbmc\|sushy\|virsh]` | Hard power off via BMC |
| `bmc-reset <host> [--driver vbmc\|sushy]` | Out-of-band hard reset |
| `boot-dev <host> <disk\|pxe\|cdrom> [--driver ...]` | Set next boot device |
| `path-failure <a\|b>` | Link-down path leaf uplink |
| `fw-failover` | Power-cut primary firewall (HA drill) |
| `power-loss <a\|b>` | Simulate breaker loss for path servers via BMC |
| `status` | Show active faults and BMC state |
| `reset` | Remove all injected faults/limits |

Options: `--dry-run` (print planned mutations), `--net <logical_net>`, `--driver <vbmc|sushy|virsh>`

---

## Requirements

| Area | Requirement |
|---|---|
| Host | Debian Linux. Other distributions may work, but `doctor` expects Debian package names. |
| Virtualization | KVM (`/dev/kvm`), QEMU, libvirt, `virsh` connectivity to `qemu:///system` |
| Host tools | `qemu-img`, `qemu-nbd`, `nft`, `tc`, `ip`, `xorriso`, `acl`, `socat`, `curl`, `jq`, `ssh`, `python3`, `ping` |
| Privileges | Passwordless `sudo -n` for `lab-manager.sh` operations |
| BMC/consoles | `vbmc` + the **`vbmcd` manager daemon running** (Debian ships no unit — see below), `ipmitool` (IPMI); `sushy-emulator`, `python3-bcrypt` (Redfish); `socat` (console shim). The BMC password (env or `BMC_PASS_FILE`) must be **≤ 20 bytes** — the IPMI lanplus limit; `config_validate` enforces it |
| Base image | Debian amd64 cloud qcow2 at `master/master.qcow2` or `BUILD_IMAGE_SOURCE` |
| Capacity | `doctor` checks host against active profile. Default: 4 CPUs, 12 GiB RAM, 2 GiB reserve |

Install dependencies:

```bash
sudo apt-get update
sudo apt-get install -y \
  qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients \
  nftables iproute2 curl jq openssh-client python3 iputils-ping \
  xorriso acl socat python3-bcrypt ipmitool python3-virtualbmc pipx
pipx install sushy-tools
pipx ensurepath
sudo apt-get install -y shellcheck libxml2-utils python3-libvirt  # for full test gate + Redfish driver
```

`sushy-emulator` runs in an isolated pipx venv that cannot see the system
`python3-libvirt`; without it the emulator logs "libvirt driver not loaded"
and every Redfish request fails. Bridge the gap by linking the bindings
(same CPython minor version → ABI compatible) into the venv:

```bash
VENV=$(pipx environment --value PIPX_LOCAL_VENVS)/sushy-tools
PYV=$($VENV/bin/python -c 'import sys; print(f"python{sys.version_info[0]}.{sys.version_info[1]}")')
DP=/usr/lib/python3/dist-packages
for f in libvirt.py libvirt_qemu.py "libvirtmod.cpython-${PYV#python}-x86_64-linux-gnu.so" \
         "libvirtmod_qemu.cpython-${PYV#python}-x86_64-linux-gnu.so"; do
  sudo ln -sf "$DP/$f" "$VENV/lib/$PYV/site-packages/$f"
done
```

Re-run this after any `pipx upgrade sushy-tools` (the venv is recreated).

`python3-virtualbmc` ships `vbmcd` (the manager daemon `vbmc add/start` talk to)
but no systemd unit. Without it running, `build` fails at BMC registration with
"Failed to connect to the vbmcd server". Create a unit that runs it as the
lab user (the vbmc client and vbmcd must share the same home/config paths):

```bash
sudo tee /etc/systemd/system/vbmcd.service >/dev/null <<'EOF'
[Unit]
Description=VirtualBMC manager daemon (lab BMC emulation)
After=network.target libvirtd.service
Wants=libvirtd.service

[Service]
User=<lab-user>
ExecStart=/usr/bin/vbmcd --foreground
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now vbmcd
```

Direct libvirt access without sudo also requires the lab user in the `libvirt`
and `kvm` groups: `sudo usermod -aG libvirt,kvm <lab-user>` (re-login after).

---

## Architecture

| Component | Path | Description |
|---|---|---|
| Lab lifecycle | `lab-manager.sh` | Build, start, stop, provision, status, console |
| Fault injection | `fault.sh` | Network, link, disk, power, BMC faults and drills |
| Config | `config.sh` | Paths, networks, defaults, validation, derived values |
| Profiles | `profiles/<name>/` | Roster, networks, ASNs, VLAN/VNI, VRRP, provisioning |
| Templates | `templates/` | Domain, network, sushy config templates |
| Libraries | `lib/` | Logging, host, SSH, qcow2, net, BMC, OOB, status export |
| OT/Power | `ot/power-daemon.py` | Coupled power-to-compute fencing daemon |
| Read-only UI | `server/`, `public/` | DC3 Console — read-only dashboard on :8765 |
| Control plane | `control/` | DC3 Control — authenticated control on :8766 |
| Tests | `tests/` | Lab static gate + UI/control unit + integration |

---

## Documentation

- [SPEC.md](SPEC.md) — Product scope, screens, API contracts, acceptance criteria
- [AGENTS.md](AGENTS.md) — Project rules: portability, safety, coding standards
- [CONTRIBUTING.md](CONTRIBUTING.md) — Setup, bug reports, PR process
- [docs/api.md](docs/api.md) — Read-only API endpoints
- [docs/control-api.md](docs/control-api.md) — Control plane API & action reference
- [docs/architecture.md](docs/architecture.md) — System architecture & data flow
- [docs/folder-structure.md](docs/folder-structure.md) — Repository layout
- [docs/development-guide.md](docs/development-guide.md) — Local setup, test execution
- [docs/fixtures.md](docs/fixtures.md) — Mock fixture scenarios
- [docs/testing.md](docs/testing.md) — Test modules, browser checklist
- [profiles/tier3-dc/cabling.md](profiles/tier3-dc/cabling.md) — Authoritative NIC order & addressing

---

## Testing

```bash
# Lab static gate (no VMs)
bash tests/run.sh

# Power daemon offline tests
python3 tests/test-power-daemon.py

# UI + Control unit & integration tests
python3 -m unittest discover -s tests -v

# Shell script linting
bash -n run.sh lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
shellcheck -x run.sh lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
```

No Node, npm, or build step required.

---

## Safety & Portability

- **Immutable base image:** `master/master.qcow2` is read-only (mode 0444). VMs boot from copy-on-write overlays with relative backing paths.
- **Scoped safety:** Lab state lives in `inet dc3_lab` and `inet dc3_lab_fault`, on `dc3-*` libvirt networks, in lab-owned domains. No global firewall flushes.
- **Portability:** Every script resolves `LAB_ROOT` from `${BASH_SOURCE[0]}`. Moving the repo across drives works without path rewrites.
- **Read-only boundary:** DC3 Console (`:8765`) has **no write endpoints**. DC3 Control (`:8766`) requires authentication, CSRF, confirmations, and audit logging for all mutations.
- **Secrets:** Never commit `keys/`, `config.local.sh`, `.state/`, `BMC_PASS`, SSH keys, or live snapshots.

---

## Project Structure

```
datacenter-L-III/
├── AGENTS.md                    # Project rules
├── README.md                    # This file
├── SPEC.md                      # Product scope & contracts
├── CONTRIBUTING.md              # Contribution guide
├── run.sh                       # Unified entry point
├── config.sh                    # Lab configuration
├── config.local.sh.example      # Machine-local overrides template
├── lab-manager.sh               # Lab lifecycle CLI
├── fault.sh                     # Fault injection CLI
├── lib/                         # Shared libraries
│   ├── logging.sh
│   ├── host.sh
│   ├── ssh.sh
│   ├── qcow2.sh
│   ├── net.sh
│   ├── bmc.sh
│   ├── oob.sh
│   ├── status_export.sh         # Read-only record exporter
│   └── status_json.py           # Snapshot JSON encoder
├── profiles/
│   ├── base/                    # Minimal 2-node profile
│   └── tier3-dc/                # Full 12-node Tier-3 profile
├── templates/                   # Domain, network, sushy templates
├── ot/                          # OT/BMS simulation
├── docs/                        # Documentation
├── public/                      # Static frontend (shared)
├── server/                      # Read-only BFF (DC3 Console)
├── control/                     # Control plane (DC3 Control)
├── fixtures/                    # Mock snapshots
├── schema/                      # JSON Schema
├── tests/                       # Unified test suite
├── patches/                     # Historical lab patches
└── (runtime: images/, overlays/, keys/, logs/, .state/, master/ — gitignored)
```