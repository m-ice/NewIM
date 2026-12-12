// The Worker commits opaque Rust store records; IndexedDB owns durability and ordering.
const DATABASE = "newim-web-sdk";
const SCHEMA = 1;
const STORES = ["metadata", "records"];
const TOTAL = "total";
const MAX_INTEGER = 9223372036854775807n;
const MAX_RECORD_BYTES = 256 * 1024;
const MAX_ACCOUNT_BYTES = 64 * 1024 * 1024;
const MAX_DATABASE_BYTES = 256 * 1024 * 1024;
const MAX_RECORDS = 32768;
const MAX_ACCOUNTS = 1024;
const utf8 = new TextEncoder();

export class StoreError extends Error {
  constructor(code) {
    super(code);
    this.name = "StoreError";
    this.code = code;
  }
}

function requireStore(condition, code) {
  if (!condition) throw new StoreError(code);
}

function storageError(error) {
  if (error instanceof StoreError) return error;
  switch (error?.name) {
    case "QuotaExceededError": return new StoreError("STORE_FULL");
    case "VersionError": return new StoreError("STORE_UNSUPPORTED_SCHEMA");
    case "InvalidStateError": return new StoreError("STORE_RECOVERY_REQUIRED");
    case "AbortError": return new StoreError("STORE_CANCELLED");
    default: return new StoreError("STORE_IO");
  }
}

function openDatabase() {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open(DATABASE, SCHEMA);
    let blocked = false;
    request.onblocked = () => {
      blocked = true;
      reject(new StoreError("STORE_BUSY"));
    };
    request.onerror = () => reject(storageError(request.error));
    request.onupgradeneeded = ({ oldVersion }) => {
      if (blocked) {
        request.transaction.abort();
        return;
      }
      if (oldVersion < 1) {
        const db = request.result;
        const metadata = db.createObjectStore("metadata");
        db.createObjectStore("records");
        metadata.add({ accounts: 0, bytes: 0 }, TOTAL);
      }
    };
    request.onsuccess = () => {
      const db = request.result;
      if (blocked || !STORES.every(name => db.objectStoreNames.contains(name))) {
        db.close();
        if (!blocked) reject(new StoreError("STORE_CORRUPT"));
        return;
      }
      resolve(db);
    };
  });
}

function partitionKey(origin, account) {
  requireStore(typeof origin === "string" && origin.length <= 1024 &&
    typeof account === "string" && /^[a-zA-Z0-9_-]{1,128}$/.test(account), "STORE_INVALID_INPUT");
  let url;
  try {
    url = new URL(origin);
  } catch {
    throw new StoreError("STORE_INVALID_INPUT");
  }
  requireStore(url.protocol === "https:" && url.origin === origin, "STORE_INVALID_INPUT");
  return [origin, account];
}

function recordsInPartition(partition) {
  return IDBKeyRange.bound(partition, [...partition, []]);
}

function integer(value) {
  return typeof value === "string" && /^(0|[1-9][0-9]{0,18})$/.test(value) &&
    BigInt(value) <= MAX_INTEGER;
}

function increment(value) {
  const next = BigInt(value) + 1n;
  requireStore(next <= MAX_INTEGER, "STORE_CAPACITY_EXCEEDED");
  return next.toString();
}

function count(value, max) {
  return Number.isSafeInteger(value) && value >= 0 && value <= max;
}

function checkVersion(version, code) {
  requireStore(version && typeof version.instance === "string" &&
    /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(version.instance) &&
    integer(version.generation) && version.generation !== "0" && integer(version.revision), code);
  return { instance: version.instance, generation: version.generation, revision: version.revision };
}

function checkMetadata(value) {
  checkVersion(value, "STORE_CORRUPT");
  requireStore(count(value.rows, MAX_RECORDS) && count(value.bytes, MAX_ACCOUNT_BYTES) &&
    (value.rows === 0) === (value.bytes === 0), "STORE_CORRUPT");
  return value;
}

function checkTotal(value) {
  requireStore(value && count(value.accounts, MAX_ACCOUNTS) &&
    count(value.bytes, MAX_DATABASE_BYTES), "STORE_CORRUPT");
  return value;
}

function checkKey(collection, key, code) {
  requireStore(typeof collection === "string" && /^[a-z][a-z0-9_]{0,31}$/.test(collection) &&
    typeof key === "string" && key.length > 0 && key.length <= 512 &&
    !key.includes("\0") && !/\p{Surrogate}/u.test(key), code);
}

