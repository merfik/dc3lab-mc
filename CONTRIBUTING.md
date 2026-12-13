# Contributing to Datacenter-L-III

Thanks for helping improve the lab. This repository is a portable KVM/libvirt test environment; changes that keep it reproducible, scoped, and safe are welcome.

Before changing code, read the [README](README.md), [Architecture](docs/architecture.md), and [Project rules](AGENTS.md).

## Development setup

### Host

The lab targets a Debian Linux host with KVM and libvirt. Other distributions may work, but `doctor` expects Debian package names and will warn on a different OS.

```bash
sudo apt-get update
sudo apt-get install -y \
  qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients \
  nftables iproute2 curl jq openssh-client python3 iputils-ping \
  xorriso acl socat python3-bcrypt ipmitool python3-virtualbmc pipx

# sushy-emulator is distributed through sushy-tools.
pipx install sushy-tools

# Optional, but needed for the full static gate.
sudo apt-get install -y shellcheck libxml2-utils
```

Ensure `~/.local/bin` is on `PATH` so `doctor` can find `sushy-emulator`; `pipx ensurepath` can add it. The current console shim uses `socat`. `xorriso` is required to build cloud-init seed ISOs. `qemu-nbd` and the NBD kernel module are used by `build-image`; load the module with `sudo modprobe nbd` if it is not already available.

The invoking user needs:

- Read/write access to `/dev/kvm`.
- Access to libvirt at `qemu:///system`.
- Passwordless `sudo -n` for the operations `lab-manager.sh` performs.

Run the authoritative preflight and follow its remediation messages:

```bash
./lab-manager.sh --profile tier3-dc doctor
```

### Tools and versions

| Tool | Requirement |
|---|---|
| Bash | 4 or newer; configuration uses associative arrays |
| Python 3 | 3.10 or newer; the power daemon uses PEP 604 union types |
| QEMU / libvirt | No pinned version; `doctor` checks commands, KVM, libvirt connectivity, bridge support, and ACLs |
| ShellCheck | Optional for running the gate; required for a clean ShellCheck result |
| xmllint | Optional; enables XML well-formedness checks |

### Base image

The repository does not bundle a Debian base image. Place a Debian amd64 cloud qcow2 at `master/master.qcow2`, or point `BUILD_IMAGE_SOURCE` at another image in `config.local.sh`. Treat it as read-only:

```bash
chmod 0444 master/master.qcow2
./lab-manager.sh build-image
```

`build-image` bakes `images/master-debian.qcow2` and `images/master-net.qcow2` from that source. The VM overlays are created later by `build`.

### IDE

Any editor is fine. There is no repository-specific IDE configuration or formatter. Recommended editor support:

- ShellCheck integration for Bash files.
- Markdown preview with GitHub Flavored Markdown and Mermaid support.
- YAML/XML syntax highlighting for the templates and configs.

### Verify the checkout

```bash
bash tests/run.sh
./lab-manager.sh --profile tier3-dc doctor
```

`doctor` may report baked images missing until `build-image` has run. That is expected on a fresh checkout.

## Reporting bugs

Use this template when filing a bug. Keep it specific enough that someone else can reproduce the failure.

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

What happened instead, including the full error output.

### Environment

- Commit: output of `git rev-parse HEAD`
- Host OS and kernel:
- QEMU / libvirt versions:
- Active profile:
- Affected VM or network:
- `./lab-manager.sh --profile <name> doctor` output:

### Logs

Relevant lines from `.state/events.log`, `.state/logs/`, or `logs/power-events.log`.
```

Redact `BMC_PASS`, private keys, `config.local.sh`, `.env`, and any real host or network details before posting. The lab defaults are disposable, but credentials and keys should still be treated as secrets.

## Suggesting enhancements

Include:

- The problem or lab scenario the change enables.
- The proposed behavior or interface.
- Alternatives you considered.
- Scope and safety impact: which tables, bridges, domains, and profiles are touched.
- Whether the change affects `base`, `tier3-dc`, or both.

Small, focused proposals are easier to review than broad rewrites.

## Pull requests

### Keep changes focused

- Branch from `main` and use a descriptive branch name.
- Make one logical change per pull request.
- Avoid unrelated formatting or refactoring.
- Keep operational scripts free of literal VM hostnames, lab IPs, bridge names, and absolute lab paths; put values in `config.sh` or the active profile.

### Run checks before opening

```bash
bash -n lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
shellcheck -x lab-manager.sh fault.sh lib/*.sh profiles/*/*.sh tests/run.sh
bash tests/run.sh
```

`tests/run.sh` is the project gate. If you change power policy or the daemon, also run:

```bash
python3 tests/test-power-daemon.py
```

For boot, network, provisioning, VM lifecycle, or BMC changes, validate on a lab host with `doctor`, `build`/`start`, `provision`, and `smoke-check` as appropriate. There is no CI workflow in this repository, so include the commands you ran and their results in the pull request.

### Update documentation

Update the relevant documentation when behavior changes:

- Root [README](README.md) for user-facing commands or requirements.
- [Architecture](docs/architecture.md) for topology, lifecycle, network, fault, or OT behavior.
- [Folder structure](docs/folder-structure.md) for file layout.
- [Development guide](docs/development-guide.md) for workflow or test changes.
- [Cabling matrix](profiles/tier3-dc/cabling.md) for NIC order, addressing, or wiring.

Use GitHub Flavored Markdown, language hints on fenced code blocks, and relative links.

### Pull request description

Include:

- What changed and why.
- The commands and checks you ran.
- Safety impact and scope.
- Documentation changes.
- Any known limitation or follow-up.

### Do not commit

- `.state/`, `images/`, `overlays/`, `keys/`, or `logs/*.log`.
- `master/*.qcow2`, `config.local.sh`, `.env`, or any secret.
- Generated XML, seeds, ISO files, or `__pycache__`.

## Review process

A maintainer reviews each pull request for:

- Correctness against the stated behavior.
- Safety boundaries: lab-owned tables, bridges, and domains only; no global firewall changes.
- Portability: no hardcoded lab paths, addresses, or hostnames.
- Test coverage and a green `tests/run.sh`.
- Documentation and cabling accuracy.

Named maintainers and a formal response SLA are not yet documented in the repository; reviews are handled on a best-effort basis. Expect feedback on scope, safety, or test evidence, and update the branch in response. A maintainer merges after the checks pass and review conversations are resolved.

## Other ways to help

- Reproduce bugs on another Debian host or after moving the repository to a different drive.
- Test the quick-start and troubleshooting instructions against a clean checkout.
- Improve the cabling matrix, architecture notes, or fault-drill explanations.
- Add a profile or drill for a scenario you need.
- Report documentation drift when a command, flag, or default no longer matches the code.

<!-- TODO: add a LICENSE file and contribution terms; no license is currently declared. -->
