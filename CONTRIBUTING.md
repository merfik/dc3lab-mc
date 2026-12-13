# Contributing to Datacenter-L-III

Thanks for helping improve the lab and its web consoles. This repository contains:

- **Lab** — Portable KVM/libvirt test environment (`lab-manager.sh`, `fault.sh`, `ot/`)
- **DC3 Console** — Read-only operations dashboard (`server/`, `public/`, `:8765`)
- **DC3 Control** — Authenticated control plane (`control/`, `:8766`)

Before changing code, read the [README](README.md), [Architecture](docs/architecture.md), and [Project rules](AGENTS.md).

---

## Development Setup

### Host Requirements

The lab targets a Debian Linux host with KVM and libvirt. Other distributions may work, but `doctor` expects Debian package names.

```bash
sudo apt-get update
sudo apt-get install -y \
  qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients \
  nftables iproute2 curl jq openssh-client python3 iputils-ping \
  xorriso acl socat python3-bcrypt ipmitool python3-virtualbmc pipx

# sushy-emulator via sushy-tools
pipx install sushy-tools
pipx ensurepath

# Optional, but needed for the full static gate
sudo apt-get install -y shellcheck libxml2-utils
```

Ensure `~/.local/bin` is on `PATH` so `doctor` can find `sushy-emulator`. The console shim uses `socat`. `xorriso` builds cloud-init seed ISOs. `qemu-nbd` and the NBD kernel module are used by `build-image`; load with `sudo modprobe nbd` if needed.

The invoking user needs:
- Read/write access to `/dev/kvm`
- Access to libvirt at `qemu:///system`
- Passwordless `sudo -n` for `lab-manager.sh` operations

Run the authoritative preflight:

```bash
./lab-manager.sh --profile tier3-dc doctor
```

### Tools & Versions

| Tool | Requirement |
|---|---|
| Bash | 4+ (associative arrays) |
| Python | 3.10+ (PEP 604 union types) |
| QEMU / libvirt | No pinned version; `doctor` checks commands, KVM, connectivity, bridges, ACLs |
| ShellCheck | Optional for gate; required for clean result |
| xmllint | Optional; enables XML well-formedness checks |

### Base Image

The repository does not bundle a Debian base image. Place a Debian amd64 cloud qcow2 at `master/master.qcow2`, or point `BUILD_IMAGE_SOURCE` in `config.local.sh`. Treat it as read-only:

```bash
chmod 0444 master/master.qcow2
./lab-manager.sh build-image
```

`build-image` bakes `images/master-debian.qcow2` and `images/master-net.qcow2`. VM overlays are created later by `build`.

### IDE

Any editor works. Recommended:
- ShellCheck integration for Bash
- Markdown preview with GFM + Mermaid
- YAML/XML syntax highlighting for templates/configs

### Verify Checkout

```bash
bash tests/run.sh              # Lab static gate
python3 -m unittest discover -s tests -v  # UI + Control tests
```

`doctor` may report baked images missing until `build-image` runs — expected on fresh checkout.

---

## Running the Stack

```bash
# Lab CLI
./run.sh lab doctor
./run.sh lab --profile tier3-dc build
./run.sh lab --profile tier3-dc start

# Read-only console (mock)
./run.sh console --mock

# Read-only console (live)
./run.sh console --live --profile tier3-dc

# Control plane (mock, fake mutations)
python3 -m control.manage_users alice --role operator
./run.sh control --mock

# Control plane (live, real mutations)
./run.sh control --live --profile tier3-dc --enable-mutations
```

---

## Reporting Bugs

Use this template. Keep it specific enough to reproduce.

```markdown
### Summary
One sentence describing the problem.

### Steps to reproduce
1. Exact command or sequence.
2. Profile and host used.
3. What happened.

### Expected behavior
What should have happened.

### Actual behavior
What happened instead, including full error output.

### Environment
- Commit: `git rev-parse HEAD`
- Host OS and kernel:
- QEMU / libvirt versions:
- Active profile:
- Affected VM or network:
- `./lab-manager.sh --profile <name> doctor` output:

### Logs
Relevant lines from `.state/events.log`, `.state/logs/`, or `logs/power-events.log`.
```

**Redact** `BMC_PASS`, private keys, `config.local.sh`, `.env`, and real host/network details before posting.

---

## Suggesting Enhancements

Include:
- The problem or lab scenario the change enables
- The proposed behavior or interface
- Alternatives considered
- Scope and safety impact: which tables, bridges, domains, profiles are touched
- Whether the change affects `base`, `tier3-dc`, or both
- For UI/Control: which screen, endpoint, or action is affected

Small, focused proposals are easier to review than broad rewrites.

---

## Pull Request Process

### Keep Changes Focused
- Branch from `main` with a descriptive name
- One logical change per PR
- Avoid unrelated formatting/refactoring
- **No hardcoded paths, IPs, hostnames, bridge names** in operational scripts — use `config.sh` or active profile

### Run Checks Before Submitting

```bash
# Lab static gate
bash -n lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
shellcheck -x lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
bash tests/run.sh
python3 tests/test-power-daemon.py

# UI + Control tests
python3 -m unittest discover -s tests -v
python3 -m compileall -q server control tests
bash -n run.sh
shellcheck -x run.sh
```

For boot, network, provisioning, VM lifecycle, or BMC changes, validate on a lab host with `doctor`, `build`/`start`, `provision`, `smoke-check` as appropriate. Include commands and results in the PR.

### Update Documentation
When behavior changes, update:
- [README](README.md) — user-facing commands/requirements
- [Architecture](docs/architecture.md) — topology, lifecycle, network, fault, OT, control plane
- [Folder structure](docs/folder-structure.md) — file layout
- [Development guide](docs/development-guide.md) — workflow, test changes
- [Cabling matrix](profiles/tier3-dc/cabling.md) — NIC order, addressing, wiring
- [SPEC.md](SPEC.md) — product scope, screens, API contracts
- [AGENTS.md](AGENTS.md) — project rules

Use GFM, language hints on fenced blocks, relative links.

### PR Description Must Include
- What changed and why
- Commands and checks run
- Safety impact and scope
- Documentation changes
- Known limitations or follow-ups

### Do Not Commit
- `.state/`, `images/`, `overlays/`, `keys/`, `logs/*.log`
- `master/*.qcow2`, `config.local.sh`, `.env`, any secret
- Generated XML, seeds, ISO files, `__pycache__`

---

## Review Process

Maintainers review for:
- Correctness against stated behavior
- Safety: lab-owned tables/bridges/domains only; no global firewall changes
- Portability: no hardcoded lab paths, addresses, hostnames
- Test coverage and green `tests/run.sh` + `python3 -m unittest discover -s tests`
- Documentation and cabling accuracy

Reviews on best-effort basis. Expect feedback on scope, safety, test evidence. Maintainer merges after checks pass and conversations resolve.

---

## Read-Only Boundary (DC3 Console)

DC3 Console (`:8765`) has **no write endpoints**. It only issues GET requests to a local read-only API. Do not add hidden write endpoints.

If you need control actions (start/stop VMs, fault injection, BMC actions), they belong in **DC3 Control** (`:8766`) with:
- Authentication & authorisation
- Confirmation dialogs
- Audit logging
- Threat model

---

## Other Ways to Help
- Reproduce bugs on another Debian host or after moving the repo
- Test quick-start/troubleshooting against a clean checkout
- Improve cabling matrix, architecture notes, fault-drill explanations
- Add a profile or drill for a scenario you need
- Report documentation drift when a command/flag/default no longer matches code

<!-- TODO: add a LICENSE file and contribution terms; no license is currently declared. -->