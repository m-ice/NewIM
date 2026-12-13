const route = new URL(".", import.meta.url);
const delay = milliseconds => new Promise(resolve => setTimeout(resolve, milliseconds));

class CheckFailure extends Error {}

function require(condition, label) {
  if (!condition) throw new CheckFailure(label);
}

async function waitFor(poll, label) {
  const deadline = performance.now() + 18_000;
  while (performance.now() < deadline) {
    const value = await poll();
    if (value) return value;
    await delay(35);
  }
  throw new CheckFailure("timed out waiting for " + label);
}

async function take(api, handle, type) {
  return waitFor(() => {
    const event = api.next(handle, type);
    if (event) return event;
    for (const failure of ["adapter_error", "store_error", "friend_failed"]) {
      require(!api.next(handle, failure), failure + " before " + type);
    }
    return null;
  }, type);
}

async function invoke(api, handle, method, args = {}) {
  require(await api.invoke(handle, method, args) === "", "command failed: " + method);
}

function provide(api, handle, request, credential) {
  const expires = String(credential.expiresAtMs);
  require(api.provide(handle, request, credential.bearer, expires), "credential was not accepted");
  require(!api.provide(handle, request, credential.bearer, expires), "credential request was reused");
}

async function ready(api, handle, room, credential, wrongCredential) {
  await invoke(api, handle, "selectConversation", { conversationId: room });
  let request = await take(api, handle, "credential_required");
  require(request.account === credential.account, "credential request used the wrong account");
  require(!api.provide(handle, request.request, credential.bearer, "0"), "expired credential was accepted");
  if (wrongCredential) {
    provide(api, handle, request.request, wrongCredential);
    const retry = await take(api, handle, "credential_required");
    require(retry.cause === "rejected" && retry.account === credential.account &&
      retry.request !== request.request, "the gateway did not reject another account's credential");
    request = retry;
  }
  provide(api, handle, request.request, credential);
  await take(api, handle, "ready");
}

async function send(api, handle, room, id, sequence) {
  await invoke(api, handle, "send", { frame: JSON.stringify({
    protocolVersion: 1,
    kind: "send",
    body: { clientMsgId: id, conversationId: room, version: 1, type: "text", payload: { text: "H5 check" } },
  }) });
  const ack = await take(api, handle, "send_ack");
  require(ack.clientMsgId === id && ack.conversationSeq === String(sequence) &&
    typeof ack.serverMsgId === "string" && ack.serverMsgId.length > 0, "incorrect persisted send acknowledgement");
}

async function history(api, handle, room, ids) {
  await waitFor(async () => {
    await invoke(api, handle, "listMessages", { conversationId: room, limit: 16 });
    const { items } = await take(api, handle, "messages");
    return items.length === ids.length && items.every((item, index) =>
      item.clientMsgId === ids[index] && item.conversationSeq === String(index + 1));
  }, "ordered committed message history");
}

async function friend(api, handle, requestId, request) {
  await invoke(api, handle, "friendRequest", { requestId, request });
  const event = await take(api, handle, "friend_result");
  require(event.requestId === requestId && event.operation === request.operation, "friend reply used the wrong request");
  return event.result;
}

async function syncFriends(api, handle) {
  for (let index = 0; index < 16; index++) {
    const requestId = "safari_sync_" + index;
    await invoke(api, handle, "syncFriends", { requestId, limit: 1 });
    const progress = await take(api, handle, "friends_synced");
    require(progress.requestId === requestId, "friend sync used the wrong request");
    if (!progress.hasMore) {
      require(typeof progress.revision === "string" && /^\d+$/.test(progress.revision), "invalid friend checkpoint");
      return progress.revision;
    }
  }
  throw new CheckFailure("friend sync exceeded the fixture page bound");
}

