import { StoreError } from "./indexed-store.mjs";

const COLLECTION = "sqlite_v1";
const PAGE_BYTES = 4096;
const BLOCK_BYTES = 64 * 1024;
export const MAX_SNAPSHOT_BYTES = 60 * 1024 * 1024;

function key(index) {
  return index.toString().padStart(4, "0");
}

function aligned(length) {
  return length > 0 && length % PAGE_BYTES === 0;
}

function equal(previous, current) {
  if (previous?.byteLength !== current.byteLength) return false;
  for (let index = 0; index < current.byteLength; index++) {
    if (previous[index] !== current[index]) return false;
  }
  return true;
}

// The records belong to one version of the in-memory SQLite database.
export class SQLiteBlocks {
  #blocks;
  #byteLength = 0;

  constructor(records) {
    if (!Array.isArray(records) || records.length > MAX_SNAPSHOT_BYTES / BLOCK_BYTES) {
      throw new StoreError("STORE_CORRUPT");
    }
    this.#blocks = records.map((record, index) => {
      const { collection, key: id, value } = record;
      if (collection !== COLLECTION || id !== key(index) || !(value instanceof Uint8Array) ||
          !aligned(value.byteLength) || value.byteLength > BLOCK_BYTES ||
          (index < records.length - 1 && value.byteLength !== BLOCK_BYTES)) {
        throw new StoreError("STORE_CORRUPT");
      }
      this.#byteLength += value.byteLength;
      return value;
    });
  }

  get byteLength() {
    return this.#byteLength;
  }

  writeTo(target) {
    if (!(target instanceof Uint8Array) || target.byteLength !== this.#byteLength) {
      throw new StoreError("STORE_INVALID_INPUT");
    }
    for (let index = 0; index < this.#blocks.length; index++) {
      target.set(this.#blocks[index], index * BLOCK_BYTES);
    }
  }

  // Called synchronously from the Worker step. On a failed CAS the Worker
  // discards this view and reopens the committed blocks with a fresh engine.
  stage(snapshot) {
    if (!(snapshot instanceof Uint8Array) || !aligned(snapshot.byteLength)) {
      throw new StoreError("STORE_CORRUPT");
    }
    if (snapshot.byteLength > MAX_SNAPSHOT_BYTES) throw new StoreError("STORE_CAPACITY_EXCEEDED");
    const changes = [];
    const count = Math.ceil(snapshot.byteLength / BLOCK_BYTES);
    for (let index = 0; index < count; index++) {
      const offset = index * BLOCK_BYTES;
      const block = snapshot.subarray(offset, offset + BLOCK_BYTES);
      if (!equal(this.#blocks[index], block)) {
        const value = block.slice();
        this.#blocks[index] = value;
        changes.push({ collection: COLLECTION, key: key(index), value });
      }
    }
    for (let index = count; index < this.#blocks.length; index++) {
      changes.push({ collection: COLLECTION, key: key(index), value: null });
    }
    this.#blocks.length = count;
    this.#byteLength = snapshot.byteLength;
    return changes;
  }
}
