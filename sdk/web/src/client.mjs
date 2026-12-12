import { StoreError } from "./indexed-store.mjs";

const OPEN_TIMEOUT_MS = 10_000;

class WebSession extends EventTarget {
  #worker;
  #account;
  #credentials;
  #credentialRequest = null;
  #pending = new Map();
  #networkChanges = [];
  #networkRequest = null;
  #nextId = 0;
  #lifecycle = new AbortController();

  constructor(account, credentials) {
    super();
    this.#account = account;
    this.#credentials = credentials;
    this.#worker = new Worker(new URL("./worker.mjs", import.meta.url), { type: "module" });
    this.#worker.onmessage = ({ data }) => this.#receive(data);
    this.#worker.onerror = () => this.#failed("STORE_IO");
    this.#worker.onmessageerror = () => this.#failed("STORE_IO");
  }

  async initialize() {
    const timer = setTimeout(() => this.#end("STORE_IO"), OPEN_TIMEOUT_MS);
    try {
      await this.#request("open", { account: this.#account });
    } finally {
      clearTimeout(timer);
    }
    const { signal } = this.#lifecycle;
    for (const [name, type] of [["online", "network_available"], ["offline", "network_lost"]]) {
      addEventListener(name, () => this.#queueNetworkChange(type), { signal });
    }
    return this;
  }

  #receive(data) {
    if (!this.#worker) return;
    switch (data.kind) {
      case "reply": {
        if (data.id === this.#networkRequest) {
          this.#networkRequest = null;
          this.#flushNetworkChanges();
          break;
        }
        const pending = this.#pending.get(data.id);
        this.#pending.delete(data.id);
        pending?.resolve(data.status);
        break;
      }
      case "event":
        this.dispatchEvent(new CustomEvent("event", { detail: data.event }));
        break;
      case "credentials":
        void this.#loadCredential(data.operation, data.cause);
        break;
      case "cancel_credentials":
        if (this.#credentialRequest?.operation === data.operation) this.#cancelCredential();
        break;
      case "failure":
        this.#failed(data.code);
        break;
    }
  }

  async #loadCredential(operation, cause) {
    this.#cancelCredential();
    const abort = new AbortController();
    const state = { operation, abort };
    this.#credentialRequest = state;
    let credential = null;
    try {
      const value = await this.#credentials({ account: this.#account, cause, signal: abort.signal });
      if (typeof value?.account === "string" && typeof value?.bearer === "string" &&
          typeof value?.expiresAtMs === "number") {
        const { account, bearer, expiresAtMs } = value;
        credential = { account, bearer, expiresAtMs };
      }
    } catch {
      // The shared session schedules the next credential attempt.
    }
    if (this.#credentialRequest !== state) return;
    this.#credentialRequest = null;
    this.#worker?.postMessage({ kind: "credentials", operation, credential });
  }

  #cancelCredential() {
    const state = this.#credentialRequest;
    this.#credentialRequest = null;
    state?.abort.abort();
  }

  #queueNetworkChange(type) {
    // Keep the loss that invalidates the old connection before its recovery.
    if (type === "network_lost") this.#networkChanges.length = 0;
    if (this.#networkChanges.at(-1) !== type) this.#networkChanges.push(type);
    this.#flushNetworkChanges();
  }

  #flushNetworkChanges() {
    if (!this.#worker || this.#networkRequest !== null) return;
    const type = this.#networkChanges.shift();
    if (!type) return;
    const id = ++this.#nextId;
    this.#networkRequest = id;
    try {
      this.#worker.postMessage({ kind: "submit", id, event: { type } });
    } catch {
      this.#failed("STORE_IO");
    }
  }

  #request(kind, fields) {
    if (!this.#worker) return Promise.reject(new StoreError("STORE_CANCELLED"));
    if (this.#pending.size >= 64) return Promise.resolve(3);
    const id = ++this.#nextId;
    return new Promise((resolve, reject) => {
      this.#pending.set(id, { resolve, reject });
      try {
        this.#worker.postMessage({ kind, id, ...fields });
      } catch {
        this.#pending.delete(id);
        reject(new StoreError("STORE_INVALID_INPUT"));
      }
    });
  }

  submit(event) {
    return this.#request("submit", { event });
  }

  #failed(code) {
    this.#end(code);
    this.dispatchEvent(new CustomEvent("event", { detail: { type: "store_error", code } }));
  }

  #end(code) {
    if (!this.#worker) return;
    this.#lifecycle.abort();
    this.#cancelCredential();
    this.#worker.terminate();
    this.#worker = null;
    this.#networkChanges.length = 0;
    this.#networkRequest = null;
    for (const pending of this.#pending.values()) pending.reject(new StoreError(code));
    this.#pending.clear();
  }

  close() {
    this.#end("STORE_CANCELLED");
  }
}

/// Open one account from the site's verified login and credential refresh path.
export async function openWebSession({ account, credentials, signal } = {}) {
  if (location.protocol !== "https:" || typeof account !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(account) ||
      typeof credentials !== "function" || (signal != null && !(signal instanceof AbortSignal))) {
    throw new StoreError("STORE_INVALID_INPUT");
  }
  if (signal?.aborted) throw new StoreError("STORE_CANCELLED");
  const session = new WebSession(account, credentials);
  const cancel = () => session.close();
  try {
    signal?.addEventListener("abort", cancel, { once: true });
    await session.initialize();
    if (signal?.aborted) throw new StoreError("STORE_CANCELLED");
    return session;
  } catch (error) {
    session.close();
    throw error;
  } finally {
    signal?.removeEventListener("abort", cancel);
  }
}
