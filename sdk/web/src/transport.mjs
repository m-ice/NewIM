const GRANT = "/api/v1/browser/gateway-grant";
const SOCKET = /^\/api\/v1\/browser\/gateway\/[0-9a-f]{32}$/;
const SETTINGS = /^\/api\/v1\/conversations\/[A-Za-z0-9_-]{1,128}\/settings$/;
export const SUBPROTOCOL = "newim.v1";
export const MAX_EVENT_BYTES = 1024 * 1024;
export const MAX_FRAME_BYTES = 66_048;
export const REQUEST_TIMEOUT_MS = 10_000;

export class TransportError extends Error {
  constructor(reason) {
    super(reason);
    this.reason = reason;
  }
}

async function bodyText(response, limit) {
  if (!response.body) return "";
  const reader = response.body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let size = 0;
  let text = "";
  const decode = (bytes, options) => {
    try { return decoder.decode(bytes, options); }
    catch { throw new TransportError("protocol"); }
  };
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) return text + decode();
      size += value.byteLength;
      if (size > limit) throw new TransportError("protocol");
      text += decode(value, { stream: true });
    }
  } catch (error) {
    void reader.cancel().catch(() => {});
    throw error;
  } finally {
    reader.releaseLock();
  }
}

function endpoint(method, path, bearer, signal, body) {
  const url = new URL(path, location.origin);
  if (url.protocol !== "https:" || url.origin !== location.origin ||
      !path.startsWith("/api/v1/") || url.pathname !== path || url.search || url.hash) {
    throw new TransportError("protocol");
  }
  const headers = { Authorization: `Bearer ${bearer}` };
  if (body !== undefined) headers["Content-Type"] = "application/json";
  const options = { method, body, headers, signal, mode: "same-origin",
    credentials: "same-origin", redirect: "error", cache: "no-store" };
  if (path === GRANT) {
    // Send Origin even under a no-referrer policy. The URL above is checked
    // against the Worker origin and redirects are rejected.
    options.mode = "cors";
    options.referrerPolicy = "no-referrer";
  }
  return fetch(url, options);
}

export async function request(effect, bearer, signal) {
  const { method, path, body: payload } = effect;
  if (method !== "POST") {
    const settingsRequest = SETTINGS.test(path) &&
      ((method === "GET" && payload === "") || (method === "PATCH" && typeof payload === "string"));
    if (!settingsRequest) throw new TransportError("protocol");
  }
  const response = await endpoint(method, path, bearer, signal, method === "GET" ? undefined : payload);
  const traceId = response.headers.get("X-NewIM-Trace-Id");
  const body = await bodyText(response, MAX_EVENT_BYTES);
  return { status: response.status, body, ...(traceId ? { traceId } : {}) };
}

async function jsonResponse(response, status, limit) {
  if (response.status !== status) {
    void response.body?.cancel().catch(() => {});
    if (response.status === 401) throw new TransportError("unauthorized");
    if (response.status === 403) throw new TransportError("conversation_forbidden");
    if (response.status === 429 || response.status >= 500) throw new TransportError("temporary");
    throw new TransportError("protocol");
  }
  try {
    return JSON.parse(await bodyText(response, limit));
  } catch (error) {
    if (error instanceof SyntaxError) throw new TransportError("protocol");
    throw error;
  }
}

export async function verifyAccount(account, bearer, signal) {
  const profile = await jsonResponse(await endpoint("GET", "/api/v1/users/me", bearer, signal), 200, 65_536);
  if (profile?.version !== 1 || profile.profile?.userId !== account) throw new TransportError("unauthorized");
}

export async function socketUrl(bearer, signal) {
  const grant = await jsonResponse(await endpoint("POST", GRANT, bearer, signal), 201, 1024);
  if (typeof grant?.path !== "string" || !SOCKET.test(grant.path)) throw new TransportError("protocol");
  const url = new URL(grant.path, location.origin);
  url.protocol = "wss:";
  return url;
}
