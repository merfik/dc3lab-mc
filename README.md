# Datacenter-L-III

<!-- TODO: add CI, version, and license badges when those exist. This repository currently has no CI workflow, release tags, or LICENSE file. -->

Portable KVM/QEMU + libvirt lab that simulates a Tier-3-style data center: MMR border routers, an HA firewall pair, a spine/leaf fabric with separate Path A and Path B planes, dual-homed servers, an out-of-band management plane, scoped fault injection, and a power-to-compute OT daemon.

The lab runs from its own directory (`$LAB_ROOT`) with no hardcoded host paths in operational scripts. It is a simulation for testing routing, failover, and operations workflows, not a certified Tier III facility or production infrastructure.

## What it simulates

- A 12-node `tier3-dc` roster: `mmr-a/b`, `fw-a/b`, `spine-a/b`, `leaf-a1`, `leaf-b1`, `srv-main-01/02`, `srv-standby-01`, and `bms-node-01`.
- Four lab-owned libvirt networks (`oob`, `transit`, `path-a`, `path-b`) plus an externally managed WAN.
- FRR BGP/EVPN with kernel VXLAN, keepalived VRRP, per-path server routing, and a host-enforced Path A / Path B air-gap.
- Emulated BMCs through vbmc/IPMI and sushy/Redfish, plus serial consoles on the OOB plane.
- Network, link, storage, power, and composite failover faults.
- A dry-run-first power-to-compute daemon that fences only lab-owned `srv-main-*` domains.

## Why use it

- Exercise BGP/EVPN, VRRP, dual-path failover, BMC fencing, and fault recovery without physical hardware.
- Move the repository between hosts or drives without rewriting paths; VM overlays use relative qcow2 backing files.
- Mutate only lab-owned tables, bridges, interfaces, and domains. There are no global firewall flushes.
- Validate most of the configuration and fault logic with `tests/run.sh` before booting the roster.

## Requirements

| Area | Requirement |
|---|---|
| Host | Debian Linux. Other distributions may work, but `doctor` expects Debian package names and warns otherwise. |
| Virtualization | KVM (`/dev/kvm`), QEMU, libvirt, and `virsh` connectivity to `qemu:///system`. |
| Host tools | `qemu-img`, `qemu-nbd`, `nft`, `tc`, `ip`, `xorriso`, `acl`, `socat`, `curl`, `jq`, `ssh`, `python3`, and `ping`. |
| Privileges | Passwordless `sudo -n` for the operations `lab-manager.sh` performs. |
| BMC and consoles | `vbmc` and `ipmitool` for IPMI; `sushy-emulator` and `python3-bcrypt` for Redfish; `socat` for the serial-console shim. |
| Base image | A Debian amd64 cloud qcow2 at `master/master.qcow2`, or `BUILD_IMAGE_SOURCE` pointing at another path. |
| Capacity | `doctor` checks the host against the active profile. Default floors are 4 host CPUs and 12 GiB RAM, with a 2 GiB host reserve. |

