const ENTRY = "/static/newim-web/sdk/web/src/client.mjs";
const OPEN_TIMEOUT_MS = 15_000;
const CREDENTIAL_TIMEOUT_MS = 8_000;
const COMMAND_LIMIT = 64;
const JSON_LIMIT = 256 * 1024;
const commands = new Map([
  ["selectConversation", { type: "select_conversation", optional: ["conversationId"] }],
  ["refreshDirectory", { type: "refresh_directory" }],
  ["send", { type: "queue_send", strings: { frame: "body" } }],
  ["resumeSend", { type: "resume_send", strings: { clientId: "clientId" } }],
  ["dismissSend", { type: "dismiss_send", strings: { clientId: "clientId" } }],
  ["listConversations", { type: "list_conversations", optional: ["after"], booleans: ["pinnedFirst"], page: true }],
  ["getConversationSettings", { type: "get_conversation_settings",
    strings: { requestId: "requestId", conversationId: "conversationId" } }],
  ["updateConversationSettings", { type: "update_conversation_settings",
    strings: { requestId: "requestId", conversationId: "conversationId", expectedVersion: "expectedVersion" },
    optional: ["draft"], booleans: ["pinned", "muted"], nullableBooleans: true }],
  ["friendRequest", { type: "friend_request", strings: { requestId: "requestId" } }],
  ["syncFriends", { type: "sync_friends", strings: { requestId: "requestId" }, booleans: ["refresh"], page: true }],
  ["listCachedFriends", { type: "list_cached_friends", strings: { requestId: "requestId", collection: "collection" },
    optional: ["afterId", "afterRequestId"], page: true }],
  ["listMessages", { type: "list_messages", strings: { conversationId: "conversationId" }, optional: ["after"], page: true }],
  ["listPending", { type: "list_pending", optional: ["after"], page: true }],
  ["resume", { type: "resume" }],
  ["takeMetrics", { type: "take_metrics" }],
  ["syncFromNotification", { type: "notification", strings: { marker: "marker" } }],
  ["logout", { type: "logout" }],
]);
const statusCodes = ["", "invalid_input", "closed", "busy"];
const accountEvents = new Set(["conversation_settings", "conversation_settings_failed",
  "friend_result", "friend_failed", "friends_synced", "cached_friends"]);

let current = null;
let nextSession = 0;
let nextRequest = 0;

function callback(target, ...args) {
  try { target?.(...args); } catch { /* Consumer callbacks are isolated from the SDK. */ }
}

function deliver(state, event) {
  if (current !== state) return;
  if (state.loggedOut && accountEvents.has(event.type)) return;
  callback(state.listener, state.id, event.type, JSON.stringify(event));
}

function errorCode(error) {
  switch (error?.code) {
    case "STORE_INVALID_INPUT": return "invalid_input";
    case "STORE_BUSY": return "busy";
    case "STORE_CANCELLED": return "closed";
    default: return String(error?.code ?? "").startsWith("STORE_") ? "store_unavailable" : "internal_failure";
  }
}

function finishCredential(state, pending, value) {
  if (!pending || state.credential !== pending) return false;
  state.credential = null;
  clearTimeout(pending.timer);
  pending.signal.removeEventListener("abort", pending.abort);
  pending.resolve(value);
  return true;
}

function requestCredential(state, { account, cause, signal }) {
  if (current !== state || state.loggedOut || signal.aborted) return null;
  finishCredential(state, state.credential, null);
  return new Promise(resolve => {
    const request = String(++nextRequest);
    const pending = { request, account, signal, resolve, expires: performance.now() + CREDENTIAL_TIMEOUT_MS };
    pending.abort = () => finishCredential(state, pending, null);
    pending.timer = setTimeout(pending.abort, CREDENTIAL_TIMEOUT_MS);
    state.credential = pending;
    signal.addEventListener("abort", pending.abort, { once: true });
    deliver(state, { type: "credential_required", request, account, cause });
  });
}

function activeCredential(session, request) {
  if (!current || current.id !== session || current.loggedOut) return null;
  const waiting = current.credential;
  return waiting && waiting.request === request && performance.now() < waiting.expires ? waiting : null;
}

export function provideCredential(session, request, bearer, expiresAtMs) {
  const waiting = activeCredential(session, request);
  if (!waiting || typeof bearer !== "string" || !/^n1_[0-9a-f]{32}_[A-Za-z0-9_-]{43}$/.test(bearer) ||
      typeof expiresAtMs !== "string") return false;
  const expires = Number(expiresAtMs);
  if (!Number.isSafeInteger(expires) || String(expires) !== expiresAtMs || expires <= Date.now()) return false;
  return finishCredential(current, waiting, { account: waiting.account, bearer, expiresAtMs: expires });
}

