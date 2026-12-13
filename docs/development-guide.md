# Development guide

This is the working guide for changing the lab. For first-time host setup, see [CONTRIBUTING.md](../CONTRIBUTING.md). For design context, see [Architecture](architecture.md).

## 1. Fast feedback

Run these from the repository root:

```bash
# Full static gate
bash tests/run.sh

# Targeted power-policy tests
python3 tests/test-power-daemon.py

# Syntax and ShellCheck for scripts you changed
bash -n lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
shellcheck -x lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
```

`tests/run.sh` skips ShellCheck if it is not installed and skips XML well-formedness if `xmllint` is not installed. Install both for the full gate:

```bash
sudo apt-get install -y shellcheck libxml2-utils
```

## 2. What the test gate covers

`tests/run.sh` is static; it does not boot VMs. It currently checks:

1. Corrupted binaries are not masquerading as shell scripts.
2. `bash -n` for every tracked shell script.
3. `shellcheck -x` when available.
4. Default configuration validation and derived addresses.
5. Negative validation cases: bad OOB IPs, duplicate BMC ports, bad overrides, invalid CIDRs, unknown networks, invalid boot modes, and invalid roles.
6. OOB network XML and its static DHCP lease.
7. Non-OOB managed networks remain DHCP-free in libvirt.
8. The externally managed WAN is never rendered.
9. The Path A / Path B air-gap rules are present and scoped to `inet dc3_lab`.
10. IPv4/CIDR helper behavior.
11. Vendor image slot fallback.
12. Offline power-to-compute policy, safety, CLI, and fake-double tests.
13. `tier3-dc` profile validation and its 12-node roster.
14. Operational scripts contain no literal VM hostnames or IPs; values live in configuration.
15. LLDP forwarding plans name only lab-managed bridges.
16. Tier-3 provision rendering is variable-driven and idempotent.

Do not weaken a check to make a change pass. Fix the configuration or behavior instead, or add a regression test when the check cannot express the new requirement.

## 3. Manual lab validation

Static tests are necessary but not sufficient. For changes that affect boot, networking, provisioning, or BMC behavior, validate on the lab host:

```bash
./lab-manager.sh --profile tier3-dc doctor
./lab-manager.sh build-image          # first run or after changing the base
./lab-manager.sh --profile tier3-dc build
./lab-manager.sh --profile tier3-dc start
./lab-manager.sh --profile tier3-dc provision
./lab-manager.sh --profile tier3-dc smoke-check
./lab-manager.sh --profile tier3-dc status
```

Use `--host <vm>` to limit an operation to one VM while debugging. Use `console <vm>` for the OOB serial console.

For a fault change, start with a dry run, inject, inspect, and reset:

```bash
./fault.sh --profile tier3-dc --dry-run net-loss srv-main-01 10 --net path-a
./fault.sh --profile tier3-dc net-loss srv-main-01 10 --net path-a
./fault.sh --profile tier3-dc status
./fault.sh --profile tier3-dc reset
```

`fault.sh reset` removes injected network, link, and disk state. It does not power off or power on VMs by itself.

`lab-manager.sh reset` is a full rebuild: it recreates overlays, boots, provisions, and runs `smoke-check`. `destroy` removes the lab domains, BMC entries, overlays, keys, and console sockets; a full destroy also removes the lab networks. Both are destructive; `-y` skips the confirmation prompt for automation.

## 4. Configuration changes

### Precedence

The effective configuration is assembled in this order:

1. Defaults in `config.sh`.
2. `config.local.sh`, if present.
3. The active `profiles/<name>/profile.conf`.
4. Per-host defaults derived in `config.sh` (for example `VM_INDEX` and BMC ports).

The profile is sourced after `config.local.sh`, so the profile can override a local value. To change a value that the profile declares, use a copy of the profile or a custom profile rather than relying on `config.local.sh`.

### Validate configuration directly

`doctor` runs `config_validate`, but you can run it directly while iterating:

```bash
ACTIVE_PROFILE=tier3-dc bash -c '
  source ./config.sh
  source ./lib/logging.sh
  source ./lib/host.sh
  source ./lib/qcow2.sh
  source ./lib/net.sh
  source ./lib/ssh.sh
  source ./lib/bmc.sh
  config_validate
'
```

