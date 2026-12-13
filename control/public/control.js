"use strict";

const API_BASE = "";
const SESSION_COOKIE = "dc3_session";
const CSRF_COOKIE = "dc3_csrf";
const CSRF_HEADER = "X-CSRF-Token";

let session = null;
let actions = [];
let snapshot = null;

const els = {
  modeBadge: document.getElementById("mode-badge"),
  authUser: document.getElementById("auth-user"),
  logoutButton: document.getElementById("logout-button"),
  freshness: document.getElementById("freshness"),
  globalBanner: document.getElementById("global-banner"),
  dashboardSummary: document.getElementById("dashboard-summary"),
  manageActions: document.getElementById("manage-actions"),
  jobsBody: document.getElementById("jobs-body"),
  auditList: document.getElementById("audit-list"),
};

function setBanner(el, message, kind) {
  el.textContent = message;
  el.className = `banner banner-${kind}`;
  el.hidden = false;
}

function hideBanner(el) {
  el.hidden = true;
}

function getCookie(name) {
  const match = document.cookie.match(
    new RegExp(`(?:^|; )${name}=([^;]*)`)
  );
  return match ? decodeURIComponent(match[1]) : "";
}

function csrfToken() {
  return getCookie(CSRF_COOKIE);
}

async function json(path, { method = "GET", body, authRequired = true } = {}) {
  const headers = { Accept: "application/json" };
  const init = { method, credentials: "include", headers };
  if (body) {
    headers["Content-Type"] = "application/json";
    init.body = JSON.stringify(body);
  }
  if (authRequired && (method === "POST")) {
    headers[CSRF_HEADER] = csrfToken();
  }
  const response = await fetch(path, init);
  let payload;
  try {
    payload = await response.json();
  } catch (err) {
    payload = {};
  }
  if (!response.ok) {
    const err = new Error(payload.error || `request failed (${response.status})`);
    err.status = response.status;
    err.payload = payload;
    throw err;
  }
  return payload;
}

async function loadSession() {
  try {
    const payload = await json("/api/v1/auth/session", { authRequired: false });
    session = payload.authenticated ? payload : null;
    if (!session) {
      window.location.replace("/login");
      return;
    }
    els.authUser.textContent = `${session.username} (${session.role})`;
    const modeEl = els.modeBadge;
    modeEl.textContent = payload.fixture ? "mock" : "live";
    modeEl.className = `badge badge-${payload.fixture ? "info" : "ok"}`;
  } catch (err) {
    window.location.replace("/login");
  }
}

async function logout() {
  try {
    await json("/api/v1/auth/logout", { method: "POST" });
  } catch (err) {
    // ignore; clear locally regardless
  }
  session = null;
  window.location.replace("/login");
}

els.logoutButton.addEventListener("click", logout);

async function loadSnapshot() {
  try {
    snapshot = await json("/api/v1/control/snapshot");
    renderDashboard();
    renderActions();
    els.freshness.textContent = `Updated just now`;
    els.freshness.className = "banner banner-info";
    els.freshness.hidden = false;
  } catch (err) {
    setBanner(els.globalBanner, `Snapshot collection failed: ${err.message}`, "bad");
  }
}

function renderDashboard() {
  if (!snapshot) return;
  const summary = snapshot.summary || {};
  const lab = snapshot.lab || {};
  const power = snapshot.power || {};
  const cards = [
    { label: "Nodes total", value: summary.nodes_total ?? "unknown", tone: "info" },
    { label: "Nodes running", value: summary.nodes_running ?? "unknown", tone: "ok" },
    { label: "Active faults", value: summary.faults_active ?? "unknown", tone: summary.faults_active ? "bad" : "ok" },
    { label: "Power condition", value: summary.power_condition ?? "UNKNOWN", tone: "info" },
    { label: "Partial data", value: String(!!summary.partial), tone: summary.partial ? "warn" : "ok" },
    { label: "Profile", value: lab.profile ?? "unknown", tone: "info" },
    { label: "Mode", value: lab.mock ? "mock" : "live", tone: lab.mock ? "info" : "ok" },
  ];
  els.dashboardSummary.innerHTML = cards.map((card) => {
    return `
      <div class="card tone-border-${card.tone}">
        <div class="card-label">${escapeHtml(card.label)}</div>
        <div class="card-value">${escapeHtml(card.value)}</div>
        <div class="card-detail">${escapeHtml(card.tone)}</div>
      </div>
    `;
  }).join("");
}