export function rejectCredential(session, request) {
  return finishCredential(current, activeCredential(session, request), null);
}

function invalidate(state) {
  if (current !== state) return;
  current = null;
  state.listener = null;
  clearTimeout(state.openDeadline);
  state.opening.abort();
  finishCredential(state, state.credential, null);
  state.sdk?.close();
}

export function closeSession(session) {
  if (!current || current.id !== session) return false;
  invalidate(current);
  return true;
}

function sameOrigin(origin) {
  if (typeof origin !== "string") return false;
  try {
    const address = new URL(origin);
    return address.protocol === "https:" && address.origin === location.origin && address.pathname === "/" &&
      !address.search && !address.hash && !address.username && !address.password;
  } catch {
    return false;
  }
}

async function initialize(state, origin, account) {
  if (current !== state) return;
  try {
    if (!sameOrigin(origin)) {
      deliver(state, { type: "adapter_error", code: "invalid_input" });
      invalidate(state);
      return;
    }
    const url = new URL(ENTRY, location.origin).href;
    const { openWebSession } = await import(/* @vite-ignore */ url);
    if (current !== state) return;
    const sdk = await openWebSession({
      account, credentials: detail => requestCredential(state, detail), signal: state.opening.signal,
    });
    if (current !== state) {
      sdk.close();
      return;
    }
    state.sdk = sdk;
    sdk.addEventListener("event", ({ detail }) => {
      deliver(state, detail);
      if (detail.type === "store_error") invalidate(state);
    });
    if (navigator.onLine) {
      const status = await sdk.submit({ type: "network_available" });
      if (status !== 0) {
        deliver(state, { type: "adapter_error", code: statusCodes[status] ?? "internal_failure" });
        invalidate(state);
      }
    }
  } catch (error) {
    deliver(state, { type: "adapter_error", code: errorCode(error) });
    invalidate(state);
  } finally {
    clearTimeout(state.openDeadline);
  }
}

export function openSession(origin, account, listener) {
  if (current) invalidate(current);
  const opening = new AbortController();
  const state = { id: String(++nextSession), listener, credential: null, sdk: null, queued: 0, loggedOut: false, opening };
  current = state;
  const cancelled = new Promise(resolve => opening.signal.addEventListener("abort", resolve, { once: true }));
  state.openDeadline = setTimeout(() => {
    deliver(state, { type: "adapter_error", code: "store_unavailable" });
    invalidate(state);
  }, OPEN_TIMEOUT_MS);
  state.commands = Promise.race([cancelled, Promise.resolve().then(() => initialize(state, origin, account))]);
  return state.id;
}

function input(spec, json) {
  const args = JSON.parse(json);
  if (!args || typeof args !== "object" || Array.isArray(args)) throw new TypeError();
  const event = { type: spec.type };
  if (spec.type === "friend_request") {
    if (!args.request || typeof args.request !== "object" || Array.isArray(args.request)) throw new TypeError();
    event.request = args.request;
  }
  for (const [key, name] of Object.entries(spec.strings ?? {})) {
    if (typeof args[key] !== "string") throw new TypeError();
    event[name] = args[key];
  }
  for (const key of spec.optional ?? []) {
    if (args[key] != null && typeof args[key] !== "string") throw new TypeError();
    event[key] = args[key] ?? null;
  }
  for (const key of spec.booleans ?? []) {
    if (args[key] === undefined || (spec.nullableBooleans && args[key] === null)) continue;
    if (typeof args[key] !== "boolean") throw new TypeError();
    event[key] = args[key];
  }
  if (spec.page) {
    if (!Number.isSafeInteger(args.limit) || args.limit < 1) throw new TypeError();
    event.limit = args.limit;
  }
  return event;
}

export function invokeSession(session, method, json, result) {
  const state = current;
  const reject = code => queueMicrotask(() => callback(result, code));
  if (!state || state.id !== session || state.loggedOut) return reject("closed");
  if (typeof method !== "string" || method.length > 32 || typeof json !== "string" || json.length > JSON_LIMIT) {
    return reject("invalid_input");
  }
  const spec = commands.get(method);
  if (!spec) return reject("unsupported_method");
  if (state.queued >= COMMAND_LIMIT) return reject("busy");

  let event;
  try { event = input(spec, json); } catch { return reject("invalid_input"); }
  state.queued++;
  state.commands = state.commands.then(async () => {
    let code = "closed";
    if (current === state && state.sdk && !state.loggedOut) {
      if (event.type === "logout") {
        state.loggedOut = true;
        finishCredential(state, state.credential, null);
      }
      try { code = statusCodes[await state.sdk.submit(event)] ?? "internal_failure"; }
      catch (error) { code = errorCode(error); }
    }
    state.queued--;
    callback(result, current === state ? code : "closed");
  });
}
