import { StoreError } from "./indexed-store.mjs";
import { openSessionTransaction } from "./session-transaction.mjs";
import { wasmSessionFactory } from "./wasm-session.mjs";
import { MAX_EVENT_BYTES, MAX_FRAME_BYTES, REQUEST_TIMEOUT_MS, SUBPROTOCOL, request, socketUrl, verifyAccount } from "./transport.mjs";

const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: true });
const publicEvents = new Set([
  "network_available", "network_changed", "network_lost", "refresh_directory", "resume", "logout",
  "select_conversation", "notification", "queue_send", "resume_send", "take_metrics",
  "list_pending", "dismiss_send", "list_messages", "list_conversations",
  "get_conversation_settings", "update_conversation_settings",
  "friend_request", "sync_friends", "list_cached_friends",
]);

function encodeInput(nowMs, event) {
  const random = crypto.getRandomValues(new Uint32Array(1))[0];
  try {
    return encoder.encode(JSON.stringify({ nowMs, random, event }));
  } catch {
    return null;
  }
}

function fail(operation, reason = "temporary") {
  return { type: "transport_failed", operation, reason };
}

class WorkerSession {
  #session;
  #account;
  #operations = new Map();
  #credentialRequest = null;
  #credentialDeadline;
  #bearer = null;
  #tail = Promise.resolve();
  #now = 0;
  #closed = false;
  #timer;
  #tickPending = false;

