import {
  asText,
  badgeClass,
  collectFencedTargets,
  consoleCommand,
  countLinks,
  dotClass,
  eventDetail,
  eventLabel,
  eventMatchesNode,
  faultTouchesNode,
  faultsForNode,
  formatDateTime,
  formatPort,
  nodeTierLabel,
  relativeAge,
  resetCommand,
  titleCase,
  toneForCondition,
  toneForDaemon,
  toneForEvent,
  toneForFeed,
  toneForLink,
  toneForNodeState,
  toneForSeverity,
} from "./format.js";

function clear(element) {
  if (element) {
    element.replaceChildren();
  }
}

function element(tag, className = "", text = undefined) {
  const node = document.createElement(tag);
  if (className) {
    node.className = className;
  }
  if (text !== undefined) {
    node.textContent = text;
  }
  return node;
}

function badge(text, tone, extraClass = "") {
  const node = element("span", `${badgeClass(tone)}${extraClass ? ` ${extraClass}` : ""}`, text);
  return node;
}

function stateWithDot(text, tone) {
  const wrap = element("span", "state-cell");
  wrap.append(element("span", dotClass(tone)));
  wrap.append(element("span", "", text));
  return wrap;
}

function detailItem(label, value, options = {}) {
  const item = element("div", "detail-item");
  item.append(element("span", "detail-label", label));
  const valueNode = element("span", `detail-value${options.mono ? " code" : ""}`, asText(value));
  item.append(valueNode);
  return item;
}

function emptyState(title, message) {
  const wrap = element("div", "empty-state");
  wrap.append(element("strong", "", title));
  if (message) {
    wrap.append(element("span", "", message));
  }
  return wrap;
}

function panel(title) {
  const section = element("section", "panel");
  section.append(element("h3", "", title));
  return section;
}

function faultCard(fault, snapshot) {
  const card = element("article", "fault-card");
  const header = element("div", "fault-card-header");
  header.append(element("span", "fault-kind", titleCase(asText(fault.kind, "fault"))));
  header.append(badge(asText(fault.confidence, "unknown"), fault.confidence === "confirmed" ? "info" : "warn"));
  card.append(header);
  card.append(element("div", "fault-scope", asText(fault.scope)));
  const meta = element("div", "fault-meta");
  meta.append(badge(`source: ${asText(fault.source)}`, "idle"));
  meta.append(badge(fault.active ? "active" : "inactive", fault.active ? "bad" : "idle"));
  card.append(meta);

  if (fault.detail) {
    const details = element("details", "fault-detail");
    details.append(element("summary", "", "Raw detail"));
    const pre = element("pre", "", asText(fault.detail));
    details.append(pre);
    card.append(details);
  }

  const recovery = element("div", "recovery");
  recovery.append(element("span", "", "Recovery is manual and outside this UI:"));
  recovery.append(element("code", "code", resetCommand(snapshot)));
  card.append(recovery);
  return card;
}

