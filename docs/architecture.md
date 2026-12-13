# Architecture

This document describes the lab that the repository actually builds. It is a simulated Tier-3-style data center, not a certified Tier III facility and not production infrastructure.

## 1. Design principles

| Principle | Implementation |
|---|---|
| Configuration over constants | Paths, networks, addresses, bridge names, and roster data live in `config.sh` and `profiles/<name>/profile.conf`. Operational scripts derive values from them. |
| Portability | `LAB_ROOT` is resolved from each script's own location. VM disks are copy-on-write overlays with relative backing paths, plus a metadata-only `qemu-img rebase -u` before start. |
| Scoped safety | Lab state lives in `inet dc3_lab` and `inet dc3_lab_fault`, on `dc3-*` libvirt networks, and in lab-owned domains. There are no global firewall flushes. |
| Idempotent lifecycle | `build`, `start`, `provision`, `reset`, and `destroy` are separate, repeatable operations. Destructive commands require confirmation unless run with `-y`. |
| Dry-run first | `fault.sh --dry-run` prints planned mutations. `ot/power-daemon.py` is dry-run by default and requires `--arm` for real BMC actions. |
| Static validation | `tests/run.sh` checks syntax, ShellCheck, configuration, addressing, air-gap rules, profile rendering, and offline power policy without booting a VM. |

## 2. Topology

The full `tier3-dc` profile has 12 VMs. The `base` profile reuses the default two-node roster in `config.sh`.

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
| `spine-a` | `main` | all four managed networks | Route reflector in fabric ASN 65100 |
| `spine-b` | `standby` | all four managed networks | Route reflector in fabric ASN 65100 |
| `leaf-a1` | `main` | `oob`, `path-a` | Path A leaf; VTEP 10.254.30.11 |
| `leaf-b1` | `standby` | `oob`, `path-b` | Path B leaf; VTEP 10.254.40.11 |
| `srv-main-01`, `srv-main-02` | `node` | `oob`, `path-a`, `path-b` | Dual-homed workload servers |
| `srv-standby-01` | `node` | `oob`, `path-b` | Single-homed standby server |
| `bms-node-01` | `node` | `oob`, `path-a`, `path-b` | BMS/OT node |

`VM_ROLE` values (`main`, `standby`, `node`) label intent and drive provisioning/health checks. They do not create HA by themselves; FRR, keepalived, and `dc3-path-health` provide the routing and failover behavior.

The authoritative NIC order and per-node wiring are in the [Tier-3 cabling matrix](../profiles/tier3-dc/cabling.md).

### Networks

| Logical network | libvirt network | Bridge | CIDR | Behavior |
|---|---|---|---|---|
| `oob` | `dc3-oob` | `br-dc3-oob` | `10.255.0.0/24` | NAT and DHCP with static per-MAC leases |
| `transit` | `dc3-trn` | `br-dc3-trn` | `10.200.0.0/24` | Static addresses, no DHCP |
| `path-a` | `dc3-pa` | `br-dc3-pa` | `10.30.0.0/24` | Static addresses, no DHCP |
| `path-b` | `dc3-pb` | `br-dc3-pb` | `10.40.0.0/24` | Static addresses, no DHCP |
| `wan` | `default` | external | DHCP | Externally managed libvirt NAT network |

OOB addresses come from `VM_IP`. Non-OOB managed networks derive their address from `20 + VM_INDEX` unless `VM_NET_IP["host,network"]` overrides it. The WAN is never defined or torn down by the lab.

### Air-gap

With `NET_ISOLATE=true` (the default), `lib/net.sh` renders an nftables table named by `NFT_TABLE` (default `inet dc3_lab`). Its forward chain drops traffic between the Path A and Path B bridges:

```text
iifname "br-dc3-pa" oifname "br-dc3-pb" drop
iifname "br-dc3-pb" oifname "br-dc3-pa" drop
```

The rule is scoped to the lab table and the two lab bridges. It does not flush or replace host-global firewall state. Guest-local dual-homed paths and the firewall HA boundary still work as designed; the host simply stops forwarding between the two path bridges.

## 3. Control plane and lifecycle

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
  LM->>VMs: SSH and profile provision script
  Operator->>LM: smoke-check
  LM->>VMs: SSH, systemd, profile health
  LM->>Host: BMC and OOB checks
