import assert from "node:assert/strict";
import { openPage as openChromiumPage } from "./chromium.mjs";
import { openFirefox } from "./firefox.mjs";
import { openWebDriver } from "./webdriver.mjs";

const [browser, debugPort, origin, phase, sessionPath] = process.argv.slice(2);
const firefox = browser === "firefox" ? await openFirefox(debugPort) : null;
const webdriver = browser === "webdriver" ? await openWebDriver(debugPort, sessionPath) : null;
const gateway = "https://im.example";

async function page() {
  if (webdriver) return webdriver.openPage(origin);
  const tab = firefox ? await firefox.openPage(origin) : await openChromiumPage(debugPort, origin);
  try {
    await tab.evaluate("import('/tests/storage-page.mjs').then(module => { globalThis.storage = module; })");
    return {
      ...tab,
      call(method, ...parameters) {
        return tab.evaluate("storage." + method + "(" + parameters.map(value => JSON.stringify(value)).join(",") + ")");
      },
    };
  } catch (error) {
    await tab.close();
    throw error;
  }
}

async function runSessionTransactions(a, b) {
  const open = { origin: gateway, account: "worker-session" };
  const start = tab => tab.call("sessionCommand", open);
  const step = (tab, event, failure = null) => tab.call("sessionCommand", { event, failure });
  const output = (generation, value, concurrent = null) => ({
    outputs: [generation, value], status: 0, trace: ["complete", "output"], concurrent,
  });
  try {
    assert.deepEqual(await Promise.all([start(a), start(b)]), [true, true]);
    assert.deepEqual(await step(a, { text: "committed" }), output("1", "committed"));
    assert.deepEqual(await step(b, {}), { code: "STORE_STALE_REVISION", trace: ["abort"] });
    assert.deepEqual(await step(b, {}), { code: "STORE_RECOVERY_REQUIRED", trace: [] });
    assert.equal(await start(b), true);
    assert.deepEqual(await step(b, {}, "busy"), output("1", "committed", "STORE_BUSY"));

    assert.deepEqual(await step(a, { text: "rollback" }, "abort"),
      { code: "STORE_CANCELLED", trace: ["write", "abort"] });
    assert.equal(await start(a), true);
    assert.deepEqual(await step(a, { text: "closed" }, "close"),
      { code: "STORE_CANCELLED", trace: ["write", "abort"] });
    assert.equal(await start(a), true);
    assert.deepEqual(await step(a, {}), output("1", "committed"));

    assert.deepEqual(await step(b, { advance: true }), output("1", "committed"));
    assert.deepEqual(await step(a, {}), { code: "STORE_STALE_GENERATION", trace: ["abort"] });
    assert.equal(await start(a), true);
    assert.deepEqual(await step(a, {}), output("2", "committed"));
    const snapshot = await a.call("open", gateway, open.account);
    assert.deepEqual(snapshot.records, [
      ["pending", "msg", "committed"], ["sync", "checkpoint", "committed"],
    ]);
    console.log("PASS Worker output follows IndexedDB completion and failed steps reopen from committed state");
  } finally {
    await Promise.all([a.call("sessionCommand", { close: true }), b.call("sessionCommand", { close: true })]);
  }
}

const wasmAccount = "wasm-session";
const openWasm = (tab, account = wasmAccount) => tab.call("sessionCommand", { origin: gateway, account, wasm: true });
const wasmStep = (tab, nowMs, type, failure = null) => tab.call("sessionCommand", {
  event: { nowMs, event: { type } }, failure,
});

function wasmOutput(result) {
  assert.equal(result.status, 0, JSON.stringify(result));
  assert.deepEqual(result.trace, ["complete", "output"]);
  return result.outputs.map(output => JSON.parse(output).type);
}

