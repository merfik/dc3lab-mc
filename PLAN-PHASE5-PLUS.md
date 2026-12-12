# PLAN-PHASE5-PLUS.md — Tier-3 DC Phase 5+ Network Backlog

**Status:** Proposed execution plan for review. No scripts, live VMs, host bridges, or
nftables state were changed while producing this document.
**Profile:** `tier3-dc` (12 nodes, 4 lab bridges).
**Sources read:** `AGENTS.md`, `SPEC.md`, `PLAN.md`, `PLAN01.md`, `PLAN02.md`,
`PLAN03.md`, `config.sh`, `profiles/tier3-dc/profile.conf`,
`profiles/tier3-dc/provision.sh`, `profiles/tier3-dc/health.sh`,
`profiles/tier3-dc/drills.sh`, `profiles/tier3-dc/cabling.md`,
`lab-manager.sh`, `fault.sh`, `lib/net.sh`, `lib/ssh.sh`, `tests/run.sh`.

---

## 1. Why this plan exists

`PLAN.md` Phase 5+ still lists:

- server SVIs on leaves plus a real VXLAN/EVPN dataplane;
- verified iBGP EVPN (or an explicit reconciliation with the earlier
  eBGP-underlay design);
- per-path VRRP/HA on `fw-a`/`fw-b` beyond the transit VIP;
- a full MMR ↔ server multi-path ping/failover matrix in `drills.sh`;
- honest LLDP handling for QEMU/Linux-bridge labs.

This plan closes those items without changing the lab's external architecture or
introducing hardcoded node names, IPs, bridge names, or paths into operational
scripts.

### 1.1 Baseline findings (verified on disk)

- The lab is currently **cold**: all `tier3-dc` libvirt domains are shut off;
  the `br-dc3-*` bridges exist but have no carrier. A cold `build`/`start` is
  therefore the first live gate, not a hot re-provision.
- `provision.sh` currently builds FRR eBGP sessions and a minimal OVS
  `vx-srv` port. It does not create Linux SVIs, server VLANs, a real VXLAN
  dataplane, or EVPN route reflection.
- Leaves use AS `65100`; spines use AS `65003`; EVPN address-family is
  activated on the eBGP leaf/spine sessions, but there are no route
  reflectors and no iBGP overlay.
- `profile.conf` has `FW_VIP_PATH_A="10.30.0.1"` and
  `FW_VIP_PATH_B="10.40.0.1"`. Those are the **host bridge gateway
  addresses**, so they cannot be used as VRRP VIPs. The profile comment only
  calls out the transit collision.
- `provision.sh` defaults `FABRIC_VNI_SERVER` to `10100`, while
  `profile.conf` says `1010` and `health.sh` expects `1010`. This must be
  removed rather than "fixed" with another default.
- `fault.sh path-failure a|b` partitions the host bridges with nftables.
  Guest-routed traffic never traverses the host forward chain, so this does
  not reliably simulate a leaf/path failure.
- `drills.sh` wraps the firewall checks in `|| true`, so a failed firewall
  failover can still produce a zero exit status.
- LLDP is explicitly best-effort today because Linux bridges do not forward
  the LLDP link-local group address by default.

These findings drive the design below.

---

## 2. Design decisions

### 2.1 Fabric protocol: single iBGP AS 65100, spines as RRs

**Decision:** use one iBGP AS (`FABRIC_ASN_FABRIC=65100`) for `spine-a`,
`spine-b`, `leaf-a1`, and `leaf-b1`. The spines are route reflectors for
both IPv4 underlay routes and EVPN. eBGP remains:
`mmr-*` ↔ `fw-*` (AS 65001/65002) and `fw-*` ↔ `spine-*` (AS 65002/65100).
Leaves also run eBGP to the firewalls on their path for north-south server
routes.

**Reconciliation with PLAN01/PLAN02:** those documents said
"eBGP underlay (MMR↔FW↔spine) + iBGP EVPN spine↔leaf". Implementing that
literally requires two BGP instances/views on each spine (AS 65003 underlay
plus AS 65100 overlay), which complicates FRR provisioning, health checks,
and troubleshooting without adding value in a two-spine/two-leaf lab. The
single-iBGP fabric keeps the essential requirement — **verified iBGP EVPN
with spines acting as route reflectors** — and is the cleaner fit here.
`SPEC.md` requires BGP EVPN/VXLAN, not a specific underlay protocol;
`AGENTS.md` does not mandate one either. Record this deviation in `PLAN.md`
and `README.md` when the phase is closed.

**Why not keep the current eBGP-EVPN baseline?** It works as a control
plane, but it is not an RR design and does not satisfy the explicit "iBGP
EVPN mode" backlog item. The single-AS design does.

### 2.2 Server SVI / VXLAN / EVPN dataplane

There is no MLAG/EVPN multihoming support in this lab, so do **not** pretend
that a server's two NICs are one LAG. Use two independent per-path VLANs:

| Item | Path A | Path B |
|---|---|---|
| Server VLAN | `FABRIC_VLAN_SERVER_A` (110) | `FABRIC_VLAN_SERVER_B` (120) |
| VNI | `FABRIC_VNI_SERVER_A` (10110) | `FABRIC_VNI_SERVER_B` (10120) |
| Server subnet | `FABRIC_SERVER_NET_A` (`10.130.0.0/24`) | `FABRIC_SERVER_NET_B` (`10.140.0.0/24`) |
| Access leaf | `leaf-a1` | `leaf-b1` |
| Local access SVI | `FABRIC_LEAF_SVI_A[leaf-a1]` (`.1`) | `FABRIC_LEAF_SVI_B[leaf-b1]` (`.1`) |
| Remote verification SVI | `FABRIC_LEAF_SVI_A[leaf-b1]` (`.2`) | `FABRIC_LEAF_SVI_B[leaf-a1]` (`.2`) |
| VXLAN interface | `FABRIC_VXLAN_IF_A` (`vxlan-a`) | `FABRIC_VXLAN_IF_B` (`vxlan-b`) |
| SVI bridge | `FABRIC_SVI_BRIDGE_A` (`br-svi-a`) | `FABRIC_SVI_BRIDGE_B` (`br-svi-b`) |

- Each leaf gets a loopback VTEP from `FABRIC_LEAF_VTEP` inside the existing
  `FABRIC_VTEP_NET_A/B` ranges (`10.254.30.0/24`, `10.254.40.0/24`).
- Each leaf creates both VNIs. Only the access leaf has a local 802.1Q
  access subinterface for its path's server VLAN. The remote leaf has the
  VXLAN device and an SVI for verification/forwarding, but no local access
  subinterface.
- Linux bridge + kernel VXLAN is used instead of OVS. FRR's EVPN/zebra
  integration with the Linux bridge is the supported, debuggable path here.
  The baked image already provides `iproute2`, `frr`, and `lldpd`. OVS may
  remain installed but is no longer part of the dataplane.
- VXLAN devices use `nolearning`, `dstport 4789`, an explicit local VTEP, an
  explicit remote VTEP (one remote leaf per VNI), and `mtu =
  FABRIC_VXLAN_MTU` (1450). This avoids multicast/BUM complexity in a
  two-leaf lab. Because ARP for the remote SVI/server is broadcast, the
  helper must also install the all-zero flood FDB entry for each remote
  (`bridge fdb append 00:00:00:00:00:00 dev <vxlan> dst <remote>`) so BUM
  traffic has a destination. A future third leaf must add a proper BUM
  flood/FDB design.
- Server hosts keep their existing untagged path IPs for diagnostics, and
  add VLAN subinterfaces for the dataplane:
  - `srv-main-01`: A `10.130.0.21`, B `10.140.0.21`
  - `srv-main-02`: A `10.130.0.22`, B `10.140.0.22`
  - `srv-standby-01`: B `10.140.0.23`
  - `bms-node-01`: A `10.130.0.24`, B `10.140.0.24`
- Servers use the access-leaf SVI as their per-path default gateway
  (`.1`). Their path A default is metric 100 and path B metric 200.
  A small `dc3-path-health` guest service probes the leaf SVI on each path
  and removes/restores the corresponding default route. This is required
  because a server's virtio link stays up when the leaf VM dies, so the
  kernel cannot infer path loss from carrier alone.
