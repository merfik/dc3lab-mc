# Testing

The test suite uses only the Python standard library + shell. No Node, npm, browser driver, or build step required.

---

## Quick Run

```bash
cd /opt/qemu/datacenter-L-III

# Lab static gate (no VMs)
bash tests/run.sh

# Power daemon offline tests
python3 tests/test-power-daemon.py

# UI + Control unit & integration tests
python3 -m unittest discover -s tests -v

# Python bytecode compile check
python3 -m compileall -q server control tests

# Shell script linting
bash -n run.sh lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
shellcheck -x run.sh lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
```

If `shellcheck` not installed, skip; Python tests are primary gate. Install for full gate:
```bash
sudo apt-get install -y shellcheck libxml2-utils
```

---

## Test Modules

| File | Coverage |
|---|---|
| `tests/test_schema.py` | JSON Schema validation for every fixture; summary/relationship consistency; secret scan |
| `tests/test_server.py` | Read-only API: snapshot, events, healthz, schema, static files, 405 responses, path traversal, live-mode failure, power log reader |
| `tests/test_frontend.py` | Required files; no frameworks/build artifacts; no DOM HTML sinks; no hardcoded lab values; import resolution; run-script standards; read-only server construction |
| `tests/test_control_auth.py` | Auth, sessions, CSRF, rate limiting, login/logout |
| `tests/test_control_actions.py` | Action registry, validation, argv building, dry-run support |
| `tests/test_control_runner.py` | Fake mode, redaction, timeout, process-group kill |
| `tests/test_control_server.py` | Integration: login, preview, execute, jobs, audit, mutations disabled/enabled |
| `tests/browser-checklist.md` | Manual browser checks per screen and state |

### Schema Test Implementation

Implements JSON Schema subset: `type`, `required`, `properties`, `additionalProperties`, `items`, `enum`, `const`, `minimum`, `maximum`, `minLength`, `minItems`, `maxItems`, local `$ref`. Not every keyword implemented.

---

## Lab Static Gate (`bash tests/run.sh`)

Static; no VM boot. Checks:

1. Corrupted binaries not masquerading as shell scripts
2. `bash -n` for every tracked shell script
3. `shellcheck -x` when available
4. Default config validation & derived addresses
5. Negative validation: bad OOB IPs, duplicate BMC ports, bad overrides, invalid CIDRs, unknown networks, invalid boot modes, invalid roles
6. OOB network XML + static DHCP lease
7. Non-OOB managed networks remain DHCP-free in libvirt
8. Externally managed WAN never rendered
9. Path A / Path B air-gap rules present & scoped to `inet dc3_lab`
10. IPv4/CIDR helper behavior
11. Vendor image slot fallback
12. Offline power-to-compute policy, safety, CLI, fake-double tests
13. `tier3-dc` profile validation & 12-node roster
14. Operational scripts contain no literal VM hostnames/IPs; values in config
15. LLDP forwarding plans name only lab-managed bridges
16. Tier-3 provision rendering variable-driven & idempotent

**Do not weaken a check to make a change pass.** Fix config/behavior instead, or add regression test when check can't express new requirement.

---

## UI + Control Tests (`python3 -m unittest discover -s tests`)

### Static Source Rules

Frontend tests fail if `public/` contains:
- `innerHTML`, `outerHTML`, `insertAdjacentHTML`, `document.write`, `eval(`, `new Function`
- Framework names or build artifacts
- Hardcoded lab node names, IPs, bridge names, profile names
- Secret markers or external URLs

Server tests fail if live path uses `shell=True`, `os.system`, or method other than `GET`/`HEAD` for data access.

---

## Mock Smoke Test

```bash
./run.sh console --mock
```

Open <http://127.0.0.1:8765> and walk the checklist in `tests/browser-checklist.md`.

### Live Smoke Test (Read-Only Console)

```bash
./run.sh console --live --profile tier3-dc
```

Verify:
1. Header no longer shows mock banner; fixture selector hidden
2. `/api/v1/healthz` reports `"mode": "live"`
3. Snapshot arrives, or UI shows clear error (no fixture substitution)
4. No lab state changes after opening UI. Compare `virsh list --all` and `fault.sh status` before/after — unchanged.

### Live Smoke Test (Control Plane)

```bash
python3 -m control.manage_users alice --role operator
./run.sh control --live --profile tier3-dc --enable-mutations
```

Open <http://127.0.0.1:8766>, sign in, verify:
1. Manage tab shows actions; preview works
2. Execute with `--enable-mutations` → job queued → audit entry
3. Without `--enable-mutations` → 403 "mutations disabled"
4. Role enforcement: create viewer, verify cannot execute operator actions

---

## Manual Browser Checklist

Covers:
- Every screen and empty state
- Loading, stale, partial, error states
- Fixture switching (console)
- Keyboard navigation and focus
- Drawer open/close and `Esc`
- Colour-independent status labels
- Reduced motion
- 1024 px and 1280 px layouts
- No console errors
- No secret or private values in page or network panel

See [`../tests/browser-checklist.md`](../tests/browser-checklist.md).

---

## What Is Not Automated

- Real browser rendering pass
- Screen-reader output
- Contrast measurement in browser
- Live lab collection on every platform
- Interactive serial console

These are manual checks. Do not claim passing unless run.

---

## Static Source Rules

Frontend tests fail if `public/` contains:
- `innerHTML`, `outerHTML`, `insertAdjacentHTML`, `document.write`, `eval(`, `new Function`
- Framework names or build artifacts
- Hardcoded lab node names, IPs, bridge names, profile names
- Secret markers or external URLs

Server tests fail if live path uses `shell=True`, `os.system`, or method other than `GET`/`HEAD` for data access.

---

## Adding a Fixture

1. Copy closest fixture in `fixtures/`
2. Keep `schema_version` = `1.0`, `read_only` = `true`, `lab.mock` = `true`
3. Update `summary` when changing node/fault counts
4. Add collector notice to `errors[]` for partial data
5. Add name to `FIXTURES` in `server/lab_status.py` and `public/js/app.js`
6. Add row to `docs/fixtures.md` and `tests/browser-checklist.md`
7. Run tests & check new scenario in browser

**Do not add live-lab snapshots to repo.** Keep real hostnames, addresses, credentials, screenshots out of fixtures.