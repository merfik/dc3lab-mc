# Lab Patch — Historical Record

The read-only `status-json` lab patch is **already applied and committed** in this repository (commit `c8f2c75ac242abbb3c3e8c35fdec9d5183101edf`). This document is kept for historical reference.

---

## Patch Series

| Patch | Purpose |
|---|---|
| `0001-project-status-json.patch` | Add read-only `status-json` command, exporter, JSON encoder, docs, profile tier metadata, and test |

Base commit: `c8f2c75ac242abbb3c3e8c35fdec9d5183101edf`.

---

## What It Changes

| File | Change |
|---|---|
| `config.sh` | Declare optional `VM_TIER` reporting map |
| `lab-manager.sh` | Add `status-json` usage and dispatch |
| `lib/status_export.sh` | New read-only record exporter |
| `lib/status_json.py` | New record parser and snapshot encoder |
| `profiles/tier3-dc/profile.conf` | Add `VM_TIER` metadata for UI grouping |
| `docs/ui-api.md` | New read-only contract |
| `README.md` | Link the status API |
| `tests/run.sh` | Add status JSON contract check |
| `tests/test-status-json.py` | CLI and parser contract tests |

The command:
```bash
./lab-manager.sh --profile tier3-dc status-json
```
prints one JSON object to stdout. It never takes the lab lock and never mutates lab state. Missing permissions, absent BMCs, or stopped VMs become `errors[]` and `unknown` values, not fabricated healthy values.

---

## Verify (Already Applied)

```bash
cd /opt/qemu/datacenter-L-III
bash -n lab-manager.sh lib/status_export.sh
shellcheck -x lab-manager.sh lib/status_export.sh
python3 -m py_compile lib/status_json.py
python3 tests/test-status-json.py
./lab-manager.sh --profile tier3-dc status-json > /tmp/status.json
python3 -m json.tool /tmp/status.json >/dev/null
python3 - <<'PY'
import json
data = json.load(open('/tmp/status.json'))
assert data['read_only'] is True
assert data['schema_version'] == '1.0'
assert data['lab']['profile'] == 'tier3-dc'
assert data['summary']['nodes_total'] == 12
print('status-json contract OK')
PY
! grep -qE 'BMC_PASS|BEGIN OPENSSH|PRIVATE KEY' /tmp/status.json
```

---

## Rollback (If Ever Needed)

```bash
cd /opt/qemu/datacenter-L-III
git apply -R patches/0001-project-status-json.patch
```

Rollback removes the new files and restores `config.sh`, `lab-manager.sh`, `profiles/tier3-dc/profile.conf`, `README.md`, and `tests/run.sh` to the base commit state.

---

## Known Test-Gate Issue (Historical)

At the base commit, `tests/run.sh` aborted at a pre-existing LLDP check after the nested `managed` loop ended with the unmanaged `wan` network under `set -e` and `pipefail`. The patch added its status-json check before that point, so the new check ran, but the full gate still exited non-zero for the pre-existing reason. The full lab gate was not green at that commit. Fixing the harness was a separate change.

---

## Safety

- Exporter uses only read-only commands.
- `sudo -n` only for `nft list` and `tc show`; failure → warning record.
- No secret values emitted.
- No user-controlled arguments reach exporter from UI.
- Partial collection still produces valid JSON with `partial: true` and `errors[]`.
- UI never applies the patch itself.

---

## Archive

The patch file is archived at [`patches/0001-project-status-json.patch`](../patches/0001-project-status-json.patch) and [`patches/README.md`](../patches/README.md).