- The cloud-init seed sets static addresses for the non-OOB NICs with no
  default gateway, so the helper owns the data-plane defaults. OOB uses
  libvirt DHCP and normally installs an OOB default; the helper re-metrics
  that default instead of deleting it, so OOB remains a management
  fallback. The VLAN parent interface is resolved from
  the server's base path address, never assumed to be `ens5`:
  `srv-standby-01` has only `path-b`, so its B VLAN lives on `ens4.120`.
  `srv-main-01`/`srv-main-02`/`bms-node-01` have both paths and therefore
  use `ens4.110` and `ens5.120`.
- Server provisioning sets `net.ipv4.conf.all.rp_filter=0` and
  `net.ipv4.conf.default.rp_filter=0`; with two default routes, return
  traffic can legitimately arrive on the non-preferred path and strict
  reverse-path filtering would drop it.
- The OOB NIC uses libvirt DHCP, which normally installs a default route via
  the OOB gateway. On every node that adds a lab data default (leaves and
  servers), the helper re-metrics the existing OOB default to
  `FABRIC_OOB_DEFAULT_METRIC` (1000) instead of deleting it, so the path
  defaults (100/200) win while OOB remains a management fallback. Without
  this, the OOB default would override the leaf's path-VIP default and the
  server's VLAN defaults.
- Leaves advertise **only their local access server subnet** into BGP. That
  prevents a blackhole where the remote leaf advertises a subnet it can only
  reach through the failed access leaf. Both leaves still have SVIs for both
  server subnets so EVPN L2 forwarding and cross-leaf verification work.
- EVPN Type-2 MAC/IP routes are verified with `show bgp l2vpn evpn route
  type 2`, `show evpn mac vni`, `bridge fdb`, and an actual cross-leaf ping
  from the remote SVI to a server address.

### 2.3 North-south routing and multi-path

- Each leaf has a static default route via its path's firewall VRRP VIP.
  This deliberately exercises per-path VRRP for server-originated traffic.
- Leaves run eBGP with both firewalls on their path and advertise their
  access server subnet. Firewalls learn `10.130.0.0/24` from `leaf-a1` and
  `10.140.0.0/24` from `leaf-b1`.
- Firewalls advertise those server subnets to the MMR pair over the
  existing transit eBGP sessions. MMRs use `maximum-paths 2` (or 4) so the
  two firewall paths can be used.
- Route policy keeps the VXLAN underlay on the spine fabric:
  - leaves advertise only their local access server subnet and their VTEP
    `/32` to spine iBGP peers;
  - leaves advertise only the local access server subnet to firewall peers;
  - firewalls do not advertise server subnets or VTEP `/32`s to spines or
    leaves;
  - spines do not advertise server subnets or VTEP `/32`s to firewalls.
  This prevents firewall-learned VTEP routes from being preferred over the
  iBGP underlay and keeps the direct leaf→firewall north-south path
  authoritative.
- Firewalls and MMRs do not need a default route for the test matrix;
  MMR↔server routes are explicit server-subnet routes learned over BGP.
  WAN/default work remains out of scope for Phase 5+.

### 2.4 Per-path VRRP/HA

Run three independent keepalived instances on each firewall:

| Instance | VIP variable | VRID | Interface |
|---|---|---|---|
| Transit | `FW_VRRP_TRANSIT_VIP` | `FW_VRRP_ID_TRANSIT` | transit |
| Path A | `FW_VIP_PATH_A` | `FW_VRRP_ID_PATH_A` | path-a |
| Path B | `FW_VIP_PATH_B` | `FW_VRRP_ID_PATH_B` | path-b |

- Change path VIPs from `.1` (host bridge gateways) to `.254` in
  `profile.conf`; transit remains `.254`.
- `fw-a` is MASTER (priority 120), `fw-b` is BACKUP (110).
- Use unicast VRRP with `unicast_src_ip`/`unicast_peer` derived from the
  other firewall's address. Use `track_interface` per instance (no
  `vrrp_sync_group`, which would tie all VIPs together):
  - transit instance: transit;
  - path A instance: path-a **and** transit;
  - path B instance: path-b **and** transit.
  This gives independent path A/B failover for a leaf-side path loss, while
  a transit/uplink loss on the primary firewall puts both path instances in
  FAULT and moves the VIPs to the secondary, so server-originated traffic
  can still reach the MMR through it.
- Resolve each instance's guest interface from `VM_NETS`/`vm_net_index`
  (for example `ens5` for path-a and `ens6` for path-b on `fw-a`); never
  hardcode `ens*` names in the script.
- Leaves' static default via the path VIP means a firewall failover is
  transparent after gratuitous ARP.
- Keepalived auth is a profile variable (`FW_VRRP_AUTH`), not a literal in
  the script.
- This plan targets the Debian `master-net` firewall fallback. If the
  `fw-opnsense.qcow2` vendor slot is present, keepalived/FRR provisioning
  is not applied there; that appliance needs its own configuration and is
  out of scope for this phase.

### 2.5 LLDP: explicit, honest limitation handling

Default: `NET_LLDP_FORWARD=false`. Do not claim LLDP proves the cabling
matrix. In a QEMU/Linux-bridge lab, guests share a bridge; even if LLDP
frames are forwarded, every guest sees every other guest on that bridge,
not a dedicated point-to-point peer.

Authoritative topology check (default): verify `VM_NETS`, NIC order, MACs,
and bridge membership:

- host side: `virsh domiflist <host>` MAC/source bridge vs `mac_for` and
  `NET_BRIDGE`;
- guest side: `ip -o link` expected `ensN`/MAC;
- static: `tests/run.sh` compares `cabling.md` rows with `VM_NETS` and
  bridge names.

Optional LLDP opt-in: set `NET_LLDP_FORWARD=true` and
`NET_LLDP_GROUP_FWD_MASK=0x4000`. `lib/net.sh` writes the mask only to
lab-managed bridges (`/sys/class/net/<bridge>/bridge/group_fwd_mask`) via
`run_root`; `net_teardown`/subsequent teardown restores `0`. If enabled,
health checks LLDP **segment adjacency**: the neighbor set on a bridge must
match the nodes attached to that bridge in `VM_NETS`. It must not be
described as point-to-point cabling validation.

### 2.6 Fault injection and drills

- Add `fault.sh link-down <host> --net <net>` and `link-up` using
  `virsh domif-setlink` with the deterministic MAC from `mac_for`. This
  actually cuts a guest's link, unlike the host nft forward-chain
  partition.
- Redefine `path-failure a|b` to cut the path leaf's uplink (from profile
  leaf groups), with an option to document/keep the host `partition`
  command for host-routed tests.
- Replace the remaining `fault.sh` literals (`fw-a`, `srv-main-01`,
  `srv-*`, `bms-node-*`) with `FABRIC_FW_PRIMARY`,
  `FABRIC_SERVER_NODES`, and `VM_ROLE`.
- `fault.sh reset` must restore all lab link states to up in addition to
  removing nft/tc/disk faults.
- `drills.sh` must fail hard on any unmet expectation. No `|| true` on
  convergence, VRRP, or ping assertions.
- Drills use the profile's role arrays, never literal node names.

---

## 3. Target addressing and peer matrix

Values below are the proposed profile values. They must live only in
`profiles/tier3-dc/profile.conf` (and optional `config.local.sh` overrides),
never in operational scripts.

### 3.1 Node groups

| Group | Members |
|---|---|
| MMR | `mmr-a`, `mmr-b` |
| Firewall | `fw-a` (primary), `fw-b` (secondary) |
| Spine | `spine-a`, `spine-b` |
| Leaf | `leaf-a1` (Path A), `leaf-b1` (Path B) |
| Servers | `srv-main-01`, `srv-main-02`, `srv-standby-01`, `bms-node-01` |

### 3.2 Underlay

