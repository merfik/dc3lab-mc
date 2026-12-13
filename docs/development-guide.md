# Development Guide

This is the working guide for changing the **Lab**, **DC3 Console**, or **DC3 Control**. For first-time host setup, see [CONTRIBUTING.md](../CONTRIBUTING.md). For design context, see [Architecture](architecture.md).

---

## 1. Fast Feedback

Run these from the repository root (`/opt/qemu/datacenter-L-III`):

```bash
# Lab static gate (no VMs)
bash tests/run.sh

# Targeted power-policy tests
python3 tests/test-power-daemon.py

# UI + Control unit & integration tests
python3 -m unittest discover -s tests -v

# Syntax & ShellCheck for shell scripts
bash -n run.sh lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
shellcheck -x run.sh lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh

# Python bytecode compile check
python3 -m compileall -q server control tests
```

`tests/run.sh` skips ShellCheck if not installed and skips XML well-formedness if `xmllint` not installed. Install for full gate:

```bash
sudo apt-get install -y shellcheck libxml2-utils
```

---

## 2. What the Test Gate Covers

### Lab Static Gate (`bash tests/run.sh`)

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
16. Tier-3 provision rendering is variable-driven & idempotent

**Do not weaken a check to make a change pass.** Fix config/behavior instead, or add regression test when check can't express new requirement.

### UI + Control Tests (`python3 -m unittest discover -s tests`)

| Module | Coverage |
|---|---|
| `test_schema.py` | JSON Schema validation for every fixture; summary/relationship consistency; secret scan |
| `test_server.py` | Snapshot, events, healthz, schema, static files, 405 responses, path traversal, live-mode failure, power log reader |
| `test_frontend.py` | Required files; no frameworks/build artifacts; no DOM HTML sinks; no hardcoded lab values; import resolution; run-script standards; read-only server construction |
| `test_control_auth.py` | Auth, sessions, CSRF, rate limiting, login/logout |
| `test_control_actions.py` | Action registry, validation, argv building, dry-run support |
| `test_control_runner.py` | Fake mode, redaction, timeout, process-group kill |
| `test_control_server.py` | Integration: login, preview, execute, jobs, audit, mutations disabled/enabled |
| `browser-checklist.md` | Manual browser checks per screen/state |

**Static source rules** — frontend tests fail if `public/` contains:
- `innerHTML`, `outerHTML`, `insertAdjacentHTML`, `document.write`, `eval(`, `new Function`
- Framework names or build artifacts
- Hardcoded lab node names, IPs, bridge names, profile names
- Secret markers or external URLs

**Server tests fail** if live path uses `shell=True`, `os.system`, or method other than `GET`/`HEAD` for data access.

---

## 3. Manual Lab Validation

Static tests necessary but not sufficient. For changes affecting boot, networking, provisioning, BMC:

```bash
./lab-manager.sh --profile tier3-dc doctor
./lab-manager.sh build-image          # first run or after changing base
./lab-manager.sh --profile tier3-dc build
./lab-manager.sh --profile tier3-dc start
./lab-manager.sh --profile tier3-dc provision
./lab-manager.sh --profile tier3-dc smoke-check
./lab-manager.sh --profile tier3-dc status
```

Use `--host <vm>` to limit to one VM while debugging. Use `console <vm>` for OOB serial console.

For fault changes, dry-run → inject → inspect → reset:

```bash
./fault.sh --profile tier3-dc --dry-run net-loss srv-main-01 10 --net path-a
./fault.sh --profile tier3-dc net-loss srv-main-01 10 --net path-a
./fault.sh --profile tier3-dc status
./fault.sh --profile tier3-dc reset
```

`fault.sh reset` removes injected network/link/disk state; does not power VMs.

`lab-manager.sh reset` = full rebuild (recreate overlays, boot, provision, smoke-check). `destroy` = remove domains, BMC, overlays, keys, sockets, networks. Both destructive; `-y` skips confirmation.

---

## 4. Running the Servers

### DC3 Console (Read-Only, :8765)

```bash
# Mock mode (no lab required)
./run.sh console --mock

# Live mode (requires lab)
./run.sh console --live --profile tier3-dc
```

Open <http://127.0.0.1:8765>. Fixture selector in header: `all-running`, `partial`, `faults`, `power-loss`, `empty`.

