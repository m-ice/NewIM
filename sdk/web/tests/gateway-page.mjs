import { openWebSession } from "./client.mjs";

const browserDraft = "浏览器草稿";

function require(value, label) {
  if (!value) throw new Error(label);
}

async function waitFor(poll, label, timeout = 12_000) {
  const until = performance.now() + timeout;
  while (performance.now() < until) {
    const found = await poll();
    if (found) return found;
    await new Promise(resolve => setTimeout(resolve, 25));
  }
  throw new Error(label);
}

async function start(credential, room, wrongBearer = null) {
  const events = [];
  const causes = [];
  const session = await openWebSession({ account: credential.account, async credentials({ cause }) {
    causes.push(cause);
    if (cause === "revoked") return null;
    if (wrongBearer && causes.length === 1) return { ...credential, bearer: wrongBearer };
    return credential;
  } });
  session.addEventListener("event", ({ detail }) => events.push(detail));
  const take = (type, predicate = () => true) => waitFor(() => {
    const error = events.find(event => event.type === "store_error");
    if (error) throw new Error(error.code);
    const index = events.findIndex(event => event.type === type && predicate(event));
    return index === -1 ? undefined : events.splice(index, 1)[0];
  }, "no committed event: " + type);
  const submit = async event => require(await session.submit(event) === 0, "SDK rejected " + event.type);
  try {
    require(await session.submit({ type: "http" }) === 1, "application supplied a transport completion");
    await submit({ type: "select_conversation", conversationId: room });
    await submit({ type: "network_available" });
    await take("ready");
    return { session, take, submit, causes };
  } catch (error) {
    session.close();
    throw new Error(error.message + " (credentials " + causes.join(",") + "; events " + events.map(event => event.type).join(",") + ")");
  }
}

async function queueSend(host, room, id) {
  const body = JSON.stringify({ protocolVersion: 1, kind: "send", body: {
    clientMsgId: id, conversationId: room, version: 1, type: "text", payload: { text: "Browser test " + id },
  } });
  await host.submit({ type: "queue_send", body });
  await host.take("send_queued", event => event.clientMsgId === id);
}

async function expectAck(host, id, sequence) {
  const ack = await host.take("send_ack", event => event.clientMsgId === id);
  require(ack.conversationSeq === sequence && typeof ack.serverMsgId === "string", "unexpected durable ACK");
}

async function send(host, room, id, sequence) {
  await queueSend(host, room, id);
  await expectAck(host, id, sequence);
}

async function messages(host, room) {
  await host.submit({ type: "list_messages", conversationId: room, limit: 16 });
  return (await host.take("messages")).items;
}

async function pending(host) {
  await host.submit({ type: "list_pending", limit: 16 });
  return (await host.take("pending")).items;
}

async function readSettings(host, room, requestId) {
  await host.submit({ type: "get_conversation_settings", conversationId: room, requestId });
  return (await host.take("conversation_settings", event =>
    event.requestId === requestId && event.conversationId === room)).settings;
}

async function friend(host, requestId, operation, fields) {
  await host.submit({ type: "friend_request", requestId, request: { operation, ...fields } });
  const event = await host.take("friend_result", value =>
    value.requestId === requestId && value.operation === operation);
  return event.result;
}

async function syncFriends(host) {
  for (let page = 0; page < 16; page++) {
    const requestId = "friend-sync-" + page;
    await host.submit({ type: "sync_friends", requestId, limit: 1 });
    const progress = await host.take("friends_synced", event => event.requestId === requestId);
    if (!progress.hasMore) {
      require(typeof progress.revision === "string", "friend sync did not publish a checkpoint");
      return progress.revision;
    }
  }
  throw new Error("friend sync did not finish within the fixture page bound");
}

async function cachedFriends(host, collection = "friends") {
  const requestId = "friend-cache-" + collection;
  await host.submit({ type: "list_cached_friends", requestId, collection, limit: 10 });
  return host.take("cached_friends", event =>
    event.requestId === requestId && event.collection === collection);
}