| Network | CIDR | Host gateway | Notes |
|---|---|---|---|
| oob | `10.255.0.0/24` | `.1` | SSH/BMC/console only |
| transit | `10.200.0.0/24` | `.1` | MMR/FW/spine eBGP; VRRP `.254` |
| path-a | `10.30.0.0/24` | `.1` | A-side underlay; VRRP `.254` |
| path-b | `10.40.0.0/24` | `.1` | B-side underlay; VRRP `.254` |
| VTEP A | `10.254.30.0/24` | - | `leaf-a1` VTEP `.11` |
| VTEP B | `10.254.40.0/24` | - | `leaf-b1` VTEP `.11` |

### 3.3 Server VLANs / SVIs

| Leaf | VTEP | SVI A | SVI B | Local access VLAN |
|---|---|---|---|---|
| `leaf-a1` | `10.254.30.11` | `10.130.0.1` | `10.140.0.2` | A/110 |
| `leaf-b1` | `10.254.40.11` | `10.130.0.2` | `10.140.0.1` | B/120 |

### 3.4 BGP peer map (`peer:network`)

| Node | Peers |
|---|---|
| `mmr-a`, `mmr-b` | `fw-a:transit`, `fw-b:transit` |
| `fw-a`, `fw-b` | `mmr-a:transit`, `mmr-b:transit`, `spine-a:transit`, `spine-b:transit`, `leaf-a1:path-a`, `leaf-b1:path-b` |
| `spine-a`, `spine-b` | `fw-a:transit`, `fw-b:transit`, `leaf-a1:path-a`, `leaf-b1:path-b` |
| `leaf-a1` | `spine-a:path-a`, `spine-b:path-a`, `fw-a:path-a`, `fw-b:path-a` |
| `leaf-b1` | `spine-a:path-b`, `spine-b:path-b`, `fw-a:path-b`, `fw-b:path-b` |

`FABRIC_BGP_PEERS` in `profile.conf` is the source of truth. Peer IPs are
resolved with `vm_net_ip <peer> <net>`, not literals. Spines, leaves, and
firewalls derive RR-client/EVPN activation from the peer group; no script
looks up literal hostnames.

---

## 4. File change map

| File | Change | Live/rebuild class |
|---|---|---|
| `config.sh` | add `NET_LLDP_FORWARD`, `NET_LLDP_GROUP_FWD_MASK`, `profile_config_validate` hook; no fabric literals | none |
| `profiles/tier3-dc/profile.conf` | ASNs, role arrays, peer map, VTEP/SVI/VLAN/VNI/subnet maps, server VLAN IPs, VRRP IDs/VIPs/auth, validation function | none |
| `profiles/tier3-dc/guest-fabric.sh` **(new)** | persistent guest L2/VXLAN/SVI/VLAN configuration from `/etc/dc3-lab/fabric.env`; idempotent; systemd-friendly | live via `provision` |
| `profiles/tier3-dc/path-health.sh` **(new)** | probe per-path leaf SVI, add/remove server default routes | live via `provision` |
| `profiles/tier3-dc/provision.sh` | rewrite to render/apply FRR, keepalived, guest fabric env, systemd units, path-health; `MODE=render` for tests; no literal hostnames/IPs | live via `provision` (FRR/keepalived flap) |
| `profiles/tier3-dc/health.sh` | BGP/EVPN/RR/VXLAN/SVI/VRRP/ping/MAC-LLDP checks; no literal hostnames | live via `smoke-check` |
| `profiles/tier3-dc/drills.sh` | baseline matrix, EVPN cross-leaf, spine/FW/path failover; strict exit | live drill |
| `profiles/tier3-dc/cabling.md` | VLAN/VNI/SVI/VRRP mapping; QEMU LLDP limitation; flattened-bridge fidelity note | docs |
| `lab-manager.sh` | pass `NODE_GROUP`, `PATH_SIDE`, `FABRIC_PEERS`, fabric maps/env; scp `guest-fabric.sh`/`path-health.sh`; no node literals | live via `provision` |
| `fault.sh` | `link-down`/`link-up`; dynamic primary FW; redefine `path-failure`; restore links in `reset` | live fault tooling |
| `lib/net.sh` | scoped LLDP `group_fwd_mask` opt-in; pure plan function for tests | live host sysfs (optional) |
| `tests/run.sh` | fabric config assertions, peer-map/cabling checks, render tests, hardcoded-literal scan, new script syntax/shellcheck | none |
| `PLAN.md` | tick Phase 5+ items; record iBGP reconciliation | docs |
| `README.md` | quickstart additions for SVI/VXLAN/EVPN/VRRP/LLDP opt-in | docs |

**No changes are planned to** `templates/domain.xml.tmpl`,
`create_seed_iso`, `NET_CIDR`, `NET_BRIDGE`, or `VM_NETS`. Therefore this
plan does **not** require a full `reset`/rebuild. If an implementation step
does edit seeds/domain XML or network CIDRs, it moves into the
"stop + build/net-reload + start" or `reset -y` class.

---

## 5. Configuration variables (exact names)

All of these belong in `profiles/tier3-dc/profile.conf` unless marked
`config.sh`. Example values are shown only to make the plan reviewable.

```bash
# profile.conf
FABRIC_ASN_MMR=65001
FABRIC_ASN_FW=65002
FABRIC_ASN_FABRIC=65100          # spines + leaves; spines are RRs
# Migration: delete FABRIC_ASN_SPINE. If FABRIC_ASN_EVPN is retained as a
# compatibility alias, it must equal FABRIC_ASN_FABRIC; all new code uses
# FABRIC_ASN_FABRIC exclusively.
FABRIC_ASN_EVPN=65100

FABRIC_MMR_NODES=(mmr-a mmr-b)
FABRIC_FW_NODES=(fw-a fw-b)
FABRIC_FW_PRIMARY=fw-a
FABRIC_FW_SECONDARY=fw-b
FABRIC_SPINE_NODES=(spine-a spine-b)
FABRIC_LEAF_A_NODES=(leaf-a1)
FABRIC_LEAF_B_NODES=(leaf-b1)
FABRIC_LEAF_NODES=(leaf-a1 leaf-b1)
FABRIC_SERVER_NODES=(srv-main-01 srv-main-02 srv-standby-01 bms-node-01)

# peer:network records
declare -A FABRIC_BGP_PEERS=(
  [mmr-a]="fw-a:transit fw-b:transit"
  [mmr-b]="fw-a:transit fw-b:transit"
  [fw-a]="mmr-a:transit mmr-b:transit spine-a:transit spine-b:transit leaf-a1:path-a leaf-b1:path-b"
  [fw-b]="mmr-a:transit mmr-b:transit spine-a:transit spine-b:transit leaf-a1:path-a leaf-b1:path-b"
  [spine-a]="fw-a:transit fw-b:transit leaf-a1:path-a leaf-b1:path-b"
  [spine-b]="fw-a:transit fw-b:transit leaf-a1:path-a leaf-b1:path-b"
  [leaf-a1]="spine-a:path-a spine-b:path-a fw-a:path-a fw-b:path-a"
  [leaf-b1]="spine-a:path-b spine-b:path-b fw-a:path-b fw-b:path-b"
)

FABRIC_VTEP_NET_A="10.254.30.0/24"
FABRIC_VTEP_NET_B="10.254.40.0/24"
declare -A FABRIC_LEAF_VTEP=(
  [leaf-a1]="10.254.30.11"
  [leaf-b1]="10.254.40.11"
)

FABRIC_SERVER_NET_A="10.130.0.0/24"
FABRIC_SERVER_NET_B="10.140.0.0/24"
FABRIC_VLAN_SERVER_A=110
FABRIC_VLAN_SERVER_B=120
FABRIC_VNI_SERVER_A=10110
FABRIC_VNI_SERVER_B=10120
FABRIC_VXLAN_MTU=1450
FABRIC_SVI_BRIDGE_A="br-svi-a"
FABRIC_SVI_BRIDGE_B="br-svi-b"
FABRIC_VXLAN_IF_A="vxlan-a"
FABRIC_VXLAN_IF_B="vxlan-b"
FABRIC_VTEP_IF="dc3-vtep"
# One-time cleanup of the pre-Phase-5 OVS scaffolding; no new OVS is used.
FABRIC_LEGACY_OVS_BRIDGE="br-dc3"

declare -A FABRIC_LEAF_SVI_A=(
  [leaf-a1]="10.130.0.1"
  [leaf-b1]="10.130.0.2"
)
declare -A FABRIC_LEAF_SVI_B=(
  [leaf-a1]="10.140.0.2"
  [leaf-b1]="10.140.0.1"
)
declare -A VM_SERVER_VLAN_IP_A=(
  [srv-main-01]="10.130.0.21" [srv-main-02]="10.130.0.22" [bms-node-01]="10.130.0.24"
)
declare -A VM_SERVER_VLAN_IP_B=(
  [srv-main-01]="10.140.0.21" [srv-main-02]="10.140.0.22"
  [srv-standby-01]="10.140.0.23" [bms-node-01]="10.140.0.24"
)
FABRIC_SERVER_DEFAULT_METRIC_A=100
FABRIC_SERVER_DEFAULT_METRIC_B=200
FABRIC_OOB_DEFAULT_METRIC=1000
FABRIC_SERVER_HEALTH_POLL_SEC=2
FABRIC_SERVER_HEALTH_FAILS=3
FABRIC_SERVER_HEALTH_RECOVERS=3

# Firewall VRRP
FW_VIP_PATH_A="10.30.0.254"
FW_VIP_PATH_B="10.40.0.254"
FW_VRRP_TRANSIT_VIP="10.200.0.254"
FW_VRRP_ID_TRANSIT=51
FW_VRRP_ID_PATH_A=52
FW_VRRP_ID_PATH_B=53
FW_VRRP_AUTH="dc3lab"             # lab-only credential; never production
FW_VRRP_PRIORITY_MASTER=120
FW_VRRP_PRIORITY_BACKUP=110

# config.sh
NET_LLDP_FORWARD="${NET_LLDP_FORWARD:-false}"
NET_LLDP_GROUP_FWD_MASK="${NET_LLDP_GROUP_FWD_MASK:-0x4000}"
```

