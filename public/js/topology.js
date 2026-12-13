import {
  asText,
  faultsForNode,
  toneForLink,
  toneForNodeState,
} from "./format.js";

const SVG_NS = "http://www.w3.org/2000/svg";

function svgElement(tag, attributes = {}, text = undefined) {
  const node = document.createElementNS(SVG_NS, tag);
  for (const [key, value] of Object.entries(attributes)) {
    node.setAttribute(key, String(value));
  }
  if (text !== undefined) {
    node.textContent = text;
  }
  return node;
}

function groupByTier(nodes) {
  const groups = [];
  const index = new Map();
  for (const node of nodes) {
    const tier = asText(node.tier, "unknown");
    if (!index.has(tier)) {
      index.set(tier, groups.length);
      groups.push({ tier, nodes: [] });
    }
    groups[index.get(tier)].nodes.push(node);
  }
  return groups;
}

export function renderTopology(container, snapshot, selectedId = "", onSelect = () => {}) {
  container.replaceChildren();
  const networks = Array.isArray(snapshot.networks) ? snapshot.networks : [];
  const nodes = Array.isArray(snapshot.nodes) ? snapshot.nodes : [];

  if (!networks.length || !nodes.length) {
    const empty = document.createElement("div");
    empty.className = "empty-state";
    const title = document.createElement("strong");
    title.textContent = "Topology unavailable";
    const note = document.createElement("span");
    note.textContent = "The snapshot has no nodes or networks to draw.";
    empty.append(title, note);
    container.append(empty);
    return;
  }

  const groups = groupByTier(nodes);
  const rowHeight = 36;
  const groupGap = 16;
  const headerTop = 24;
  const headerHeight = 60;
  const left = 220;
  const rightMargin = 24;
  const width = Math.max(980, left + rightMargin + networks.length * 170);
  const columnWidth = (width - left - rightMargin) / networks.length;
  const startY = headerTop + headerHeight + 36;
  const contentHeight = groups.reduce((sum, group) => sum + group.nodes.length * rowHeight + groupGap, 0);
  const height = Math.max(560, startY + contentHeight + 34);

  const svg = svgElement("svg", {
    viewBox: `0 0 ${width} ${height}`,
    role: "group",
    "aria-label": "Network attachment diagram. Use the attachment matrix below for a tabular view.",
    preserveAspectRatio: "xMinYMin meet",
  });

  const defs = svgElement("defs");
  const gradient = svgElement("linearGradient", { id: "topo-header", x1: "0", y1: "0", x2: "0", y2: "1" });
  gradient.append(
    svgElement("stop", { offset: "0%", "stop-color": "rgba(102,179,255,0.13)" }),
    svgElement("stop", { offset: "100%", "stop-color": "rgba(102,179,255,0.02)" }),
  );
  defs.append(gradient);
  svg.append(defs);

  svg.append(
    svgElement(
      "text",
      { x: 16, y: 14, class: "topo-axis-label" },
      "NODE / TIER",
    ),
  );
  svg.append(
    svgElement(
      "text",
      { x: left + 8, y: 14, class: "topo-axis-label" },
      "LOGICAL NETWORK PLANE",
    ),
  );

  const networkCenters = [];
  networks.forEach((network, index) => {
    const x = left + index * columnWidth;
    const center = x + columnWidth / 2;
    networkCenters.push(center);
    const isOob = network.name === "oob";
    const band = svgElement("rect", {
      x,
      y: headerTop,
      width: columnWidth - 2,
      height: headerHeight,
      rx: 8,
      class: `topo-col-band${index % 2 ? " topo-col-band-alt" : ""}${isOob ? " topo-oob-band" : ""}`,
    });
    svg.append(band);
    svg.append(
      svgElement(
        "text",
        { x: center, y: headerTop + 26, "text-anchor": "middle", class: "topo-network-label" },
        asText(network.name),
      ),
    );
    svg.append(
      svgElement(
        "text",
        { x: center, y: headerTop + 43, "text-anchor": "middle", class: "topo-network-sub" },
        asText(network.cidr, "external / DHCP"),
      ),
    );
    svg.append(
      svgElement(
        "text",
        { x: center, y: headerTop + 56, "text-anchor": "middle", class: "topo-network-sub" },
        asText(network.state),
      ),
    );
    svg.append(
      svgElement(
        "line",
        {
          x1: center,
          y1: headerTop + headerHeight,
          x2: center,
          y2: height - 20,
          class: "topo-grid-line",
        },
      ),
    );
  });

  const airGap = snapshot.lab && snapshot.lab.air_gap ? snapshot.lab.air_gap : null;
  if (airGap && Array.isArray(airGap.between) && airGap.between.length >= 2) {
    const first = networks.findIndex((network) => network.name === airGap.between[0]);
    const second = networks.findIndex((network) => network.name === airGap.between[1]);
    if (first >= 0 && second >= 0) {
      const x = (networkCenters[first] + networkCenters[second]) / 2;
      const enabled = airGap.enabled === true;
      svg.append(
        svgElement("line", {
          x1: x,
          y1: headerTop + headerHeight + 4,
          x2: x,
          y2: height - 18,
          class: `topo-airgap-line${enabled ? "" : " is-off"}`,
        }),
      );
      svg.append(
        svgElement(
          "text",
          {
            x,
            y: height - 6,
            "text-anchor": "middle",
            class: `topo-airgap-label${enabled ? "" : " is-off"}`,
          },
          enabled ? "air-gap" : "air-gap off",
        ),
      );
    }
  }

  let y = startY;
  for (const group of groups) {
    svg.append(
      svgElement(
        "text",
        { x: 16, y: y + 15, class: "topo-tier-label" },
        group.tier,
      ),
    );

    group.nodes.forEach((node, rowIndex) => {
      const rowY = y + rowIndex * rowHeight;
      const centerY = rowY + rowHeight / 2;
      const row = svgElement("rect", {
        x: 8,
        y: rowY,
        width: width - 16,
        height: rowHeight,
        rx: 6,
        class: `topo-row${node.id === selectedId ? " is-selected" : ""}`,
        tabindex: "0",
        role: "button",
        "aria-label": `Open details for ${asText(node.id)}`,
        "data-node": asText(node.id),
      });
      row.addEventListener("click", () => onSelect(node.id));
      row.addEventListener("keydown", (event) => {
        if (event.key === "Enter" || event.key === " ") {
          event.preventDefault();
          onSelect(node.id);
        }
      });
      svg.append(row);

      svg.append(
        svgElement("rect", {
          x: 16,
          y: rowY + 4,
          width: left - 32,
          height: rowHeight - 8,
          rx: 5,
          class: "topo-node-box",
        }),
      );
      svg.append(
        svgElement(
          "text",
          { x: 26, y: rowY + 17, class: "topo-node-name" },
          asText(node.id),
        ),
      );
      svg.append(
        svgElement(
          "text",
          { x: 26, y: rowY + 29, class: "topo-node-sub" },
          `${asText(node.role)} · ${asText(node.state)}`,
        ),
      );

      const nodeFaults = faultsForNode(snapshot, node);
      if (nodeFaults.length) {
        const warning = svgElement("circle", {
          cx: left - 22,
          cy: centerY,
          r: 6,
          fill: "var(--bad)",
          stroke: "var(--panel)",
          "stroke-width": 2,
        });
        warning.append(svgElement("title", {}, `${nodeFaults.length} active fault(s) touch this node`));
        svg.append(warning);
      }

      networks.forEach((network, networkIndex) => {
        const attachment = (node.networks || []).find((entry) => entry && entry.name === network.name);
        if (!attachment) {
          return;
        }
        const tone = toneForLink(attachment.link);
        const nodeTone = toneForNodeState(node.state);
        const dot = svgElement("circle", {
          cx: networkCenters[networkIndex],
          cy: centerY,
          r: 6,
          class: `topo-dot topo-dot-${tone}${nodeTone === "idle" ? " topo-dot-dim" : ""}`,
        });
        dot.append(
          svgElement(
            "title",
            {},
            `${asText(node.id)} → ${asText(network.name)} · ${asText(attachment.ip, "external / DHCP")} · ${asText(attachment.iface)} · link ${asText(attachment.link)}`,
          ),
        );
        svg.append(dot);
      });
    });

    y += group.nodes.length * rowHeight + groupGap;
  }

  container.append(svg);
  const caption = document.getElementById("topology-caption");
  if (caption) {
    const airGapText = airGap
      ? `Air-gap ${airGap.enabled ? "enabled" : "disabled"} between ${asText(airGap.between?.[0])} and ${asText(airGap.between?.[1])}.`
      : "Air-gap state is unknown.";
    caption.textContent = `${nodes.length} nodes across ${networks.length} logical networks. ${airGapText} Select a row for details.`;
  }
}
