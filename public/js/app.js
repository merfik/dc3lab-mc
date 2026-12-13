import { ApiError, fetchHealth, fetchSnapshot } from "./api.js";
import {
  asText,
  relativeAge,
} from "./format.js";
import {
  renderAbout,
  renderErrors,
  renderFaults,
  renderNodeDrawer,
  renderNodesTable,
  renderOverviewFaults,
  renderOverviewPaths,
  renderOverviewPower,
  renderPowerDaemon,
  renderPowerEvents,
  renderPowerFenced,
  renderPowerSummary,
  renderSummary,
  renderTierOptions,
  renderTopologyAttachments,
  renderTopologyLegend,
  renderTopologyMeta,
} from "./render.js";
import { renderTopology } from "./topology.js";

const FIXTURES = [
  ["all-running", "All running"],
  ["partial", "Partial data"],
  ["faults", "Active faults"],
  ["power-loss", "Power loss"],
  ["empty", "Empty roster"],
];
const VIEWS = ["overview", "topology", "nodes", "faults", "power", "about"];
const POLL_INTERVAL_MS = 5000;
const STALE_AFTER_FAILURES = 3;

const refs = {
  freshness: document.getElementById("freshness"),
  freshnessText: document.getElementById("freshness-text"),
  refreshButton: document.getElementById("refresh-button"),
  fixtureControl: document.getElementById("fixture-control"),
  fixtureSelect: document.getElementById("fixture-select"),
  modeBanner: document.getElementById("mode-banner"),
  globalBanner: document.getElementById("global-banner"),
  tabs: [...document.querySelectorAll(".tab")],
  views: [...document.querySelectorAll(".view")],
  overviewSummary: document.getElementById("overview-summary"),
  overviewPaths: document.getElementById("overview-paths"),
  overviewFaults: document.getElementById("overview-faults"),
  overviewPower: document.getElementById("overview-power"),
  overviewErrors: document.getElementById("overview-errors"),
  topologyMeta: document.getElementById("topology-meta"),
  topologySvg: document.getElementById("topology-svg"),
  topologyLegend: document.getElementById("topology-legend"),
  topologyAttachments: document.getElementById("topology-attachments"),
  nodesBody: document.getElementById("nodes-body"),
  nodesCount: document.getElementById("nodes-count"),
  nodeSearch: document.getElementById("node-search"),
  tierFilter: document.getElementById("tier-filter"),
  stateFilter: document.getElementById("state-filter"),
  faultsList: document.getElementById("faults-list"),
  powerSummary: document.getElementById("power-summary"),
  powerFenced: document.getElementById("power-fenced"),
  powerDaemon: document.getElementById("power-daemon"),
  powerEvents: document.getElementById("power-events"),
  aboutContent: document.getElementById("about-content"),
  drawer: document.getElementById("node-drawer"),
  drawerBackdrop: document.getElementById("drawer-backdrop"),
  drawerTitle: document.getElementById("drawer-title"),
  drawerBody: document.getElementById("drawer-body"),
  drawerClose: document.getElementById("drawer-close"),
};

const state = {
  snapshot: null,
  health: null,
  isMock: false,
  fixture: "all-running",
  view: "overview",
  filters: { query: "", tier: "", state: "" },
  selectedNode: null,
  lastGood: null,
  lastGoodAt: null,
  pollFailures: 0,
  loading: true,
  inFlight: false,
  pendingReload: false,
  requestToken: 0,
  lastFocus: null,
};

function banner(node, message, tone) {
  if (!node) {
    return;
  }
  node.textContent = message;
  node.className = `banner banner-${tone}`;
  node.hidden = false;
}

function hideBanner(node) {
  if (!node) {
    return;
  }
  node.hidden = true;
  node.textContent = "";
}

function setupFixtureOptions() {
  if (!refs.fixtureSelect) {
    return;
  }
  refs.fixtureSelect.replaceChildren();
  for (const [value, label] of FIXTURES) {
    const option = document.createElement("option");
    option.value = value;
    option.textContent = label;
    refs.fixtureSelect.append(option);
  }
  refs.fixtureSelect.value = state.fixture;
}

function setView(view, updateHash = true) {
  const next = VIEWS.includes(view) ? view : "overview";
  state.view = next;
  for (const tab of refs.tabs) {
    if (tab.dataset.view === next) {
      tab.setAttribute("aria-current", "page");
    } else {
      tab.removeAttribute("aria-current");
    }
  }
  for (const section of refs.views) {
    section.hidden = section.id !== `view-${next}`;
  }
  if (updateHash && window.location.hash !== `#${next}`) {
    window.history.replaceState(null, "", `#${next}`);
  }
}