### 5.1 Validation rules

Add a `profile_config_validate` function in `profile.conf` and call it from
`config_validate` when defined:

- `FABRIC_*_NODES` groups partition `VM_LIST` exactly once; no unknown or
  duplicate nodes.
- Every `FABRIC_BGP_PEERS` key/peer is in `VM_LIST`; the peer is attached to
  the named network; peer ASN resolves consistently from its group.
- `FABRIC_FW_PRIMARY` and `FABRIC_FW_SECONDARY` are distinct members of
  `FABRIC_FW_NODES` and are the only keepalived instances.
- Spines and leaves all resolve to `FABRIC_ASN_FABRIC`; `FABRIC_ASN_SPINE`
  is rejected if still present, and `FABRIC_ASN_EVPN`, if present, must
  equal `FABRIC_ASN_FABRIC` (65100).
- Leaf VTEPs are unique, inside `FABRIC_VTEP_NET_A/B`, and assigned to the
  lab-owned `FABRIC_VTEP_IF` dummy interface.
- `FABRIC_LEGACY_OVS_BRIDGE` is non-empty and distinct from every
  `NET_BRIDGE` value.
- Server subnets are valid, unique, do not overlap any `NET_CIDR` or VTEP
  range, and use the prefix advertised by the SVIs.
- VLANs are 1..4094, VNIs are 1..16777215, and both are unique.
- SVI addresses are inside their server subnet and unique.
- Every server VLAN IP key is attached to the corresponding path;
  addresses are inside the subnet, unique, and not equal to an SVI or VRRP
  VIP.
- `FW_VIP_PATH_A/B` and transit VIP are inside their `NET_CIDR`, are not
  the network/broadcast/host gateway, and do not collide with any
  `VM_NET_IP` or SVI.
- VRRP IDs are unique 1..255; master/backup priorities differ.
- `FABRIC_OOB_DEFAULT_METRIC` is greater than both server path metrics.
- Health poll interval and fail/recover counts are positive integers.
- `NET_LLDP_GROUP_FWD_MASK` is exactly `0x4000` when forwarding is enabled.

`config_validate` remains the single static gate; no live lab is needed.

---

## 6. Step-by-step execution order

Every code step ends with `bash -n` + `shellcheck -x` + `tests/run.sh`.
Every live step ends with `smoke-check` or a documented drill assertion.
Run live steps only after review and a git commit of the code/config changes.

### Step 0 — Capture baseline (read-only)

```bash
cd "$(git rev-parse --show-toplevel)"   # or the lab root
git status --short
git log -1 --oneline
./lab-manager.sh --profile tier3-dc doctor
virsh --connect qemu:///system list --all
ip -br link show type bridge | grep -E 'br-dc3|br-dc'
sudo -n nft list tables | grep dc3 || true
```

**Pass:** expected tier3 domains are either all shut off (cold start) or all
running; `doctor` reports capacity and only expected vendor-slot warnings.
**Blast radius:** none. Do not run `destroy`, do not flush nftables.

### Step 1 — Profile, config, and static validation (no live changes)

Files: `config.sh`, `profiles/tier3-dc/profile.conf`, `tests/run.sh`.

1. Add the variables from §5 and the validation hook.
2. Fix `FW_VIP_PATH_A/B` to `.254`; remove old singular VNI/VLAN defaults.
3. Add role/peer maps and `profile_config_validate`.
4. Add `tests/run.sh` checks for groups, ASN consistency, VIP/SVI/subnet
   collisions, peer map, and old 65003 absence.
5. Add the `NET_LLDP_*` values and a pure test helper in `lib/net.sh`.

**Pass:**

```bash
bash -n config.sh profiles/tier3-dc/profile.conf lib/net.sh
shellcheck -x config.sh lib/*.sh tests/run.sh
ACTIVE_PROFILE=tier3-dc bash -c '
  set -euo pipefail
  source ./config.sh
  source ./lib/logging.sh; source ./lib/host.sh; source ./lib/qcow2.sh
  source ./lib/net.sh; source ./lib/ssh.sh; source ./lib/bmc.sh
  config_validate
'
./tests/run.sh
```

Expected: `Configuration OK: 12 VMs, 5 networks, profile=tier3-dc` and all
tests green.
**Blast radius:** none.

### Step 2 — Guest fabric helper, provision rewrite, render tests (no live)

Files: `profiles/tier3-dc/guest-fabric.sh` (new),
`profiles/tier3-dc/path-health.sh` (new),
`profiles/tier3-dc/provision.sh`, `lab-manager.sh`, `tests/run.sh`.

Implement:

- `provision.sh` with `MODE=render|apply`.
  - Render/apply FRR from `FABRIC_BGP_PEERS`, `NODE_GROUP`, `PATH_SIDE`,
    `FABRIC_ASN_FABRIC`, and server-subnet maps.
  - Render/apply keepalived for `FABRIC_FW_NODES` only.
  - Write `/etc/dc3-lab/fabric.env`, install the guest helper and systemd
    unit, then enable and restart `dc3-fabric-net.service` so config
    changes are applied idempotently.
  - Install/enable `dc3-path-health.service` on server nodes with
    `Wants=dc3-fabric-net.service` and `After=dc3-fabric-net.service`, and
    restart it after the fabric service so it re-reads the rendered env.
  - Ensure `iputils-ping` is present on leaves and servers; `path-health`
    and the drills depend on `ping`.
  - Remove the legacy `FABRIC_LEGACY_OVS_BRIDGE` if `ovs-vsctl` exists and
    the bridge is lab-owned; the new dataplane is Linux bridge + kernel
    VXLAN, not OVS.
  - Add an FRR drop-in on leaves with `Wants=dc3-fabric-net.service` and
    `After=dc3-fabric-net.service`, so systemd creates the VXLAN/SVI
    interfaces before FRR starts.
  - Back up existing `/etc/frr/frr.conf` and `/etc/keepalived` before
    overwriting; validate with `keepalived -t` when available and roll back
    on restart failure.
  - No literal node names or IP defaults.