export function renderSummary(container, snapshot) {
  clear(container);
  const summary = snapshot.summary || {};
  const total = Number(summary.nodes_total ?? (snapshot.nodes || []).length);
  const running = Number(summary.nodes_running ?? 0);
  const notRunning = Math.max(0, total - running);
  const faults = Number(summary.faults_active ?? 0);
  const partial = summary.partial === true;
  const errors = Array.isArray(snapshot.errors) ? snapshot.errors : [];
  const power = snapshot.power || {};
  const airGap = snapshot.lab && snapshot.lab.air_gap ? snapshot.lab.air_gap : null;

  const nodeTone = total > 0 && running === total ? "ok" : running === 0 ? "idle" : "warn";
  const nodeCard = element("article", `card tone-border-${nodeTone}`);
  const nodeLabel = element("div", "card-label");
  nodeLabel.append(element("span", "", "Nodes running"));
  nodeLabel.append(badge(`${running}/${total}`, nodeTone));
  nodeCard.append(nodeLabel);
  nodeCard.append(element("div", `card-value tone-${nodeTone}`, `${running} / ${total}`));
  nodeCard.append(
    element(
      "div",
      "card-detail",
      total === 0
        ? "No nodes in this snapshot"
        : notRunning > 0
          ? `${notRunning} not running`
          : "All roster nodes running",
    ),
  );
  container.append(nodeCard);

  const faultTone = faults > 0 ? "bad" : "ok";
  const faultCardEl = element("article", `card tone-border-${faultTone}`);
  const faultLabel = element("div", "card-label");
  faultLabel.append(element("span", "", "Active faults"));
  faultLabel.append(badge(faults > 0 ? "attention" : "clear", faultTone));
  faultCardEl.append(faultLabel);
  faultCardEl.append(element("div", `card-value tone-${faultTone}`, String(faults)));
  faultCardEl.append(
    element("div", "card-detail", faults > 0 ? "Observed lab faults; see Faults" : "No active lab faults observed"),
  );
  container.append(faultCardEl);

  const condition = asText(power.condition, "UNKNOWN");
  const powerTone = toneForCondition(condition);
  const powerCard = element("article", `card tone-border-${powerTone}`);
  const powerLabel = element("div", "card-label");
  powerLabel.append(element("span", "", "Power condition"));
  powerLabel.append(badge(condition, powerTone));
  powerCard.append(powerLabel);
  powerCard.append(element("div", `card-value tone-${powerTone}`, titleCase(condition)));
  powerCard.append(
    element("div", "card-detail", `Path A ${asText(power.path_a, "UNKNOWN")} · Path B ${asText(power.path_b, "UNKNOWN")}`),
  );
  container.append(powerCard);

  const gapEnabled = Boolean(airGap && airGap.enabled);
  const gapTone = gapEnabled ? "ok" : "idle";
  const gapCard = element("article", `card tone-border-${gapTone}`);
  const gapLabel = element("div", "card-label");
  gapLabel.append(element("span", "", "Path A/B air-gap"));
  gapLabel.append(badge(gapEnabled ? "enabled" : "disabled", gapTone));
  gapCard.append(gapLabel);
  gapCard.append(element("div", `card-value tone-${gapTone}`, gapEnabled ? "On" : "Off"));
  gapCard.append(
    element(
      "div",
      "card-detail",
      airGap && Array.isArray(airGap.between) && airGap.between.length
        ? `Between ${airGap.between.join(" and ")}`
        : "Isolation pair unknown",
    ),
  );
  container.append(gapCard);

  const dataTone = partial ? "warn" : "ok";
  const dataCard = element("article", `card tone-border-${dataTone}`);
  const dataLabel = element("div", "card-label");
  dataLabel.append(element("span", "", "Snapshot"));
  dataLabel.append(badge(partial ? "partial" : "complete", dataTone));
  dataCard.append(dataLabel);
  dataCard.append(element("div", `card-value tone-${dataTone}`, partial ? "Partial" : "Complete"));
  dataCard.append(
    element("div", "card-detail", errors.length ? `${errors.length} collector notice${errors.length === 1 ? "" : "s"}` : "No collector notices"),
  );
  container.append(dataCard);
}

export function renderOverviewPaths(container, snapshot) {
  clear(container);
  const list = element("div", "path-list");
  const networks = Array.isArray(snapshot.networks) ? snapshot.networks : [];
  if (!networks.length) {
    list.append(emptyState("No networks in snapshot", "The collector returned no network records."));
    container.append(list);
    return;
  }

  for (const network of networks) {
    const counts = countLinks(snapshot, network.name);
    const total = counts.total || 1;
    const tone = counts.down > 0 ? "bad" : counts.unknown > 0 ? "warn" : counts.up > 0 ? "ok" : "idle";
    const row = element("div", "path-row");

    const name = element("div", "path-name");
    name.append(element("span", "", asText(network.name)));
    name.append(element("code", "", asText(network.cidr, "external")));
    row.append(name);

    const meterWrap = element("div");
    const meter = element("div", "meter");
    meter.setAttribute("role", "img");
    meter.setAttribute(
      "aria-label",
      `${network.name}: ${counts.up} up, ${counts.down} down, ${counts.unknown} unknown`,
    );
    const up = element("span", "meter-up");
    up.style.width = `${(counts.up / total) * 100}%`;
    const down = element("span", "meter-down");
    down.style.width = `${(counts.down / total) * 100}%`;
    const unknown = element("span", "meter-unknown");
    unknown.style.width = `${(counts.unknown / total) * 100}%`;
    meter.append(up, down, unknown);
    meterWrap.append(meter);
    const labels = element("div", "meter-labels");
    labels.append(element("span", "", `${counts.total} attached`));
    labels.append(element("span", "", `${counts.up} up · ${counts.down} down · ${counts.unknown} unknown`));
    meterWrap.append(labels);
    row.append(meterWrap);

    const tags = element("div", "fault-meta");
    tags.append(badge(network.managed ? "managed" : "external", network.managed ? "info" : "idle"));
    tags.append(badge(asText(network.state), tone));
    row.append(tags);

    list.append(row);
  }
  container.append(list);
}