function initialView() {
  const requested = window.location.hash.replace(/^#/, "");
  return VIEWS.includes(requested) ? requested : "overview";
}

function renderSkeletons() {
  if (refs.overviewSummary) {
    refs.overviewSummary.replaceChildren();
    for (let index = 0; index < 5; index += 1) {
      const skeleton = document.createElement("div");
      skeleton.className = "skeleton";
      refs.overviewSummary.append(skeleton);
    }
  }
  for (const node of [
    refs.overviewPaths,
    refs.overviewFaults,
    refs.overviewPower,
    refs.overviewErrors,
    refs.topologySvg,
    refs.faultsList,
    refs.powerSummary,
    refs.powerEvents,
    refs.aboutContent,
  ]) {
    if (node) {
      node.textContent = "Loading…";
    }
  }
}

function updateFreshness(mode = "ok", message = "") {
  if (!refs.freshness || !refs.freshnessText) {
    return;
  }
  refs.freshness.classList.remove("is-stale", "is-error");
  if (mode === "stale") {
    refs.freshness.classList.add("is-stale");
  } else if (mode === "error") {
    refs.freshness.classList.add("is-error");
  }
  if (message) {
    refs.freshnessText.textContent = message;
    return;
  }
  if (state.loading) {
    refs.freshnessText.textContent = "Loading…";
    return;
  }
  if (state.lastGood) {
    refs.freshnessText.textContent = `Updated ${relativeAge(state.lastGood.generated_at)}`;
    return;
  }
  refs.freshnessText.textContent = "No snapshot";
}

function updateModeBanner() {
  if (!refs.modeBanner) {
    return;
  }
  if (state.isMock) {
    banner(refs.modeBanner, "Mock fixture data. This is not live lab state. Choose a scenario in the header.", "info");
  } else {
    hideBanner(refs.modeBanner);
  }
}

function updateGlobalBanner() {
  if (!refs.globalBanner) {
    return;
  }
  if (state.loading && !state.snapshot) {
    hideBanner(refs.globalBanner);
    return;
  }
  if (!state.snapshot) {
    return;
  }
  const errors = Array.isArray(state.snapshot.errors) ? state.snapshot.errors : [];
  const partial = state.snapshot.summary && state.snapshot.summary.partial === true;
  if (partial) {
    banner(
      refs.globalBanner,
      `Partial snapshot: ${errors.length || "one or more"} collector notice${errors.length === 1 ? "" : "s"}. Missing values are shown as unknown.`,
      "warn",
    );
  } else {
    hideBanner(refs.globalBanner);
  }
}

function renderFatal(error) {
  if (refs.overviewSummary) {
    const box = document.createElement("div");
    box.className = "error-state";
    const title = document.createElement("strong");
    title.textContent = "No snapshot available";
    const detail = document.createElement("p");
    detail.textContent = error instanceof Error ? error.message : String(error);
    box.append(title, detail);
    refs.overviewSummary.replaceChildren(box);
  }
  for (const node of [
    refs.overviewPaths,
    refs.overviewFaults,
    refs.overviewPower,
    refs.overviewErrors,
    refs.topologySvg,
    refs.faultsList,
    refs.powerSummary,
    refs.powerEvents,
    refs.aboutContent,
  ]) {
    if (node) {
      node.textContent = "Unavailable until a snapshot is received.";
    }
  }
  if (refs.nodesBody) {
    const row = document.createElement("tr");
    const cell = document.createElement("td");
    cell.className = "empty-cell";
    cell.colSpan = 8;
    cell.textContent = "No snapshot available.";
    row.append(cell);
    refs.nodesBody.replaceChildren(row);
  }
}

function refreshSelectedNodeView() {
  if (!state.selectedNode || !state.snapshot) {
    return;
  }
  const node = state.snapshot.nodes.find((item) => item.id === state.selectedNode);
  if (!node) {
    closeDrawer();
    return;
  }
  renderNodeDrawer(refs.drawerBody, state.snapshot, node);
  refs.drawerTitle.textContent = node.id;
}

function renderAll() {
  const snapshot = state.snapshot;
  if (!snapshot) {
    return;
  }
  state.isMock = Boolean(snapshot.lab && snapshot.lab.mock);
  updateModeBanner();

  if (refs.fixtureControl) {
    refs.fixtureControl.hidden = !state.isMock;
  }

  renderSummary(refs.overviewSummary, snapshot);
  renderOverviewPaths(refs.overviewPaths, snapshot);
  renderOverviewFaults(refs.overviewFaults, snapshot);
  renderOverviewPower(refs.overviewPower, snapshot);
  renderErrors(refs.overviewErrors, snapshot.errors);

  renderTopologyMeta(refs.topologyMeta, snapshot);
  renderTopology(refs.topologySvg, snapshot, state.selectedNode || "", openNode);
  renderTopologyLegend(refs.topologyLegend);
  renderTopologyAttachments(refs.topologyAttachments, snapshot);

  renderTierOptions(refs.tierFilter, snapshot, state.filters.tier);
  renderNodesTable(refs.nodesBody, refs.nodesCount, snapshot, state.filters, state.selectedNode || "");

  renderFaults(refs.faultsList, snapshot);
  renderPowerSummary(refs.powerSummary, snapshot);
  renderPowerFenced(refs.powerFenced, snapshot);
  renderPowerDaemon(refs.powerDaemon, snapshot);
  renderPowerEvents(refs.powerEvents, snapshot);
  renderAbout(refs.aboutContent, snapshot, state.health);

  updateGlobalBanner();
  updateFreshness("ok");
  refreshSelectedNodeView();
}

async function loadHealth() {
  try {
    state.health = await fetchHealth();
    if (state.health && state.health.mode === "mock") {
      state.isMock = true;
      if (refs.fixtureSelect && FIXTURES.some(([value]) => value === state.health.fixture)) {
        state.fixture = state.health.fixture;
        refs.fixtureSelect.value = state.fixture;
      }
    } else if (state.health && state.health.mode === "live") {
      state.isMock = false;
    }
  } catch (error) {
    state.health = null;
    if (!(error instanceof ApiError) || error.status !== 0) {
      banner(refs.globalBanner, "The API health endpoint did not answer. Snapshot requests will still be attempted.", "warn");
    }
  }
}

async function loadSnapshot({ initial = false } = {}) {
  if (state.inFlight) {
    state.pendingReload = true;
    return;
  }
  state.inFlight = true;
  const token = state.requestToken + 1;
  state.requestToken = token;
  if (initial) {
    state.loading = true;
    renderSkeletons();
    updateFreshness("ok");
  }
  if (refs.refreshButton) {
    refs.refreshButton.disabled = true;
  }

  try {
    const fixture = state.isMock ? state.fixture : "";
    const snapshot = await fetchSnapshot(fixture);
    if (token !== state.requestToken) {
      return;
    }
    state.snapshot = snapshot;
    state.lastGood = snapshot;
    state.lastGoodAt = Date.now();
    state.pollFailures = 0;
    state.loading = false;
    renderAll();
  } catch (error) {
    if (token !== state.requestToken) {
      return;
    }
    state.loading = false;
    state.pollFailures += 1;
    if (state.snapshot) {
      if (state.pollFailures >= STALE_AFTER_FAILURES) {
        updateFreshness("stale", `Stale · last update ${relativeAge(state.lastGood?.generated_at)}`);
        banner(
          refs.globalBanner,
          `Live updates are failing. Showing the last good snapshot from ${relativeAge(state.lastGood?.generated_at)}. ${error instanceof Error ? error.message : ""}`.trim(),
          "warn",
        );
      } else {
        updateFreshness("stale", `Update failed · retrying`);
      }
    } else {
      updateFreshness("error", "No snapshot");
      banner(refs.globalBanner, error instanceof Error ? error.message : String(error), "bad");
      renderFatal(error);
    }
  } finally {
    if (token === state.requestToken) {
      state.inFlight = false;
      if (refs.refreshButton) {
        refs.refreshButton.disabled = false;
      }
      if (state.pendingReload) {
        state.pendingReload = false;
        window.setTimeout(() => loadSnapshot(), 0);
      }
    }
  }
}

function openNode(id) {
  if (!state.snapshot) {
    return;
  }
  const node = state.snapshot.nodes.find((item) => item.id === id);
  if (!node) {
    return;
  }
  state.lastFocus = document.activeElement;
  state.selectedNode = id;
  refs.drawerTitle.textContent = node.id;
  renderNodeDrawer(refs.drawerBody, state.snapshot, node);
  refs.drawer.hidden = false;
  refs.drawerBackdrop.hidden = false;
  document.body.style.overflow = "hidden";
  renderNodesTable(refs.nodesBody, refs.nodesCount, state.snapshot, state.filters, state.selectedNode);
  renderTopology(refs.topologySvg, state.snapshot, state.selectedNode, openNode);
  refs.drawerClose.focus();
}

function closeDrawer() {
  if (refs.drawer.hidden) {
    return;
  }
  refs.drawer.hidden = true;
  refs.drawerBackdrop.hidden = true;
  document.body.style.overflow = "";
  state.selectedNode = null;
  if (state.snapshot) {
    renderNodesTable(refs.nodesBody, refs.nodesCount, state.snapshot, state.filters, "");
    renderTopology(refs.topologySvg, state.snapshot, "", openNode);
  }
  if (state.lastFocus && typeof state.lastFocus.focus === "function") {
    state.lastFocus.focus();
  }
}

function trapDrawerFocus(event) {
  if (event.key !== "Tab" || refs.drawer.hidden) {
    return;
  }
  const focusable = [
    ...refs.drawer.querySelectorAll(
      'a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])',
    ),
  ].filter((node) => node.offsetParent !== null);
  if (!focusable.length) {
    return;
  }
  const first = focusable[0];
  const last = focusable[focusable.length - 1];
  if (event.shiftKey && document.activeElement === first) {
    event.preventDefault();
    last.focus();
  } else if (!event.shiftKey && document.activeElement === last) {
    event.preventDefault();
    first.focus();
  }
}

function setupEvents() {
  for (const tab of refs.tabs) {
    tab.addEventListener("click", () => setView(tab.dataset.view || "overview"));
  }
  window.addEventListener("hashchange", () => setView(initialView(), false));

  if (refs.refreshButton) {
    refs.refreshButton.addEventListener("click", () => loadSnapshot());
  }
  if (refs.fixtureSelect) {
    refs.fixtureSelect.addEventListener("change", () => {
      state.fixture = refs.fixtureSelect.value;
      state.selectedNode = null;
      closeDrawer();
      loadSnapshot();
    });
  }

  if (refs.nodeSearch) {
    refs.nodeSearch.addEventListener("input", () => {
      state.filters.query = refs.nodeSearch.value.trim();
      if (state.snapshot) {
        renderNodesTable(refs.nodesBody, refs.nodesCount, state.snapshot, state.filters, state.selectedNode || "");
      }
    });
  }
  if (refs.tierFilter) {
    refs.tierFilter.addEventListener("change", () => {
      state.filters.tier = refs.tierFilter.value;
      if (state.snapshot) {
        renderNodesTable(refs.nodesBody, refs.nodesCount, state.snapshot, state.filters, state.selectedNode || "");
      }
    });
  }
  if (refs.stateFilter) {
    refs.stateFilter.addEventListener("change", () => {
      state.filters.state = refs.stateFilter.value;
      if (state.snapshot) {
        renderNodesTable(refs.nodesBody, refs.nodesCount, state.snapshot, state.filters, state.selectedNode || "");
      }
    });
  }

  if (refs.nodesBody) {
    refs.nodesBody.addEventListener("click", (event) => {
      const row = event.target.closest("tr[data-node]");
      if (row) {
        openNode(row.dataset.node);
      }
    });
    refs.nodesBody.addEventListener("keydown", (event) => {
      const row = event.target.closest("tr[data-node]");
      if (!row) {
        return;
      }
      if (event.key === "Enter" || event.key === " ") {
        event.preventDefault();
        openNode(row.dataset.node);
      }
    });
  }

  if (refs.drawerClose) {
    refs.drawerClose.addEventListener("click", closeDrawer);
  }
  if (refs.drawerBackdrop) {
    refs.drawerBackdrop.addEventListener("click", closeDrawer);
  }
  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && !refs.drawer.hidden) {
      closeDrawer();
    }
    trapDrawerFocus(event);
  });

  document.addEventListener("visibilitychange", () => {
    if (!document.hidden && !state.inFlight) {
      loadSnapshot();
    }
  });
}

async function init() {
  setupFixtureOptions();
  setupEvents();
  setView(initialView(), false);
  renderSkeletons();
  await loadHealth();
  await loadSnapshot({ initial: true });

  window.setInterval(() => {
    if (!document.hidden && !state.inFlight) {
      loadSnapshot();
    }
  }, POLL_INTERVAL_MS);

  window.setInterval(() => {
    updateFreshness(state.pollFailures >= STALE_AFTER_FAILURES ? "stale" : "ok");
  }, 1000);
}

init().catch((error) => {
  banner(refs.globalBanner, `Console failed to start: ${asText(error?.message, String(error))}`, "bad");
  renderFatal(error);
});