- `lab-manager.sh`:
  - compute `NODE_GROUP`/`PATH_SIDE` from profile arrays;
  - serialize peer records from `FABRIC_BGP_PEERS` + `vm_net_ip`;
  - pass the fabric env values (including both server VLAN IPs, VTEP/SVI
    values for the local leaf, `FABRIC_OOB_DEFAULT_METRIC`, the local
    firewall's VRRP peer addresses/VRIDs/priorities/auth, and
    `TRANSIT_IFACE`/`PATH_A_IFACE`/`PATH_B_IFACE` derived from
    `vm_net_index`);
  - scp `guest-fabric.sh` and `path-health.sh` with `provision.sh`.
- `guest-fabric.sh`:
  - resolve base path interfaces from the guest's existing path IPs;
  - re-metric any existing OOB default route to
    `FABRIC_OOB_DEFAULT_METRIC` before adding lab defaults;
  - create/repair the `FABRIC_VTEP_IF` dummy interface with the leaf VTEP
    `/32`, VLAN subinterfaces, SVI bridges, VXLAN devices, SVI IPs, MTU
    1450, local/remote VTEP, `nolearning`, the all-zero BUM FDB entry for
    the remote VTEP, and static default via the firewall VRRP VIP on
    leaves;
  - create server VLAN subinterfaces and per-path default routes;
  - remove/recreate only lab-owned devices from the rendered env when their
    VNI/VLAN/local/remote parameters no longer match.
- `path-health.sh`: poll each path SVI, add/remove the corresponding default
  route with the configured metric, and require
  `FABRIC_SERVER_HEALTH_FAILS` consecutive failures before removing a path
  and `FABRIC_SERVER_HEALTH_RECOVERS` consecutive successes before restoring
  it, so FRR/provision restarts do not flap the server default.
- `tests/run.sh`: render-mode FRR/keepalived/env assertions for a leaf, a
  spine, a firewall, and a server.

**Pass:**

```bash
bash -n profiles/tier3-dc/guest-fabric.sh profiles/tier3-dc/path-health.sh \
  profiles/tier3-dc/provision.sh lab-manager.sh
shellcheck -x profiles/tier3-dc/guest-fabric.sh \
  profiles/tier3-dc/path-health.sh profiles/tier3-dc/provision.sh lab-manager.sh
./tests/run.sh
```

Expected render assertions:
- leaf FRR: `router bgp 65100`, spine peers `remote-as 65100`,
  `advertise-all-vni`, access subnet `network`, no `route-reflector-client`;
- spine FRR: leaf peers `route-reflector-client` and `next-hop-self` in
  IPv4, `route-reflector-client` in EVPN;
- firewall keepalived: three instances, path VIPs `.254`, VRIDs 51/52/53;
- server env: VLAN A/B IDs, VNI A/B, server IPs, SVI gateways, metrics.
**Blast radius:** none.

### Step 3 — Fault engine, health, drills, LLDP code (no live)

Files: `fault.sh`, `profiles/tier3-dc/health.sh`,
`profiles/tier3-dc/drills.sh`, `profiles/tier3-dc/cabling.md`,
`lib/net.sh`, `tests/run.sh`.

Implement:

- `fault.sh link-down|link-up <host> --net <net>` via
  `virsh domif-setlink` and `mac_for`; restore all links in `reset`.
- `path-failure a|b` uses the profile leaf group (no literal leaf names).
- `fw-failover` uses `FABRIC_FW_PRIMARY`.
- `health.sh`:
  - expected BGP peers from `FABRIC_BGP_PEERS`, established in IPv4 and
    EVPN where applicable; spine RR checks;
  - leaf VXLAN/SVI/EVPN/VNI checks, including the all-zero BUM FDB entry;
    remote SVI ping;
  - server VLAN IP/default/path-health checks;
  - firewall keepalived/VIP reachability checks;
  - MMR server-route and ECMP checks;
  - host MAC/bridge topology check; LLDP only when opted in.
- `drills.sh`: baseline matrix, cross-leaf EVPN dataplane, spine-a cut,
  primary FW cut, Path A leaf link cut, primary-FW path-A link cut; strict
  failures and all targets derived from the profile arrays.
- `cabling.md`: update tables with VLAN/VNI/SVI/VRRP; document QEMU
  shared-bridge/LLDP limitation and the opt-in.
- `lib/net.sh`: `net_apply_lldp_forward` / `net_clear_lldp_forward` only
  for managed bridges, and a pure plan function for tests.

**Pass:**

```bash
bash -n fault.sh lib/net.sh profiles/tier3-dc/health.sh \
  profiles/tier3-dc/drills.sh
shellcheck -x fault.sh lib/net.sh profiles/tier3-dc/health.sh \
  profiles/tier3-dc/drills.sh
./tests/run.sh
```

Expected tests: no literal `VM_LIST` hostnames in operational scripts
(config/profile/cabling/docs/tests excluded), no literal IPs in
`provision.sh`/`guest-fabric.sh`/`path-health.sh`/`health.sh`/
`drills.sh`/`fault.sh` except accepted regex/test fixtures, cabling table
matches `VM_NETS`, LLDP mask plan only names managed bridges.
**Blast radius:** none.

### Step 4 — Commit the code/config gate

```bash
./tests/run.sh
git add config.sh lab-manager.sh fault.sh lib/net.sh \
  profiles/tier3-dc tests/run.sh
git commit -m "Phase 5+: iBGP EVPN fabric, server SVIs, per-path VRRP, failover drills"
```

Do not commit `.state/`, logs, overlays, keys, or generated seeds.
**Blast radius:** none.

### Step 5 — Cold start (current state) or rolling preflight

If the lab is cold (verified at plan time):

```bash
./lab-manager.sh --profile tier3-dc doctor
./lab-manager.sh --profile tier3-dc build
./lab-manager.sh --profile tier3-dc start
```

If the lab is already running, skip `build`/`start` and do not redefine
domains; use `provision` only.

Wait for OOB SSH on all nodes, then run the **old** smoke baseline once to
record the pre-change state (profile health may fail after the code changes
until Step 6–10 are applied; capture the raw table rather than forcing it):

```bash
./lab-manager.sh --profile tier3-dc smoke-check || true
```

**Blast radius:** start/stop of lab VMs only; no host-global changes.
**Pass:** all 12 domains running, OOB SSH reachable, BMC/IPMI/Redfish
reachable. If capacity or vendor-slot warnings block the build, stop and
resolve before continuing.

### Step 6 — Apply the fabric control plane (spines + leaves)

This is the highest-blast-radius live step: the spine AS changes from
65003 to 65100, so all spine/leaf and FW/spine BGP sessions flap. Apply in
a quiet window; the lab is not production.

```bash
export ACTIVE_PROFILE=tier3-dc
source ./config.sh
for h in "${FABRIC_SPINE_NODES[@]}" "${FABRIC_LEAF_NODES[@]}"; do
  ./lab-manager.sh --profile tier3-dc --host "$h" provision
done
```

Expected order inside each provision: guest fabric interfaces first, then
FRR; leaves create VXLAN/SVIs before FRR restarts.

**Pass:**

```bash
export ACTIVE_PROFILE=tier3-dc; source ./config.sh; source ./lib/ssh.sh
for h in "${FABRIC_SPINE_NODES[@]}" "${FABRIC_LEAF_NODES[@]}"; do
  ssh_run "$h" 'sudo -n vtysh -c "show bgp summary"' | head -20
  ssh_run "$h" 'sudo -n vtysh -c "show bgp l2vpn evpn summary"' | head -20
done
for h in "${FABRIC_LEAF_NODES[@]}"; do
  ssh_run "$h" 'sudo -n ip -d link show | grep -E "vxlan-(a|b)"; sudo -n bridge fdb show | grep -E "vxlan-(a|b)"'
  ssh_run "$h" 'sudo -n vtysh -c "show evpn vni"'
done
```

Expected:
- spines and leaves show AS 65100;
- each leaf has established iBGP to both spines;
- each spine shows leaf peers as RR clients;
- leaves show `advertise-all-vni`/VNI 10110 and 10120;
- leaf VXLAN links exist with the expected VTEPs, VNI, and MTU 1450.