function escapeHtml(text) {
  const div = document.createElement("div");
  div.textContent = text === null || text === undefined ? "" : String(text);
  return div.innerHTML;
}

function renderActions() {
  if (!actions.length) {
    els.manageActions.innerHTML = "<p class=muted>No actions available.</p>";
    return;
  }
  els.manageActions.innerHTML = actions.map((action) => renderActionCard(action)).join("");
  // wire up preview / confirm buttons
  actions.forEach((action) => {
    const form = document.getElementById(`form-${action.id}`);
    const previewBtn = document.getElementById(`preview-${action.id}`);
    const confirmBtn = document.getElementById(`confirm-${action.id}`);
    const previewBox = document.getElementById(`preview-${action.id}-box`);
    const confirmBox = document.getElementById(`confirm-${action.id}-box`);

    previewBtn.addEventListener("click", async () => {
      const params = readParams(form, action.params);
      if (!params) return;
      previewBtn.disabled = true;
      previewBox.hidden = true;
      confirmBox.hidden = true;
      try {
        const result = await json("/api/v1/control/preview", {
          method: "POST",
          body: { action: action.id, params },
        });
        previewBox.innerHTML = formatPreview(result.preview);
        previewBox.hidden = false;
        document.getElementById(`token-${action.id}`).value = result.confirm_token || "";
        confirmBox.hidden = false;
      } catch (err) {
        previewBox.textContent = `Preview failed: ${err.message}`;
        previewBox.className = "preview-box";
        previewBox.hidden = false;
      } finally {
        previewBtn.disabled = false;
      }
    });

    confirmBtn.addEventListener("click", async () => {
      const params = readParams(form, action.params);
      if (!params) return;
      const token = document.getElementById(`token-${action.id}`).value;
      if (!token) {
        alert("Please preview first");
        return;
      }
      confirmBtn.disabled = true;
      try {
        const result = await json("/api/v1/control/execute", {
          method: "POST",
          body: { action: action.id, params, confirm_token: token },
        });
        confirmBox.textContent = `Executed &mdash; job ${result.job_id} (${result.status})`;
        confirmBox.hidden = false;
        loadJobs();
      } catch (err) {
        confirmBox.textContent = `Execute failed: ${err.message}`;
        confirmBox.hidden = false;
      } finally {
        confirmBtn.disabled = false;
      }
    });
  });
}

function readParams(form, params) {
  const values = {};
  for (const param of params) {
    const input = form.elements[param.name];
    if (!input) {
      alert(`Missing input for ${param.name}`);
      return null;
    }
    let value = input.value;
    if (param.type === "integer") {
      const num = Number(value);
      if (!Number.isInteger(num)) {
        alert(`${param.name} must be an integer`);
        return null;
      }
      value = num;
    }
    values[param.name] = value;
  }
  return values;
}

function renderActionCard(action) {
  const inputs = action.params.map((param) => renderParamInput(param)).join("");
  const riskPill = `<span class="pill">${escapeHtml(action.risk)}</span>`;
  const nativePill = action.dry_run_native ? `<span class="pill">dry-run native</span>` : `<span class="pill">simulated</span>`;
  return `
    <div class="action-card">
      <div class="action-meta">${riskPill}${nativePill}</div>
      <h3>${escapeHtml(action.label)}</h3>
      <p>${escapeHtml(action.description)}</h3>
      <form id="form-${action.id}" novalidate>${inputs}</form>
      <div>
        <button class="button" type="button" id="preview-${action.id}">Preview</button>
        <button class="button button-primary" type="button" id="confirm-${action.id}" hidden>Confirm</button>
        <input type="hidden" id="token-${action.id}" value="">
      </div>
      <div id="preview-${action.id}-box" class="preview-box" hidden></div>
      <div id="confirm-${action.id}-box" class="preview-box" hidden></div>
    </div>
  `;
}

