# Tier-3 DC cabling matrix (logical)

Source of truth for intended wiring. NIC index = guest NIC order (ens3 = NIC0).

| Node | NIC0 (ens3) | NIC1 (ens4) | NIC2 (ens5) | NIC3 (ens6) |
|---|---|---|---|---|
| mmr-a | oob `br-dc3-oob` | transit `br-dc3-trn` | wan `default` | - |
| mmr-b | oob | transit | wan | - |
| fw-a | oob | transit | path-a `br-dc3-pa` | path-b `br-dc3-pb` |
| fw-b | oob | transit | path-a | path-b |
| spine-a | oob | transit | path-a | path-b |
| spine-b | oob | transit | path-a | path-b |
| leaf-a1 | oob | path-a | - | - |
| leaf-b1 | oob | path-b | - | - |
| srv-main-01 | oob | path-a | path-b | - |
| srv-main-02 | oob | path-a | path-b | - |
| srv-standby-01 | oob | path-b | - | - |
| bms-node-01 | oob | path-a | path-b | - |

## Addressing (OOB / data)

- OOB: `10.255.0.0/24`, gateway `10.255.0.1` (libvirt DHCP static leases).
- Transit: `10.200.0.0/24`, host `10.200.0.1`, nodes `10.200.0.(20+VM_INDEX)`.
- Path A: `10.30.0.0/24`, host `10.30.0.1`, nodes `10.30.0.(20+VM_INDEX)`.
- Path B: `10.40.0.0/24`, host `10.40.0.1`, nodes `10.40.0.(20+VM_INDEX)`.
- WAN: libvirt `default` NAT (DHCP), unmanaged by lab.

## Air-gap rule

Host nftables table `inet dc3_lab` drops forwarding between `br-dc3-pa` and `br-dc3-pb`.
Failover boundaries are guest-local (dual-homed servers / fw HA paths), not host-bridged.

## Fabric L2/L3 overlay (Phase 5+)

Source of truth: `profiles/tier3-dc/profile.conf` (`FABRIC_*` maps).

| Item | Path A | Path B |
|---|---|---|
| Access leaf | `leaf-a1` | `leaf-b1` |
| Server VLAN / VNI | 110 / 10110 | 120 / 10120 |
| Server subnet | `10.130.0.0/24` | `10.140.0.0/24` |
| Leaf SVI (access) | `10.130.0.1` (leaf-a1) | `10.140.0.1` (leaf-b1) |
| Leaf SVI (remote/verify) | `10.130.0.2` (leaf-b1) | `10.140.0.2` (leaf-a1) |
| VTEP | `10.254.30.11` | `10.254.40.11` |
| VRRP VIP (firewall) | `10.30.0.254` (VRID 52) | `10.40.0.254` (VRID 53) |

Transit VRRP VIP is `10.200.0.254` (VRID 51). Firewall HA is three
independent keepalived instances; path instances track their path interface
and transit. Servers use the local leaf SVI as per-path default
(metric 100 A / 200 B); `dc3-path-health` removes a path's default when its
leaf SVI is unreachable. The OOB DHCP default is re-metriced to 1000.

Dataplane: Linux bridge + kernel VXLAN (`nolearning`, explicit remote VTEP,
MTU 1450, all-zero BUM FDB entry). FRR provides EVPN (spines are route
reflectors, leaves `advertise-all-vni`).

## LLDP limitation (QEMU/Linux bridge)

QEMU guests on a shared Linux bridge are one L2 segment, so LLDP (even when
forwarded) proves segment membership, not point-to-point cabling. Default
`NET_LLDP_FORWARD=false`; the authoritative topology check is MAC/NIC-order/
bridge membership against `VM_NETS`. To opt in, set `NET_LLDP_FORWARD=true`
(`NET_LLDP_GROUP_FWD_MASK=0x4000`) in `config.local.sh`; the mask is applied
only to lab-managed bridges and cleared on teardown.
