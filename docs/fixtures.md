# Fixtures

Fixtures are read-only sample snapshots used for development without a running
lab. They are served in mock mode:

```bash
./run.sh --mock
```

The UI shows a persistent **Mock fixture data** banner whenever the snapshot has
`lab.mock: true`. A fixture is never presented as live lab state.

## Scenarios

| Fixture | Purpose |
|---|---|
| `all-running.json` | Healthy baseline; all roster nodes running, no faults, normal power |
| `partial.json` | Some nodes stopped/paused/undefined and collector notices present |
| `faults.json` | Partition, netem delay/loss, and link-down faults |
| `power-loss.json` | Dual-feed loss, fenced servers, dry-run disabled and armed events |
| `empty.json` | No nodes, unknown power, no events; empty-state coverage |

All fixtures follow [`schema/snapshot.schema.json`](../schema/snapshot.schema.json)
and the contract in [`SPEC.md`](../SPEC.md).

## Selecting a fixture

In mock mode, use the **Scenario** selector in the header. The browser requests:

```text
/api/v1/snapshot?fixture=partial
```

The server rejects an unknown fixture with `400`. In live mode, fixture
selection is unavailable and the query is rejected; the UI hides the selector.

## Editing fixtures

1. Change one fixture at a time.
2. Keep `schema_version` at `1.0`.
3. Keep `read_only` at `true`.
4. Keep `lab.mock` at `true`.
5. Update `summary` when changing node or fault counts.
6. Add a collector notice to `errors[]` when demonstrating partial data.
7. Run the tests:

   ```bash
   python3 -m unittest discover -s tests -v
   ```

The schema test checks required fields, types, enums, and summary consistency.
It does not prove that a fixture is realistic; values are illustrative.

## Fixture invariants

- Node IDs are unique.
- Network names are unique.
- Every `links[].source` names a node in `nodes[]`.
- Every `links[].network` names a network in `networks[]`.
- Every `node.networks[].name` names a network in `networks[]`.
- `node.oob_ip` matches the node's `oob` attachment when one exists.
- `summary.nodes_total` equals the number of nodes.
- `summary.nodes_running` equals the number of `running` nodes.
- `summary.faults_active` equals the number of active faults.
- `summary.partial` is true exactly when `errors[]` is non-empty.

## Adding a scenario

1. Copy the closest fixture.
2. Change only the fields needed for the scenario.
3. Add the new name to `FIXTURES` in `server/dc3_ui.py` and
   `public/js/app.js`.
4. Add a row to this document and to
   [`tests/browser-checklist.md`](../tests/browser-checklist.md).
5. Run the tests and check the new scenario in a browser.

Do not add live-lab snapshots to the repository. Keep real hostnames, addresses,
credentials, and screenshots out of fixtures.
