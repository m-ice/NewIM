import assert from "node:assert/strict";
import test from "node:test";
import { request, TransportError } from "../src/transport.mjs";

test("conversation settings methods are scoped to their HTTPS endpoint", async t => {
  const origin = "https://example.invalid";
  const path = "/api/v1/conversations/room_123/settings";
  const calls = [];
  const originalLocation = Object.getOwnPropertyDescriptor(globalThis, "location");
  Object.defineProperty(globalThis, "location", { value: { origin }, configurable: true });
  t.after(() => {
    if (originalLocation) Object.defineProperty(globalThis, "location", originalLocation);
    else delete globalThis.location;
  });
  t.mock.method(globalThis, "fetch", async (url, options) => {
    calls.push({ url, options });
    return new Response("{}");
  });
  const signal = new AbortController().signal;
  const bearer = "test";
  await request({ method: "GET", path, body: "" }, bearer, signal);
  await request({ method: "PATCH", path, body: '{"draft":""}' }, bearer, signal);
  await request({ method: "POST", path: "/api/v1/sync/messages", body: "{}" }, bearer, signal);
  assert.ok(calls.every(({ url, options }) =>
    url.origin === origin && options.mode === "same-origin" && options.redirect === "error" &&
    options.signal === signal && options.headers.Authorization === "Bearer test"));
  assert.deepEqual(calls.map(({ options }) => [options.method, options.body]),
    [["GET", undefined], ["PATCH", '{"draft":""}'], ["POST", "{}"]]);
  assert.equal(calls[0].options.headers["Content-Type"], undefined);
  assert.equal(calls[1].options.headers["Content-Type"], "application/json");

  for (const effect of [
    { method: "GET", path, body: "{}" },
    { method: "POST", path, body: "{}" },
    { method: "PATCH", path, body: { draft: "" } },
    { method: "PUT", path, body: "{}" },
    { method: "GET", path: "/api/v1/sync/messages", body: "" },
    { method: "PATCH", path: "/api/v1/sync/messages", body: "{}" },
    { method: "PATCH", path: path + "?version=1", body: "{}" },
  ]) {
    await assert.rejects(request(effect, bearer, signal), TransportError, `${effect.method} ${effect.path}`);
  }
  assert.equal(calls.length, 3);
});
