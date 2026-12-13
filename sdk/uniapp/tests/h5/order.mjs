import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { pathToFileURL } from "node:url";

const [port, origin, browser] = process.argv.slice(2);
const browserTests = join(process.env.NEWIM_WEB_SDK_ROOT, "sdk/web/tests");
const engine = browser === "firefox" ? "firefox" : "chromium";
const driver = await import(pathToFileURL(join(browserTests, engine + ".mjs")));
const firefox = engine === "firefox" ? await driver.openFirefox(port, { acceptInsecureCerts: true }) : null;
const { sender, receiver, room, pagingRoom } = JSON.parse(readFileSync(0, "utf8"));

async function wait(poll, label) {
  const deadline = Date.now() + 18_000;
  while (Date.now() < deadline) {
    const value = await poll();
    if (value) return value;
    await delay(30);
  }
  throw new Error("Timed out waiting for " + label);
}

async function page() {
  const tab = await (firefox ? firefox.openPage(origin) : driver.openPage(port, origin));
  try {
    await wait(() => tab.evaluate("typeof window.newimH5 === 'object'"), "compiled uni-app plugin");
    return {
      close: tab.close,
      setOffline: tab.setOffline ?? (offline => tab.request("Network.overrideNetworkState", {
        offline, latency: 0, downloadThroughput: -1, uploadThroughput: -1,
      })),
      call(method, ...args) {
        return tab.evaluate("window.newimH5." + method + "(" + args.map(arg => JSON.stringify(arg)).join(",") + ")");
      },
      evaluate: tab.evaluate,
    };
  } catch (error) {
    await tab.close();
    throw error;
  }
}

const take = (tab, session, type) => wait(async () => {
  const event = await tab.call("next", session, type);
  if (event || type === "adapter_error") return event;
  for (const failure of ["adapter_error", "store_error"]) {
    const error = await tab.call("next", session, failure);
    if (error) throw new Error(failure + " while waiting for " + type + ": " + error.code);
  }
  return null;
}, type);
const invoke = (tab, session, method, args = {}) => tab.call("invoke", session, method, args);

async function provide(tab, session, request, credential) {
  assert.equal(await tab.call("provide", session, request, credential.bearer, String(credential.expiresAtMs)), true);
  assert.equal(await tab.call("provide", session, request, credential.bearer, String(credential.expiresAtMs)), false);
}

async function ready(tab, session, credential, wrongCredential) {
  const selected = await invoke(tab, session, "selectConversation", { conversationId: room });
  if (selected !== "") {
    const failure = await tab.call("next", session, "adapter_error") ?? await tab.call("next", session, "store_error");
    assert.equal(selected, "", failure?.code ?? "select conversation on session open");
  }
  let waiting = await take(tab, session, "credential_required");
  assert.equal(waiting.account, credential.account);
  assert.equal(await tab.call("provide", session, waiting.request, credential.bearer, "0"), false);
  if (wrongCredential) {
    await provide(tab, session, waiting.request, wrongCredential);
    const retry = await take(tab, session, "credential_required");
    assert.equal(retry.cause, "rejected");
    assert.notEqual(retry.request, waiting.request);
    waiting = retry;
  }
  await provide(tab, session, waiting.request, credential);
  await take(tab, session, "ready");
}

async function send(tab, session, clientMsgId, sequence) {
  await queueMessage(tab, session, clientMsgId);
  const ack = await take(tab, session, "send_ack");
  assert.equal(ack.clientMsgId, clientMsgId);
  assert.equal(ack.conversationSeq, sequence);
}

async function queueMessage(tab, session, clientMsgId) {
  const frame = JSON.stringify({ protocolVersion: 1, kind: "send", body: {
    clientMsgId, conversationId: room, version: 1, type: "text", payload: { text: "H5 check" },
  } });
  assert.equal(await invoke(tab, session, "send", { frame }), "");
}

