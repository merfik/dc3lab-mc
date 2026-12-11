make emulation behave identically to physical rack hardware, load real vendor virtual appliances into QEMU:

Data Centre Layer	Real Hardware Equivalent	QEMU / Virtual Image to Use
Core Routers (MMR-A & MMR-B)	Cisco ASR / Juniper MX	Cisco CSR1000v / Catalyst 8000v or Juniper vMX (runs real IOS-XE / Junos).
Perimeter Firewalls (HA Pair)	Palo Alto PA-Series / FortiGate	Palo Alto VM-Series or FortiGate-VM (configured in Active/Passive HA over dedicated HA1/HA2 links).
Spine-Leaf ToR Switches	Arista 7050X / Cisco Nexus 9000	Arista vEOS-lab or Cisco Nexus 9000v (supports real BGP EVPN, VXLAN, and MLAG).
BMS / EPMS & PLC Controllers	Schneider EcoStruxure / Siemens S7	OpenPLC Runtime (runs real IEC 61131-3 ladder logic) + FUXA or ScadaBR for the HMI dashboard.
Smart PDUs, UPS & Chillers	APC / Eaton / Vertiv Units	SNMP Simulator (snmpsim) or ModbusPal exposing real vendor MIBs (e.g., APC PowerNet MIB) for voltage, breaker state, and inlet temp.
Out-of-Band (OOB) Management	Opengear Console Server + IPMI	Dedicated management switch connected to OpenBMC VMs (simulating real server iDRAC/iLO baseboard controllers).

Reproducing Tier 3 Physical Wiring & Topology

To mirror a true Tier 3 layout rather than a flat test lab, enforce these four wiring rules in virtual topology
Air-Gapped Path A & Path B Wiring. Never cross-connect Path A and Path B switches except at designated failover boundaries (such as Firewall HA sync links, MLAG peer-links, and dual-homed server NICs).
Out-of-Band (OOB) Management Plane. Build a completely separate physical network (10.255.0.0/24) connecting a virtual serial console server to the management ports (mgmt0) of every switch, firewall, PDU simulator, and server BMC. If Path A and Path B both fail, you can still console into every device.
Hardware-Accurate Point-to-Point Links. In EVE-NG or Containerlab, map every link explicitly (e.g., Spine-A:Ethernet1 ↔ Leaf-A1:Ethernet49, Spine-A:Ethernet2 ↔ Leaf-A2:Ethernet49) and configure LACP port-channels, BGP peering, and LLDP so show lldp neighbors matches a real data centre cabling matrix.
Coupled Power-to-Compute Logic. Write a small Python daemon on your BMS VM that polls your simulated UPS/PDU Modbus registers. If you flip the Path A switchgear breaker to OPEN in your SCADA HMI and Path B is unavailable, the script sends an IPMI power-off command via the OOB network to the OpenBMC interface of the affected QEMU server VMs—accurately simulating a physical rack power loss.