Leaf→firewall eBGP sessions and the leaves' default routes via the path
VIPs are deliberately **not** a Step 6 gate: the firewalls still run the old
configuration until Step 7. North-south dataplane remains down between
Steps 6 and 7; do not run drills in that window.

**Rollback:** provision restores the previous `frr.conf` backup on failure;
re-run the old commit's provision or `reset --host` if needed.
**Blast radius:** control-plane flap, brief data-plane pause; no host
network edits.

### Step 7 — Apply the firewall pair

```bash
for h in "${FABRIC_FW_NODES[@]}"; do
  ./lab-manager.sh --profile tier3-dc --host "$h" provision
done
```

**Pass:**

```bash
export ACTIVE_PROFILE=tier3-dc; source ./config.sh; source ./lib/ssh.sh
for h in "${FABRIC_FW_NODES[@]}"; do
  ssh_run "$h" 'sudo -n systemctl is-active keepalived'
  ssh_run "$h" 'sudo -n vtysh -c "show bgp summary"'
done
fw_primary="${FABRIC_FW_PRIMARY}"
fw_secondary="${FABRIC_FW_SECONDARY}"
ssh_run "$fw_primary" "ip -4 addr show | grep -F '$FW_VRRP_TRANSIT_VIP'"
ssh_run "$fw_primary" "ip -4 addr show | grep -F '$FW_VIP_PATH_A'"
ssh_run "$fw_primary" "ip -4 addr show | grep -F '$FW_VIP_PATH_B'"
ssh_run "$fw_secondary" "! ip -4 addr show | grep -qF '$FW_VRRP_TRANSIT_VIP' && ! ip -4 addr show | grep -qF '$FW_VIP_PATH_A' && ! ip -4 addr show | grep -qF '$FW_VIP_PATH_B'"
for h in "${FABRIC_LEAF_NODES[@]}"; do
  ssh_run "$h" "ping -c1 -W1 $FW_VIP_PATH_A >/dev/null && ping -c1 -W1 $FW_VIP_PATH_B >/dev/null"
done
```

Expected: `FABRIC_FW_PRIMARY` owns all three VIPs baseline;
`FABRIC_FW_SECONDARY` is keepalived-active with no VIPs; both firewalls have
established MMR/spine/leaf sessions. The leaf→firewall eBGP sessions
deferred from Step 6 must now be established, and each leaf's path VIP ping
must succeed.
**Blast radius:** VIP movement and BGP flap; OOB SSH is unaffected.
**Rollback:** restore keepalived/FRR backups; stop keepalived if a VIP
conflicts.

### Step 8 — Apply server VLANs and path health

```bash
for h in "${FABRIC_SERVER_NODES[@]}"; do
  ./lab-manager.sh --profile tier3-dc --host "$h" provision
done
```

**Pass:**

```bash
export ACTIVE_PROFILE=tier3-dc; source ./config.sh; source ./lib/ssh.sh
for h in "${FABRIC_SERVER_NODES[@]}"; do
  ssh_run "$h" 'ip -br -4 addr show | grep -E "10\."'
  ssh_run "$h" 'ip route show default'
  ssh_run "$h" 'systemctl is-active dc3-path-health'
done
srv="${FABRIC_SERVER_NODES[0]}"
leaf_a="${FABRIC_LEAF_A_NODES[0]}"
leaf_b="${FABRIC_LEAF_B_NODES[0]}"
a_iface="ens$((3 + $(vm_net_index "$srv" path-a))).${FABRIC_VLAN_SERVER_A}"
b_iface="ens$((3 + $(vm_net_index "$srv" path-b))).${FABRIC_VLAN_SERVER_B}"
# local leaf SVIs
ssh_run "$srv" "ping -c1 -W1 ${FABRIC_LEAF_SVI_A[$leaf_a]} -I $a_iface"
ssh_run "$srv" "ping -c1 -W1 ${FABRIC_LEAF_SVI_B[$leaf_b]} -I $b_iface"
# remote leaf SVIs across VXLAN
ssh_run "$srv" "ping -c1 -W1 ${FABRIC_LEAF_SVI_A[$leaf_b]} -I $a_iface"
ssh_run "$srv" "ping -c1 -W1 ${FABRIC_LEAF_SVI_B[$leaf_a]} -I $b_iface"
```

Expected: each server has the correct VLAN IP(s), default via the local
leaf SVI with metrics 100/200, any OOB default re-metriced to 1000, and
path-health active. The remote-leaf SVI pings prove VXLAN forwarding in the
server's direction.
**Blast radius:** server default-route changes; OOB SSH is unaffected.
**Rollback:** stop/disable `dc3-path-health`, remove lab VLAN subinterfaces,
or `reset --host` for that server.

### Step 9 — Apply MMR multipath

```bash
for h in "${FABRIC_MMR_NODES[@]}"; do
  ./lab-manager.sh --profile tier3-dc --host "$h" provision
done
```

**Pass:**

```bash
export ACTIVE_PROFILE=tier3-dc; source ./config.sh; source ./lib/ssh.sh
for h in "${FABRIC_MMR_NODES[@]}"; do
  ssh_run "$h" "sudo -n vtysh -c 'show ip route $FABRIC_SERVER_NET_A'"
  ssh_run "$h" "sudo -n vtysh -c 'show ip route $FABRIC_SERVER_NET_B'"
done
```

Expected: each server subnet is reachable with two firewall next hops
(ECMP) and `maximum-paths` is active.
**Blast radius:** route churn only.
**Rollback:** restore `frr.conf` backup and restart FRR.

### Step 10 — LLDP handling (default: topology verification)

Default run (no host sysfs change):

```bash
./lab-manager.sh --profile tier3-dc smoke-check
```

Health must report that MAC/bridge topology verification passed and that
LLDP is disabled by policy. This is the accepted default.

Optional opt-in:

```bash
# config.local.sh (untracked host override)
NET_LLDP_FORWARD=true
NET_LLDP_GROUP_FWD_MASK=0x4000

# net_setup runs on start and applies the mask without stopping VMs
./lab-manager.sh --profile tier3-dc start
```

**Pass:**

```bash
for b in $(bash -c 'ACTIVE_PROFILE=tier3-dc; source ./config.sh; source ./lib/net.sh; for n in "${NET_LIST[@]}"; do net_is_managed "$n" && printf "%s\n" "${NET_BRIDGE[$n]}"; done'); do
  printf '%s: ' "$b"
  sudo -n cat "/sys/class/net/$b/bridge/group_fwd_mask"
done
```

Expected: `0x4000` only on lab-managed bridges. LLDP neighbor checks, if
enabled, match the **bridge segment membership** derived from `VM_NETS`,
not a point-to-point cabling claim.

### Step 11 — Full smoke and manual dataplane checks

```bash
./lab-manager.sh --profile tier3-dc smoke-check
```

Manual EVPN/VXLAN checks:

```bash
export ACTIVE_PROFILE=tier3-dc; source ./config.sh; source ./lib/ssh.sh
leaf_a="${FABRIC_LEAF_A_NODES[0]}"
leaf_b="${FABRIC_LEAF_B_NODES[0]}"
srv="${FABRIC_SERVER_NODES[0]}"
a_ip="${VM_SERVER_VLAN_IP_A[$srv]}"
b_ip="${VM_SERVER_VLAN_IP_B[$srv]}"
# remote SVI -> server on the other leaf, proving VXLAN/EVPN forwarding
ssh_run "$leaf_b" "ping -c2 -W1 $a_ip"
ssh_run "$leaf_a" "ping -c2 -W1 $b_ip"
# server -> remote leaf SVI, proving the reverse VXLAN direction
ssh_run "$srv" "ping -c2 -W1 -I $a_ip ${FABRIC_LEAF_SVI_A[$leaf_b]}"
ssh_run "$srv" "ping -c2 -W1 -I $b_ip ${FABRIC_LEAF_SVI_B[$leaf_a]}"
# EVPN control-plane evidence
ssh_run "$leaf_a" 'sudo -n vtysh -c "show bgp l2vpn evpn route type 2"'
ssh_run "$leaf_b" 'sudo -n vtysh -c "show evpn mac vni all"'
```