async function setOffline(tab, offline) {
  const event = offline ? "offline" : "online";
  await tab.evaluate(`(() => {
    window.newimNetworkChanged = false;
    addEventListener("${event}", () => { window.newimNetworkChanged = true; }, { once: true });
  })()`);
  await tab.setOffline(offline);
  await wait(() => tab.evaluate(`window.newimNetworkChanged && navigator.onLine === ${!offline}`),
    event + " event");
}

async function messages(tab, session) {
  assert.equal(await invoke(tab, session, "listMessages", { conversationId: room, limit: 16 }), "");
  return (await take(tab, session, "messages")).items.map(row => [row.clientMsgId, row.conversationSeq]);
}

async function conversations(tab, session, args) {
  assert.equal(await invoke(tab, session, "listConversations", args), "");
  return take(tab, session, "conversations");
}

async function readSettings(tab, session, requestId) {
  assert.equal(await invoke(tab, session, "getConversationSettings", { requestId, conversationId: room }), "");
  const result = await take(tab, session, "conversation_settings");
  assert.equal(result.requestId, requestId);
  assert.equal(result.conversationId, room);
  return result.settings;
}

async function friendRequest(tab, session, requestId, request) {
  assert.equal(await invoke(tab, session, "friendRequest", { requestId, request }), "");
  const event = await take(tab, session, "friend_result");
  assert.equal(event.requestId, requestId);
  assert.equal(event.operation, request.operation);
  return event.result;
}

async function syncFriends(tab, session) {
  for (let count = 0; count < 24; count++) {
    assert.equal(await invoke(tab, session, "syncFriends", { requestId: "friend_sync", limit: 1 }), "");
    const result = await take(tab, session, "friends_synced");
    assert.equal(result.requestId, "friend_sync");
    if (!result.hasMore) {
      assert.match(result.revision, /^\d+$/);
      return result.revision;
    }
  }
  assert.fail("friend sync did not finish");
}

async function cachedFriends(tab, session, requestId, collection) {
  assert.equal(await invoke(tab, session, "listCachedFriends", { requestId, collection, limit: 1 }), "");
  const page = await take(tab, session, "cached_friends");
  assert.equal(page.requestId, requestId);
  assert.equal(page.collection, collection);
  return page;
}

