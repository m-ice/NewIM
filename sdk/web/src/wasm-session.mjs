import { StoreError } from "./indexed-store.mjs";
import { SQLiteBlocks } from "./sqlite-blocks.mjs";

const ABI_VERSION = 1;
const encoder = new TextEncoder();
const decoder = new TextDecoder();

function instantiate(module) {
  let memory;
  const { exports } = new WebAssembly.Instance(module, { newim: {
    monotonic_millis() {
      return performance.now();
    },
    epoch_millis(pointer) {
      new DataView(memory.buffer).setBigInt64(pointer, BigInt(Date.now()), true);
      return 0;
    },
    entropy(pointer, length) {
      try {
        const target = new Uint8Array(memory.buffer, pointer, length);
        for (let start = 0; start < target.length; start += 65536) {
          crypto.getRandomValues(target.subarray(start, start + 65536));
        }
        return 0;
      } catch {
        return 2;
      }
    },
  } });
  memory = exports.memory;
  if (!(memory instanceof WebAssembly.Memory) || exports.newim_web_abi_version?.() !== ABI_VERSION) {
    throw new StoreError("STORE_UNSUPPORTED_ENGINE");
  }
  return exports;
}

class WasmSession {
  #exports;
  #snapshot;
  #generation;

  constructor(module, account, version, records) {
    const snapshot = new SQLiteBlocks(records);
    if ((snapshot.byteLength === 0) !== (version.revision === "0")) {
      throw new StoreError("STORE_CORRUPT");
    }
    this.#exports = instantiate(module);
    this.#snapshot = snapshot;
    this.#generation = BigInt(version.generation);
    const metadata = encoder.encode(JSON.stringify({ account, instance: version.instance, generation: version.generation }));
    const input = this.#reserve(metadata.byteLength + snapshot.byteLength);
    input.set(metadata);
    snapshot.writeTo(input.subarray(metadata.byteLength));
    if (this.#exports.newim_web_open(metadata.byteLength) !== 0) this.#fail();
    if (this.#exports.newim_web_generation() !== this.#generation) {
      throw new StoreError("STORE_STALE_GENERATION");
    }
  }

  #view(pointer, length) {
    return new Uint8Array(this.#exports.memory.buffer, pointer, length);
  }

  #reserve(length) {
    const pointer = this.#exports.newim_web_reserve(length);
    if (pointer === 0) this.#fail();
    return this.#view(pointer, length);
  }

  #fail() {
    const { newim_web_error_ptr, newim_web_error_len } = this.#exports;
    const length = newim_web_error_len();
    const code = length ? decoder.decode(this.#view(newim_web_error_ptr(), length)) : "STORE_IO";
    throw new StoreError(code);
  }

  step(input) {
    const wasm = this.#exports;
    this.#reserve(input.byteLength).set(input);
    const status = wasm.newim_web_submit();
    if (wasm.newim_web_error_len()) this.#fail();
    if (status < 0 || status >= 6) this.#fail();
    if (status === 1) return { status, changes: [], advanceGeneration: false, outputs: [] };

    const generation = wasm.newim_web_generation();
    const advanceGeneration = generation === this.#generation + 1n;
    if (!advanceGeneration && generation !== this.#generation) {
      throw new StoreError("STORE_STALE_GENERATION");
    }
    if (wasm.newim_web_snapshot() !== 0) this.#fail();
    const length = wasm.newim_web_snapshot_len();
    const changes = length ? this.#snapshot.stage(this.#view(wasm.newim_web_snapshot_ptr(), length)) : [];

    const outputs = [];
    for (let length = wasm.newim_web_event_len(); length; length = wasm.newim_web_event_len()) {
      outputs.push(this.#view(wasm.newim_web_event_ptr(), length).slice());
      wasm.newim_web_pop_event();
    }
    this.#generation = generation;
    return { status, changes, advanceGeneration, outputs };
  }
}

// A compiled module can be shared. Each Worker session has its own memory and host imports.
export function wasmSessionFactory(module) {
  return (account, version, records) => new WasmSession(module, account, version, records);
}