### DC3 Control (Authenticated, :8766)

```bash
# Create operator (once)
python3 -m control.manage_users alice --role operator

# Mock mode (fake mutations, safe for dev)
./run.sh control --mock

# Live mode with real mutations
./run.sh control --live --profile tier3-dc --enable-mutations
```

Open <http://127.0.0.1:8766>. Sign in → Manage / Jobs / Audit tabs.

### Server Options

```bash
./run.sh console [--mock|--live] [--fixture NAME] [--lab-root PATH] [--profile NAME] [--bind ADDR] [--port PORT] [--timeout SEC]
./run.sh control [--mock|--live] [--fixture NAME] [--lab-root PATH] [--profile NAME] [--bind ADDR] [--port PORT] [--timeout SEC] [--enable-mutations]
```

Defaults: mode=`mock`, fixture=`all-running`, bind=`127.0.0.1`, console port=`8765`, control port=`8766`, profile=`tier3-dc`, lab root=`DC3_LAB_ROOT` or `..`, timeout=`10` sec.

---

## 5. Configuration Changes

### Precedence

Effective config assembled in order:

1. Defaults in `config.sh`
2. `config.local.sh` (if present)
3. Active `profiles/<name>/profile.conf`
4. Per-host defaults derived in `config.sh` (`VM_INDEX`, BMC ports)

Profile sourced after `config.local.sh` → profile can override local. To change a profile-declared value, use a profile copy or custom profile (not `config.local.sh`).

### Validate Configuration Directly

`doctor` runs `config_validate`; run directly while iterating:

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

### Add/Change a VM

Edit active profile, not operational scripts. Minimum:
- `VM_LIST` order (defines `VM_INDEX`, NIC order, derived addresses, BMC ports)
- `VM_ROLE`, `VM_NETS`, `VM_IP`, `VM_MAC`
- Optional: `VM_VCPU`, `VM_RAM_MB`, `VM_IMAGE`, `VM_BOOT_MODE`, `VM_BMC_DRIVER`, `VM_NET_IP`
- Fabric arrays/peer maps if VM participates in tier3 fabric
- [cabling.md](../profiles/tier3-dc/cabling.md) if NIC order/wiring changes

Validation enforces: unique OOB addresses, unique MACs (incl. derived per-NIC), unique BMC ports, valid roles/boot modes/network membership, non-colliding derived addresses.

### Add/Change a Network

Update `NET_*` arrays in `config.sh` or active profile:
- `NET_LIST`, `NET_NAME`, `NET_BRIDGE`, `NET_CIDR`, `NET_NAT`, `NET_DHCP`, `NET_MANAGED`

Add network to relevant `VM_NETS`. If participates in air-gap, update `lib/net.sh` and air-gap test in `tests/run.sh`. If externally managed, `NET_MANAGED=false` + provide `NET_NAME`.

`net-reload` requires all lab VMs stopped. With `NET_ISOLATE=true` (default), refuses (scoped `inet dc3_lab` table recreated in-place unsupported; use rebuild path).

### Add a Profile

Create `profiles/<name>/` with:
- `profile.conf` → `PROFILE_NAME`, `PROFILE_DESCRIPTION`, roster, profile-specific values
- `provision.sh` → guest configuration
- `health.sh` → `profile_health_check`
- Optional: `guest-fabric.sh`, `path-health.sh`, `drills.sh`

Then:
```bash
./lab-manager.sh --profile my-profile doctor
bash tests/run.sh
```

`tests/run.sh` explicitly validates `tier3-dc`; add targeted assertions for new profile invariants.

### Vendor Images

`VM_IMAGE` names without slash → resolve in `IMAGES_DIR`; with slash → relative to `LAB_ROOT`. If vendor image absent, `VM_IMAGE_FALLBACK` used when set; `doctor` warns. Place vendor qcow2 in `images/`, make read-only before build:

```bash
chmod 0444 images/fw-opnsense.qcow2
```

Substitute actual slot filename. Don't edit base image in place; create new image, rebuild overlays.

---

## 6. Lifecycle & Fault Changes

### `lab-manager.sh`

- Add command to `usage` text
- Add to case lists near bottom
- Source values from config; no hostnames/IPs/bridges/absolute paths
- Use `vm_require`, `target_hosts`, existing lib helpers
- Use `lock_lab` for mutations
- Add/extend test when statically checkable

