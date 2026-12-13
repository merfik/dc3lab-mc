# Browser checklist

Manual checks for DC3 Console. Mark an item only after observing it in a real
browser against the stated mode.

## Setup

- [ ] `python3 -m unittest discover -s tests -v` passes.
- [ ] `./run.sh --mock` starts on `http://127.0.0.1:8765`.
- [ ] Browser console has no errors or failed requests on first load.
- [ ] The header shows **read-only**.
- [ ] The mock banner says the data is not live.
- [ ] The fixture selector is visible in mock mode.

## Overview

- [ ] Summary cards show node counts, active faults, power condition, air-gap,
  and snapshot completeness.
- [ ] Network plane rows show attached/up/down/unknown counts.
- [ ] Active faults list matches the fixtures.
- [ ] Power summary shows condition, Path A/B, daemon state, armed, and dry-run.
- [ ] Collector notices appear for the partial fixture.
- [ ] Partial data shows a warning banner, not a healthy-looking page.

## Topology

- [ ] Every network in the snapshot has a column with name and CIDR.
- [ ] Every node appears in its tier group.
- [ ] Attachment dots match the attachment matrix.
- [ ] Path A and Path B are visually distinct.
- [ ] The air-gap boundary is visible and its on/off state matches the snapshot.
- [ ] OOB is visually separated as a management lane.
- [ ] The attachment matrix has the same rows as the diagram.
- [ ] Clicking a node opens the detail drawer.
- [ ] `Tab` reaches node rows; `Enter` and `Space` open the drawer.

## Nodes

- [ ] The table lists every node.
- [ ] Search matches node, role, address, MAC, and interface values.
- [ ] Tier and state filters combine correctly.
- [ ] Clear filters restores the full list.
- [ ] Empty filter result shows a clear empty state.
- [ ] Fault badges count only faults that touch the node.
- [ ] Row click opens the drawer.
- [ ] Row `Tab`/`Enter` opens the drawer.
- [ ] Selected row is visually marked.

## Node detail

- [ ] Identity fields match the table.
- [ ] Every NIC row shows network, NIC index, address, MAC, host interface, and
  link state.
- [ ] External/DHCP networks show `external / DHCP`, not a fake address.
- [ ] BMC driver, address, port, state, and alternates are shown.
- [ ] Console port and state are shown.
- [ ] Console command uses the snapshot profile and node ID.
- [ ] Copy command copies the exact text and reports success or failure.
- [ ] Power feeds and fenced flag are shown.
- [ ] Node power events are filtered correctly.
- [ ] `Esc` closes the drawer.
- [ ] Backdrop click closes the drawer.
- [ ] Focus returns to the row that opened the drawer.

## Faults

- [ ] Active faults show kind, scope, confidence, source, and raw detail.
- [ ] Empty fixture shows "No active lab faults observed".
- [ ] Recovery guidance is text only; there is no reset button.
- [ ] No action button mutates lab state.

## Power and OT

- [ ] Condition, Path A, Path B, daemon mode, and fenced count are shown.
- [ ] Fenced targets list matches the fixture events.
- [ ] Dry-run is explicit when `dry_run` is true.
- [ ] Armed is explicit when `armed` is true.
- [ ] Event timeline is newest first.
- [ ] Empty fixture shows an empty event state.
- [ ] No breaker or fencing control is present.

## About

- [ ] Profile, repository, commit, collector, schema version, generated time,
  and mode are shown.
- [ ] Mock mode is labeled as mock fixture data.
- [ ] Read-only boundary is stated.
- [ ] Air-gap state and pair are shown.
- [ ] Data sources and limitations are shown.
- [ ] Collection notices appear when present.

## States

- [ ] First load shows skeletons, not an empty topology.
- [ ] Stop the mock server and keep the page open: after three failed polls,
  the stale banner appears and the last good data remains.
- [ ] Start the server again and press **Refresh**: stale warning clears.
- [ ] Load with the server down: error state is clear and no fixture data is
  substituted.
- [ ] `empty.json` renders every screen without crashing.
- [ ] `partial.json` marks missing values as unknown.
- [ ] `faults.json` shows all expected faults.
- [ ] `power-loss.json` shows fenced targets and dual-feed loss.
- [ ] Switching fixtures updates the page and closes the drawer.

## Accessibility

- [ ] Keyboard reaches every tab, filter, row, and drawer control.
- [ ] Focus is always visible.
- [ ] Tabs use `aria-current`.
- [ ] Drawer is announced as a dialog and traps focus.
- [ ] `Esc` closes the dialog.
- [ ] Status is never conveyed by colour alone.
- [ ] Tables have captions and header cells.
- [ ] Freshness and error banners are announced.
- [ ] `prefers-reduced-motion` disables shimmer and transitions.
- [ ] Text remains readable at 200% zoom.
- [ ] No horizontal page scroll at 1024 px; wide tables scroll locally.

## Responsive

- [ ] 1280 px: two-column panels and full table.
- [ ] 1024 px: layout remains usable; tables scroll inside their container.
- [ ] Narrow viewport: header controls wrap; drawer is full width.

## Security and privacy

- [ ] Network panel shows only `GET` requests to `/api/v1/` and static files.
- [ ] No request contains `BMC_PASS`, `BMC_USER`, a private key, or a seed.
- [ ] No secret appears in the DOM, console, local storage, or screenshots.
- [ ] No external origin is contacted.
- [ ] `POST`, `PUT`, `PATCH`, `DELETE`, and `OPTIONS` return `405` with
  `Allow: GET`.
- [ ] Path traversal attempts return `404`.
- [ ] The API is bound to `127.0.0.1` unless an authenticated proxy is used.

## Live-mode check

- [ ] The lab patch is applied and `status-json` returns valid JSON.
- [ ] `./run.sh --live --profile tier3-dc` starts.
- [ ] The mock banner is absent and the fixture selector is hidden.
- [ ] Health reports `"mode": "live"`.
- [ ] The snapshot matches `status-json` at the same time.
- [ ] Stopping the lab command produces a clear error, not fixture data.
- [ ] Lab state is unchanged after using the UI.