Expected: all pings succeed; EVPN Type-2 routes include the server MAC/IP;
remote FDB entries point at the other leaf's VTEP.

### Step 12 — Baseline and failover drills

```bash
./profiles/tier3-dc/drills.sh
```

Drill assertions (strict):

1. **Baseline matrix:** every `mmr-*` can ping every IP present in
   `VM_SERVER_VLAN_IP_A`/`_B` (so `srv-standby-01` B only); every server can
   ping both MMR transit IPs; every leaf can ping both spines and both
   firewalls; every leaf can ping both remote SVIs.
2. **EVPN dataplane:** `leaf-b1` → server A VLAN IP and `leaf-a1` → server B
   VLAN IP succeed; VXLAN FDB/EVPN Type-2 present.
3. **Spine-a power cut:** EVPN/BGP reconverges via spine-b; the
   MMR↔server and cross-leaf dataplane matrix still passes; leaf→spine-b
   and leaf→firewall adjacency passes; leaf→spine-a is expected to fail
   while spine-a is down; spine-a restarts, rejoins, and the full baseline
   matrix passes again.
4. **Primary firewall cut:** `fw-b` takes all three VIPs; leaf VIP pings and
   the MMR↔server matrix pass; leaf→`fw-a` adjacency is expected to fail
   while `fw-a` is down; `fw-a` restarts and preempts.
5. **Path A access loss:** `fault.sh link-down <Path-A leaf> --net path-a`;
   after BGP withdrawal, `mmr-*` → server A VLAN IP must fail and server B
   IP must pass. Because the leaf's single data NIC carries both its uplink
   and the access segment, the server's A VLAN interface stays up but its
   A gateway/leaf SVI becomes unreachable; `dc3-path-health` detects that
   and removes the A default so traffic switches to path B. Restore and
   re-verify.
6. **Firewall path-A loss:** `fault.sh link-down fw-a --net path-a`;
   path-A VIP moves to `fw-b` while transit/path-B VIPs stay on `fw-a`;
   the MMR↔server and cross-leaf dataplane matrix passes; leaf→path-A VIP
   and leaf→`fw-b` pings pass; leaf→`fw-a` path-a is expected to fail until
   restore; restore and verify preemption.
7. **Reset:** `fault.sh reset` restores links, nft/tc/disk state; smoke and
   matrix green again.

Expected command result: exit code 0 and a printed pass/fail matrix. Any
failed expectation must abort non-zero; no `|| true`.

### Step 13 — Final acceptance and documentation

```bash
./tests/run.sh
./lab-manager.sh --profile tier3-dc smoke-check
./profiles/tier3-dc/drills.sh
grep -rnEi "nftmc|replication\.sh" --exclude-dir=.git . || true
git status --short
```

Acceptance:
- `tests/run.sh`: 0 failed.
- `smoke-check`: all 12 rows `OK` (BMC/IPMI/Redfish, SSH, systemd, profile).
- `drills.sh`: exit 0 with all baseline/failover assertions.
- `grep` legacy check: zero operational matches (documentation/history
  references, if any, must be explained).
- `PLAN.md` Phase 5+ boxes ticked; `README.md` updated with the iBGP
  reconciliation, SVI/VXLAN/EVPN topology, VRRP/HA behavior, LLDP policy,
  and drill commands.

---

## 7. Blast-radius summary

| Step | Live effect | Requires stop/rebuild? | Reversible? |
|---|---|---|---|
| Profile/config/validation | none | no | git revert |
| Guest helper/provision code | none until applied | no | git revert |
| Fault/health/drills/LLDP code | none until used | no | git revert |
| Cold build/start | all lab VMs | yes, cold only | `stop`/`destroy` (destructive, explicit) |
| Spine/leaf FRR | BGP/EVPN flap | no | restore FRR backup |
| Leaf guest fabric (VTEP/SVI/VXLAN) | new interfaces, leaf default route, OOB default re-metric | no | stop helper/remove lab links; OOB metric is reversible |
| Firewall keepalived/FRR | VIP/BGP flap | no | restore backups; stop keepalived |
| Server VLANs/path-health | VLANs, default routes, OOB default re-metric | no | stop service/remove links |
| MMR multipath | route churn | no | restore FRR backup |
| LLDP opt-in | host bridge link-local forwarding | no | set mask 0 or delete bridge |
| Drills | temporary power/link cuts | no | `fault.sh reset`/start |

**Explicitly out of the live-apply class:** any edit to
`create_seed_iso`, `templates/domain.xml.tmpl`, `VM_NETS`, `NET_CIDR`,
`NET_BRIDGE`, or libvirt network XML. Those require
`stop` + `build`/`net-reload` + `start`, or `reset -y`.

---

## 8. Failure handling and rollback

- Before each live step, confirm `git status` contains only intended code
  changes and that the previous step's smoke/drill gate is green.
- `provision.sh` writes timestamped backups of `/etc/frr/frr.conf` and
  `/etc/keepalived/keepalived.conf` before replacement and restores them if
  the service fails to restart.
- If BGP/EVPN does not converge, collect `show bgp summary`,
  `show bgp l2vpn evpn summary`, `show evpn vni`, `ip -d link show`, and
  `bridge fdb` from both leaves and both spines before changing anything.
- If a server loses OOB SSH after VLAN changes, use the OOB console
  (`lab-manager.sh console <host>`) and remove the VLAN subinterface/default
  route; OOB is on a separate bridge and is not touched by this plan.
- `fault.sh reset` is the mandatory cleanup after every failed drill; it must
  restore link state, nft fault rules, tc qdiscs, and disk throttles.
- `lab-manager.sh --host <host> reset -y` is the destructive last resort; it
  rebuilds that overlay from the immutable base. Never edit
  `master/master.qcow2`.
- Host bridges/nftables are only touched through `lib/net.sh` and the lab
  tables (`inet dc3_lab`, `inet dc3_lab_fault`). Never flush host-global
  rules or modify sibling labs.

---

## 9. Risks and mitigations

| Risk | Mitigation |
|---|---|
| FRR EVPN cannot program kernel VXLAN FDB | Check `/sys/module/vxlan`, `ip -d link show`, `show evpn vni`, `bridge fdb`; if unsupported, stop and reassess rather than claiming success. Linux VXLAN is the intended path; OVS/EVPN is not a drop-in fallback. |
| Single iBGP AS changes spine AS and flaps all fabric sessions | Schedule as a lab maintenance window; apply spines+leaves together; have `frr.conf` backups and a rollback commit. Document the deviation from PLAN01. |
| Path VIP `.254` collides with a future lab address | `profile_config_validate` rejects VIP/gateway/VM collisions; values live only in profile. |
| VXLAN MTU/fragmentation | Set `FABRIC_VXLAN_MTU=1450` on VXLAN/bridge/server VLAN links; use `ping -M do -s 1400` in acceptance checks. |
| Asymmetric server/firewall routing | Provisioning sets `rp_filter=0` on net nodes and servers; unique SVI IPs/no anycast; verify return pings in both directions. |
| Server default route does not fail over on leaf death | `dc3-path-health` probes the leaf SVI and removes the dead path's default route; drills assert it. |
| OOB DHCP default overrides the lab defaults | Re-metric it to `FABRIC_OOB_DEFAULT_METRIC`; verify `ip route show default` shows 100/200/1000 as intended. |
| `dc3-path-health` only proves leaf SVI reachability | It is an access-path probe; firewall/spine failures are covered by VRRP, BGP, and the drill matrix. Do not claim it detects every upstream failure. |
| Firewall-learned VTEP routes bypass the spine underlay | Leaf/spine route-maps keep VTEP `/32`s inside the iBGP fabric; health asserts the firewall has no VTEP routes. |
| LLDP misleadingly suggests direct cabling | Default off; MAC/bridge topology is authoritative; opt-in checks segment membership only. |
| `path-failure` still does not match physical wiring | Use `link-down` for guest links; keep host nft `partition` for host-routed tests only; document semantics. |
| Hardcoded literal scan false positives | Scan only non-comment operational lines; exclude `config.sh`, the active profile, docs, and tests; allow explicit regex/test fixtures with comments. |
| Host capacity/12 VMs | `doctor`/`CAPACITY_MIN_*` gate; use `--profile base` only for unrelated work. |
| Sibling lab interference | `dc3-*` names, `br-dc3-*`, vbmc 6251+, sushy 8001, `inet dc3_lab*`; never touch `dc-*` domains/networks. |