  constructor(session, account) {
    this.#session = session;
    this.#account = account;
    this.#timer = setInterval(() => {
      if (this.#tickPending) return;
      this.#tickPending = true;
      this.#enqueue(async () => {
        try { await this.#submit({ type: "tick" }); }
        finally { this.#tickPending = false; }
      });
    }, 500);
  }

  #enqueue(action) {
    this.#tail = this.#tail.then(() => {
      if (!this.#closed) return action();
    }).catch(error => {
      this.close();
      self.postMessage({ kind: "failure", code: error instanceof StoreError ? error.code : "STORE_IO" });
    });
  }

  dispatch(message) {
    this.#enqueue(async () => {
      const { kind, id, event, operation, credential } = message;
      if (kind === "credentials") {
        await this.#acceptCredential(operation, credential);
      } else if (kind === "submit") {
        const status = publicEvents.has(event?.type) ? await this.#submit(event) : 1;
        self.postMessage({ kind: "reply", id, status });
      }
    });
  }

  async #submit(event, credential = null) {
    this.#now = Math.max(this.#now, Date.now());
    const input = encodeInput(this.#now, event);
    if (!input || input.byteLength > MAX_EVENT_BYTES) {
      if (event.operation && (event.type === "http" || event.type === "frame")) {
        return this.#submit(fail(event.operation, "protocol"));
      }
      return 1;
    }
    const { status, outputs, advanceGeneration } = await this.#session.submit(input);
    if (status === 0) {
      if (credential) this.#bearer = credential;
      if (event.type === "logout") this.#bearer = null;
    }
    if (advanceGeneration) this.#bearer = null;
    let notifyAuthorization = advanceGeneration && event.type !== "logout";
    for (const bytes of outputs) {
      const effect = JSON.parse(decoder.decode(bytes));
      if (notifyAuthorization && effect.type === "credentials_required") {
        this.#authorizationPending();
        notifyAuthorization = false;
      }
      this.#effect(effect);
    }
    if (notifyAuthorization) this.#authorizationPending();
    return status;
  }

  #authorizationPending() {
    self.postMessage({ kind: "event", event: { type: "authorization_pending" } });
  }

  async #acceptCredential(operation, credential) {
    if (this.#credentialRequest !== operation) return;
    this.#credentialRequest = null;
    clearTimeout(this.#credentialDeadline);
    const { account, bearer, expiresAtMs } = credential ?? {};
    if (account !== this.#account || typeof bearer !== "string" || !/^n1_[0-9a-f]{32}_[A-Za-z0-9_-]{43}$/.test(bearer) ||
        !Number.isSafeInteger(expiresAtMs) || expiresAtMs <= Date.now()) {
      await this.#submit(fail(operation));
      return;
    }
    const state = this.#start(operation);
    void verifyAccount(account, bearer, state.abort.signal).then(() => {
      this.#complete(operation, state, { type: "credentials", operation, account, expiresAtMs, verified: true }, bearer);
    }).catch(error => this.#complete(operation, state, fail(operation, error.reason)));
  }

  #effect(effect) {
    switch (effect.type) {
      case "credentials_required":
        this.#bearer = null;
        this.#cancel(this.#credentialRequest);
        this.#credentialRequest = effect.operation;
        this.#credentialDeadline = setTimeout(() => this.#enqueue(async () => {
          if (this.#credentialRequest !== effect.operation) return;
          this.#cancel(effect.operation);
          await this.#submit(fail(effect.operation));
        }), REQUEST_TIMEOUT_MS);
        self.postMessage({ kind: "credentials", operation: effect.operation, cause: effect.cause });
        return;
      case "http":
        this.#http(effect);
        return;
      case "open_socket":
        this.#openSocket(effect);
        return;
      case "subscribe":
        this.#subscribe(effect);
        return;
      case "cancel":
        this.#cancel(effect.operation);
        return;
      case "metrics":
        this.#http(effect);
        return;
      default:
        self.postMessage({ kind: "event", event: effect });
    }
  }

  #start(operation) {
    const state = { abort: new AbortController(), socket: null, opened: false, queued: 0, closing: false };
    state.deadline = setTimeout(() => state.abort.abort(), REQUEST_TIMEOUT_MS);
    this.#operations.set(operation, state);
    return state;
  }

  #cancel(operation) {
    if (this.#credentialRequest !== null && operation === this.#credentialRequest) {
      this.#credentialRequest = null;
      clearTimeout(this.#credentialDeadline);
      self.postMessage({ kind: "cancel_credentials", operation });
    }
    const state = this.#operations.get(operation);
    if (!state) return;
    this.#operations.delete(operation);
    clearTimeout(state.deadline);
    state.abort.abort();
    state.socket?.close();
  }

  #complete(operation, state, event, credential = null) {
    this.#enqueue(async () => {
      if (this.#operations.get(operation) !== state) return;
      this.#cancel(operation);
      if (event) await this.#submit(event, credential);
    });
  }

  #http(effect) {
    const metrics = effect.type === "metrics";
    const operation = metrics ? Symbol() : effect.operation;
    const state = this.#start(operation);
    if (!this.#bearer) {
      this.#complete(operation, state, metrics ? null : fail(operation, "unauthorized"));
      return;
    }
    void request(effect, this.#bearer, state.abort.signal).then(result => {
      this.#complete(operation, state, metrics ? null : { type: "http", operation, verified: true, ...result });
    }).catch(error => this.#complete(operation, state, metrics ? null : fail(operation, error.reason)));
  }

  #openSocket({ operation, subprotocol }) {
    const state = this.#start(operation);
    if (!this.#bearer || subprotocol !== SUBPROTOCOL) {
      this.#complete(operation, state, fail(operation, this.#bearer ? "protocol" : "unauthorized"));
      return;
    }
    void socketUrl(this.#bearer, state.abort.signal).then(url => {
      if (this.#operations.get(operation) !== state) return;
      clearTimeout(state.deadline);
      const ws = new WebSocket(url, SUBPROTOCOL);
      state.socket = ws;
      state.deadline = setTimeout(() => this.#complete(operation, state, fail(operation)), REQUEST_TIMEOUT_MS);
      ws.onopen = () => {
        clearTimeout(state.deadline);
        if (ws.protocol !== SUBPROTOCOL) {
          this.#complete(operation, state, fail(operation, "protocol"));
          return;
        }
        state.opened = true;
        this.#socketEvent(operation, state, { type: "socket_opened", operation, verified: true, subprotocol });
      };
      ws.onmessage = ({ data }) => this.#frame(operation, state, data);
      ws.onclose = ({ code, reason }) => this.#complete(operation, state,
        state.opened ? { type: "socket_closed", operation, code, reason } : fail(operation));
    }).catch(error => this.#complete(operation, state, fail(operation, error.reason)));
  }

  #socketEvent(operation, state, event) {
    this.#enqueue(async () => {
      if (event.type === "frame") state.queued--;
      if (this.#operations.get(operation) === state) await this.#submit(event);
    });
  }

  #subscribe({ operation, body }) {
    const state = this.#operations.get(operation);
    if (!state) return;
    if (state.socket?.readyState !== WebSocket.OPEN) {
      this.#complete(operation, state, fail(operation));
      return;
    }
    try {
      state.socket.send(body);
      this.#socketEvent(operation, state, { type: "socket_subscribed", operation });
    } catch {
      this.#complete(operation, state, fail(operation));
    }
  }

  #frame(operation, state, data) {
    if (state.closing || this.#operations.get(operation) !== state) return;
    if (typeof data !== "string" || data.length > MAX_FRAME_BYTES || encoder.encode(data).byteLength > MAX_FRAME_BYTES ||
        state.queued >= 128) {
      state.closing = true;
      state.socket.close();
      return;
    }
    state.queued++;
    this.#socketEvent(operation, state, { type: "frame", operation, body: data });
  }

  close() {
    if (this.#closed) return;
    this.#closed = true;
    clearInterval(this.#timer);
    this.#bearer = null;
    this.#cancel(this.#credentialRequest);
    for (const operation of this.#operations.keys()) this.#cancel(operation);
    this.#session.close();
  }
}

let actor;
let opened = false;
self.onmessage = async ({ data }) => {
  if (data?.kind === "open" && !opened) {
    opened = true;
    try {
      if (location.protocol !== "https:") throw new StoreError("STORE_INVALID_INPUT");
      const response = await fetch(new URL("./newim_web.wasm", import.meta.url), { mode: "same-origin", redirect: "error" });
      const module = await WebAssembly.compileStreaming(response);
      actor = new WorkerSession(await openSessionTransaction(location.origin, data.account, wasmSessionFactory(module)), data.account);
      self.postMessage({ kind: "reply", id: data.id, status: 0 });
    } catch (error) {
      self.postMessage({ kind: "failure", code: error instanceof StoreError ? error.code : "STORE_UNSUPPORTED_ENGINE" });
    }
    return;
  }
  actor?.dispatch(data);
};
