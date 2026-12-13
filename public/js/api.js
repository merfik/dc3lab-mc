import { isSchemaCompatible, asText } from "./format.js";

const API_ROOT = "/api/v1";
const DEFAULT_TIMEOUT_MS = 12000;

export class ApiError extends Error {
  constructor(message, options = {}) {
    super(message);
    this.name = "ApiError";
    this.status = options.status ?? 0;
    this.collector = options.collector ?? "api";
    this.cause = options.cause;
  }
}

function timeoutSignal(timeoutMs, externalSignal) {
  const controller = new AbortController();
  const timer = window.setTimeout(() => controller.abort(new DOMException("Request timed out", "TimeoutError")), timeoutMs);
  if (externalSignal) {
    if (externalSignal.aborted) {
      window.clearTimeout(timer);
      controller.abort(externalSignal.reason);
    } else {
      externalSignal.addEventListener(
        "abort",
        () => {
          window.clearTimeout(timer);
          controller.abort(externalSignal.reason);
        },
        { once: true },
      );
    }
  }
  return {
    signal: controller.signal,
    clear: () => window.clearTimeout(timer),
  };
}

async function readErrorBody(response) {
  try {
    const data = await response.json();
    if (data && typeof data === "object") {
      return {
        message: asText(data.error, `HTTP ${response.status}`),
        collector: asText(data.collector, "api"),
      };
    }
  } catch {
    // Fall through to the status text.
  }
  return { message: `HTTP ${response.status} ${response.statusText}`.trim(), collector: "api" };
}

async function getJSON(path, options = {}) {
  const timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const controller = timeoutSignal(timeoutMs, options.signal);
  let response;
  try {
    response = await fetch(`${API_ROOT}${path}`, {
      method: "GET",
      headers: { Accept: "application/json" },
      cache: "no-store",
      credentials: "same-origin",
      signal: controller.signal,
    });
  } catch (error) {
    if (error && (error.name === "AbortError" || error.name === "TimeoutError")) {
      throw new ApiError("The status API did not respond in time.", { cause: error });
    }
    throw new ApiError("The status API is unreachable.", { cause: error });
  } finally {
    controller.clear();
  }

  if (!response.ok) {
    const detail = await readErrorBody(response);
    throw new ApiError(detail.message, {
      status: response.status,
      collector: detail.collector,
    });
  }

  try {
    return await response.json();
  } catch (error) {
    throw new ApiError("The status API returned invalid JSON.", { cause: error });
  }
}

export async function fetchSnapshot(fixture = "", options = {}) {
  const query = fixture ? `?fixture=${encodeURIComponent(fixture)}` : "";
  const snapshot = await getJSON(`/snapshot${query}`, options);
  if (!isSchemaCompatible(snapshot)) {
    throw new ApiError("The snapshot does not match the supported schema version.");
  }
  return snapshot;
}

export async function fetchHealth(options = {}) {
  return getJSON("/healthz", options);
}