function recordBytes(fullKey, value) {
  requireStore(value instanceof Uint8Array && value.byteLength <= MAX_RECORD_BYTES, "STORE_CORRUPT");
  // Logical bytes include key material; the browser accounts separately for its own overhead.
  return fullKey.reduce((size, part) => size + utf8.encode(part).byteLength, value.byteLength);
}

function captureChanges(partition, changes) {
  requireStore(Array.isArray(changes) && changes.length <= 2 * MAX_RECORDS, "STORE_INVALID_INPUT");
  const keys = new Set();
  let bytes = 0;
  const captured = [];
  for (const change of changes) {
    requireStore(change && typeof change === "object", "STORE_INVALID_INPUT");
    const { collection, key, value } = change;
    checkKey(collection, key, "STORE_INVALID_INPUT");
    requireStore(value === null || (value instanceof Uint8Array &&
      value.byteLength <= MAX_RECORD_BYTES), "STORE_INVALID_INPUT");
    const unique = collection + "\0" + key;
    requireStore(!keys.has(unique), "STORE_INVALID_INPUT");
    keys.add(unique);
    const fullKey = [...partition, collection, key];
    const weight = value === null ? 0 : recordBytes(fullKey, value);
    bytes += weight;
    requireStore(bytes <= MAX_ACCOUNT_BYTES, "STORE_CAPACITY_EXCEEDED");
    try {
      captured.push({ fullKey, value: value === null ? null : new Uint8Array(value), weight });
    } catch (error) {
      if (!(error instanceof TypeError)) throw error;
      throw new StoreError("STORE_INVALID_INPUT");
    }
  }
  return captured;
}

class IndexedStore {
  #db;
  #partition;
  #active = new Set();
  #closed = false;

  constructor(db, partition) {
    this.#db = db;
    this.#partition = partition;
    db.onversionchange = () => this.close();
    db.onclose = () => this.close();
  }

  // Requests are chained in IndexedDB callbacks to keep the transaction active.
  #transaction(mode, operation) {
    return new Promise((resolve, reject) => {
      requireStore(!this.#closed, "STORE_RECOVERY_REQUIRED");
      let tx;
      try {
        tx = this.#db.transaction(STORES, mode);
      } catch (error) {
        reject(storageError(error));
        return;
      }
      this.#active.add(tx);
      let result;
      let failure;
      tx.oncomplete = () => {
        this.#finishTransaction(tx);
        resolve(result);
      };
      tx.onabort = () => {
        this.#finishTransaction(tx);
        const error = failure ?? storageError(tx.error ?? { name: "AbortError" });
        reject(error);
      };
      const guard = callback => {
        try {
          callback();
        } catch (error) {
          failure = storageError(error);
          if (failure.code === "STORE_CORRUPT") this.close();
          else tx.abort();
        }
      };
      const request = (op, callback) => {
        op.onsuccess = () => guard(() => callback(op.result));
      };
      const finish = value => { result = value; };
      guard(() => {
        const metadata = tx.objectStore("metadata");
        const records = tx.objectStore("records");
        request(metadata.get(TOTAL), rawTotal => {
          const total = checkTotal(rawTotal);
          request(metadata.openCursor(this.#partition), cursor => {
            const current = cursor === null ? null : checkMetadata(cursor.value);
            requireStore(current === null || (total.accounts > 0 && total.bytes >= current.bytes),
              "STORE_CORRUPT");
            operation({ metadata, records, request, finish, current, total });
          });
        });
      });
    });
  }

  #finishTransaction(tx) {
    this.#active.delete(tx);
    if (this.#closed && this.#active.size === 0) this.#db.close();
  }