```

### `doctor`

`lab-manager.sh doctor` checks:

- Debian host detection, QEMU, libvirt, `virsh`, `nft`, `tc`, `ip`, `xorriso`, ACL tools, `socat`, SSH tools, `python3`, and related commands.
- KVM access, nested virtualization, bridge support, passwordless `sudo -n`, libvirt connectivity, and `libvirt-qemu` traversal.
- Aggregate host CPU and RAM against the active profile's roster.
- BMC dependencies for the configured drivers.
- `config_validate` and vendor image slots.
- Base image presence, read-only mode, and recorded checksums.

Run it with the profile you intend to build:

```bash
./lab-manager.sh --profile tier3-dc doctor
```

### `build-image`

`build-image` bakes two read-only images from `BUILD_IMAGE_SOURCE` (default `master/master.qcow2`):

- `images/master-debian.qcow2` — Debian plus cloud-init and server-side packages.
- `images/master-net.qcow2` — the Debian base plus FRR, Open vSwitch, lldpd, keepalived, and related tools.

The bake uses NBD and chroot; it does not boot a VM. The upstream image is never modified. Both outputs are set to mode `0444`. `MASTER_IMAGE` defaults to `master-debian.qcow2`; the `tier3-dc` profile assigns `master-net.qcow2` to MMR, spine, leaf, and firewall fallback slots.

### `build`

`build` validates the configuration, creates runtime directories, and defines the managed libvirt networks. It then loops over the target VMs:

1. Ensures a per-host SSH key.
2. Creates a qcow2 overlay with a relative backing path.
3. Enables cloud-init inside the overlay.
4. Renders a NoCloud seed ISO with the SSH key and network configuration.
5. Defines the libvirt domain from `templates/domain.xml.tmpl`.

After the loop, `build` registers and starts the target BMC endpoints and starts the host-side OOB console shim.

### `start`, `provision`, and `smoke-check`

- `start` re-applies the networks, starts the OOB console shim, rebases each stopped overlay to its current backing image, and starts the domain.
- `provision` waits for SSH, copies the active profile's `provision.sh` and helper scripts, and runs them with role, address, interface, and fabric variables derived from configuration.
- `smoke-check` prints a per-VM table covering SSH, systemd failed units, BMC state, and the profile health check, then checks the OOB gateway.

### `reset` and `destroy`

- `reset` preflights base images and checksums, recreates overlays, boots the VMs, re-registers BMC endpoints, runs `provision`, and finishes with `smoke-check`.
- `destroy` removes lab domains, BMC entries, overlays, keys, console sockets, and, for a full destroy, the lab networks. It does not remove the upstream or baked base images.

Mutating commands take a `flock` on `.state/lab.lock`. `--host` limits operations to one VM; `--boot-mode` overrides the profile boot mode; `-y` skips destructive confirmations.

## 4. Network planes

### Host networking

`lib/net.sh` renders a libvirt network definition for every managed network. The OOB network carries static DHCP leases for all VMs. The transit, Path A, and Path B networks are DHCP-free; cloud-init writes static addresses and routes into the guests. The WAN is referenced as an external network and is never rendered or torn down.

### Fabric overlay

The `tier3-dc` fabric is implemented with FRR, keepalived, Linux bridges, and kernel VXLAN:

| Item | Path A | Path B |
|---|---|---|
| Server VLAN / VNI | 110 / 10110 | 120 / 10120 |
| Server subnet | `10.130.0.0/24` | `10.140.0.0/24` |
| Leaf SVI | `10.130.0.1` on `leaf-a1` | `10.140.0.1` on `leaf-b1` |
| Remote leaf SVI | `10.130.0.2` on `leaf-b1` | `10.140.0.2` on `leaf-a1` |
| VTEP | `10.254.30.11` | `10.254.40.11` |
| Firewall VRRP VIP | `10.30.0.254` (VRID 52) | `10.40.0.254` (VRID 53) |

- Spines and leaves share iBGP ASN `65100`; the spines act as route reflectors.
- MMR routers use ASN `65001`; firewalls use ASN `65002`.
- Leaves run Linux bridge SVIs and kernel VXLAN interfaces (`vxlan-a`, `vxlan-b`) with VXLAN MTU 1450 and EVPN.
- Firewalls run three keepalived instances: transit VIP `10.200.0.254` (VRID 51), Path A VIP, and Path B VIP. Path instances are bound to their path interface and explicitly track transit.
- Servers use the local leaf SVI as their per-path default: metric 100 for Path A and 200 for Path B. The OOB DHCP default is re-metriced to 1000. `dc3-path-health` removes a path's default when its leaf SVI is unreachable.
- The net image includes Open vSwitch, but the current `tier3-dc` dataplane is Linux bridge plus kernel VXLAN. `FABRIC_LEGACY_OVS_BRIDGE` is retained for one-time cleanup, not as an active dataplane.

LLDP is disabled by default. On a shared QEMU Linux bridge, LLDP proves segment membership, not point-to-point cabling. Set `NET_LLDP_FORWARD=true` in `config.local.sh` to forward LLDP on lab-managed bridges only; the default topology check is MAC/NIC order and bridge membership against `VM_NETS`.

## 5. OOB, BMC, and serial consoles

- VirtualBMC exposes IPMI endpoints on `BMC_IPMI_ADDRESS` at ports `6251+`. The first VM index gets `6251`; the base is `6250`.
- sushy-emulator exposes Redfish at `http://127.0.0.1:8001` by default. Its allow-list is rendered from the active `VM_LIST`.
- BMC credentials come from `BMC_USER` / `BMC_PASS` or `BMC_PASS_FILE`. The power daemon additionally reads `BMC_USER` / `BMC_PASS` from the environment and never logs the password.
- Each domain exposes a serial unix socket under `.state/console/`. The host-side `socat` shim listens on the OOB gateway at `5000 + VM_INDEX` (first VM: `5001`) and forwards to the socket.
- `./lab-manager.sh --profile tier3-dc console <host>` connects through the shim.
- `status` prints VM state, network state, BMC state, console state, and the active fault table.