async function cachedFriends(api, handle, collection) {
  const requestId = "safari_cache_" + collection;
  await invoke(api, handle, "listCachedFriends", { requestId, collection, limit: 1 });
  const result = await take(api, handle, "cached_friends");
  require(result.requestId === requestId && result.collection === collection, "unexpected friend cache page");
  return result;
}

function hasFriend(page, account, remark) {
  return page.items.length === 1 && page.items[0].profile.userId === account && page.items[0].remark === remark;
}

async function establishFriendship(main, receive, peer, transmit, sender, receiver) {
  const requestId = "uni_safari_application";
  const applied = await friend(peer, transmit, "apply", { operation: "apply", requestId, peerId: receiver.account });
  require(applied.application?.state === "pending", "friend application did not commit");
  const incomingRevision = await syncFriends(main, receive);
  const incoming = await cachedFriends(main, receive, "incoming");
  require(incoming.revision === incomingRevision && incoming.items.length === 1 &&
    incoming.items[0].requestId === requestId &&
    incoming.items[0].applicantId === sender.account, "the committed friend application was not visible");
  const accepted = await friend(main, receive, "accept", {
    operation: "respond", applicantId: sender.account, requestId, decision: "accept",
  });
  require(accepted.application?.state === "accepted", "friend approval did not commit");
  await friend(main, receive, "remark", { operation: "remark", peerId: sender.account, remark: "H5 Safari" });
  const revision = await syncFriends(main, receive);
  const peerView = await friend(peer, transmit, "list", { operation: "list", limit: 1 });
  require(peerView.page.items.length === 1 && peerView.page.items[0].remark === "", "private friend remark leaked");
  return revision;
}

async function request(path, options) {
  const response = await fetch(path, {
    cache: "no-store", redirect: "error", signal: AbortSignal.timeout(18_000), ...options,
  });
  require(response.ok, "fixture request failed with HTTP " + response.status);
  return response;
}