The full Debian install command and optional test tools are in [CONTRIBUTING.md](CONTRIBUTING.md#development-setup). The authoritative check is:

```bash
./lab-manager.sh --profile tier3-dc doctor
```

`doctor` prints PASS/FAIL per dependency and the exact Debian package hint for anything missing.

## Quick start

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

## Command reference

| Command | What it does |
|---|---|
| `doctor` | Checks host dependencies, KVM, libvirt, ACLs, BMC tools, capacity, config, vendor slots, and base images. |
| `build-image` | Bakes `master-debian.qcow2` and `master-net.qcow2` from the upstream base using NBD and chroot. |
| `build` | Creates runtime directories, networks, SSH keys, overlays, seed ISOs, domains, BMC entries, and the console shim. |
| `start` | Re-applies networks, rebases overlays to their current backing image, and starts the domains. |
| `stop` | Requests a graceful shutdown and force-offs after the configured timeout. |
| `reboot` | Reboots running domains and starts stopped ones. |
| `provision` | Waits for SSH and runs the active profile's provisioning script on each VM. |
| `smoke-check` | Prints SSH, systemd, OOB IP, BMC, and profile-health status per VM. |
| `status` | Shows VM, network, BMC, console, and active fault state. |
| `status-json` | Emits a read-only JSON snapshot for dashboards and reporting. Never mutates lab state. |
| `console <host>` | Connects to the OOB serial console. |
| `net-reload` | Re-renders libvirt networks while VMs are stopped. |
| `reset` | Recreates overlays, boots, provisions, and runs `smoke-check`. Destructive. |
| `destroy` | Removes lab domains, BMC entries, overlays, keys, and console sockets; a full destroy also removes lab networks. Destructive. |

Global flags include `--profile <name>`, `--host <vm>`, `--boot-mode <bios|uefi|pxe>`, and `-y` for destructive commands. `net-reload` refuses while lab VMs are running. With the default `NET_ISOLATE=true`, it also refuses because the scoped `inet dc3_lab` table cannot be recreated in place; use a rebuild path for network changes.

## Read-only status JSON

`status-json` emits one JSON snapshot for dashboards and reporting. It never takes the lab lock and never mutates VMs, networks, firewalls, BMCs, or overlays.

```bash
./lab-manager.sh --profile tier3-dc status-json > /tmp/status.json
python3 -m json.tool /tmp/status.json >/dev/null
```

The contract is documented in [`docs/ui-api.md`](docs/ui-api.md). Missing data is reported as `unknown` or `UNKNOWN`; collector warnings appear in `errors[]` and set `summary.partial`. The command requires `python3` and the read-only helpers already used by `status`.

## Profiles

| Profile | Roster | Use |
|---|---|---|
| `base` | `srv-main-01`, `srv-standby-01` | Minimal two-node verification |
| `tier3-dc` | 12 VMs | Full MMR, firewall, spine/leaf, server, and BMS topology |

`config.sh` defaults `ACTIVE_PROFILE` to `base`. Select the full topology with `--profile tier3-dc` or `ACTIVE_PROFILE=tier3-dc`.

Profile data lives in `profiles/<name>/profile.conf`. Machine-local settings can go in `config.local.sh` (see `config.local.sh.example`), but the active profile is sourced after that file and can override it. To change a profile-defined value, use a profile copy or a custom profile.

## Topology and networks

| Group | Nodes |
|---|---|
| Edge | `mmr-a`, `mmr-b` |
| Firewall | `fw-a` (primary), `fw-b` (secondary) |
| Spine | `spine-a`, `spine-b` |
| Leaf | `leaf-a1` (Path A), `leaf-b1` (Path B) |
| Servers | `srv-main-01`, `srv-main-02`, `srv-standby-01` |
| OT / BMS | `bms-node-01` |

| Logical network | libvirt network | Bridge | CIDR | Behavior |
|---|---|---|---|---|
| `oob` | `dc3-oob` | `br-dc3-oob` | `10.255.0.0/24` | NAT and DHCP with static per-MAC leases |
| `transit` | `dc3-trn` | `br-dc3-trn` | `10.200.0.0/24` | Static, no DHCP |
| `path-a` | `dc3-pa` | `br-dc3-pa` | `10.30.0.0/24` | Static, no DHCP |
| `path-b` | `dc3-pb` | `br-dc3-pb` | `10.40.0.0/24` | Static, no DHCP |
| `wan` | `default` | external | DHCP | Externally managed libvirt NAT; never defined or torn down by the lab |

With the default `NET_ISOLATE=true`, the host enforces the air-gap in the scoped nftables table `inet dc3_lab`: forwarding between `br-dc3-pa` and `br-dc3-pb` is dropped. The rule does not flush host-global firewall state, and guest-local dual-homed paths still work.

Fabric highlights for `tier3-dc`:

- Server VLAN/VNI: Path A `110/10110` (`10.130.0.0/24`), Path B `120/10120` (`10.140.0.0/24`).
- Spines and leaves share iBGP ASN `65100`; spines act as route reflectors.
- MMR routers use ASN `65001`; firewalls use ASN `65002`.
- Leaves use Linux bridges and kernel VXLAN with MTU 1450 and FRR EVPN.
- Firewalls run three VRRP instances: transit `10.200.0.254` (VRID 51), Path A `10.30.0.254` (VRID 52), and Path B `10.40.0.254` (VRID 53).
- Servers prefer Path A (metric 100) over Path B (metric 200); the OOB default is re-metriced to 1000. `dc3-path-health` withdraws a path default when its leaf SVI becomes unreachable.
- LLDP is off by default because a shared QEMU Linux bridge proves segment membership, not point-to-point cabling. Opt in with `NET_LLDP_FORWARD=true` in `config.local.sh`.

The complete NIC order, addressing, and wiring matrix is in [profiles/tier3-dc/cabling.md](profiles/tier3-dc/cabling.md).

## OOB, BMC, and consoles

- By default, VirtualBMC IPMI endpoints listen on `127.0.0.1` at ports `6251+` (base `6250` plus the 1-based VM index).
- By default, sushy-emulator Redfish listens at `http://127.0.0.1:8001` and exposes only domains in the active `VM_LIST`.
- Serial consoles are unix sockets under `.state/console/`, exposed by the `socat` shim on the OOB gateway at `5001+` (base `5000` plus the VM index).
- `console <host>` connects through the shim. `status` shows console and BMC state.
- BMC credentials come from `BMC_USER` / `BMC_PASS` or `BMC_PASS_FILE`; the tracked defaults are for the disposable lab only.

```bash
./lab-manager.sh --profile tier3-dc console mmr-a
./lab-manager.sh --profile tier3-dc status
```

## Fault injection

`fault.sh` mutates only lab-owned state: the `inet dc3_lab_fault` nftables table, lab VM tap interfaces, lab domains, and their disk throttles.

- Network delay and loss: `net-lag <host> <ms> [jitter]`, `net-loss <host> <percent>`, `net-drop <host>`.
- Link state: `link-down <host>`, `link-up <host>`.
- Partition: `partition <netA> <netB>`.
- Storage: `disk-slow <host> <read_iops> <write_iops>`.
- Power and BMC: `power-cut <host>`, `bmc-reset <host>`, `boot-dev <host> <disk|pxe|cdrom>`.
- Drills: `path-failure <a|b>`, `fw-failover`, `power-loss <a|b>`.
- State: `status`, `reset`.

```bash
./fault.sh --profile tier3-dc --dry-run path-failure a
./fault.sh --profile tier3-dc path-failure a
./fault.sh --profile tier3-dc fw-failover
./fault.sh --profile tier3-dc power-loss b
./fault.sh --profile tier3-dc status
./fault.sh --profile tier3-dc reset
```

`--dry-run` is a global option; place it before the command. `net-lag`, `net-loss`, and `net-drop` shape host-to-guest egress only. `net-drop` refuses OOB unless `--net oob` is explicit. `reset` removes injected network, link, and disk state; it does not power VMs back on. Use `lab-manager.sh start` or `reset` for power recovery.

## OT and power-to-compute

`ot/power-daemon.py` polls two breaker feeds (`CLOSED`, `OPEN`, `HEARTBEAT_LOST`, `UNKNOWN`) and applies the policy in [SPEC.md](SPEC.md). Default behavior is dry-run; real BMC fencing requires `--arm`.

- Single feed open: log `degraded-feed`, keep `srv-main-*` running (N+1), do not fence.
- Dual feed loss: fence only eligible `srv-main-*` domains, and only with `--arm`.
- Any `UNKNOWN`: fail-safe hold; no fencing and no restoration.
- Restoration: previously fenced, both feeds `CLOSED`, explicit `--auto-restore`, hold-down elapsed, and `--arm` for a real power-on.
- Targets are generated from the active `VM_LIST` and `BMC_IPMI_PORT`, then restricted to `srv-main-*`. Credentials are read from `BMC_USER` / `BMC_PASS` in the environment.

The daemon still needs Modbus endpoints for a polling cycle, including dry-run:

```bash
# Replace these with reachable Modbus endpoints.
OT_MODBUS_A_HOST=breaker-a.example OT_MODBUS_B_HOST=breaker-b.example \
  python3 ot/power-daemon.py --profile tier3-dc --once --dry-run \
  --log-file logs/power-events.log
```

See [ot/README.md](ot/README.md) for the full CLI and [SPEC.md](SPEC.md) for the complete truth table. The `ot/snmpsim`, `ot/openplc`, and `ot/fuxa` directories are scaffolds; the implemented OT component is the power daemon and its offline tests.

## Testing

```bash
# Static gate: syntax, ShellCheck, configuration, addressing, air-gap,
# profile rendering, and offline power policy. No running lab required.
bash tests/run.sh

# Targeted power-policy tests.
python3 tests/test-power-daemon.py
```

`tests/run.sh` skips ShellCheck if it is absent and skips XML well-formedness if `xmllint` is absent. Install both for full coverage. There is no CI workflow in this repository; run the gate locally before submitting changes.

## Troubleshooting and support

| Symptom | First check |
|---|---|
| `doctor` fails | Missing packages, `/dev/kvm` access, libvirt connectivity, passwordless `sudo -n`, or base images |
| `build` fails | `master/master.qcow2` present/readable, baked images not writable, capacity, or vendor-slot fallback |
| `provision` or `smoke-check` fails | `status`, SSH reachability, cloud-init seed, per-host key, and profile health output |
| Console does not connect | `socat` installed, console shim state in `status`, and OOB gateway reachability |
| Faults appear stuck | `./fault.sh --profile tier3-dc status`, then `./fault.sh --profile tier3-dc reset` |
| Lab moved to another drive | Re-run `start`/`smoke-check`; overlays rebase to relative backing paths |

Runtime evidence is in `.state/events.log`, `.state/logs/`, and `logs/`. Use the bug-report template in [CONTRIBUTING.md](CONTRIBUTING.md#reporting-bugs) and redact credentials, keys, and host-local overrides.

<!-- TODO: add the hosted issue-tracker URL when one is configured. -->

## Documentation

- [Documentation index](docs/README.md)
- [Architecture](docs/architecture.md)
- [Folder structure](docs/folder-structure.md)
- [Development guide](docs/development-guide.md)
- [Tier-3 cabling matrix](profiles/tier3-dc/cabling.md)
- [OT / BMS simulation](ot/README.md)
- [Power-to-compute policy](SPEC.md)

## Maintainers and contributors

This lab is maintained by the project maintainers; contributor history is in `git log`. See [CONTRIBUTING.md](CONTRIBUTING.md) for setup, bug reports, enhancements, and pull requests.

<!-- TODO: add named maintainers and public contact details. -->

## Safety and portability

- The base image is immutable: `master/master.qcow2` is expected to be mode `0444`. VMs boot from copy-on-write overlays.
- Overlay backing paths are relative to `overlays/`, and `start` performs a metadata-only `qemu-img rebase -u` before boot.
- Firewall state is scoped to `inet dc3_lab` and `inet dc3_lab_fault`; there are no global nftables/iptables flushes.
- Fault, BMC, and power operations target only lab-owned domains and interfaces.
- Sibling labs and unrelated libvirt domains are out of scope. The `dc3-*` names, bridges, ports, and tables are chosen to avoid collisions.
- Run `bash tests/run.sh` before and after changes.

<!-- TODO: add a LICENSE file and a license statement before external distribution. -->