The emulated BMC only sees domains in the active profile. Fencing and BMC commands are not intended to touch unrelated libvirt guests.

## 6. Fault engine

`fault.sh` loads the same configuration as `lab-manager.sh`, validates target hosts and networks, and applies scoped mutations.

| Family | Commands | Mechanism and scope |
|---|---|---|
| Delay and loss | `net-lag`, `net-loss`, `net-drop` | `tc netem` on the host side of the selected lab tap interface |
| Link state | `link-down`, `link-up` | `virsh domif-setlink` by the derived MAC |
| Partition | `partition` | nftables drop rules between two lab bridges in `inet dc3_lab_fault` |
| Storage | `disk-slow` | `virsh blkdeviotune` on the VM disk |
| Power and BMC | `power-cut`, `bmc-reset`, `boot-dev` | vbmc/IPMI, sushy/Redfish, or `virsh` for power-cut |
| Drills | `path-failure`, `fw-failover`, `power-loss` | Composite operations over the primitives above |
| State | `status`, `reset` | Inspect or remove injected state |

```bash
./fault.sh --profile tier3-dc --dry-run path-failure a
./fault.sh --profile tier3-dc path-failure a
./fault.sh --profile tier3-dc fw-failover
./fault.sh --profile tier3-dc status
./fault.sh --profile tier3-dc reset
```

`--dry-run` is a global option and is placed before the command. `reset` deletes the fault table, removes `tc` qdiscs from lab interfaces, restores guest link state, and clears disk throttles. It does not power VMs back on; use `start` or `reset` in `lab-manager.sh` for that.

Notes and limits:

- `net-lag`, `net-loss`, and `net-drop` shape the host-to-guest direction. Guest-originated replies are not delayed or dropped by that qdisc.
- `net-drop` refuses to drop OOB unless `--net oob` is passed explicitly.
- `path-failure` link-downs the selected leaf's path NIC. `fw-failover` power-cuts the primary firewall. `power-loss` iterates node-role VMs that are attached only to the selected path.
- Every mutation is restricted to lab-owned tables, lab VM tap interfaces, and lab domains. `reset` is the supported cleanup path.

## 7. OT and power-to-compute

`ot/power-daemon.py` polls two breaker feeds and applies the policy in [SPEC.md](../SPEC.md). The feed states are `CLOSED`, `OPEN`, `HEARTBEAT_LOST`, and `UNKNOWN`.