async function run(report) {
  require(report.secure && route.origin === location.origin, "compiled host is outside the trusted origin");
  const bootstrap = await request(new URL("bootstrap", route));
  const { room, sender, receiver, gatewayRestart } = await bootstrap.json();
  require(typeof room === "string" && sender?.account && receiver?.account &&
    sender.account !== receiver.account && gatewayRestart === true, "invalid fixture setup");

  const main = await waitFor(() => window.newimH5, "compiled H5 host");
  const iframe = document.createElement("iframe");
  const peerURL = new URL(location.href);
  peerURL.searchParams.set("newim-safari-peer", "1");
  iframe.src = peerURL.href;
  iframe.title = "NewIM H5 test peer";
  document.body.append(iframe);
  let receive;
  let transmit;
  let peer;
  try {
    peer = await waitFor(() => iframe.contentWindow?.newimH5, "second compiled H5 host");
    const old = main.open(receiver.account);
    const stale = await take(main, old, "credential_required");
    const oldCallbacks = main.count(old);
    receive = main.open(receiver.account);
    require(!main.provide(old, stale.request, receiver.bearer, String(receiver.expiresAtMs)) &&
      !main.reject(old, stale.request) && !main.close(old), "retired credential handle remained active");
    require(await main.invoke(old, "resume", {}) === "closed", "retired session still accepted commands");
    await ready(main, receive, room, receiver, sender);
    transmit = peer.open(sender.account);
    await ready(peer, transmit, room, sender);
    report.checks.push("account proof");
    require(main.count(old) === oldCallbacks, "retired session received a callback");
    report.checks.push("stale credentials");

    const ids = ["safari_live", "safari_reply", "safari_before_restart_1", "safari_before_restart_2"];
    await send(peer, transmit, room, ids[0], 1);
    await take(main, receive, "messages_changed");
    await history(main, receive, room, ids.slice(0, 1));
    await send(main, receive, room, ids[1], 2);
    await history(peer, transmit, room, ids.slice(0, 2));
    await send(peer, transmit, room, ids[2], 3);
    await send(peer, transmit, room, ids[3], 4);
    await history(main, receive, room, ids);
    report.checks.push("live delivery");

    const revision = await establishFriendship(main, receive, peer, transmit, sender, receiver);
    const peerRemark = "申请方的备注";
    await friend(peer, transmit, "peer_remark", { operation: "remark", peerId: receiver.account, remark: peerRemark });
    const peerRevision = await syncFriends(peer, transmit);
    while (main.next(receive, "ready")) { /* Wait for READY from the new gateway. */ }
    while (peer.next(transmit, "ready")) { /* Wait for READY from the new gateway. */ }
    const restart = await request("/fixture/restart-gateway", { method: "POST" });
    require(restart.status === 204, "gateway replacement did not finish");
    await take(main, receive, "ready");
    await take(peer, transmit, "ready");
    ids.push("browser_gateway_gap");
    await history(main, receive, room, ids);
    ids.push("safari_after_restart");
    await send(peer, transmit, room, ids.at(-1), 6);
    await history(main, receive, room, ids);
    report.checks.push("gateway recovery");

    require(main.close(receive), "receiver could not close");
    ids.push("safari_while_closed");
    await send(peer, transmit, room, ids.at(-1), 7);
    require(peer.close(transmit), "sender could not close");
    transmit = null;
    receive = main.open(receiver.account);
    await ready(main, receive, room, receiver);
    await history(main, receive, room, ids);
    const restored = await cachedFriends(main, receive, "friends");
    require(restored.revision === revision && hasFriend(restored, sender.account, "H5 Safari"),
      "the committed friend page did not survive reopening");
    const removal = { operation: "remove", peerId: sender.account };
    const removed = await friend(main, receive, "remove", removal);
    const retry = await friend(main, receive, "retry_remove", removal);
    require(removed.removed === true && retry.removed === false, "friend removal was not idempotent");
    const removalRevision = await syncFriends(main, receive);
    const afterRemoval = await cachedFriends(main, receive, "friends");
    require(BigInt(removalRevision) === BigInt(revision) + 1n &&
      afterRemoval.revision === removalRevision && afterRemoval.items.length === 0, "the friend removal did not replay");

    transmit = peer.open(sender.account);
    await ready(peer, transmit, room, sender);
    const reopened = await cachedFriends(peer, transmit, "friends");
    require(reopened.revision === peerRevision && hasFriend(reopened, receiver.account, peerRemark),
      "the sender's friend record did not survive reopening");
    const { page } = await friend(peer, transmit, "after_removal", { operation: "list", limit: 1 });
    require(page.latestRevision === peerRevision && hasFriend(page, receiver.account, peerRemark),
      "one-sided removal changed the sender's friend record");
    require(await syncFriends(peer, transmit) === peerRevision, "one-sided removal advanced the sender's revision");
    const retained = await cachedFriends(peer, transmit, "friends");
    require(retained.revision === peerRevision && hasFriend(retained, receiver.account, peerRemark),
      "the sender's cached friend record changed after sync");
    report.checks.push("persisted reopen");

    await invoke(main, receive, "logout");
    require(await main.invoke(receive, "resume", {}) === "closed" &&
      await main.invoke(receive, "listCachedFriends", {}) === "closed", "logged-out session still accepted commands");
    report.checks.push("logout");
  } finally {
    if (receive) main.close(receive);
    if (transmit) peer.close(transmit);
    iframe.remove();
  }
}

if (window.parent === window && !new URL(location.href).searchParams.has("newim-safari-peer")) {
  const report = { secure: isSecureContext, origin: location.origin, agent: navigator.userAgent, checks: [], error: "" };
  const status = document.createElement("output");
  status.textContent = "NewIM H5 Safari checks in progress";
  document.body.append(status);
  try {
    await run(report);
  } catch (error) {
    report.error = error instanceof CheckFailure ? error.message : "unexpected H5 browser error";
  }
  status.textContent = report.error || "NewIM H5 Safari checks passed";
  await request(new URL("result", route), {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(report),
  });
}
