export const SCHEMA_VERSION = "1.0";

const DATE_FORMAT = new Intl.DateTimeFormat(undefined, {
  year: "numeric",
  month: "short",
  day: "2-digit",
  hour: "2-digit",
  minute: "2-digit",
  second: "2-digit",
});

export function asText(value, fallback = "unknown") {
  if (value === null || value === undefined || value === "") {
    return fallback;
  }
  return String(value);
}

export function titleCase(value) {
  return asText(value)
    .replace(/[_-]+/g, " ")
    .replace(/\b\w/g, (letter) => letter.toUpperCase());
}

export function toneForNodeState(state) {
  switch (state) {
    case "running":
      return "ok";
    case "paused":
      return "warn";
    case "stopped":
    case "undefined":
    case "unknown":
      return "idle";
    default:
      return "idle";
  }
}

export function toneForLink(link) {
  switch (link) {
    case "up":
      return "ok";
    case "down":
      return "bad";
    default:
      return "idle";
  }
}

export function toneForFeed(feed) {
  switch (feed) {
    case "CLOSED":
      return "ok";
    case "OPEN":
      return "bad";
    case "HEARTBEAT_LOST":
      return "warn";
    default:
      return "idle";
  }
}

export function toneForCondition(condition) {
  switch (condition) {
    case "NORMAL":
      return "ok";
    case "DEGRADED_FEED":
    case "HOLD":
      return "warn";
    case "DUAL_FEED_LOSS":
      return "bad";
    default:
      return "idle";
  }
}

export function toneForSeverity(severity) {
  return severity === "error" ? "bad" : "warn";
}

export function toneForDaemon(daemon) {
  if (!daemon || typeof daemon !== "object") {
    return "idle";
  }
  if (daemon.dry_run || daemon.armed === false) {
    return "info";
  }
  if (daemon.state === "running") {
    return "ok";
  }
  return "idle";
}

export function badgeClass(tone) {
  return `badge badge-${tone}`;
}

export function dotClass(tone) {
  return `dot dot-${tone}`;
}

export function formatDateTime(value) {
  if (!value) {
    return "unknown";
  }
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) {
    return asText(value);
  }
  return DATE_FORMAT.format(date);
}

export function relativeAge(value, now = Date.now()) {
  if (!value) {
    return "unknown";
  }
  const then = new Date(value).getTime();
  if (Number.isNaN(then)) {
    return "unknown";
  }
  const seconds = Math.max(0, Math.round((now - then) / 1000));
  if (seconds < 5) {
    return "just now";
  }
  if (seconds < 60) {
    return `${seconds}s ago`;
  }
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) {
    return `${minutes}m ago`;
  }
  const hours = Math.floor(minutes / 60);
  if (hours < 24) {
    return `${hours}h ago`;
  }
  const days = Math.floor(hours / 24);
  return `${days}d ago`;
}

export function formatPort(value) {
  if (value === null || value === undefined || value === "") {
    return "unknown";
  }
  const port = Number(value);
  return Number.isFinite(port) ? String(port) : asText(value);
}

export function isSchemaCompatible(snapshot) {
  return Boolean(
    snapshot &&
      typeof snapshot === "object" &&
      snapshot.schema_version === SCHEMA_VERSION &&
      snapshot.read_only === true &&
      Array.isArray(snapshot.nodes) &&
      Array.isArray(snapshot.networks) &&
      Array.isArray(snapshot.links) &&
      Array.isArray(snapshot.faults) &&
      Array.isArray(snapshot.errors),
  );
}

export function faultTouchesNode(fault, node) {
  if (!fault || !node) {
    return false;
  }
  const scope = asText(fault.scope, "");
  if (!scope) {
    return false;
  }
  if (node.id && scope.includes(node.id)) {
    return true;
  }
  if (Array.isArray(node.networks)) {
    return node.networks.some((entry) => entry && entry.name && scope.includes(entry.name));
  }
  return false;
}

export function faultsForNode(snapshot, node) {
  if (!snapshot || !Array.isArray(snapshot.faults)) {
    return [];
  }
  return snapshot.faults.filter((fault) => fault && fault.active && faultTouchesNode(fault, node));
}

export function collectFencedTargets(snapshot) {
  const targets = new Set();
  if (!snapshot || !Array.isArray(snapshot.nodes)) {
    return [];
  }

  // The collector's node flag is the current authoritative state. If any node
  // carries a power record, do not replay historical fence events: a completed
  // restore would otherwise keep the target listed forever.
  let hasPowerRecords = false;
  for (const node of snapshot.nodes) {
    if (node && node.power && typeof node.power === "object") {
      hasPowerRecords = true;
      if (node.power.fenced === true) {
        targets.add(asText(node.id));
      }
    }
  }
  if (hasPowerRecords) {
    return [...targets].filter((item) => item && item !== "unknown").sort();
  }

  // Fallback for snapshots that only provide event history.
  if (Array.isArray(snapshot.power?.events)) {
    for (const event of snapshot.power.events) {
      if (!event || typeof event !== "object") {
        continue;
      }
      if (Array.isArray(event.fenced)) {
        targets.clear();
        event.fenced.forEach((item) => targets.add(asText(item)));
      }
      if (event.event === "fence-completed" && event.target) {
        targets.add(asText(event.target));
      }
      if (event.event === "restore-completed" && event.target) {
        targets.delete(asText(event.target));
      }
      if (event.event === "dual-feed-loss" && Array.isArray(event.targets)) {
        event.targets.forEach((item) => targets.add(asText(item)));
      }
    }
  }
  return [...targets].filter((item) => item && item !== "unknown").sort();
}