async function durableVersion(account) {
  // The Worker owns record validation. Read only the commit revision in this page.
  const db = await new Promise((resolve, reject) => {
    const open = indexedDB.open("newim-web-sdk", 1);
    open.onupgradeneeded = () => open.transaction.abort();
    open.onerror = () => reject(open.error);
    open.onsuccess = () => resolve(open.result);
  });
  try {
    const revision = await new Promise((resolve, reject) => {
      const tx = db.transaction("metadata", "readonly");
      const row = tx.objectStore("metadata").get([location.origin, account]);
      tx.oncomplete = () => resolve(row.result?.revision);
      tx.onabort = () => reject(tx.error);
    });
    require(typeof revision === "string", "browser account has no committed store revision");
    return revision;
  } finally {
    db.close();
  }
}

async function createFriendship(observer, peer, sender, receiver) {
  const requestId = "browser-friend";
  const applied = await friend(observer, "apply", "apply", { requestId, peerId: sender.account });
  require(applied.application?.state === "pending", "browser apply did not return the committed request");
  const accepted = await friend(peer, "accept", "respond", {
    requestId, applicantId: receiver.account, decision: "accept",
  });
  require(accepted.application?.state === "accepted", "browser peer did not accept the request");
  await friend(observer, "remark", "remark", { peerId: sender.account, remark: "浏览器备注" });
  const revision = await syncFriends(observer);
  const view = await cachedFriends(observer);
  require(view.revision === revision && view.items.length === 1 &&
    view.items[0].profile.userId === sender.account && view.items[0].remark === "浏览器备注",
    "browser friend view does not match the committed page");
  await syncFriends(peer);
  const other = await cachedFriends(peer);
  require(other.items.length === 1 && other.items[0].profile.userId === receiver.account &&
    other.items[0].remark === "", "another account obtained the caller's private remark");
  return revision;
}

async function conversations(host, options) {
  await host.submit({ type: "list_conversations", ...options });
  return host.take("conversations");
}

async function checkCommittedDraft(host, room, version, draft, label) {
  const { items } = await conversations(host, { limit: 16 });
  const settings = items.find(item => item.conversationId === room)?.settings;
  require(settings?.version === version && settings.draft === draft, label);
}

async function checkPinnedOrder(host, firstRoom, secondRoom, firstPinned) {
  const first = await conversations(host, { limit: 1, pinnedFirst: true });
  require(first.items.length === 1 && first.items[0].conversationId === firstRoom &&
    (first.items[0].settings?.pinned === true) === firstPinned && typeof first.next === "string",
    "browser returned the wrong first conversation page");
  const second = await conversations(host, { limit: 1, pinnedFirst: true, after: first.next });
  require(second.items.length === 1 && second.items[0].conversationId === secondRoom &&
    second.items[0].settings?.pinned !== true && second.next === null,
    "browser returned the wrong second conversation page");
  return first.next;
}

async function saveDraft(host, room, requestId, expectedVersion, draft) {
  await host.submit({ type: "update_conversation_settings", conversationId: room,
    requestId, expectedVersion, draft });
  const { settings } = await host.take("conversation_settings", event =>
    event.requestId === requestId && event.conversationId === room);
  require(settings.version === String(BigInt(expectedVersion) + 1n) && settings.draft === draft,
    "browser got versioned settings acknowledgement");
  await host.take("ready");
  await checkCommittedDraft(host, room, settings.version, draft, "browser committed updated draft");
}

async function expectHistory(host, room, ids, label) {
  const items = await messages(host, room);
  require(items.length === ids.length && items.every((item, index) =>
    item.clientMsgId === ids[index] && item.conversationSeq === String(index + 1)), label);
}

async function checkOpenTimeout(account) {
  const stalled = await import("/stall/client.mjs");
  try {
    const session = await stalled.openWebSession({ account, credentials: () => null });
    session.close();
    throw new Error("session opened before receiving WASM");
  } catch (error) {
    require(error.code === "STORE_IO", "stalled WASM request did not time out");
  }
}