let view;
let peer;
try {
  view = await page();
  peer = await page();
  const invalid = await view.call("open", receiver.account, "http://invalid.example");
  assert.equal((await take(view, invalid, "adapter_error")).code, "invalid_input");
  assert.equal(await view.evaluate(`(() => {
    const handle = window.newimH5.open(${JSON.stringify(receiver.account)});
    const command = window.newimH5.invoke(handle, "resume", {});
    window.newimH5.close(handle);
    return command;
  })()`), "closed");

  const old = await view.call("open", receiver.account);
  const stale = await take(view, old, "credential_required");
  const before = await view.call("count", old);
  let receive = await view.call("open", receiver.account);
  assert.equal(await view.call("provide", old, stale.request, receiver.bearer, String(receiver.expiresAtMs)), false);
  assert.equal(await view.call("reject", old, stale.request), false);
  assert.equal(await view.call("close", old), false);
  assert.equal(await invoke(view, old, "resume"), "closed");
  await ready(view, receive, receiver, sender);
  assert.equal(await view.call("reject", receive), false);
  assert.equal(await view.call("count", old), before);
  assert.equal(await invoke(view, receive, "listMessages", { conversationId: room, limit: 2, after: 9007199254740992 }),
    "invalid_input");
  assert.equal(await invoke(view, receive, "setPushToken", { token: "unused" }), "unsupported_method");
  assert.equal(await invoke(view, receive, "setPushNotificationPermission", { allowed: true }), "unsupported_method");
  console.log("PASS H5 callback order, account proof and stale credential replies");

  const transmit = await peer.call("open", sender.account);
  await ready(peer, transmit, sender);
  assert.equal(await invoke(view, receive, "friendRequest", { requestId: "invalid", request: [] }), "invalid_input");
  assert.equal(await invoke(view, receive, "syncFriends", { requestId: "invalid", limit: 1, refresh: null }), "invalid_input");
  const application = { operation: "apply", requestId: "uni_h5_application", peerId: receiver.account, message: "好友申请" };
  const applied = await friendRequest(peer, transmit, "apply", application);
  assert.equal(applied.application.state, "pending");
  assert.deepEqual(await friendRequest(peer, transmit, "retry", application), applied);
  const incomingRevision = await syncFriends(view, receive);
  const incoming = await cachedFriends(view, receive, "incoming", "incoming");
  assert.equal(incoming.revision, incomingRevision);
  assert.equal(incoming.items[0].requestId, application.requestId);
  assert.equal(incoming.items[0].applicantId, sender.account);
  const approved = await friendRequest(view, receive, "accept", { operation: "respond",
    requestId: application.requestId, applicantId: sender.account, decision: "accept" });
  assert.equal(approved.application.state, "accepted");
  await friendRequest(view, receive, "remark", { operation: "remark", peerId: sender.account, remark: "浏览器好友备注" });
  const published = await syncFriends(view, receive);
  const peerView = await friendRequest(peer, transmit, "peer_list", { operation: "list", limit: 1 });
  assert.equal(peerView.page.items[0].remark, "");
  const initial = await readSettings(view, receive, "1");
  assert.equal(initial.version, "0");
  const patch = { requestId: "2", conversationId: room, expectedVersion: initial.version, draft: "浏览器草稿" };
  assert.equal(await invoke(view, receive, "updateConversationSettings", { ...patch, pinned: 1 }), "invalid_input");
  assert.equal(await invoke(view, receive, "updateConversationSettings", { ...patch, pinned: true }), "");
  const saved = await take(view, receive, "conversation_settings");
  assert.equal(saved.requestId, "2");
  assert.equal(saved.settings.version, "1");
  assert.equal(saved.settings.draft, patch.draft);
  assert.equal(saved.settings.pinned, true);
  await take(view, receive, "ready");
  const peerSettings = await readSettings(peer, transmit, "1");
  assert.equal(peerSettings.draft, "");
  assert.equal(peerSettings.pinned, false);
  assert.equal(await invoke(view, receive, "listConversations", { limit: 1, pinnedFirst: 1 }), "invalid_input");
  assert.equal(await invoke(view, receive, "listConversations", { limit: 1, pinnedFirst: null }), "invalid_input");
  const legacy = await conversations(view, receive, { limit: 1 });
  assert.deepEqual(legacy.items.map(item => item.conversationId), [pagingRoom]);
  assert.equal(legacy.next, pagingRoom);
  const lastLegacy = await conversations(view, receive, { limit: 1, after: legacy.next, pinnedFirst: false });
  assert.deepEqual(lastLegacy.items.map(item => item.conversationId), [room]);
  assert.equal(lastLegacy.next, null);
  assert.equal(await invoke(view, receive, "listConversations", {
    limit: 1, pinnedFirst: true, after: legacy.next,
  }), "invalid_input");
  const pinned = await conversations(view, receive, { limit: 1, pinnedFirst: true });
  assert.deepEqual(pinned.items.map(item => item.conversationId), [room]);
  assert.equal(pinned.items[0].settings.pinned, true);
  assert.equal(typeof pinned.next, "string");
  const ordinary = await conversations(view, receive, { limit: 1, pinnedFirst: true, after: pinned.next });
  assert.deepEqual(ordinary.items.map(item => item.conversationId), [pagingRoom]);
  assert.equal(ordinary.next, null);
  console.log("PASS H5 pinned conversation paging and legacy cursor");

  await send(peer, transmit, "uni_live", "1");
  await take(view, receive, "messages_changed");
  assert.deepEqual(await messages(view, receive), [["uni_live", "1"]]);

  await setOffline(view, true);
  await queueMessage(view, receive, "uni_queued");
  assert.equal((await take(view, receive, "send_queued")).clientMsgId, "uni_queued");
  await send(peer, transmit, "uni_disconnected", "2");
  assert.deepEqual(await messages(view, receive), [["uni_live", "1"]]);
  assert.equal(await view.call("next", receive, "send_ack"), null);
  await setOffline(view, false);
  await take(view, receive, "ready");
  const resumedAck = await take(view, receive, "send_ack");
  assert.equal(resumedAck.clientMsgId, "uni_queued");
  assert.equal(resumedAck.conversationSeq, "3");
  const recovered = [["uni_live", "1"], ["uni_disconnected", "2"], ["uni_queued", "3"]];
  assert.deepEqual(await messages(view, receive), recovered);
  console.log("PASS H5 missed delivery and queued send after reconnecting the same session");

  assert.equal(await view.call("close", receive), true);

  await send(peer, transmit, "uni_offline", "4");
  receive = await view.call("open", receiver.account);
  await ready(view, receive, receiver);
  const restoredFriend = await cachedFriends(view, receive, "reopened_friends", "friends");
  assert.equal(restoredFriend.revision, published);
  assert.equal(restoredFriend.items[0].profile.userId, sender.account);
  assert.equal(restoredFriend.items[0].remark, "浏览器好友备注");
  assert.equal(await peer.call("close", transmit), true);
  const other = await view.call("open", sender.account);
  assert.equal(await invoke(view, receive, "listCachedFriends", {}), "closed", "retired friend handle");
  await ready(view, other, sender);
  const otherCache = await cachedFriends(view, other, "other_account", "friends");
  assert.equal(otherCache.revision, null);
  assert.deepEqual(otherCache.items, []);
  const peerRemark = "申请方的备注";
  await friendRequest(view, other, "peer_remark", { operation: "remark", peerId: receiver.account, remark: peerRemark });
  const peerRevision = await syncFriends(view, other);

  receive = await view.call("open", receiver.account);
  await ready(view, receive, receiver);
  assert.deepEqual((await cachedFriends(view, receive, "back_to_account", "friends")).items, restoredFriend.items);
  const removed = await friendRequest(view, receive, "remove", { operation: "remove", peerId: sender.account });
  assert.equal(removed.removed, true);
  assert.equal(BigInt(await syncFriends(view, receive)), BigInt(published) + 1n);
  assert.deepEqual((await cachedFriends(view, receive, "removed_friends", "friends")).items, []);
  console.log("PASS H5 friends approval, private remark, cache reopen and incremental removal");

  const retained = await peer.call("open", sender.account);
  await ready(peer, retained, sender);
  const { page: peerList } = await friendRequest(peer, retained, "after_removal", { operation: "list", limit: 1 });
  assert.equal(peerList.latestRevision, peerRevision);
  assert.equal(peerList.items.length, 1);
  assert.equal(peerList.items[0].profile.userId, receiver.account);
  assert.equal(peerList.items[0].remark, peerRemark);
  assert.equal(await syncFriends(peer, retained), peerRevision);
  const retainedCache = await cachedFriends(peer, retained, "retained", "friends");
  assert.equal(retainedCache.revision, peerRevision);
  assert.deepEqual(retainedCache.items, peerList.items);
  assert.equal(await peer.call("close", retained), true);
  console.log("PASS H5 one-sided removal preserves the peer's friend, remark and revision");

  assert.deepEqual(await messages(view, receive), [...recovered, ["uni_offline", "4"]]);
  assert.equal(await invoke(view, receive, "listConversations", { limit: 16 }), "");
  const directory = await take(view, receive, "conversations");
  const settings = directory.items.find(item => item.conversationId === room).settings;
  assert.equal(settings.draft, patch.draft);
  assert.equal(await invoke(view, receive, "updateConversationSettings", {
    requestId: "3", conversationId: room, expectedVersion: settings.version, pinned: false, draft: "",
  }), "");
  const cleared = await take(view, receive, "conversation_settings");
  assert.equal(cleared.requestId, "3");
  assert.equal(cleared.settings.version, "2");
  assert.equal(cleared.settings.draft, "");
  assert.equal(cleared.settings.pinned, false);
  await take(view, receive, "ready");
  const reordered = await conversations(view, receive, { limit: 1, pinnedFirst: true });
  assert.deepEqual(reordered.items.map(item => item.conversationId), [pagingRoom]);
  console.log("PASS H5 versioned conversation settings, account isolation, reopen and clear");
  console.log("PASS H5 durable ACK, live delivery and replay after reopen");

  const read = { requestId: "4", conversationId: room };
  assert.equal(await invoke(view, receive, "getConversationSettings", read), "");
  assert.equal(await invoke(view, receive, "logout"), "");
  assert.equal(await invoke(view, receive, "resume"), "closed", "resume after logout");
  assert.equal(await invoke(view, receive, "listPending", { limit: 16 }), "closed", "read after logout");
  assert.equal(await invoke(view, receive, "getConversationSettings", read), "closed", "settings after logout");
  assert.equal(await invoke(view, receive, "listCachedFriends", {}), "closed", "friend cache after logout");
  assert.deepEqual(await Promise.all([
    invoke(view, receive, "listPending", { limit: "16" }),
    invoke(view, receive, "setPushToken", { token: "unused" }),
  ]), ["closed", "closed"], "closed handle takes precedence over validation and platform support");
  assert.equal(await view.call("next", receive, "conversation_settings_failed"), null, "settings failure after logout");
  assert.equal(await view.call("close", receive), true);
  assert.equal(await invoke(view, receive, "resume"), "closed");
  const expiring = await view.call("open", receiver.account);
  await ready(view, expiring, { ...receiver, expiresAtMs: Math.min(receiver.expiresAtMs, Date.now() + 6000) });
  await setOffline(view, true);
  await take(view, expiring, "authorization_pending");
  assert.equal(await invoke(view, expiring, "listCachedFriends", { requestId: "expired", collection: "friends", limit: 1 }),
    "busy");
  assert.equal(await view.call("next", expiring, "credential_required"), null);
  assert.equal(await view.call("close", expiring), true);
  await setOffline(view, false);
  console.log("PASS H5 offline expiry invalidates the friend view after the committed generation change");
  const renewing = await view.call("open", receiver.account);
  await ready(view, renewing, { ...receiver, expiresAtMs: Math.min(receiver.expiresAtMs, Date.now() + 6000) });
  const renewal = await wait(async () => {
    const types = await view.call("types", renewing);
    return types.includes("authorization_pending") && types.includes("credential_required") ? types : null;
  }, "online authorization renewal");
  assert.ok(renewal.indexOf("authorization_pending") < renewal.indexOf("credential_required"),
    "friend access must be invalidated before the host is asked for credentials");
  assert.equal(await view.call("close", renewing), true);
  console.log("PASS H5 online expiry clears the view before requesting new credentials");
  console.log("PASS H5 logout and close invalidate the public handle");

  const cancelled = await view.evaluate(`(async () => {
    const OriginalWorker = window.Worker;
    let started;
    const opening = new Promise(resolve => { started = resolve; });
    let terminated = 0;
    window.Worker = class {
      postMessage(message) {
        if (message.kind === "open") started();
      }
      terminate() { terminated++; }
    };
    try {
      const api = window.newimH5;
      const old = api.open("opening");
      const queued = api.invoke(old, "syncFriends", { requestId: "pending", limit: 1 });
      await opening;
      const next = api.open("replacement");
      api.close(next);
      return [terminated, await queued, api.count(old)];
    } finally {
      window.Worker = OriginalWorker;
    }
  })()`);
  assert.deepEqual(cancelled, [1, "closed", 0]);
  console.log("PASS H5 account switch cancels the opening Worker and queued friend sync");
} finally {
  try { await Promise.all([view?.close(), peer?.close()]); }
  finally { firefox?.close(); }
}
