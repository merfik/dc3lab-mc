# DC3 Console API

The DC3 Console server is a read-only HTTP server for the UI. It serves static
files from `public/` and a small JSON API from `/api/v1/`. It has no write
endpoints.

Base URL: `http://127.0.0.1:8765` by default.

## Read-only guarantees

- All API endpoints are `GET` or `HEAD`. Other methods return `405` with
  `Allow: GET`.
- The server never runs a user-supplied command. Live mode runs exactly one
  fixed command:

  ```text
  <lab-root>/lab-manager.sh --profile <profile> status-json
  ```

- The server never returns `BMC_PASS`, `BMC_USER`, SSH private keys, cloud-init
  seeds, or the contents of `config.local.sh`.
- Responses use `Cache-Control: no-store` for API data.
- Static files are served only from `public/`; encoded traversal is rejected.
- The default bind address is `127.0.0.1`. Do not expose the server directly to
  an untrusted network; use an authenticated reverse proxy with TLS if remote
  access is required.

## Endpoints

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/api/v1/snapshot` | Full read-only snapshot |
| `GET` | `/api/v1/snapshot?fixture=NAME` | Mock fixture selection; mock mode only |
| `GET` | `/api/v1/events?limit=N` | Recent power events; `N` is 1–500, default 100 |
| `GET` | `/api/v1/healthz` | API process health, not lab health |
| `GET` | `/api/v1/schema` | JSON Schema for the snapshot |

Static routes:

| Path | Content |
|---|---|
| `/` | `public/index.html` |
| `/css/styles.css` | Styles |
| `/js/*.js` | ES modules |

### `GET /api/v1/snapshot`

Returns one snapshot:

```json
{
  "schema_version": "1.0",
  "generated_at": "2026-12-12T18:30:00Z",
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
    "nodes_running": 12,
    "nodes_stopped": 0,
    "faults_active": 0,
    "power_condition": "NORMAL",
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

The full shape is defined by [`schema/snapshot.schema.json`](../schema/snapshot.schema.json).
The example is abridged; `nodes`, `networks`, `links`, `faults`, and `power`
are populated by the collector.

In mock mode, `?fixture=NAME` selects one of the fixtures in `fixtures/`.
In live mode, the query is rejected with `400`; the server always calls the
fixed `status-json` command for the active profile.

### `GET /api/v1/events?limit=N`

Returns a read-only event envelope:

```json
{
  "schema_version": "1.0",
  "generated_at": "2026-12-12T18:30:00Z",
  "read_only": true,
  "events": []
}
```

In mock mode, events come from the selected fixture's `power.events`.
In live mode, events come from the lab power-event log (`logs/power-events.log`
by default, or `OT_POWER_LOG` if set). Invalid `limit` values return `400`.

### `GET /api/v1/healthz`

```json
{
  "ok": true,
  "schema_version": "1.0",
  "read_only": true,
  "mode": "mock",
  "profile": "tier3-dc",
  "fixture": "all-running"
}
```

`fixture` is the active mock fixture; it is `null` in live mode. This reports
the API process, not lab health. A `200` here does not mean the lab is healthy.

### `GET /api/v1/schema`

Returns the JSON Schema document used to validate snapshots.

## Error shape

```json
{
  "error": "unknown fixture",
  "collector": "api",
  "status": 400
}
```

| Status | Meaning |
|---|---|
| `400` | Invalid fixture, limit, or mode-specific query |
| `404` | Unknown API route or static file |
| `405` | Method is not `GET` or `HEAD`; response includes `Allow: GET` |
| `503` | Snapshot or event collection failed; live mode fails closed |

Live mode never substitutes fixture data when the lab command fails. The UI
keeps the last good snapshot and shows a stale warning.

## Status semantics

| Field | Values | Rule |
|---|---|---|
| `node.state` | `running`, `stopped`, `paused`, `undefined`, `unknown` | Normalised from libvirt |
| `node.tier` | `mmr`, `fw`, `spine`, `leaf`, `server`, `bms`, `unknown` | From the active profile |
| `link` | `up`, `down`, `unknown` | Host interface state |
| `health.state` | `ok`, `degraded`, `failed`, `unknown` | `unknown` in v1 |
| `fault.confidence` | `confirmed`, `inferred` | `confirmed` only for direct reads |
| `lab.air_gap.enabled` | boolean | Configured Path A/B isolation setting |
| `lab.air_gap.between` | two network names | Pair from the active profile; not hardcoded by the UI |
| `power.condition` | `NORMAL`, `DEGRADED_FEED`, `DUAL_FEED_LOSS`, `HOLD`, `UNKNOWN` | Latest breaker event |
| `summary.partial` | boolean | True if any collector reported a notice |

Missing data is not healthy. Do not infer `ok` from an empty `errors` array.

## Security headers

Every response includes:

```text
Content-Security-Policy: default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'
X-Content-Type-Options: nosniff
X-Frame-Options: DENY
Referrer-Policy: no-referrer
Permissions-Policy: geolocation=(), microphone=(), camera=()
```

## Implementation notes

- Server: `server/dc3_ui.py`, Python 3 standard library only.
- No framework, bundler, package manager, or build step.
- The browser talks only to the same origin that served the page.
- The lab project is never written to.
- The UI project owns `fixtures/`, `schema/`, and `public/`.
- The lab-side contract is delivered separately as a patch; see
  [`docs/patch.md`](patch.md).