async function runWasmSessions(a, b) {
  const metadata = async tab => (await tab.call("storedState", gateway, wasmAccount)).state;
  try {
    assert.equal(await openWasm(a), true);
    assert.equal(await openWasm(b), true);
    const initial = await metadata(a);
    assert.deepEqual(await a.call("sessionCommand", { event: '{"nowMs"' }), {
      status: 1, outputs: [], trace: ["complete", "output"], concurrent: null,
    });
    assert.deepEqual(await metadata(a), initial);
    assert.deepEqual(await wasmStep(a, 10, "network_available", "abort"), {
      code: "STORE_CANCELLED", trace: ["write", "abort"],
    });
    assert.equal((await metadata(a)).revision, "0");
    assert.deepEqual(wasmOutput(await wasmStep(b, 10, "network_available")), ["credentials_required"]);
    const snapshot = await metadata(a);
    assert.equal(snapshot.revision, "1");
    assert.ok(snapshot.rows > 1);
    assert.equal(await openWasm(a), true);
    assert.deepEqual(wasmOutput(await wasmStep(a, 11, "network_available")), ["credentials_required"]);
    assert.deepEqual(await metadata(a), snapshot);

    assert.deepEqual(wasmOutput(await wasmStep(b, 12, "logout")), ["cancel"]);
    const loggedOut = await metadata(a);
    assert.equal(loggedOut.generation, "2");
    assert.equal(loggedOut.revision, "2");
    assert.deepEqual(await wasmStep(a, 12, "tick"), { code: "STORE_STALE_GENERATION", trace: ["abort"] });
    assert.equal(await openWasm(a), true);
    assert.deepEqual(wasmOutput(await wasmStep(a, 13, "network_available")), ["credentials_required"]);
    assert.deepEqual(await metadata(a), loggedOut);
    console.log("PASS shared WASM session commits SQLite blocks and restores generation after rollback and logout");

    const brokenAccount = "wasm-corrupt";
    const broken = await a.call("open", gateway, brokenAccount);
    assert.ok((await a.call("write", broken.version, [["sqlite_v1", "0000", "x".repeat(4096)]])).value);
    const before = await a.call("storedState", gateway, brokenAccount);
    assert.deepEqual(await openWasm(a, brokenAccount), { code: "STORE_CORRUPT" });
    assert.deepEqual(await a.call("storedState", gateway, brokenAccount), before);
    const other = "wasm-other";
    const copied = await a.call("copyPartition", gateway, wasmAccount, other);
    assert.deepEqual(await openWasm(a, other), { code: "STORE_STALE_GENERATION" });
    assert.equal((await a.call("storedState", gateway, other)).state.instance, copied.instance);
    console.log("PASS shared WASM session rejects corrupt or mismatched SQLite images without rewriting them");
  } finally {
    await Promise.all([a.call("sessionCommand", { close: true }), b.call("sessionCommand", { close: true })]);
  }
}