---

## 10. Acceptance checklist

- [ ] `tests/run.sh` green (syntax, shellcheck, config, fabric assertions,
      peer/cabling/render checks, legacy grep).
- [ ] `smoke-check` green for all 12 nodes, including BGP/EVPN, VRRP,
      server VLANs, and topology checks.
- [ ] Spines and leaves are iBGP AS 65100; spines are RRs; leaves
      `advertise-all-vni`; EVPN sessions established.
- [ ] Both leaf VTEPs are reachable; VXLAN devices carry VNI 10110/10120
      with MTU 1450; remote SVI pings work across leaves.
- [ ] Server VLAN IPs, SVIs, and defaults match profile; path-health
      switches the default on leaf loss.
- [ ] `FABRIC_FW_PRIMARY` owns all three VIPs baseline;
      `FABRIC_FW_SECONDARY` takes only the affected VIP on per-path failure;
      transit and path A/B fail independently.
- [ ] MMR↔server A/B matrix passes baseline; spine-a, primary-FW, leaf-A
      link, and fw-a path-A failovers produce the documented expected
      results.
- [ ] LLDP either default-off with MAC/bridge verification or opt-in with
      scoped `group_fwd_mask=0x4000`; no point-to-point overclaim.
- [ ] `fault.sh reset` and drills' trap restore baseline.
- [ ] `PLAN.md` Phase 5+ items ticked; `README.md`/`cabling.md` updated;
      final commit made.

---

## Appendix A — Generated FRR shape (illustrative, variable-driven)

Leaf (`NODE_GROUP=leaf`):

```text
router bgp 65100
 bgp router-id <FABRIC_LEAF_VTEP>
 no bgp ebgp-requires-policy
 no bgp network import-check
 maximum-paths 4
 maximum-paths ibgp 4
 neighbor <spine-a-path-ip> remote-as 65100
 neighbor <spine-b-path-ip> remote-as 65100
 neighbor <fw-a-path-ip> remote-as 65002
 neighbor <fw-b-path-ip> remote-as 65002
 !
 address-family ipv4 unicast
  network <local-vtep>/32
  network <local-access-server-subnet>
  neighbor <spine-a-path-ip> activate
  neighbor <spine-a-path-ip> route-map TO-SPINE out
  neighbor <spine-b-path-ip> activate
  neighbor <spine-b-path-ip> route-map TO-SPINE out
  neighbor <fw-a-path-ip> activate
  neighbor <fw-a-path-ip> route-map TO-FW out
  neighbor <fw-b-path-ip> activate
  neighbor <fw-b-path-ip> route-map TO-FW out
 exit-address-family
 !
 address-family l2vpn evpn
  neighbor <spine-a-path-ip> activate
  neighbor <spine-b-path-ip> activate
  advertise-all-vni
 exit-address-family
```

`TO-SPINE` permits the local access subnet plus the VTEP `/32`; `TO-FW`
permits only the local access subnet. This keeps the VTEP underlay on the
spine fabric and avoids firewall-learned VTEP routes.

Spine (`NODE_GROUP=spine`):

```text
router bgp 65100
 bgp router-id <spine-router-id>
 no bgp ebgp-requires-policy
 no bgp network import-check
 maximum-paths 4
 maximum-paths ibgp 4
 neighbor <leaf-a1-path-ip> remote-as 65100
 neighbor <leaf-b1-path-ip> remote-as 65100
 neighbor <fw-a-transit-ip> remote-as 65002
 neighbor <fw-b-transit-ip> remote-as 65002
 !
 address-family ipv4 unicast
  neighbor <leaf-a1-path-ip> activate
  neighbor <leaf-a1-path-ip> route-reflector-client
  neighbor <leaf-a1-path-ip> next-hop-self
  neighbor <leaf-b1-path-ip> activate
  neighbor <leaf-b1-path-ip> route-reflector-client
  neighbor <leaf-b1-path-ip> next-hop-self
  neighbor <fw-a-transit-ip> activate
  neighbor <fw-a-transit-ip> route-map TO-FW out
  neighbor <fw-b-transit-ip> activate
  neighbor <fw-b-transit-ip> route-map TO-FW out
 exit-address-family
 !
 address-family l2vpn evpn
  neighbor <leaf-a1-path-ip> activate
  neighbor <leaf-a1-path-ip> route-reflector-client
  neighbor <leaf-b1-path-ip> activate
  neighbor <leaf-b1-path-ip> route-reflector-client
 exit-address-family
```

The spine's `TO-FW` route-map denies the profile's server subnets and VTEP
`/32`s, so firewall peers never see the EVPN underlay prefixes.

Firewall (`NODE_GROUP=fw`):

```text
router bgp 65002
 bgp router-id <transit-ip>
 no bgp ebgp-requires-policy
 no bgp network import-check
 maximum-paths 4
 neighbor <mmr-a-transit-ip> remote-as 65001
 neighbor <mmr-b-transit-ip> remote-as 65001
 neighbor <spine-a-transit-ip> remote-as 65100
 neighbor <spine-b-transit-ip> remote-as 65100
 neighbor <leaf-a1-path-ip> remote-as 65100
 neighbor <leaf-b1-path-ip> remote-as 65100
 !
 address-family ipv4 unicast
  neighbor <mmr-*> activate
  neighbor <spine-*> activate
  neighbor <leaf-*> activate
  neighbor <spine-*> route-map TO-SPINE out
  neighbor <leaf-*> route-map FROM-LEAF in
 exit-address-family
```

`TO-SPINE` denies the profile's server subnets and VTEP `/32`s; `FROM-LEAF`
sets a higher local preference for direct leaf routes. The exact route-map
names are implementation details; the prefixes come from
`FABRIC_SERVER_NET_A/B` and `FABRIC_LEAF_VTEP`.

## Appendix B — Guest fabric shape (illustrative)

Leaf A:

```text
dc3-vtep: 10.254.30.11/32 (dummy; advertised to the spine RRs)
br-svi-a: 10.130.0.1/24, mtu 1450
  ├─ ens4.110 (access VLAN 110)
  └─ vxlan-a: VNI 10110, local 10.254.30.11, remote 10.254.40.11,
              nolearning, dstport 4789, mtu 1450
br-svi-b: 10.140.0.2/24, mtu 1450
  └─ vxlan-b: VNI 10120, local 10.254.30.11, remote 10.254.40.11
default via 10.30.0.254 dev ens4
```

Leaf B is the mirror image: local access `ens5.120` in `br-svi-b`, SVI
`10.140.0.1`, remote SVI `10.130.0.2`, default via `10.40.0.254`.

Server:

```text
ens3 (OOB DHCP): existing default re-metriced to 1000 (management fallback)
ens4.110: 10.130.0.21/24, mtu 1450, default via 10.130.0.1 metric 100
ens5.120: 10.140.0.21/24, mtu 1450, default via 10.140.0.1 metric 200
dc3-path-health probes both SVIs and removes/restores the matching default
```

For `srv-standby-01`, which has only `path-b`, the B VLAN is `ens4.120`; the
helper derives the parent from the server's base path address rather than
assuming `ens5`. The exact commands and names are generated from the profile
env; they must not be pasted as literals into operational scripts.

## Appendix C — Explicit non-goals

- MLAG/EVPN multihoming and anycast gateway (no MLAG-capable vendor images
  in the current lab).
- Vendor appliance licensing/configuration (OPNsense, CSR1000v, vEOS,
  FortiGate, etc.); only the Debian `master-net` fallback is covered.
- IPv6, multi-host distribution, WAN/Internet default routing.
- Phase 6 OT/SNMP/OpenPLC/FUXA and live `--arm` fencing.
- Modifying sibling labs (`datacentre-layout2`, `/opt/qemu/lab`, `dc-*`).
- Claiming point-to-point LLDP proof on a shared Linux bridge.