export function renderOverviewFaults(container, snapshot) {
  clear(container);
  const faults = (Array.isArray(snapshot.faults) ? snapshot.faults : []).filter((fault) => fault && fault.active);
  if (!faults.length) {
    container.append(emptyState("No active lab faults observed", "Fault state is collected from lab-owned tables and interfaces."));
    return;
  }
  const list = element("div", "path-list");
  for (const fault of faults.slice(0, 4)) {
    const row = element("div", "path-row");
    row.append(element("span", "fault-kind", titleCase(asText(fault.kind, "fault"))));
    row.append(element("span", "fault-scope", asText(fault.scope)));
    const tags = element("div", "fault-meta");
    tags.append(badge(asText(fault.confidence, "unknown"), fault.confidence === "confirmed" ? "info" : "warn"));
    row.append(tags);
    list.append(row);
  }
  if (faults.length > 4) {
    list.append(element("p", "muted small", `+${faults.length - 4} more on the Faults page`));
  }
  container.append(list);
}

export function renderOverviewPower(container, snapshot) {
  clear(container);
  const power = snapshot.power || {};
  const daemon = power.daemon || {};
  const grid = element("div", "detail-grid");
  grid.append(detailItem("Condition", asText(power.condition, "UNKNOWN")));
  grid.append(detailItem("Path A", asText(power.path_a, "UNKNOWN")));
  grid.append(detailItem("Path B", asText(power.path_b, "UNKNOWN")));
  grid.append(detailItem("Daemon", asText(daemon.state, "unknown")));
  grid.append(detailItem("Armed", daemon.armed === true ? "yes" : "no"));
  grid.append(detailItem("Dry-run", daemon.dry_run === true ? "yes" : "no"));
  container.append(grid);
  if (daemon.dry_run === true) {
    container.append(element("p", "muted small", "Dry-run mode: no BMC fencing actions are permitted."));
  }
}

export function renderErrors(container, errors) {
  clear(container);
  if (!Array.isArray(errors) || !errors.length) {
    container.append(emptyState("No collector notices", "This does not by itself prove every subsystem is healthy."));
    return;
  }
  const list = element("ul", "error-list");
  for (const error of errors) {
    const item = element("li");
    const severity = element("span", `error-severity tone-${toneForSeverity(error.severity)}`, asText(error.severity, "warning"));
    item.append(severity);
    item.append(document.createTextNode(` ${asText(error.collector, "collector")}: ${asText(error.message)}`));
    list.append(item);
  }
  container.append(list);
}

export function renderTopologyMeta(container, snapshot) {
  clear(container);
  const airGap = snapshot.lab && snapshot.lab.air_gap ? snapshot.lab.air_gap : null;
  const text = airGap
    ? `Air-gap ${airGap.enabled ? "enabled" : "disabled"} between ${asText(airGap.between?.[0])} and ${asText(airGap.between?.[1])}.`
    : "Air-gap state not reported by the collector.";
  container.append(document.createTextNode(text));
}

export function renderTopologyLegend(container) {
  clear(container);
  const items = [
    ["dot-ok", "link up"],
    ["dot-bad", "link down"],
    ["dot-idle", "link unknown"],
    ["dot-info", "node attachment"],
  ];
  for (const [dot, label] of items) {
    const item = element("span", "legend-item");
    item.append(element("span", `dot ${dot}`));
    item.append(element("span", "", label));
    container.append(item);
  }
  const note = element("span", "legend-item");
  note.append(element("span", "code", "dashed line = Path A/B isolation boundary"));
  container.append(note);
}

