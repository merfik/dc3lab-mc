# Datacenter-L-III (portable Tier-3 virtual lab)

Portable KVM/libvirt + `virsh` lab for a Tier-3-style topology (MMR, HA firewall pair, spine/leaf, dual-path servers, OOB/BMC, fault injection, OT scaffold). Everything runs from this repo directory (`$LAB_ROOT`) with no hardcoded host paths in operational scripts.

## Quick start

```bash
cd /path/to/datacenter-L-III
bash tests/run.sh
./lab-manager.sh doctor
./lab-manager.sh --profile tier3-dc build
./lab-manager.sh --profile tier3-dc start
./lab-manager.sh --profile tier3-dc provision
./lab-manager.sh --profile tier3-dc smoke-check
./lab-manager.sh --profile tier3-dc status
```

## Profiles

- `base` — small 2-node baseline (legacy/simple).
- `tier3-dc` — 12-node Tier-3 roster: `mmr-a/b`, `fw-a/b`, `spine-a/b`, `leaf-a1/b1`, `srv-main-01/02`, `srv-standby-01`, `bms-node-01`.

Profile config: `profiles/<name>/profile.conf`. Host-local overrides: `config.local.sh` (see `config.local.sh.example`).

## Networks (lab-owned)

- `dc3-oob` / `br-dc3-oob` (`10.255.0.0/24`) — OOB management + BMC/console access
- `dc3-trn` / `br-dc3-trn` (`10.200.0.0/24`) — transit
- `dc3-pa` / `br-dc3-pa` (`10.30.0.0/24`) — Path A
- `dc3-pb` / `br-dc3-pb` (`10.40.0.0/24`) — Path B
- `wan` uses libvirt `default` NAT (externally managed)

Air-gap is enforced by scoped nftables table `inet dc3_lab` (drops forwarding between Path A and Path B only).

### Fabric overlay (tier3-dc)

- Server VLANs/VNIs: Path A `110/10110` (`10.130.0.0/24`), Path B `120/10120` (`10.140.0.0/24`).
- Leaves run Linux-bridge + kernel VXLAN (MTU 1450) with FRR EVPN; spines are route reflectors in iBGP AS `65100`.
- Firewalls run three VRRP instances (transit `.254`, path A `.254`, path B `.254`) with per-path tracking.
- Server per-path defaults (100/200) are managed by `dc3-path-health`; OOB DHCP default is re-metriced to 1000.
- LLDP is off by default: on shared QEMU bridges it proves segment membership, not point-to-point cabling. Opt in with `NET_LLDP_FORWARD=true` in `config.local.sh`; topology is otherwise verified via MAC/NIC-order/bridge checks.

## BMC / OOB

- IPMI/vbmc: ports `6251+` (per `config.sh` / profile index)
- Redfish/sushy: `http://127.0.0.1:8001` (repo-local state under `.state/`)
- Serial console shim: TCP listeners on OOB gateway (`10.255.0.1:5000+index`) bridged to libvirt console sockets

```bash
./lab-manager.sh --profile tier3-dc console mmr-a
./lab-manager.sh --profile tier3-dc status
```

## Fault injection

```bash
./fault.sh --profile tier3-dc status
./fault.sh --profile tier3-dc path-failure a
./fault.sh --profile tier3-dc fw-failover
./fault.sh --profile tier3-dc power-loss b
./fault.sh --profile tier3-dc reset
```

`fault.sh` only mutates lab-owned nftables table `inet dc3_lab_fault` and lab VM/domain state.

## OT scaffold

See `ot/README.md`. `ot/power-daemon.py` is dry-run by default; use `--arm` only when you intend to issue IPMI power commands to lab-owned BMC endpoints.

## Safety / portability notes

- Base image is immutable: `master/master.qcow2` (0444). VMs use qcow2 overlays.
- No global nftables/iptables flushes; no hardcoded `/opt` paths in operational scripts.
- Sibling labs/domains on the same host are out of scope; this lab uses `dc3-*` names/bridges/ports.
- Run `tests/run.sh` before/after changes (`bash -n` + `shellcheck -x` + config/air-gap checks).
