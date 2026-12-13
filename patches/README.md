# Lab patches

This directory contains the lab-side changes produced by the UI project. The
lab is read-only from this workspace, so the patch is generated and tested
against a clean checkout but not applied here.

## Series

| Patch | Base commit | Purpose |
|---|---|---|
| `0001-project-status-json.patch` | `c8f2c75ac242abbb3c3e8c35fdec9d5183101edf` | Add the read-only `status-json` command |

## What the patch adds

- `lab-manager.sh --profile <profile> status-json`
- `lib/status_export.sh`: read-only record exporter
- `lib/status_json.py`: record parser and snapshot encoder
- `config.sh` and `profiles/tier3-dc/profile.conf`: optional `VM_TIER`
  reporting metadata
- `docs/ui-api.md`: read-only contract
- `README.md`: status API link
- `tests/run.sh` and `tests/test-status-json.py`: contract tests

The command never takes the lab lock and never changes VM, network, nftables,
tc, BMC, console, or overlay state. Missing permissions and collector failures
become `errors[]` and `unknown` values.

## Apply

```bash
cd /opt/qemu/datacenter-L-III
git apply --check /opt/qemu/datacenter-L-III_UI/patches/0001-project-status-json.patch
git apply /opt/qemu/datacenter-L-III_UI/patches/0001-project-status-json.patch
```

Apply to a clean checkout of the base commit. The lab working tree may contain
unrelated documentation changes that touch `README.md`; those are not part of
this patch and may need manual conflict resolution.

## Verify

```bash
cd /opt/qemu/datacenter-L-III
bash -n lab-manager.sh lib/status_export.sh
shellcheck -x lab-manager.sh lib/status_export.sh
python3 -m py_compile lib/status_json.py
python3 tests/test-status-json.py
./lab-manager.sh --profile tier3-dc status-json > /tmp/status.json
python3 -m json.tool /tmp/status.json >/dev/null
```

Expected contract values:

- `schema_version` is `1.0`
- `read_only` is `true`
- `lab.mock` is `false`
- `lab.profile` matches the requested profile
- `lab.collector` is `status-json/1.0`
- `lab.air_gap` names the isolation pair from the profile
- the tier3-dc roster has 12 nodes and 5 networks
- no `BMC_PASS`, `BMC_USER`, private key, or seed material appears

## Test evidence

Validated in a clean clone of the base commit:

- `git apply --check` and `git apply` succeed.
- `bash -n` and `shellcheck -x` pass for the changed shell files.
- `python3 tests/test-status-json.py` passes 9 tests.
- `./lab-manager.sh --profile tier3-dc status-json` returns valid JSON with
  12 nodes, 5 networks, 37 links, and `lab.mock: false`.
- Live UI mode against the patched clone returns the same roster and does not
  substitute fixture data.
- The CLI output contains no secret markers.

Not claimed:

- The full `tests/run.sh` gate is not green. It hits a pre-existing LLDP test
  failure caused by the unmanaged `wan` network under `set -e`/`pipefail`, and
  the render checks have unrelated pre-existing variable gaps. The status-json
  check runs before that point and passes. See
  [`../docs/patch.md`](../docs/patch.md#known-test-gate-issue).
- No live Tier-3 lab was mutated or booted for this test.

## Rollback

```bash
cd /opt/qemu/datacenter-L-III
git apply -R /opt/qemu/datacenter-L-III_UI/patches/0001-project-status-json.patch
```

## Safety

- The exporter uses read-only probes only.
- `sudo -n` is used only for `nft list` and `tc qdisc show`.
- The UI server passes only the profile name; it never forwards request data to
  the lab command.
- Do not commit lab binaries, keys, seeds, or live snapshots alongside patches.
