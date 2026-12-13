# Read-only UI API

`lab-manager.sh --profile <profile> status-json` emits a single read-only JSON
snapshot for operations dashboards. It is designed for a UI process that must
never mutate the lab.

```bash
./lab-manager.sh --profile tier3-dc status-json > /tmp/status.json
```

The command prints one JSON object to stdout and exits `0`. Collector problems
are reported inside the snapshot and do not fabricate healthy values. A hard
failure (missing exporter, invalid lab root, timeout before any record) exits
non-zero and prints an error to stderr.

## Read-only guarantees

- The command never takes the lab lock and never changes libvirt, nftables, tc,
  BMC, or overlay state.
- It runs read-only probes only: `virsh`, `ip`, `vbmc show`, `nft list`, and
  `tc qdisc show`.
- `sudo -n` is used only for `nft list` and `tc qdisc show`. If passwordless
  sudo is unavailable, the snapshot reports a warning and marks the affected
  data unknown.
- It never prints `BMC_PASS`, `BMC_USER`, SSH private keys, cloud-init seeds, or
  the contents of `config.local.sh`.
- Output is stable enough for a read-only UI; no user input is interpolated
  into shell commands.

## Snapshot shape

Schema version `1.0`:

```json
{
  "schema_version": "1.0",
  "generated_at": "2026-12-12T19:00:00Z",
  "read_only": true,
  "lab": {
    "profile": "tier3-dc",
    "root_name": "datacenter-L-III",
    "commit": "c8f2c75",
    "collector": "status-json/1.0",
    "mock": false,
    "air_gap": { "enabled": true, "between": ["path-a", "path-b"] }
  },
  "summary": {
    "nodes_total": 12,
    "nodes_running": 0,
    "nodes_stopped": 0,
    "faults_active": 0,
    "power_condition": "UNKNOWN",
    "partial": false
  },
  "nodes": [],
  "networks": [],
  "links": [],
  "faults": [],
  "fault_table": { "state": "absent", "name": "dc3_lab_fault" },
  "power": {},
  "errors": []
}
```

The example is abridged. Arrays contain the current roster, networks, and
node-to-network links.

### Nodes

Each node has:

| Field | Meaning |
|---|---|
| `id` | Lab domain / roster name |
| `role` | Profile role (`main`, `standby`, `node`) |
| `tier` | `mmr`, `fw`, `spine`, `leaf`, `server`, `bms`, or `unknown` |
| `state` | `running`, `stopped`, `paused`, `undefined`, or `unknown` |
| `oob_ip` | OOB management address, or `null` |
| `networks[]` | NIC records: `name`, `nic`, `ip`, `mac`, `iface`, `link` |
| `bmc` | Primary BMC `driver`, `address`, `port`, `state`, and `alternates[]` |
| `console` | OOB console `port` and `state` |
| `health` | `state` and `checks`; `unknown` in v1 |
| `power` | `feeds.a`, `feeds.b`, and `fenced` |

`ip` is `null` for externally managed or DHCP-only networks. `link` is
`up`, `down`, or `unknown`; it is `unknown` when the guest is not running or the
host interface cannot be resolved.

### Networks

`networks[]` records `name`, `libvirt_name`, `bridge`, `cidr`, `managed`,
`nat`, `dhcp`, `gateway`, and `state`.

### Faults

`faults[]` records `kind`, `scope`, `active`, `confidence`, `source`, and
`detail`. Confidence is `confirmed` only for direct `virsh`, `nft`, or `tc`
reads; `inferred` is used otherwise. The UI must not offer a reset action from
this data; recovery remains an operator action through `fault.sh`.

### Power

`power` is derived from `logs/power-events.log` (or `OT_POWER_LOG`):

- `condition`: `NORMAL`, `DEGRADED_FEED`, `DUAL_FEED_LOSS`, `HOLD`, or `UNKNOWN`
- `path_a`, `path_b`: `CLOSED`, `OPEN`, `HEARTBEAT_LOST`, or `UNKNOWN`
- `daemon.state`: `running`, `stopped`, or `unknown`
- `daemon.armed`, `daemon.dry_run`
- `events`: recent events, newest last, at most 100

Missing data is `UNKNOWN`, never `NORMAL`.

## Partial data

Collector warnings are appended to `errors[]`:

```json
{
  "collector": "nft",
  "message": "nftables read requires passwordless sudo; fault table not inspected",
  "severity": "warning"
}
```

`summary.partial` is true when `errors[]` is non-empty. An empty `errors[]` does
not prove the lab is healthy; it only means no collector notice was raised.

## Tier metadata

`profiles/tier3-dc/profile.conf` sets `VM_TIER` for dashboard grouping. It is
reporting metadata only and is not consumed by build, start, fault, or
provisioning logic. Hosts without an entry are reported as `unknown`.

## Consumer rules

- Treat `schema_version` `1.0` as the only accepted version.
- Poll no faster than every 5 seconds.
- Never cache or display secret material.
- Keep the last good snapshot and label it stale when collection fails.
- Do not parse `lab-manager.sh status` or `fault.sh status`; they are
  human-readable output, not a contract.
- Do not expose this API directly to an untrusted network. Bind the consumer to
  localhost or put it behind an authenticated TLS proxy.

## Tests

```bash
python3 tests/test-status-json.py
```

The tests validate the CLI contract and the parser with synthetic records. They
do not require a running lab.
