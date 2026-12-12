import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { openWebSession } from "../src/client.mjs";

const directoryRead = { type: "list_conversations", limit: 1 };

function browser(t) {
  const events = new EventTarget();
  let worker;
  class FakeWorker {
    submitted = [];
    terminated = false;

    constructor() {
      worker = this;
    }

    postMessage(message) {
      if (message.kind === "open") queueMicrotask(() => this.reply(message));
      else this.submitted.push(message);
    }

    reply({ id }) {
      this.onmessage({ data: { kind: "reply", id, status: 0 } });
    }

    terminate() {
      this.terminated = true;
    }
  }

  for (const [key, value] of Object.entries({ Worker: FakeWorker,
    location: { protocol: "https:" }, addEventListener: events.addEventListener.bind(events) })) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, key);
    Object.defineProperty(globalThis, key, { value, configurable: true });
    t.after(() => {
      if (previous) Object.defineProperty(globalThis, key, previous);
      else delete globalThis[key];
    });
  }
  return { get worker() { return worker; }, emit: name => events.dispatchEvent(new Event(name)) };
}

async function start(t, signal) {
  const fixture = browser(t);
  const session = await openWebSession({ account: "fixture", credentials: () => null, signal });
  t.after(() => session.close());
  return { session, ...fixture };
}

function submittedTypes(worker) {
  return worker.submitted.map(({ event }) => event.type);
}

test("an already cancelled open does not start a Worker", async t => {
  const fixture = browser(t);
  await assert.rejects(openWebSession({ account: "fixture", credentials: () => null, signal: AbortSignal.abort() }),
    { code: "STORE_CANCELLED" });
  assert.equal(fixture.worker, undefined);
});

test("cancelling an open terminates its Worker before a late reply", async t => {
  const fixture = browser(t);
  const controller = new AbortController();
  const opening = openWebSession({ account: "fixture", credentials: () => null, signal: controller.signal });
  controller.abort();
  assert.equal(fixture.worker.terminated, true);
  await assert.rejects(opening, { code: "STORE_CANCELLED" });
});

test("the opening signal has no effect after the session is ready", async t => {
  const controller = new AbortController();
  const { worker } = await start(t, controller.signal);
  controller.abort();
  assert.equal(worker.terminated, false);
});

test("cancelling just after the Worker replies cannot return a closed session", async t => {
  const fixture = browser(t);
  const controller = new AbortController();
  const opening = openWebSession({ account: "fixture", credentials: () => null, signal: controller.signal });
  queueMicrotask(() => controller.abort());
  await assert.rejects(opening, { code: "STORE_CANCELLED" });
  assert.equal(fixture.worker.terminated, true);
});

test("automatic reconnect reaches the Worker while the public queue is full", async t => {
  const { session, worker, emit } = await start(t);
  emit("offline");
  await setImmediate();
  const offline = worker.submitted[0];
  assert.equal(offline.event.type, "network_lost");

  const reads = Array.from({ length: 65 }, () => session.submit(directoryRead));
  emit("online");
  worker.reply(offline);
  await setImmediate();
  const posted = submittedTypes(worker);
  for (const message of worker.submitted.slice(1)) worker.reply(message);

  assert.deepEqual(await Promise.all(reads), [...Array(64).fill(0), 3]);
  assert.deepEqual(posted, ["network_lost", ...Array(64).fill("list_conversations"), "network_available"]);
});

test("rapid browser transitions preserve one loss before the latest online state", async t => {
  const { worker, emit } = await start(t);
  emit("online");
  await setImmediate();
  for (let index = 0; index < 128; index++) {
    emit("offline");
    emit("online");
  }
  await setImmediate();
  assert.deepEqual(submittedTypes(worker), ["network_available"]);

  worker.reply(worker.submitted[0]);
  await setImmediate();
  assert.deepEqual(submittedTypes(worker), ["network_available", "network_lost"]);

  worker.reply(worker.submitted[1]);
  await setImmediate();
  assert.deepEqual(submittedTypes(worker), ["network_available", "network_lost", "network_available"]);
});

test("closing the session discards queued automatic transitions", async t => {
  const { session, worker, emit } = await start(t);
  emit("online");
  await setImmediate();
  emit("offline");
  session.close();
  worker.reply(worker.submitted[0]);
  emit("online");
  await setImmediate();
  assert.ok(worker.terminated);
  assert.deepEqual(submittedTypes(worker), ["network_available"]);
});