export function renderTopologyAttachments(container, snapshot) {
  clear(container);
  const table = element("table", "data-table");
  const caption = element("caption", "sr-only", "Node-to-network attachment matrix");
  table.append(caption);
  const thead = element("thead");
  const headRow = element("tr");
  for (const label of ["Node", "Tier", "Network", "Address", "Host interface", "Link"]) {
    headRow.append(element("th", "", label));
  }
  thead.append(headRow);
  table.append(thead);
  const tbody = element("tbody");
  let rows = 0;
  for (const node of snapshot.nodes || []) {
    for (const entry of node.networks || []) {
      rows += 1;
      const row = element("tr");
      row.append(element("td", "node-name", asText(node.id)));
      row.append(element("td", "", nodeTierLabel(node)));
      row.append(element("td", "", asText(entry.name)));
      row.append(element("td", "code", asText(entry.ip, "external / DHCP")));
      row.append(element("td", "code", asText(entry.iface)));
      const linkCell = element("td");
      linkCell.append(stateWithDot(asText(entry.link), toneForLink(entry.link)));
      row.append(linkCell);
      tbody.append(row);
    }
  }
  if (!rows) {
    const row = element("tr");
    const cell = element("td", "empty-cell", "No node-to-network attachments in the snapshot.");
    cell.colSpan = 6;
    row.append(cell);
    tbody.append(row);
  }
  table.append(tbody);
  container.append(table);
}

export function renderTierOptions(select, snapshot, currentValue = "") {
  if (!select) {
    return;
  }
  const tiers = [...new Set((snapshot.nodes || []).map((node) => node.tier).filter(Boolean))].sort();
  const desired = currentValue || select.value;
  clear(select);
  const all = element("option", "", "All tiers");
  all.value = "";
  select.append(all);
  for (const tier of tiers) {
    const option = element("option", "", titleCase(tier));
    option.value = tier;
    select.append(option);
  }
  select.value = tiers.includes(desired) ? desired : "";
}

function nodeMatchesQuery(node, query) {
  if (!query) {
    return true;
  }
  const haystack = [
    node.id,
    node.role,
    node.tier,
    node.oob_ip,
    node.bmc?.driver,
    node.bmc?.state,
    node.console?.state,
    ...(node.networks || []).flatMap((entry) => [entry.name, entry.ip, entry.mac, entry.iface, entry.link]),
  ]
    .filter(Boolean)
    .join(" ")
    .toLowerCase();
  return haystack.includes(query.toLowerCase());
}

export function renderNodesTable(tbody, countElement, snapshot, filters, selectedId = "") {
  clear(tbody);
  const nodes = [...(snapshot.nodes || [])].sort((a, b) =>
    String(a.id).localeCompare(String(b.id), undefined, { numeric: true, sensitivity: "base" }),
  );
  const visible = nodes.filter((node) => {
    if (filters.tier && node.tier !== filters.tier) {
      return false;
    }
    if (filters.state && node.state !== filters.state) {
      return false;
    }
    return nodeMatchesQuery(node, filters.query);
  });

  if (!visible.length) {
    const row = element("tr");
    const cell = element("td", "empty-cell", "No nodes match the current filters.");
    cell.colSpan = 8;
    row.append(cell);
    tbody.append(row);
  } else {
    for (const node of visible) {
      const row = element("tr");
      row.dataset.node = node.id;
      row.tabIndex = 0;
      row.setAttribute("aria-label", `Open details for ${node.id}`);
      if (node.id === selectedId) {
        row.classList.add("is-selected");
      }

      const nameCell = element("td", "node-name");
      nameCell.append(element("span", "", asText(node.id)));
      row.append(nameCell);
      row.append(element("td", "", nodeTierLabel(node)));
      row.append(element("td", "", asText(node.role)));
      const stateCell = element("td");
      stateCell.append(stateWithDot(asText(node.state), toneForNodeState(node.state)));
      row.append(stateCell);
      row.append(element("td", "code", asText(node.oob_ip)));
      row.append(element("td", "", asText(node.bmc?.state)));
      row.append(element("td", "", asText(node.console?.state)));
      const faultCell = element("td");
      const nodeFaults = faultsForNode(snapshot, node);
      if (nodeFaults.length) {
        faultCell.append(badge(String(nodeFaults.length), "bad"));
      } else {
        faultCell.append(element("span", "muted", "none"));
      }
      row.append(faultCell);
      tbody.append(row);
    }
  }

  if (countElement) {
    countElement.textContent = `${visible.length} of ${nodes.length} nodes`;
  }
  return visible;
}

function appendDetailGrid(container, items) {
  const grid = element("div", "detail-grid");
  for (const [label, value, options] of items) {
    grid.append(detailItem(label, value, options));
  }
  container.append(grid);
}