const EVENT_TONES = {
  "power-daemon-start": "info",
  "power-daemon-stop": "idle",
  "breaker-state": "info",
  "degraded-feed": "warn",
  "dual-feed-loss": "bad",
  "unknown-state": "warn",
  "fence-completed": "bad",
  "fence-failed": "bad",
  "restore-completed": "ok",
  "restore-dry-run": "info",
  "restore-skipped": "idle",
  "power-events-log-write-failed": "warn",
};

export function toneForEvent(event) {
  const name = event && event.event;
  return EVENT_TONES[name] || "info";
}

const EVENT_LABELS = {
  "power-daemon-start": "Power daemon started",
  "power-daemon-stop": "Power daemon stopped",
  "breaker-state": "Breaker state",
  "degraded-feed": "Single feed lost",
  "dual-feed-loss": "Dual feed loss",
  "unknown-state": "Unknown state hold",
  "fence-completed": "Fence completed",
  "fence-failed": "Fence failed",
  "restore-completed": "Restore completed",
  "restore-dry-run": "Restore dry-run",
  "restore-skipped": "Restore skipped",
  "power-events-log-write-failed": "Event log write failed",
};

export function eventLabel(event) {
  const name = event && event.event;
  return EVENT_LABELS[name] || titleCase(asText(name, "event"));
}

const SENSITIVE_EVENT_KEY = /(pass(word)?|secret|token|credential|private|api[_-]?key)/i;

export function eventDetail(event) {
  if (!event || typeof event !== "object") {
    return "";
  }
  const parts = [];
  for (const [key, value] of Object.entries(event)) {
    if (key === "timestamp" || key === "event" || value === null || value === undefined) {
      continue;
    }
    if (SENSITIVE_EVENT_KEY.test(key)) {
      parts.push(`${key}: [redacted]`);
      continue;
    }
    if (Array.isArray(value)) {
      parts.push(`${key}: ${value.length ? value.join(", ") : "none"}`);
    } else if (typeof value === "object") {
      parts.push(`${key}: ${JSON.stringify(value)}`);
    } else {
      parts.push(`${key}: ${value}`);
    }
  }
  return parts.join(" · ");
}

export function nodeRoleLabel(node) {
  return asText(node && node.role, "unknown");
}

export function nodeTierLabel(node) {
  const tier = asText(node && node.tier, "unknown");
  const labels = {
    mmr: "MMR",
    fw: "FW",
    spine: "Spine",
    leaf: "Leaf",
    server: "Server",
    bms: "BMS",
  };
  return labels[tier.toLowerCase()] || titleCase(tier);
}

export function consoleCommand(snapshot, node) {
  const profile = snapshot && snapshot.lab ? asText(snapshot.lab.profile, "profile") : "profile";
  const id = node ? asText(node.id, "node") : "node";
  return `./lab-manager.sh --profile ${profile} console ${id}`;
}

export function resetCommand(snapshot) {
  const profile = snapshot && snapshot.lab ? asText(snapshot.lab.profile, "profile") : "profile";
  return `./fault.sh --profile ${profile} reset`;
}

export function countLinks(snapshot, networkName) {
  const result = { up: 0, down: 0, unknown: 0, total: 0 };
  if (!snapshot || !Array.isArray(snapshot.nodes)) {
    return result;
  }
  for (const node of snapshot.nodes) {
    if (!node || !Array.isArray(node.networks)) {
      continue;
    }
    for (const entry of node.networks) {
      if (!entry || entry.name !== networkName) {
        continue;
      }
      result.total += 1;
      if (entry.link === "up") {
        result.up += 1;
      } else if (entry.link === "down") {
        result.down += 1;
      } else {
        result.unknown += 1;
      }
    }
  }
  return result;
}

export function eventMatchesNode(event, node) {
  if (!event || !node) {
    return false;
  }
  const id = asText(node.id, "");
  if (!id) {
    return false;
  }
  if (asText(event.target, "") === id) {
    return true;
  }
  if (Array.isArray(event.targets) && event.targets.includes(id)) {
    return true;
  }
  if (Array.isArray(event.fenced) && event.fenced.includes(id)) {
    return true;
  }
  return false;
}
