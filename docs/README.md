# Documentation

The root [README](../README.md) covers the project overview and quick start. This directory holds the deeper references.

## Reading paths

| I want to... | Start with |
|---|---|
| Understand the design | [Architecture](architecture.md) |
| Find a file or directory | [Folder structure](folder-structure.md) |
| Operate or change the lab | [Development guide](development-guide.md) |
| Contribute a fix or feature | [Contributing](../CONTRIBUTING.md) |
| Check intended wiring | [Tier-3 cabling matrix](../profiles/tier3-dc/cabling.md) |
| Work on power-to-compute | [OT README](../ot/README.md) and [power policy](../SPEC.md) |

## Documents

- [Architecture](architecture.md) — components, lifecycle, network planes, fault engine, and OT policy.
- [Folder structure](folder-structure.md) — annotated tree, entry points, and generated state.
- [Development guide](development-guide.md) — test gate, configuration changes, debugging, and portability checks.
- [Contributing](../CONTRIBUTING.md) — setup, bug reports, enhancements, pull requests, and review.

## Related references

- [Project rules](../AGENTS.md)
- [Power-to-compute truth table](../SPEC.md)
- [Tier-3 cabling matrix](../profiles/tier3-dc/cabling.md)
- [OT / BMS simulation](../ot/README.md)
- [Static test gate](../tests/run.sh)

## Documentation conventions

- GitHub Flavored Markdown.
- Every fenced code block has a language hint (`bash`, `text`, `python`, `mermaid`, `xml`, `json`, or `markdown`).
- Links are relative to this repository.
- Content is derived from the scripts, configuration, and tests. Unverifiable details are omitted or marked with `<!-- TODO: ... -->`.
- The [cabling matrix](../profiles/tier3-dc/cabling.md) is the source of truth for NIC order and addressing. Architecture documents link to it instead of duplicating the full matrix.