### `fault.sh`

- Add command to `usage`
- Validate target with `vm_require`, network with helpers
- Resolve interface from config (not hardcoded `vnet*`)
- Implement `--dry-run` branch before mutation
- Scope nftables to `NFT_FAULT_TABLE`, `tc`/link to lab interfaces/domains
- Extend `status` + `reset` so fault observable & removable
- Add offline test where possible

**Never:** global firewall flushes, non-lab bridges, domains outside `VM_LIST`.

---

## 7. Debugging

Start with built-in views:

```bash
./lab-manager.sh --profile tier3-dc doctor
./lab-manager.sh --profile tier3-dc status
./lab-manager.sh --profile tier3-dc smoke-check
./fault.sh --profile tier3-dc status
```

### Useful Artifacts & Commands

| Artifact | Shows |
|---|---|
| `.state/events.log` | Lab lifecycle event log |
| `.state/logs/oob-console-<host>.log` | OOB console shim output |
| `.state/logs/sushy-emulator.log` | Redfish emulator output |
| `logs/power-events.log` | Power-daemon JSONL events |
| `virsh -c qemu:///system list --all` | Domain state |
| `virsh -c qemu:///system net-list --all` | libvirt network state |
| `qemu-img info overlays/<host>.qcow2` | Overlay + backing-file state |
| `nft list table inet dc3_lab` | Air-gap rules |
| `nft list table inet dc3_lab_fault` | Injected partition rules |
| `tc qdisc show dev <tap>` | Injected delay/loss on lab interface |

Firewall/TC inspection may need root; use `sudo -n` if user lacks capabilities.

### Script-Level Debugging

```bash
bash -x ./lab-manager.sh --profile tier3-dc --host srv-main-01 status
```

### Single Guest Debugging

OOB console first. If SSH unreachable but domain running → check cloud-init seed, OOB lease, per-host key under `keys/`.

---

## 8. Portability Checks

Repo designed to move without path rewrites. After relocation/rename:

1. Confirm base image still read-only:
   ```bash
   stat -c '%a %n' images/master-debian.qcow2 images/master-net.qcow2
   ```
2. Start VM, confirm overlay points at relative backing path:
   ```bash
   ./lab-manager.sh --profile tier3-dc --host srv-main-01 start
   qemu-img info overlays/srv-main-01.qcow2 | grep 'backing file'
   ```
3. Run health check:
   ```bash
   ./lab-manager.sh --profile tier3-dc smoke-check
   ```

Overlays created with `qemu-img create -b <relative-path>`. `start` runs metadata-only `qemu-img rebase -u` before boot. If backing path absolute or outside `overlays/`, fix overlay before continuing. **Do not move a running lab.**

---

## 9. Documentation Changes

- GitHub Flavored Markdown
- Every fenced block has language hint (`bash`, `text`, `python`, `mermaid`, `xml`, `json`, `markdown`)
- Relative links only; no local absolute paths
- Derive claims from scripts/config/tests. Unverifiable → omit or `<!-- TODO: ... -->`
- Keep root [README](../README.md) as front door; depth in `docs/`
- Link to [cabling matrix](../profiles/tier3-dc/cabling.md) instead of duplicating NIC matrix
- Update cross-links when file moves

Quick relative-link check:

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

---

## 10. Definition of Done

- [ ] `bash -n` passes for every modified shell script
- [ ] `shellcheck -x` reports zero errors for every modified shell script
- [ ] `bash tests/run.sh` reports zero failures
- [ ] `config_validate` passes for active profile
- [ ] New/changed behaviour has static test when possible
- [ ] Fault changes exercised and `fault.sh reset` restores baseline
- [ ] Documentation updated (relative links + code-block language hints)
- [ ] Topology/wiring changes update [cabling.md](../profiles/tier3-dc/cabling.md)
- [ ] No generated state, keys, secrets, `config.local.sh`, `.env` staged
- [ ] No hardcoded VM hostnames, lab IPs, bridges, absolute lab paths added to operational scripts
- [ ] Portability check run when paths/backing behaviour changed
- [ ] `python3 -m unittest discover -s tests -v` passes
- [ ] `python3 -m compileall -q server control tests` passes