```mermaid
flowchart TD
  START["Read Path A and Path B feeds"] --> UNKNOWN{"Any UNKNOWN?"}
  UNKNOWN -- yes --> HOLD["Fail-safe hold<br/>no fence, no restore"]
  UNKNOWN -- no --> CLOSED{"Both CLOSED?"}
  CLOSED -- yes --> NORMAL["Normal<br/>no fence; evaluate restoration"]
  CLOSED -- no --> SINGLE{"Exactly one OPEN and the other CLOSED?"}
  SINGLE -- yes --> DEGRADED["Degraded feed<br/>keep srv-main running"]
  SINGLE -- no --> DUAL{"One OPEN and the other OPEN or HEARTBEAT_LOST?"}
  DUAL -- yes --> FENCE["Dual feed loss<br/>fence srv-main only with --arm"]
  DUAL -- no --> HOLD2["Hold<br/>fail-safe, no fence"]
  NORMAL --> RESTORE{"Previously fenced and --auto-restore?"}
  RESTORE -- no --> NORMAL
  RESTORE -- yes --> WAIT["Wait for hold-down"]
  WAIT --> ARMED{"--arm?"}
  ARMED -- yes --> POWERON["IPMI power on srv-main"]
  ARMED -- no --> DRYRUN["Log restore-dry-run"]
```

Safety properties enforced by the daemon and its offline tests:

- Targets are generated from active `VM_LIST` and `BMC_IPMI_PORT`, then restricted to `srv-main-*`. `srv-standby-*`, infrastructure, sibling domains, and wildcards are rejected.
- Real actions require `--arm`. Without it, the daemon logs only.
- Restoration requires a previously fenced target, both feeds `CLOSED`, `--auto-restore`, an elapsed `--hold-down-sec`, and `--arm` for a real power-on.
- `UNKNOWN` always fails safe: no fencing and no restoration.
- Credentials come from `BMC_USER` / `BMC_PASS`; they are never read from target files or written to logs.

The daemon still needs Modbus endpoints for a polling cycle. Provide `OT_MODBUS_A_HOST` and `OT_MODBUS_B_HOST` (or `--modbus-a-host` / `--modbus-b-host`) even in dry-run. See [ot/README.md](../ot/README.md) for the full CLI and [SPEC.md](../SPEC.md) for the complete truth table.

The `ot/snmpsim`, `ot/openplc`, and `ot/fuxa` directories are scaffolds; they are not wired into the lifecycle. The implemented OT component is the power-to-compute daemon and its offline tests.

## 8. State, portability, and safety

| Path | Purpose |
|---|---|
| `images/` | Baked read-only base images |
| `overlays/` | Per-VM qcow2 overlays |
| `keys/` | Per-host SSH keys |
| `logs/` | Runtime logs such as `power-events.log` |
| `.state/` | XML, seeds, console sockets, checksums, BMC and console state |
| `master/` | Upstream base qcow2, gitignored |

Portability relies on three behaviors:

1. Every script resolves `LAB_ROOT` from its own path, not from a hardcoded install directory.
2. Overlay backing paths are computed relative to `OVERLAYS_DIR`, so moving the repository does not break the qcow2 chain.
3. Before a VM starts, `qemu-img rebase -u` updates only the backing-file metadata to the current relative path.

The base image is treated as immutable. `doctor` rejects writable base images, and `build` records checksums under `.state/checksums/` and refuses to proceed if a base image changes unexpectedly. Overlays are disposable.

## 9. Known limitations

- LLDP cannot prove point-to-point cabling on a shared QEMU Linux bridge; it is opt-in and disabled by default.
- `net-lag`, `net-loss`, and `net-drop` shape host-to-guest egress only.
- `net-reload` refuses while lab VMs are running. With the default `NET_ISOLATE=true`, it also refuses because the scoped `inet dc3_lab` table would be recreated in place; use a rebuild path for network changes.
- The OT device simulators are scaffolds; only the power daemon and its offline policy tests are implemented.
- BMC endpoints, firewall appliances, and network operating systems are emulated. Vendor image slots fall back to Debian-based images when the vendor qcow2 is absent.
- `tests/run.sh` is static. Live behavior depends on the host and must be validated with `doctor`, `start`, `provision`, and `smoke-check`.

## 10. References

- [Tier-3 cabling matrix](../profiles/tier3-dc/cabling.md)
- [Power-to-compute policy](../SPEC.md)
- [OT README](../ot/README.md)
- [Configuration defaults](../config.sh)
- [Tier-3 profile](../profiles/tier3-dc/profile.conf)
- [Test gate](../tests/run.sh)
