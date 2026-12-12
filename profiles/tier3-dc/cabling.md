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