function renderParamInput(param) {
  const label = escapeHtml(param.name);
  let inputHtml;
  if (param.type === "integer") {
    inputHtml = `<input type="number" name="${param.name}" min="${param.minimum ?? 0}" max="${param.maximum ?? 1000}" value="${param.default ?? 0}" required>`;
  } else if (param.type === "enum") {
    const options = param.values.map((v) => `<option value="${escapeHtml(v)}">${escapeHtml(v)}</option>`).join("");
    inputHtml = `<select name="${param.name}" required>${options}</select>`;
  } else {
    inputHtml = `<input type="text" name="${param.name}" value="${escapeHtml(param.default ?? "")}" required>`;
  }
  return `
    <div class="param-row">
      <span>${label}</span>
      ${inputHtml}
    </div>
  `;
}

async function loadJobs() {
  try {
    const payload = await json("/api/v1/control/jobs");
    const rows = (payload.jobs || [])
      .map((job) => {
        const statusTone = job.status === "done" ? "ok" : job.status === "failed" ? "bad" : "idle";
        return `
          <tr>
            <td>${formatTime(job.created_at)}</td>
            <td>${escapeHtml(job.action)}</td>
            <td class="status-${job.status}">${escapeHtml(job.status)}</td>
            <td>${job.exit_code === null ? "&mdash;" : job.exit_code}</td>
            <td>${job.duration_sec === null ? "&mdash;" : job.duration_sec.toFixed(2) + "s"}</td>
          </tr>
        `;
      })
      .join("");
    els.jobsBody.innerHTML = rows || `<tr><td colspan=5 class="muted">No jobs yet.</td></tr>`;
  } catch (err) {
    els.jobsBody.innerHTML = `<tr><td colspan=5>Failed to load jobs: ${escapeHtml(err.message)}</td></tr>`;
  }
}

async function loadAudit() {
  try {
    const payload = await json("/api/v1/control/audit");
    const entries = (payload.audit || [])
      .map((entry) => {
        const ts = new Date((entry.ts || 0) * 1000).toISOString();
        return `
          <div class="audit-entry">
            <div class="meta">${escapeHtml(ts)} &middot; ${escapeHtml(entry.action)} &middot; <strong>${escapeHtml(entry.result)}</strong></div>
            <div>${escapeHtml(entry.detail || "")}</div>
          </div>
        `;
      })
      .join("");
    els.auditList.innerHTML = entries || "<p class=muted>No audit entries yet.</p>";
  } catch (err) {
    els.auditList.innerHTML = `<p>Failed to load audit: ${escapeHtml(err.message)}</p>`;
  }
}

function formatTime(ts) {
  if (!ts) return "&mdash;";
  return new Date(ts * 1000).toISOString().replace("T", " ").slice(0, 16);
}

function formatPreview(preview) {
  const lines = [
    `mode: ${preview.mode}`,
    `argv: ${preview.argv.join(" ")}`,
  ];
  if (preview.stdout) lines.push(`stdout:\n${escapeHtml(preview.stdout)}`);
  if (preview.stderr) lines.push(`stderr:\n${escapeHtml(preview.stderr)}`);
  if (preview.exit_code !== undefined) lines.push(`exit code: ${preview.exit_code}`);
  return lines.join("\n");
}

async function loadActions() {
  try {
    const payload = await json("/api/v1/control/actions");
    actions = payload.actions || [];
  } catch (err) {
    setBanner(els.globalBanner, `Failed to load actions: ${err.message}`, "bad");
  }
}

function showView(name) {
  document.querySelectorAll(".view").forEach((v) => (v.hidden = true));
  document.querySelectorAll(".tab").forEach((t) => {
    t.setAttribute("aria-current", t.dataset.view === name ? "page" : "false");
  });
  document.getElementById(`view-${name}`).hidden = false;
}

document.querySelectorAll(".tab").forEach((tab) => {
  tab.addEventListener("click", () => showView(tab.dataset.view));
});

async function poll() {
  await loadSnapshot();
  await loadJobs();
  await loadAudit();
}

async function init() {
  await loadSession();
  await loadActions();
  showView("dashboard");
  await poll();
  setInterval(poll, 5000);
}

init();