export async function run({ sender, receiver, room, nativeRoom, nativeMessage, gatewayRestart }) {
  let peer;
  let observer;
  const checks = ["open timeout", "account proof", "live delivery", "same session recovery", "persisted replay", "revocation"];
  try {
    await checkOpenTimeout(receiver.account);
    observer = await start(receiver, room, sender.bearer);
    require(observer.causes.includes("rejected"), "another account's token reached the session");
    peer = await start(sender, room);
    await send(peer, room, "browser_live", "1");
    await observer.take("messages_changed", event => event.conversationId === room);
    await expectHistory(observer, room, ["browser_live"], "live WSS message did not persist");

    const friendRevision = await createFriendship(observer, peer, sender, receiver);
    observer.session.close();
    observer = await start(receiver, room);
    const restoredFriends = await cachedFriends(observer);
    const restoredApplications = await cachedFriends(observer, "outgoing");
    require(restoredFriends.revision === friendRevision && restoredFriends.items.length === 1 &&
      restoredFriends.items[0].remark === "浏览器备注",
      "friend cache did not persist across the browser Worker reopen");
    require(restoredApplications.revision === friendRevision && restoredApplications.items.length === 1 &&
      restoredApplications.items[0].state === "accepted", "outgoing friend application was lost on reopen");
    const beforeRead = await durableVersion(receiver.account);
    require(await syncFriends(observer) === friendRevision, "empty delta changed the friend checkpoint");
    require(await durableVersion(receiver.account) === beforeRead, "empty friend delta rewrote IndexedDB");

    const removed = await friend(observer, "remove", "remove", { peerId: sender.account });
    require(removed.removed, "browser removal was not committed");
    const removalRevision = await syncFriends(observer);
    require(BigInt(removalRevision) === BigInt(friendRevision) + 1n,
      "browser did not resume friend changes from the published checkpoint");
    require(BigInt(await durableVersion(receiver.account)) > BigInt(beforeRead),
      "friend removal did not advance IndexedDB");
    observer.session.close();
    observer = await start(receiver, room);
    const afterRemoval = await cachedFriends(observer);
    require(afterRemoval.revision === removalRevision && afterRemoval.items.length === 0,
      "the IndexedDB snapshot still contains the removed friend");
    checks.push("friend cache restart");

    const initial = await readSettings(observer, room, "1");
    require(initial.version === "0" && initial.draft === "", "browser read initial settings");
    await saveDraft(observer, room, "2", initial.version, browserDraft);
    await observer.submit({ type: "update_conversation_settings", conversationId: room,
      requestId: "3", expectedVersion: "0", draft: "stale draft" });
    const conflict = await observer.take("conversation_settings_failed", event =>
      event.requestId === "3" && event.conversationId === room);
    require(conflict.code === "SYNC_ACCOUNT_STATE_CONFLICT", "stale browser write did not overwrite");
    const otherAccount = await readSettings(peer, room, "1");
    require(otherAccount.version === "0" && otherAccount.draft === "", "another account could see the draft");

    await observer.submit({ type: "network_lost" });
    await checkCommittedDraft(observer, room, "1", browserDraft, "browser retained the committed draft offline");
    await queueSend(observer, room, "browser_queued");
    await send(peer, room, "browser_disconnected", "2");
    await expectHistory(observer, room, ["browser_live"], "the offline session changed its committed history");
    const queued = await pending(observer);
    require(queued.length === 1 && queued[0].clientMsgId === "browser_queued",
      "the offline send was not retained in the outbox");

    const directoryReads = Array.from({ length: 64 }, () =>
      observer.submit({ type: "list_conversations", limit: 1 }));
    window.dispatchEvent(new Event("online"));
    await Promise.all(directoryReads);
    for (let index = 0; index < directoryReads.length; index++) await observer.take("conversations");
    await observer.take("ready");
    await expectAck(observer, "browser_queued", "3");
    require((await pending(observer)).length === 0, "the durable ACK did not clear the outbox");
    const recovered = ["browser_live", "browser_disconnected", "browser_queued"];
    await expectHistory(observer, room, recovered, "the same session did not recover missed and queued messages");
    observer.session.close();

    await send(peer, room, "browser_while_closed", "4");
    observer = await start(receiver, room);
    await expectHistory(observer, room, [...recovered, "browser_while_closed"], "reopen did not replay the missed message");
    require((await pending(observer)).length === 0, "reopen restored an acknowledged outbox entry");
    await checkCommittedDraft(observer, room, "1", browserDraft, "browser reopened with the committed draft");
    checks.push("conversation settings");

    if (gatewayRestart) {
      const restart = await fetch("/fixture/restart-gateway", { method: "POST", redirect: "error" });
      require(restart.status === 204, "fixture gateway replacement failed");
      await observer.take("ready");
      await peer.take("ready");
      const caughtUp = [...recovered, "browser_while_closed", "browser_gateway_gap"];
      await expectHistory(observer, room, caughtUp, "real gateway interruption was not recovered");
      await send(peer, room, "browser_after_gateway_restart", "6");
      await waitFor(async () => (await messages(observer, room)).some(item =>
        item.clientMsgId === "browser_after_gateway_restart"), "replacement gateway did not deliver live messages");
      await expectHistory(observer, room, [...caughtUp, "browser_after_gateway_restart"],
        "replacement gateway changed persisted message order");
      checks.push("gateway process replacement");
    }

    if (nativeRoom) {
      observer.session.close();
      observer = await start(receiver, nativeRoom);
      const items = await messages(observer, nativeRoom);
      require(items.length === 1 && items[0].clientMsgId === "desktop_before_browser" &&
        items[0].conversationSeq === "1" && items[0].serverMsgId === nativeMessage &&
        items[0].senderId === receiver.account && JSON.parse(items[0].payload).text === "desktop_before_browser",
        "browser recovered the exact desktop message committed by the gateway");
      await checkCommittedDraft(observer, nativeRoom, "1", "桌面草稿", "browser restored the desktop draft");
      const legacy = await conversations(observer, { limit: 1 });
      require(legacy.items.length === 1 && legacy.items[0].conversationId === room && legacy.next === room,
        "default browser pagination changed its order or cursor");
      const pinnedCursor = await checkPinnedOrder(observer, nativeRoom, room, true);
      require(await observer.session.submit({ type: "list_conversations", limit: 1, after: pinnedCursor }) === 1 &&
        await observer.session.submit({ type: "list_conversations", limit: 1, pinnedFirst: true, after: legacy.next }) === 1,
        "browser accepted a cursor for the wrong ordering");
      const otherPin = await readSettings(peer, nativeRoom, "2");
      require(otherPin.version === "0" && otherPin.pinned === false && otherPin.draft === "",
        "desktop pin or draft reached another account");

      await observer.submit({ type: "update_conversation_settings", conversationId: nativeRoom,
        requestId: "1", expectedVersion: "1", pinned: false });
      const { settings } = await observer.take("conversation_settings", event =>
        event.requestId === "1" && event.conversationId === nativeRoom);
      require(settings.version === "2" && settings.pinned === false && settings.draft === "桌面草稿",
        "browser unpin did not preserve the desktop draft");
      await observer.take("ready");
      await checkPinnedOrder(observer, room, nativeRoom, false);
      await saveDraft(observer, nativeRoom, "2", "2", browserDraft);
      await send(observer, nativeRoom, "browser_for_desktop", "2");
      observer.session.close();
      observer = await start(receiver, nativeRoom);
      await checkPinnedOrder(observer, room, nativeRoom, false);
      await checkCommittedDraft(observer, nativeRoom, "3", browserDraft, "browser reopened with the updated draft");
      checks.push("desktop device replay", "pinned conversation paging");
    }

    const revoked = await fetch("/fixture/revoke", { method: "POST", redirect: "error" });
    require(revoked.status === 204, "fixture revoke request failed");
    await observer.take("authorization_pending");
    await waitFor(() => observer.causes.includes("revoked"), "WSS revocation did not invalidate credentials");
    require(await observer.session.submit({ type: "list_messages", conversationId: room, limit: 16 }) === 3,
      "revoked session could read local messages");
    require(await observer.session.submit({ type: "list_conversations", limit: 1, pinnedFirst: true }) === 3,
      "revoked session could read the pinned directory");
    require(await observer.session.submit({ type: "get_conversation_settings",
      conversationId: nativeRoom ?? room, requestId: "4" }) === 3, "revoked session could read settings");
    require(await observer.session.submit({ type: "list_cached_friends", requestId: "after-revoke",
      collection: "friends", limit: 10 }) === 3, "revoked session could read cached friends");
    const denied = await fetch("/api/v1/browser/gateway-grant", { method: "POST", redirect: "error",
      headers: { Authorization: "Bearer " + receiver.bearer } });
    require(denied.status === 401, "revoked bearer obtained a browser grant");
    return checks;
  } finally {
    observer?.session.close();
    peer?.session.close();
  }
}