async function runWasmAck(a, b) {
  const fixtures = await (await fetch(origin + "/fixtures/send-ack.json")).json();
  const send = fixtures.find(frame => frame.id === "send").wire;
  const ack = fixtures.find(frame => frame.id === "ack").wire;
  const { body: identity } = JSON.parse(ack);
  const { senderId: account, conversationId, clientMsgId, serverMsgId, conversationSeq } = identity;
  let nowMs = 100;
  async function step(tab, event) {
    const result = await tab.call("sessionCommand", { event: { nowMs: ++nowMs, event } });
    wasmOutput(result);
    return result.outputs.map(output => JSON.parse(output));
  }
  function effect(effects, type) {
    const candidates = effects.filter(value => value.type === type);
    assert.equal(candidates.length, 1, JSON.stringify(effects));
    return candidates[0];
  }
  async function ready(tab, latestConversationSeq) {
    assert.equal(await openWasm(tab, account), true);
    await step(tab, { type: "select_conversation", conversationId });
    const credentials = effect(await step(tab, { type: "network_available" }), "credentials_required");
    const http = effect(await step(tab, {
      type: "credentials", operation: credentials.operation, account, verified: true, expiresAtMs: 10000,
    }), "http");
    const summary = { conversationId, revision: latestConversationSeq === "0" ? "1" : "2",
      kind: "upsert", latestConversationSeq };
    if (latestConversationSeq !== "0") summary.latestServerMsgId = serverMsgId;
    const open = effect(await step(tab, {
      type: "http", operation: http.operation, status: 200, verified: true,
      body: JSON.stringify({ items: [summary], nextCursor: "checkpoint_" + latestConversationSeq, hasMore: false }),
    }), "open_socket");
    effect(await step(tab, { type: "socket_opened", operation: open.operation,
      subprotocol: "newim.v1", verified: true }), "subscribe");
    effect(await step(tab, { type: "socket_subscribed", operation: open.operation }), "ready");
  }
  try {
    await ready(a, "0");
    const queued = await step(a, { type: "queue_send", body: send });
    assert.equal(effect(queued, "send_queued").clientMsgId, clientMsgId);
    const request = effect(queued, "http");
    assert.equal(request.path, "/api/v1/messages");
    const pending = effect(await step(a, { type: "list_pending", limit: 16 }), "pending");
    assert.deepEqual(pending.items.map(row => row.clientMsgId), [clientMsgId]);
    const before = (await a.call("storedState", gateway, account)).state.revision;
    const resolved = effect(await step(a, { type: "http", operation: request.operation,
      status: 200, verified: true, body: ack }), "send_ack");
    assert.equal(resolved.serverMsgId, serverMsgId);
    assert.equal(resolved.conversationSeq, conversationSeq);
    const after = (await a.call("storedState", gateway, account)).state.revision;
    assert.equal(BigInt(after), BigInt(before) + 1n);
    await a.call("sessionCommand", { close: true });

    await ready(b, conversationSeq);
    assert.deepEqual(effect(await step(b, { type: "list_pending", limit: 16 }), "pending").items, []);
    const messages = effect(await step(b, { type: "list_messages", conversationId, limit: 16 }), "messages");
    assert.deepEqual(messages.items.map(row => [row.clientMsgId, row.serverMsgId, row.conversationSeq]),
      [[clientMsgId, serverMsgId, conversationSeq]]);
    console.log("PASS shared WASM commits a valid ACK before publishing, then reopens the message with an empty outbox");
  } finally {
    await Promise.all([a.call("sessionCommand", { close: true }), b.call("sessionCommand", { close: true })]);
  }
}

