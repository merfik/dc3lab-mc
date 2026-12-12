# OT / BMS simulation (scaffold)

This directory holds the Tier-3 OT/BMS simulation artifacts.

## Components (planned)
- `snmpsim/` — APC PowerNet-like PDU/UPS/chiller SNMP agents.
- `openplc/` — OpenPLC runtime config for breaker/transfer logic.
- `fuxa/` — HMI/dashboard project.
- `power-daemon.py` — polls breaker state (Modbus TCP) and fences compute nodes via IPMI/vbmc.

## Power daemon (safe by default)

Dry-run (no power actions):

```bash
python3 ot/power-daemon.py --targets ot/targets.tier3-dc.example.json --log-file logs/power-events.log
```

Armed mode (issues IPMI chassis power commands):

```bash
python3 ot/power-daemon.py --targets ot/targets.tier3-dc.example.json --log-file logs/power-events.log --arm
```

Targets are lab-owned BMC endpoints only. Keep `--arm` off unless you intend to fence VMs.
