import { openSessionTransaction } from "../src/session-transaction.mjs";
import { wasmSessionFactory } from "../src/wasm-session.mjs";

const encoder = new TextEncoder();
const decoder = new TextDecoder();
let session;
let module;

function openEngine(_account, version, records) {
  let pending = records.find(record => record.collection === "pending")?.value;
  return {
    step(input) {
      const { text, advance, status = 0 } = JSON.parse(decoder.decode(input));
      const changes = [];
      if (text !== undefined) {
        const value = encoder.encode(text);
        changes.push({ collection: "pending", key: "msg", value });
        changes.push({ collection: "sync", key: "checkpoint", value });
        pending = value;
      }
      return {
        changes, advanceGeneration: Boolean(advance), status,
        outputs: [encoder.encode(version.generation), encoder.encode(pending ? decoder.decode(pending) : "empty")],
      };
    },
  };
}

async function step(event, failure) {
  const trace = [];
  const put = IDBObjectStore.prototype.put;
  const transaction = IDBDatabase.prototype.transaction;
  IDBDatabase.prototype.transaction = function (...args) {
    const tx = transaction.apply(this, args);
    tx.addEventListener("complete", () => trace.push("complete"));
    tx.addEventListener("abort", () => trace.push("abort"));
    return tx;
  };
  if (failure === "abort" || failure === "close") {
    let touched = false;
    IDBObjectStore.prototype.put = function (...args) {
      const request = put.apply(this, args);
      if (this.name === "records" && !touched) {
        touched = true;
        request.addEventListener("success", () => {
          trace.push("write");
          if (failure === "close") session.close();
          else this.transaction.abort();
        });
      }
      return request;
    };
  }
  const input = encoder.encode(typeof event === "string" ? event : JSON.stringify(event));
  try {
    const flight = session.submit(input);
    const concurrent = failure === "busy"
      ? session.submit(input).catch(error => error.code) : null;
    const { outputs, status } = await flight;
    trace.push("output");
    return { outputs: outputs.map(value => decoder.decode(value)), status, trace, concurrent: await concurrent };
  } catch (error) {
    if (error.name !== "StoreError") throw error;
    return { code: error.code, trace };
  } finally {
    IDBObjectStore.prototype.put = put;
    IDBDatabase.prototype.transaction = transaction;
  }
}

self.onmessage = async ({ data: { event, failure, origin, account, close, wasm } }) => {
  try {
    if (close) {
      session?.close();
      session = null;
      self.postMessage(true);
    } else if (origin) {
      session?.close();
      session = null;
      if (wasm && !module) module = await WebAssembly.compileStreaming(fetch("/newim_web.wasm"));
      session = await openSessionTransaction(origin, account, wasm ? wasmSessionFactory(module) : openEngine);
      self.postMessage(true);
    } else {
      self.postMessage(await step(event, failure));
    }
  } catch (error) {
    if (error.name === "StoreError") self.postMessage({ code: error.code });
    else self.postMessage({ testError: String(error) });
  }
};
