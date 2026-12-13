# Documentation

The root [README](../README.md) covers the project overview, quick start, and unified command reference. This directory holds the deeper references.

---

## Reading Paths

| I want to... | Start with |
|---|---|
| Understand the design | [Architecture](architecture.md) |
| Find a file or directory | [Folder structure](folder-structure.md) |
| Operate or change the lab | [Development guide](development-guide.md) |
| Contribute a fix or feature | [Contributing](../CONTRIBUTING.md) |
| Check intended wiring | [Tier-3 cabling matrix](../profiles/tier3-dc/cabling.md) |
| Work on power-to-compute | [OT README](../ot/README.md) and [power policy](../SPEC.md) |
| Read-only API reference | [API](api.md) |
| Control plane API reference | [Control API](control-api.md) |
| Mock fixture scenarios | [Fixtures](fixtures.md) |
| Testing & browser checklist | [Testing](testing.md) |
| Lab patch history | [Patch notes](patch.md) |

---

## Documents

| Document | Purpose |
|---|---|
| [Architecture](architecture.md) | System architecture, data flow, components, security boundaries |
| [Folder structure](folder-structure.md) | Annotated repository tree, entry points, generated state |
| [Development guide](development-guide.md) | Local setup, test gate, configuration changes, debugging, portability |
| [API](api.md) | DC3 Console read-only endpoints, snapshot contract, security headers |
| [Control API](control-api.md) | DC3 Control authenticated endpoints, action registry, job queue, audit |
| [Fixtures](fixtures.md) | Mock snapshot scenarios, invariants, how to add a scenario |
| [Testing](testing.md) | Test modules (lab gate + UI/Control), smoke tests, browser checklist |
| [Patch notes](patch.md) | Historical lab-side `status-json` patch (applied, committed) |

---

## Related References

- [Project rules](../AGENTS.md)
- [Product specification](../SPEC.md)
- [Tier-3 cabling matrix](../profiles/tier3-dc/cabling.md)
- [OT / BMS simulation](../ot/README.md)
- [Static test gate](../tests/run.sh)
- [Contributing guide](../CONTRIBUTING.md)

---

## Documentation Conventions

- GitHub Flavored Markdown.
- Every fenced code block has a language hint (`bash`, `text`, `python`, `mermaid`, `xml`, `json`, `markdown`).
- Links are relative to this repository.
- Content derived from scripts, configuration, and tests. Unverifiable details omitted or marked `<!-- TODO: ... -->`.
- The [cabling matrix](../profiles/tier3-dc/cabling.md) is the source of truth for NIC order and addressing. Architecture documents link to it instead of duplicating the full matrix.