export function renderNodeDrawer(container, snapshot, node) {
  clear(container);
  if (!node) {
    container.append(emptyState("Node unavailable", "The selected node is not in the current snapshot."));
    return;
  }

  appendDetailGrid(container, [
    ["State", asText(node.state)],
    ["Tier", nodeTierLabel(node)],
    ["Role", asText(node.role)],
    ["OOB IP", asText(node.oob_ip), { mono: true }],
    ["BMC", asText(node.bmc?.state)],
    ["Console", asText(node.console?.state)],
  ]);

  const nicSection = element("section", "detail-section");
  nicSection.append(element("h3", "", "Network interfaces"));
  const nicWrap = element("div", "table-wrap");
  const nicTable = element("table", "data-table");
  const nicCaption = element("caption", "sr-only", `Network interfaces for ${node.id}`);
  nicTable.append(nicCaption);
  const nicHead = element("thead");
  const nicHeadRow = element("tr");
  for (const label of ["Network", "NIC", "Address", "MAC", "Host interface", "Link"]) {
    nicHeadRow.append(element("th", "", label));
  }
  nicHead.append(nicHeadRow);
  nicTable.append(nicHead);
  const nicBody = element("tbody");
  const networks = Array.isArray(node.networks) ? node.networks : [];
  if (!networks.length) {
    const row = element("tr");
    const cell = element("td", "empty-cell", "No network records for this node.");
    cell.colSpan = 6;
    row.append(cell);
    nicBody.append(row);
  } else {
    for (const entry of networks) {
      const row = element("tr");
      row.append(element("td", "", asText(entry.name)));
      row.append(element("td", "code", asText(entry.nic)));
      row.append(element("td", "code", asText(entry.ip, "external / DHCP")));
      row.append(element("td", "code", asText(entry.mac)));
      row.append(element("td", "code", asText(entry.iface)));
      const linkCell = element("td");
      linkCell.append(stateWithDot(asText(entry.link), toneForLink(entry.link)));
      row.append(linkCell);
      nicBody.append(row);
    }
  }
  nicTable.append(nicBody);
  nicWrap.append(nicTable);
  nicSection.append(nicWrap);
  container.append(nicSection);

  const bmcSection = element("section", "detail-section");
  bmcSection.append(element("h3", "", "BMC"));
  appendDetailGrid(bmcSection, [
    ["Driver", asText(node.bmc?.driver)],
    ["Address", asText(node.bmc?.address), { mono: true }],
    ["Port", formatPort(node.bmc?.port), { mono: true }],
    ["State", asText(node.bmc?.state)],
  ]);
  if (Array.isArray(node.bmc?.alternates) && node.bmc.alternates.length) {
    const altList = element("ul", "error-list is-neutral");
    for (const alt of node.bmc.alternates) {
      const item = element("li");
      item.append(document.createTextNode(`${asText(alt.driver)} · ${asText(alt.address)}:${formatPort(alt.port)} · ${asText(alt.state)}`));
      altList.append(item);
    }
    bmcSection.append(altList);
  }
  container.append(bmcSection);

  const consoleSection = element("section", "detail-section");
  consoleSection.append(element("h3", "", "OOB console"));
  appendDetailGrid(consoleSection, [
    ["Port", formatPort(node.console?.port), { mono: true }],
    ["State", asText(node.console?.state)],
  ]);
  const commandRow = element("div", "command-row");
  const command = element("code", "", consoleCommand(snapshot, node));
  const copyButton = element("button", "button", "Copy command");
  copyButton.type = "button";
  copyButton.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(command.textContent || "");
      copyButton.textContent = "Copied";
    } catch {
      copyButton.textContent = "Copy failed";
    }
    window.setTimeout(() => {
      copyButton.textContent = "Copy command";
    }, 2000);
  });
  commandRow.append(command, copyButton);
  consoleSection.append(commandRow);
  consoleSection.append(
    element("p", "muted small", "This console shows the command only. It does not open an interactive session."),
  );
  container.append(consoleSection);

  const powerSection = element("section", "detail-section");
  powerSection.append(element("h3", "", "Power"));
  const feeds = node.power && node.power.feeds ? node.power.feeds : {};
  const feedRow = element("div", "fault-meta");
  feedRow.append(badge(`Path A ${asText(feeds.a, "UNKNOWN")}`, toneForFeed(feeds.a)));
  feedRow.append(badge(`Path B ${asText(feeds.b, "UNKNOWN")}`, toneForFeed(feeds.b)));
  feedRow.append(badge(node.power?.fenced ? "fenced" : "not fenced", node.power?.fenced ? "bad" : "idle"));
  powerSection.append(feedRow);
  container.append(powerSection);

  const nodeEvents = (snapshot.power?.events || []).filter((event) => eventMatchesNode(event, node));
  const eventsSection = element("section", "detail-section");
  eventsSection.append(element("h3", "", "Recent power events"));
  if (!nodeEvents.length) {
    eventsSection.append(emptyState("No power events for this node", "The event log has no records naming this node."));
  } else {
    const list = element("ul", "timeline");
    for (const event of nodeEvents.slice(-6).reverse()) {
      list.append(timelineItem(event));
    }
    eventsSection.append(list);
  }
  container.append(eventsSection);
}