### Add or change a VM

Edit the active profile, not an operational script. At minimum:

- `VM_LIST` order (it defines `VM_INDEX`, NIC order, derived addresses, and BMC ports).
- `VM_ROLE`, `VM_NETS`, `VM_IP`, and `VM_MAC`.
- Optional overrides such as `VM_VCPU`, `VM_RAM_MB`, `VM_IMAGE`, `VM_BOOT_MODE`, `VM_BMC_DRIVER`, and `VM_NET_IP`.
- Fabric arrays and peer maps if the VM participates in the tier3 fabric.
- [cabling.md](../profiles/tier3-dc/cabling.md) if NIC order or wiring changes.

Requirements enforced by validation include unique OOB addresses, unique MACs (including derived per-NIC MACs), unique BMC ports, valid roles, valid boot modes, valid network membership, and non-colliding derived addresses.

### Add or change a network

Update the `NET_*` arrays in `config.sh` or the active profile:

- `NET_LIST`
- `NET_NAME`
- `NET_BRIDGE`
- `NET_CIDR`
- `NET_NAT`
- `NET_DHCP`
- `NET_MANAGED`

Add the network to the relevant `VM_NETS` entries. If the network participates in the air-gap, update `lib/net.sh` and the air-gap test in `tests/run.sh`. If it is externally managed, keep `NET_MANAGED=false` and provide its `NET_NAME`.

`net-reload` requires all lab VMs to be stopped. With the default `NET_ISOLATE=true`, it refuses because recreating the scoped `inet dc3_lab` table in place is not supported; use a rebuild path for network changes.

### Add a profile

Create `profiles/<name>/` with:

- `profile.conf` defining `PROFILE_NAME`, `PROFILE_DESCRIPTION`, the roster, and profile-specific values.
- `provision.sh` for guest configuration.
- `health.sh` defining `profile_health_check`.
- Optional helpers such as `guest-fabric.sh`, `path-health.sh`, and `drills.sh`.

Then run:

```bash
./lab-manager.sh --profile my-profile doctor
bash tests/run.sh
```

`tests/run.sh` explicitly validates `tier3-dc`; add targeted assertions for a new profile if it introduces new invariants.

### Vendor images

`VM_IMAGE` names without a slash resolve inside `IMAGES_DIR`; names with a slash are relative to `LAB_ROOT`. If a vendor image is absent, `VM_IMAGE_FALLBACK` is used when set, and `doctor` warns. Place the vendor qcow2 in `images/` and make it read-only before building:

```bash
# The tier3-dc firewall slots expect fw-opnsense.qcow2.
chmod 0444 images/fw-opnsense.qcow2
```

Substitute the actual slot filename for a different vendor image. Do not edit a base image in place; create a new image and rebuild overlays.

## 5. Lifecycle and fault changes

### `lab-manager.sh`

- Add the command to the `usage` text.
- Add it to the appropriate case lists near the bottom of the script.
- Source values from configuration; do not add hostnames, IPs, bridges, or absolute lab paths.
- Use `vm_require`, `target_hosts`, and the existing lib helpers.
- Use `lock_lab` for mutations.
- Add or extend a test when the behavior is statically checkable.

### `fault.sh`

- Add the command to `usage`.
- Validate the target with `vm_require`, and validate the network with the existing helpers.
- Resolve the interface from configuration, not from a hardcoded `vnet*` name.
- Implement a `--dry-run` branch before any mutation.
- Scope nftables changes to `NFT_FAULT_TABLE` and `tc`/link changes to lab interfaces or lab domains.
- Extend `status` and `reset` so the fault is observable and removable.
- Add an offline test where possible.

Do not add global firewall flushes, changes to non-lab bridges, or operations on domains outside `VM_LIST`.

## 6. Debugging

Start with the built-in views:

```bash
./lab-manager.sh --profile tier3-dc doctor
./lab-manager.sh --profile tier3-dc status
./lab-manager.sh --profile tier3-dc smoke-check
./fault.sh --profile tier3-dc status
```

Useful artifacts and commands:

| Artifact | What it shows |
|---|---|
| `.state/events.log` | Lab lifecycle event log |
| `.state/logs/oob-console-<host>.log` | OOB console shim output |
| `.state/logs/sushy-emulator.log` | Redfish emulator output |
| `logs/power-events.log` | Power-daemon JSONL events |
| `virsh -c qemu:///system list --all` | Domain state |
| `virsh -c qemu:///system net-list --all` | libvirt network state |
| `qemu-img info overlays/<host>.qcow2` | Overlay and backing-file state |
| `nft list table inet dc3_lab` | Air-gap rules |
| `nft list table inet dc3_lab_fault` | Injected partition rules |
| `tc qdisc show dev <tap>` | Injected delay/loss on a lab interface |

Firewall and traffic-control inspection may require root; use `sudo -n` if your user lacks the required capabilities.

For script-level debugging, run the command under `bash -x`:

```bash
bash -x ./lab-manager.sh --profile tier3-dc --host srv-main-01 status
```

For a single guest, use the OOB console first. If SSH is unreachable but the domain is running, check the cloud-init seed, the OOB lease, and the per-host key under `keys/`.

## 7. Portability checks

The repository is designed to move without path rewrites. After a relocation or rename:

1. Confirm the base image is still read-only:
   ```bash
   stat -c '%a %n' images/master-debian.qcow2 images/master-net.qcow2
   ```
2. Start a VM and confirm the overlay still points at a relative backing path:
   ```bash
   ./lab-manager.sh --profile tier3-dc --host srv-main-01 start
   qemu-img info overlays/srv-main-01.qcow2 | grep 'backing file'
   ```
3. Run the health check:
   ```bash
   ./lab-manager.sh --profile tier3-dc smoke-check
   ```

Overlays are created with `qemu-img create -b <relative-path>`, and `start` runs a metadata-only `qemu-img rebase -u` before boot. If the backing path is absolute or points outside `overlays/`, fix the overlay before continuing. Do not move a running lab.

## 8. Documentation changes

- Use GitHub Flavored Markdown.
- Give every fenced block a language hint (`bash`, `text`, `python`, `mermaid`, `xml`, `json`, or `markdown`).
- Use relative links. Do not link to a local absolute path.
- Derive claims from scripts, configuration, or tests. If a detail cannot be verified, omit it or add `<!-- TODO: ... -->`.
- Keep the root [README](../README.md) as the front door and put depth in `docs/`.
- Link to the [cabling matrix](../profiles/tier3-dc/cabling.md) instead of duplicating the full NIC matrix.
- Update cross-links when a file moves.

A quick relative-link check:

```bash
python3 - <<'PY'
import pathlib, re, sys
root = pathlib.Path(".").resolve()
files = [root / "README.md", root / "CONTRIBUTING.md", *sorted((root / "docs").glob("*.md"))]
bad = []
for path in files:
    text = path.read_text(encoding="utf-8")
    for target in re.findall(r"\[[^\]]+\]\(([^)#]+)(?:#[^)]+)?\)", text):
        if "://" in target or target.startswith("mailto:"):
            continue
        if not (path.parent / target).resolve().exists():
            bad.append(f"{path.relative_to(root)} -> {target}")
if bad:
    print("\n".join(bad))
    sys.exit(1)
print("relative links OK")
PY
```

## 9. Definition of done

- [ ] `bash -n` passes for every modified shell script.
- [ ] `shellcheck -x` reports zero errors for every modified shell script.
- [ ] `bash tests/run.sh` reports zero failures.
- [ ] `config_validate` passes for the active profile.
- [ ] New or changed behavior has a static test when possible.
- [ ] Fault changes are exercised and `fault.sh reset` restores the baseline.
- [ ] Documentation is updated, including relative links and code-block language hints.
- [ ] Topology or wiring changes update [cabling.md](../profiles/tier3-dc/cabling.md).
- [ ] No generated state, keys, secrets, `config.local.sh`, or `.env` is staged.
- [ ] No hardcoded VM hostnames, lab IPs, bridges, or absolute lab paths were added to operational scripts.
- [ ] A relocation/portability check was run when paths or backing behavior changed.
