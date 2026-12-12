# OT / BMS simulation + coupled power-to-compute

## Power policy truth table

See `SPEC.md` — complete **CLOSED / OPEN / HEARTBEAT_LOST / UNKNOWN** 4x4 breaker truth table.

Short form:

- **Single feed OPEN:** log `degraded-feed`; keep `srv-main-*` running (N+1); do not fence.
- **Dual feed loss:** both `OPEN`, or `OPEN` + `HEARTBEAT_LOST` past timeout; fence `srv-main-*` only with `--arm`; `--dry-run` logs only.
- **Any UNKNOWN:** fail-safe hold; no fencing; no restoration.
- **Restore:** only `srv-main-*`, both feeds `CLOSED`, explicit `--auto-restore`, hold-down `--hold-down-sec`, previously fenced; real `on` requires `--arm`. No immediate unguarded power-on.
- `srv-standby-*`, `srv-main` scope violations, infrastructure, sibling `dc-*`, wildcards, and any domain outside active `VM_LIST` are rejected.

## `power-daemon.py`

Generates targets dynamically for **tier3-dc**:

- source `VM_LIST` read-only from repo `config.sh`;
- retain only `srv-main-*`;
- require config-assigned `BMC_IPMI_PORT[host]`;
- use `BMC_IPMI_ADDRESS`;
- no `srv-standby-01`;
- BMC credentials only from environment variables `BMC_USER` / `BMC_PASS` (never target files or CLI).

CLI:

```bash
# Offline / safe one-cycle check. Defaults are dry-run; no BMC commands.
python3 ot/power-daemon.py --profile tier3-dc --once --dry-run \
  --log-file logs/power-events.log

# Continuous dry-run polling.
python3 ot/power-daemon.py --profile tier3-dc --poll-interval 5 \
  --log-file logs/power-events.log

# Real fencing + explicit restoration. Requires environment credentials.
export BMC_USER=... BMC_PASS=...
python3 ot/power-daemon.py --profile tier3-dc --arm --auto-restore \
  --hold-down-sec 30 --poll-interval 5 --log-file logs/power-events.log
```

Breaker inputs (Modbus TCP holding register `0=CLOSED`, `1=OPEN`; read failure/timeout maps to `HEARTBEAT_LOST` after timeout or `UNKNOWN`, fail-safe):

```text
OT_MODBUS_A_HOST / --modbus-a-host
OT_MODBUS_PORT_A / --modbus-a-port
OT_MODBUS_B_HOST / --modbus-b-host
OT_MODBUS_PORT_B / --modbus-b-port
OT_MODBUS_REGISTER / --register
OT_HEARTBEAT_TIMEOUT_SEC / --heartbeat-timeout-sec
OT_POWER_POLL_SEC env or --poll-interval
OT_POWER_LOG / --log-file
```

## Tests (offline; no VMs/BMC)

```bash
python3 tests/test-power-daemon.py
bash tests/run.sh
```

Injectable interfaces: `BreakerReader`, `BMCRunner`, `SafeBMCRunner`, `PowerDaemon`, `IPMIBMCRunner`, `ModbusBreakerReader`. Unit tests use local fake breaker + BMC doubles. The `--once --dry-run` smoke test injects fakes; no live VM changes.