async function run(a, b) {
  const first = await a.call("open", gateway, "alpha");
  const second = await b.call("open", gateway, "alpha");
  assert.deepEqual(first, second);
  assert.deepEqual(first.records, []);
  const sequence = "9223372036854775807";
  const rows = label => [["pending", "client-1", label], ["sync", "checkpoint", sequence]];
  const contenders = await Promise.all([
    a.call("write", first.version, rows("first")),
    b.call("write", second.version, rows("second")),
  ]);
  assert.equal(contenders.filter(result => result.value).length, 1);
  assert.equal(contenders.filter(result => result.code === "STORE_STALE_REVISION").length, 1);
  const winner = contenders[0].value ? "first" : "second";
  const current = await a.call("read");
  assert.equal(current.version.revision, "1");
  assert.deepEqual(current.records, rows(winner));
  console.log("PASS independent tabs serialize pending message and sync checkpoint");

  const abort = await a.call("putWithAbort", current.version, [
    ["pending", "client-1", null], ["sync", "checkpoint", "unexpected"], ["pending", "client-2", "unexpected"],
  ]);
  assert.deepEqual(abort, { code: "STORE_CANCELLED", fired: true });
  assert.deepEqual(await a.call("open", gateway, "alpha"), current);
  assert.deepEqual(await b.call("read"), current);
  assert.deepEqual(await a.call("closeDuringWrite", current.version), { code: "STORE_CANCELLED" });
  assert.deepEqual(await a.call("readResult"), { code: "STORE_RECOVERY_REQUIRED" });
  assert.deepEqual(await a.call("open", gateway, "alpha"), current);
  console.log("PASS transaction abort and session close preserve the last committed revision");

  const change = await a.call("write", current.version, [], true);
  assert.equal(change.value.generation, "2");
  assert.equal(change.value.revision, "2");
  assert.deepEqual(await b.call("write", current.version, []), { code: "STORE_STALE_GENERATION" });
  assert.deepEqual(await a.call("write", change.value, []), { value: change.value });
  console.log("PASS old generation cannot publish and an empty commit checks the fence");

  assert.deepEqual(await a.call("invalidRecord", change.value), { code: "STORE_INVALID_INPUT" });
  assert.deepEqual(await a.call("detachedRecord", change.value), { code: "STORE_INVALID_INPUT" });
  assert.deepEqual(await a.call("write", change.value, [
    ["pending", "duplicate", "one"], ["pending", "duplicate", "two"],
  ]), { code: "STORE_INVALID_INPUT" });
  assert.equal((await a.call("copyInput", change.value)).value.revision, "3");
  const copied = await a.call("read");
  assert.deepEqual(copied.records, [
    ["pending", "client-1", winner], ["pending", "snapshot", "before"], ["sync", "checkpoint", sequence],
  ]);

  await b.call("seedRevision", gateway, "alpha", "9007199254740993");
  const exact = await a.call("read");
  assert.equal(exact.version.revision, "9007199254740993");
  const advanced = await a.call("write", exact.version, [
    ["pending", "snapshot", null], ["messages", "server-1", "acknowledged"],
  ]);
  assert.equal(advanced.value.revision, "9007199254740994");
  const persisted = await a.call("read");
  assert.deepEqual(persisted.records, [
    ["messages", "server-1", "acknowledged"],
    ["pending", "client-1", winner], ["sync", "checkpoint", sequence],
  ]);
  console.log("PASS binary input snapshot and exact 64-bit revisions survive reopen");

  for (const [edge, account] of [[gateway, "beta"], ["https://other.example", "alpha"]]) {
    const isolated = await b.call("open", edge, account);
    assert.deepEqual(isolated.records, []);
    assert.notEqual(isolated.version.instance, persisted.version.instance);
    assert.ok((await b.call("write", isolated.version, [["pending", "client-1", "isolated"]])).value);
  }
  assert.deepEqual(await a.call("open", gateway, "alpha"), persisted);
  assert.deepEqual(await b.call("openResult", gateway + "/path", "alpha"), { code: "STORE_INVALID_INPUT" });

  const beta = await b.call("open", gateway, "beta");
  await b.call("setInvalidRecord", gateway, "beta");
  const broken = await b.call("storedState", gateway, "beta");
  assert.equal(broken.invalidRecord, true);
  assert.deepEqual(await b.call("write", beta.version, [
    ["pending", "client-1", null], ["sync", "checkpoint", "ignored"],
  ]), { code: "STORE_CORRUPT" });
  assert.deepEqual(await b.call("storedState", gateway, "beta"), broken);
  assert.deepEqual(await b.call("readResult"), { code: "STORE_RECOVERY_REQUIRED" });
  assert.deepEqual(await b.call("openResult", gateway, "beta"), { code: "STORE_CORRUPT" });
  assert.deepEqual(await a.call("read"), persisted);
  console.log("PASS account isolation and corrupt rows leave revision and accounting untouched");

  const healthy = await b.call("storedState", gateway, "alpha");
  await b.call("databaseTotal", null);
  assert.deepEqual(await a.call("readResult"), { code: "STORE_CORRUPT" });
  assert.deepEqual(await b.call("openResult", gateway, "alpha"), { code: "STORE_CORRUPT" });
  await b.call("databaseTotal", healthy.total);
  assert.deepEqual(await a.call("open", gateway, "alpha"), persisted);

  const capacity = await b.call("open", gateway, "capacity");
  const full = await b.call("fillAccount", gateway, "capacity", capacity.version);
  assert.ok(full.value);
  const atLimit = await b.call("storedState", gateway, "capacity");
  assert.equal(atLimit.state.bytes, 64 * 1024 * 1024);
  assert.deepEqual(await b.call("write", full.value, [["pending", "extra", "filled"]]),
    { code: "STORE_CAPACITY_EXCEEDED" });
  const replaced = await b.call("write", full.value, [
    ["pending", "large-0", ""], ["pending", "large-1", null], ["pending", "extra", "fits"],
  ]);
  assert.ok(replaced.value);
  const reclaimed = await b.call("storedState", gateway, "capacity");
  assert.equal(reclaimed.state.rows, atLimit.state.rows);
  assert.ok(reclaimed.state.bytes < atLimit.state.bytes);
  assert.equal(atLimit.total.bytes - reclaimed.total.bytes, atLimit.state.bytes - reclaimed.state.bytes);
  await b.call("databaseTotal", { ...reclaimed.total, bytes: 256 * 1024 * 1024 });
  assert.deepEqual(await b.call("write", replaced.value, [["pending", "extra-2", "full"]]),
    { code: "STORE_CAPACITY_EXCEEDED" });
  await b.call("databaseTotal", reclaimed.total);
  assert.deepEqual(await b.call("storedState", gateway, "capacity"), reclaimed);
  console.log("PASS logical limits and transactional overwrite and delete accounting");

  assert.equal(await b.call("futureVersionKeeps", gateway, "alpha", "client-1"), winner);
  assert.deepEqual(await a.call("readResult"), { code: "STORE_RECOVERY_REQUIRED" });
  assert.deepEqual(await a.call("openResult", gateway, "alpha"), { code: "STORE_UNSUPPORTED_SCHEMA" });
  assert.equal(await b.call("deleteDatabase"), true);
  assert.equal(await b.call("missingRecordsStore"), true);
  assert.deepEqual(await a.call("openResult", gateway, "alpha"), { code: "STORE_CORRUPT" });
  assert.equal(await b.call("deleteDatabase"), true);
  const rebuilt = await a.call("open", gateway, "alpha");
  assert.deepEqual(rebuilt.records, []);
  assert.notEqual(rebuilt.version.instance, persisted.version.instance);
  assert.deepEqual(await a.call("write", persisted.version, rows(winner)), { code: "STORE_STALE_GENERATION" });
  console.log("PASS schema changes preserve data and rebuilt partitions fence old writes");
  assert.ok((await a.call("write", rebuilt.version, [
    ["pending", "restart", "unsent"], ["sync", "checkpoint", sequence],
  ])).value);
}

