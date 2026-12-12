import { openIndexedStore } from "../src/indexed-store.mjs";

const DATABASE = "newim-web-sdk";
const encoder = new TextEncoder();
const decoder = new TextDecoder();
let store;
let sessionWorker;

export async function copyPartition(origin, source, destination) {
  const from = await openIndexedStore(origin, source);
  try {
    const to = await openIndexedStore(origin, destination);
    try {
      const { records } = await from.read();
      const { version } = await to.read();
      return await to.commit(version, records);
    } finally {
      to.close();
    }
  } finally {
    from.close();
  }
}

export async function sessionCommand(data) {
  sessionWorker ??= new Worker("/tests/session-worker.mjs", { type: "module" });
  const value = await new Promise((resolve, reject) => {
    sessionWorker.onmessage = ({ data }) => data.testError ? reject(new Error(data.testError)) : resolve(data);
    sessionWorker.onerror = ({ message }) => reject(new Error(message));
    sessionWorker.postMessage(data);
  });
  if (data.close) {
    sessionWorker.terminate();
    sessionWorker = null;
  }
  return value;
}

export async function open(gateway, account) {
  store?.close();
  store = await openIndexedStore(gateway, account);
  return read();
}

export async function read() {
  const { version, records } = await store.read();
  return { version, records: records.map(({ collection, key, value }) => [collection, key, decoder.decode(value)]) };
}

export async function result(operation) {
  try {
    return { value: await operation() };
  } catch (error) {
    if (error.name !== "StoreError") throw error;
    return { code: error.code };
  }
}

export const readResult = () => result(read);
export const openResult = (...args) => result(() => open(...args));

export function write(expected, rows, advance = false) {
  return result(() => store.commit(expected, rows.map(([collection, key, value]) => ({
    collection, key, value: value === null ? null : encoder.encode(value),
  })), advance));
}

export function exceedQuota(expected) {
  const changes = Array.from({ length: 8 }, (_, index) => {
    const value = new Uint8Array(64 * 1024);
    crypto.getRandomValues(value);
    return { collection: "pending", key: "quota-" + index, value };
  });
  changes.unshift({ collection: "sync", key: "checkpoint", value: encoder.encode("ignored") });
  return result(() => store.commit(expected, changes));
}

export function copyInput(expected) {
  return result(() => {
    const value = encoder.encode("before");
    const pending = store.commit(expected, [{ collection: "pending", key: "snapshot", value }]);
    value.fill(0);
    return pending;
  });
}

export function invalidRecord(expected) {
  return result(() => store.commit(expected, [
    { collection: "pending", key: "oversized", value: new Uint8Array(256 * 1024 + 1) },
  ]));
}

export function detachedRecord(expected) {
  const value = new Uint8Array(3);
  structuredClone(value.buffer, { transfer: [value.buffer] });
  return result(() => store.commit(expected, [{ collection: "pending", key: "detached", value }]));
}

export function putWithAbort(expected, rows) {
  const nativePut = IDBObjectStore.prototype.put;
  let fired = false;
  IDBObjectStore.prototype.put = function (...args) {
    const request = nativePut.apply(this, args);
    if (!fired && this.name === "records") {
      fired = true;
      request.addEventListener("success", () => this.transaction.abort(), { once: true });
    }
    return request;
  };
  return write(expected, rows).then(outcome => ({ ...outcome, fired })).finally(() => {
    IDBObjectStore.prototype.put = nativePut;
  });
}

export function closeDuringWrite(expected) {
  const pending = write(expected, [["pending", "closed", "ignored"]]);
  store.close();
  return pending;
}

function database(version, upgrade) {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open(DATABASE, version);
    request.onupgradeneeded = () => upgrade(request.result);
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
    request.onblocked = () => reject(new Error("database open blocked"));
  });
}

async function transaction(stores, mode, operation) {
  const db = await database(1);
  try {
    return await new Promise((resolve, reject) => {
      const tx = db.transaction(stores, mode);
      const inspect = operation(tx);
      tx.oncomplete = () => {
        try {
          resolve(inspect?.());
        } catch (error) {
          reject(error);
        }
      };
      tx.onabort = () => reject(tx.error);
    });
  } finally {
    db.close();
  }
}

export function seedRevision(gateway, account, revision) {
  return transaction("metadata", "readwrite", tx => {
    const metadata = tx.objectStore("metadata");
    const key = [gateway, account];
    const request = metadata.get(key);
    request.onsuccess = () => metadata.put({ ...request.result, revision }, key);
  });
}

export function setInvalidRecord(gateway, account) {
  return transaction("records", "readwrite", tx => {
    tx.objectStore("records").put(undefined, [gateway, account, "pending", "client-1"]);
  });
}

export function storedState(gateway, account) {
  return transaction(["metadata", "records"], "readonly", tx => {
    const meta = tx.objectStore("metadata");
    const state = meta.get([gateway, account]);
    const total = meta.get("total");
    const row = tx.objectStore("records").openCursor([gateway, account, "pending", "client-1"]);
    return () => ({ state: state.result, total: total.result,
      invalidRecord: row.result !== null && row.result.value === undefined });
  });
}

export function databaseTotal(value) {
  return transaction("metadata", "readwrite", tx => {
    const metadata = tx.objectStore("metadata");
    if (value === null) metadata.delete("total");
    else metadata.put(value, "total");
  });
}

export async function missingRecordsStore() {
  const db = await database(1, db => db.createObjectStore("metadata"));
  db.close();
  return true;
}

export function fillAccount(gateway, account, expected) {
  return result(async () => {
    const cap = 64 * 1024 * 1024;
    const full = new Uint8Array(256 * 1024);
    let version = expected;
    let remaining = cap;
    let entries = [];
    for (let i = 0; ; i++) {
      const collection = "pending";
      const key = "large-" + i;
      const overhead = encoder.encode(gateway + account + collection + key).length;
      if (remaining < overhead) throw new Error("capacity fixture cannot fit exact total");
      const value = remaining < full.length + overhead ? new Uint8Array(remaining - overhead) : full;
      remaining -= value.length + overhead;
      entries.push({ collection, key, value });
      if (entries.length >= 32 || remaining === 0) {
        version = await store.commit(version, entries);
        entries = [];
      }
      if (remaining === 0) return version;
    }
  });
}

export async function futureVersionKeeps(gateway, account, key) {
  const db = await database(2, db => db.createObjectStore("future"));
  try {
    return await new Promise((resolve, reject) => {
      const tx = db.transaction("records", "readonly");
      const request = tx.objectStore("records").get([gateway, account, "pending", key]);
      tx.oncomplete = () => resolve(decoder.decode(request.result));
      tx.onabort = () => reject(tx.error);
    });
  } finally {
    db.close();
  }
}

export function deleteDatabase() {
  return new Promise((resolve, reject) => {
    const request = indexedDB.deleteDatabase(DATABASE);
    request.onsuccess = resolve;
    request.onerror = () => reject(request.error);
    request.onblocked = () => reject(new Error("database delete blocked"));
  }).then(() => true);
}