export function renderFaults(container, snapshot) {
  clear(container);
  const faults = (Array.isArray(snapshot.faults) ? snapshot.faults : []).filter((fault) => fault && fault.active);
  if (!faults.length) {
    container.append(emptyState("No active lab faults observed", "Fault flags are derived from lab-owned nftables, tc, and libvirt state."));
    return;
  }
  const grid = element("div", "fault-grid");
  for (const fault of faults) {
    grid.append(faultCard(fault, snapshot));
  }
  container.append(grid);
}

function summaryCard(label, value, tone, detail) {
  const card = element("article", `card tone-border-${tone}`);
  const cardLabel = element("div", "card-label");
  cardLabel.append(element("span", "", label));
  cardLabel.append(badge(value, tone));
  card.append(cardLabel);
  card.append(element("div", `card-value tone-${tone}`, value));
  card.append(element("div", "card-detail", detail));
  return card;
}

export function renderPowerSummary(container, snapshot) {
  clear(container);
  const power = snapshot.power || {};
  const condition = asText(power.condition, "UNKNOWN");
  const conditionTone = toneForCondition(condition);
  container.append(summaryCard("Condition", titleCase(condition), conditionTone, "Derived from the latest breaker event"));
  container.append(
    summaryCard("Path A", asText(power.path_a, "UNKNOWN"), toneForFeed(power.path_a), "Breaker feed state"),
  );
  container.append(
    summaryCard("Path B", asText(power.path_b, "UNKNOWN"), toneForFeed(power.path_b), "Breaker feed state"),
  );
  const daemon = power.daemon || {};
  const daemonTone = toneForDaemon(daemon);
  container.append(
    summaryCard(
      "Daemon mode",
      daemon.dry_run === true ? "Dry-run" : daemon.armed === true ? "Armed" : "Unknown",
      daemonTone,
      `${asText(daemon.state, "unknown")} · last event ${formatDateTime(daemon.last_event_at)}`,
    ),
  );
  const fenced = collectFencedTargets(snapshot);
  container.append(
    summaryCard("Fenced targets", String(fenced.length), fenced.length ? "bad" : "ok", fenced.length ? fenced.join(", ") : "No fenced targets reported"),
  );
}

export function renderPowerFenced(container, snapshot) {
  clear(container);
  const targets = collectFencedTargets(snapshot);
  if (!targets.length) {
    container.append(emptyState("No fenced targets", "The event log does not report any fenced nodes."));
    return;
  }
  const list = element("ul", "error-list is-bad");
  for (const target of targets) {
    const item = element("li");
    item.append(badge("fenced", "bad"));
    item.append(document.createTextNode(` ${target}`));
    list.append(item);
  }
  container.append(list);
}

export function renderPowerDaemon(container, snapshot) {
  clear(container);
  const daemon = (snapshot.power && snapshot.power.daemon) || {};
  const grid = element("div", "detail-grid");
  grid.append(detailItem("State", asText(daemon.state, "unknown")));
  grid.append(detailItem("Armed", daemon.armed === true ? "yes" : "no"));
  grid.append(detailItem("Dry-run", daemon.dry_run === true ? "yes" : "no"));
  grid.append(detailItem("Last event", formatDateTime(daemon.last_event_at)));
  container.append(grid);
  if (daemon.dry_run === true) {
    container.append(element("p", "muted small", "Dry-run is the default. No real BMC fencing action is permitted."));
  } else if (daemon.armed === true) {
    container.append(element("p", "muted small", "Armed mode permits real BMC actions. This UI never invokes them."));
  } else {
    container.append(element("p", "muted small", "Daemon mode is not reported. Treat it as unknown."));
  }
}