async function reopen(a, processRestart) {
  // Chromium caches available bucket space. Apply the quota before opening the reopened database.
  const overrideQuota = processRestart && browser === "chromium";
  if (overrideQuota) await a.request("Storage.overrideQuotaForOrigin", { origin, quotaSize: 1 });
  let persisted;
  try {
    if (overrideQuota) {
      const quota = await a.request("Storage.getUsageAndQuota", { origin });
      assert.equal(quota.quota, 1);
    }
    persisted = await a.call("open", gateway, "alpha");
    assert.equal(persisted.version.revision, "1");
    assert.deepEqual(persisted.records, [
      ["pending", "restart", "unsent"], ["sync", "checkpoint", "9223372036854775807"],
    ]);
    if (processRestart) assert.deepEqual(await a.call("exceedQuota", persisted.version), { code: "STORE_FULL" });
  } finally {
    if (overrideQuota) await a.request("Storage.overrideQuotaForOrigin", { origin });
  }
  assert.deepEqual(await a.call("open", gateway, "alpha"), persisted);
  console.log(processRestart ? "PASS browser restart and quota failure preserve the committed outbox and checkpoint"
    : "PASS closing and reopening test tabs preserves the committed outbox and checkpoint");
  const before = await a.call("storedState", gateway, wasmAccount);
  assert.equal(before.state.generation, "2");
  assert.equal(await openWasm(a), true);
  assert.deepEqual(wasmOutput(await wasmStep(a, 14, "network_available")), ["credentials_required"]);
  assert.deepEqual(await a.call("storedState", gateway, wasmAccount), before);
  await a.call("sessionCommand", { close: true });
  console.log(processRestart ? "PASS browser process restart restores the WASM SQLite session from IndexedDB"
    : "PASS reopening a test tab restores the WASM SQLite session from IndexedDB");
}

let a;
let b;
try {
  a = await page();
  if (phase === "restart") {
    await reopen(a, true);
  } else {
    b = await page();
    await runSessionTransactions(a, b);
    await run(a, b);
    await runWasmSessions(a, b);
    await runWasmAck(a, b);
    if (phase === "tabs") {
      await a.close();
      a = undefined;
      await b.close();
      b = undefined;
      a = await page();
      await reopen(a, false);
    }
  }
} finally {
  try {
    await Promise.all([a?.close(), b?.close()]);
  } finally {
    firefox?.close();
  }
}
