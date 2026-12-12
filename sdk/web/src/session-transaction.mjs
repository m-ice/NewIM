import { openIndexedStore, StoreError } from "./indexed-store.mjs";

// Keep the native session's per-event byte limit at the Worker boundary.
const MAX_EVENT_BYTES = 1024 * 1024;

function eventBytes(bytes) {
  return bytes instanceof Uint8Array && bytes.byteLength > 0 && bytes.byteLength <= MAX_EVENT_BYTES;
}

class SessionTransaction {
  #store;
  #version;
  #engine;
  #busy = false;

  constructor(store, version, engine) {
    this.#store = store;
    this.#version = version;
    this.#engine = engine;
  }

  async submit(input) {
    if (!this.#engine) throw new StoreError("STORE_RECOVERY_REQUIRED");
    if (this.#busy) throw new StoreError("STORE_BUSY");
    if (!eventBytes(input)) throw new StoreError("STORE_INVALID_INPUT");

    this.#busy = true;
    try {
      // step owns the staged bytes and performs no I/O. An input can produce
      // several storage mutations as well as an ordered list of SDK effects.
      const { changes, advanceGeneration, outputs, status } = this.#engine.step(input);
      if (!Array.isArray(outputs) || outputs.some(bytes => !eventBytes(bytes)) ||
          typeof advanceGeneration !== "boolean") {
        throw new StoreError("STORE_RECOVERY_REQUIRED");
      }
      this.#version = await this.#store.commit(this.#version, changes, advanceGeneration);
      if (!this.#engine) throw new StoreError("STORE_CANCELLED");
      return { outputs, status, advanceGeneration };
    } catch (error) {
      // The in-memory engine may already have advanced even if commit aborted.
      this.close();
      throw error;
    } finally {
      this.#busy = false;
    }
  }

  close() {
    this.#engine = null;
    this.#store.close();
  }
}

// The factory opens a fresh synchronous engine from one consistent snapshot.
// Call again after a failed step and discard callbacks owned by the old session.
export async function openSessionTransaction(origin, account, openEngine) {
  const store = await openIndexedStore(origin, account);
  try {
    const { version, records } = await store.read();
    const engine = openEngine(account, { ...version }, records);
    if (typeof engine?.step !== "function") throw new StoreError("STORE_RECOVERY_REQUIRED");
    return new SessionTransaction(store, version, engine);
  } catch (error) {
    store.close();
    throw error;
  }
}