  async initialize() {
    const partition = this.#partition;
    return this.#transaction("readwrite", ({ metadata, records, request, current, total }) => {
      if (current !== null) return;
      request(records.count(recordsInPartition(partition)), rows => {
        requireStore(rows === 0, "STORE_CORRUPT");
        requireStore(total.accounts < MAX_ACCOUNTS, "STORE_CAPACITY_EXCEEDED");
        metadata.add({
          instance: crypto.randomUUID(), generation: "1", revision: "0", rows: 0, bytes: 0,
        }, partition);
        metadata.put({ ...total, accounts: total.accounts + 1 }, TOTAL);
      });
    });
  }

  // 返回同一事务中的修订与有序记录 / Read one consistent, ordered partition snapshot.
  async read() {
    const partition = this.#partition;
    return this.#transaction("readonly", ({ records, request, finish, current }) => {
      requireStore(current !== null, "STORE_RECOVERY_REQUIRED");
      const result = [];
      let bytes = 0;
      request(records.openCursor(recordsInPartition(partition)), cursor => {
        if (cursor === null) {
          requireStore(bytes === current.bytes && result.length === current.rows, "STORE_CORRUPT");
          finish({ version: checkVersion(current, "STORE_CORRUPT"), records: result });
          return;
        }
        const fullKey = cursor.key;
        requireStore(Array.isArray(fullKey) && fullKey.length === 4 &&
          fullKey[0] === partition[0] && fullKey[1] === partition[1], "STORE_CORRUPT");
        const [, , collection, key] = fullKey;
        checkKey(collection, key, "STORE_CORRUPT");
        const value = cursor.value;
        bytes += recordBytes(fullKey, value);
        requireStore(result.length < current.rows && bytes <= current.bytes, "STORE_CORRUPT");
        result.push({ collection, key, value });
        cursor.continue();
      });
    });
  }

  // 只有数据库完成提交后才返回 / Resolve only after the database commits the whole input step.
  async commit(expected, changes, advanceGeneration = false) {
    const version = checkVersion(expected, "STORE_INVALID_INPUT");
    requireStore(typeof advanceGeneration === "boolean", "STORE_INVALID_INPUT");
    const partition = this.#partition;
    const mutations = captureChanges(partition, changes);
    const modify = advanceGeneration || mutations.length > 0;
    const mode = modify ? "readwrite" : "readonly";
    return this.#transaction(mode, ({ metadata, records, request, finish, current, total }) => {
      requireStore(current !== null, "STORE_RECOVERY_REQUIRED");
      requireStore(current.instance === version.instance && current.generation === version.generation,
        "STORE_STALE_GENERATION");
      requireStore(current.revision === version.revision, "STORE_STALE_REVISION");
      if (!modify) {
        finish(version);
        return;
      }
      let rows = current.rows;
      let bytes = current.bytes;
      let removedRows = 0;
      let removedBytes = 0;
      let remaining = mutations.length;
      const publish = () => {
        requireStore(removedRows <= current.rows && removedBytes <= current.bytes, "STORE_CORRUPT");
        const totalBytes = total.bytes - current.bytes + bytes;
        requireStore(rows <= MAX_RECORDS && bytes <= MAX_ACCOUNT_BYTES &&
          totalBytes <= MAX_DATABASE_BYTES, "STORE_CAPACITY_EXCEEDED");
        const next = {
          instance: current.instance,
          generation: advanceGeneration ? increment(current.generation) : current.generation,
          revision: increment(current.revision),
        };
        for (const { fullKey, value } of mutations) {
          if (value === null) records.delete(fullKey);
          else records.put(value, fullKey);
        }
        metadata.put({ ...next, rows, bytes }, partition);
        if (totalBytes !== total.bytes) metadata.put({ ...total, bytes: totalBytes }, TOTAL);
        finish(next);
      };
      if (remaining === 0) {
        publish();
        return;
      }
      for (const { fullKey, value, weight } of mutations) {
        request(records.openCursor(fullKey), cursor => {
          if (cursor !== null) {
            const removed = recordBytes(fullKey, cursor.value);
            removedRows++;
            removedBytes += removed;
            rows--;
            bytes -= removed;
          }
          if (value !== null) {
            rows++;
            bytes += weight;
          }
          if (--remaining === 0) publish();
        });
      }
    });
  }

  close() {
    if (this.#closed) return;
    this.#closed = true;
    if (this.#active.size === 0) {
      this.#db.close();
      return;
    }
    // Safari can drop the abort event when the connection closes before a queued transaction starts.
    for (const tx of this.#active) {
      try {
        tx.abort();
      } catch (error) {
        // A concurrent commit can finish before its completion event is delivered.
        if (error.name !== "InvalidStateError") throw error;
      }
    }
  }
}

// 每个网关和账号独立分区 / Open an independent partition for a gateway and account.
export async function openIndexedStore(origin, account) {
  const partition = partitionKey(origin, account);
  let store;
  try {
    const db = await openDatabase();
    store = new IndexedStore(db, partition);
    await store.initialize();
    return store;
  } catch (error) {
    store?.close();
    throw storageError(error);
  }
}