function timelineItem(event) {
  const tone = toneForEvent(event);
  const item = element("li", `timeline-item tone-${tone}`);
  item.append(element("span", "timeline-time", formatDateTime(event.timestamp)));
  const body = element("div", "timeline-body");
  body.append(element("span", "timeline-event", eventLabel(event)));
  const detail = eventDetail(event);
  if (detail) {
    body.append(element("span", "timeline-detail", detail));
  }
  item.append(body);
  return item;
}

export function renderPowerEvents(container, snapshot) {
  clear(container);
  const events = Array.isArray(snapshot.power?.events) ? snapshot.power.events : [];
  if (!events.length) {
    container.append(emptyState("No power events", "The lab event log is empty or was not collected."));
    return;
  }
  const list = element("ul", "timeline");
  for (const event of [...events].slice(-50).reverse()) {
    list.append(timelineItem(event));
  }
  container.append(list);
}

export function renderAbout(container, snapshot, health) {
  clear(container);
  const lab = snapshot.lab || {};
  const summary = snapshot.summary || {};
  const airGap = lab.air_gap || null;

  const snapshotPanel = panel("Snapshot");
  const snapshotGrid = element("div", "detail-grid");
  snapshotGrid.append(detailItem("Profile", asText(lab.profile)));
  snapshotGrid.append(detailItem("Repository", asText(lab.root_name)));
  snapshotGrid.append(detailItem("Commit", asText(lab.commit), { mono: true }));
  snapshotGrid.append(detailItem("Collector", asText(lab.collector)));
  snapshotGrid.append(detailItem("Schema version", asText(snapshot.schema_version)));
  snapshotGrid.append(detailItem("Generated", formatDateTime(snapshot.generated_at)));
  snapshotGrid.append(detailItem("Mode", lab.mock ? "mock fixture" : "live lab"));
  snapshotGrid.append(detailItem("Partial", summary.partial ? "yes" : "no"));
  snapshotPanel.append(snapshotGrid);
  if (health) {
    snapshotPanel.append(
      element("p", "muted small", `API mode: ${asText(health.mode)} · API schema: ${asText(health.schema_version)}`),
    );
  }
  container.append(snapshotPanel);

  const boundaryPanel = panel("Read-only boundary");
  boundaryPanel.append(
    element(
      "p",
      "",
      "This console has no start, stop, reboot, destroy, fault-injection, reset, BMC, or console-write actions. It only issues GET requests to a local read-only API.",
    ),
  );
  const boundaryGrid = element("div", "detail-grid");
  boundaryGrid.append(detailItem("API methods", "GET only"));
  boundaryGrid.append(detailItem("Default bind", "127.0.0.1"));
  boundaryGrid.append(detailItem("Air-gap", airGap ? (airGap.enabled ? "enabled" : "disabled") : "unknown"));
  boundaryGrid.append(
    detailItem(
      "Air-gap pair",
      airGap && Array.isArray(airGap.between) ? airGap.between.join(" ↔ ") : "unknown",
    ),
  );
  boundaryPanel.append(boundaryGrid);
  container.append(boundaryPanel);

  const sourcesPanel = panel("Data sources");
  const sources = element("ul", "error-list is-neutral");
  for (const line of [
    "Read-only snapshot command from the lab project.",
    "Power event JSONL log from the OT power daemon.",
    "Libvirt domain, network, BMC, nftables, and tc state collected by the lab command.",
  ]) {
    const item = element("li");
    item.append(document.createTextNode(line));
    sources.append(item);
  }
  sourcesPanel.append(sources);
  container.append(sourcesPanel);

  const limitsPanel = panel("Known limitations");
  const limits = element("ul", "error-list");
  for (const line of [
    "Health is reported as unknown unless a future collector supplies checks.",
    "No embedded serial console; the UI shows the console port and a CLI command.",
    "No live BGP, EVPN, or VXLAN route inspection.",
    "No authentication or remote exposure; bind to localhost or use an authenticated reverse proxy.",
    "Mock fixtures illustrate states; they are not live lab data.",
  ]) {
    const item = element("li");
    item.append(document.createTextNode(line));
    limits.append(item);
  }
  limitsPanel.append(limits);
  container.append(limitsPanel);

  if (Array.isArray(snapshot.errors) && snapshot.errors.length) {
    const noticesPanel = panel("Collection notices");
    renderErrors(noticesPanel, snapshot.errors);
    container.append(noticesPanel);
  }
}


