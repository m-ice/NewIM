import assert from "node:assert/strict";
import test from "node:test";
import { openWebDriver } from "./webdriver.mjs";

const origin = "http://127.0.0.1:3100";
const url = origin + "/webdriver";
const session = "/session/test";
const ready = { url, marker: "true" };

function pages(t, ...snapshots) {
  let probes = 0;
  t.mock.method(globalThis, "fetch", async (address, { method, body }) => {
    const path = new URL(address).pathname.slice(session.length);
    const payload = body === undefined ? undefined : JSON.parse(body);
    if (path === "/window" && method === "GET") return Response.json({ value: "initial" });
    if (path === "/window") return Response.json({ value: null });
    if (path === "/window/new") return Response.json({ value: { handle: "storage" } });
    if (path === "/url") {
      assert.deepEqual(payload, { url });
      return Response.json({ value: null });
    }
    assert.equal(path, "/execute/sync");
    const page = snapshots[Math.min(probes++, snapshots.length - 1)];
    const document = { readyState: page.readyState ?? "complete", documentElement: {
      dataset: { newimStorageReady: page.marker },
    } };
    const value = new Function("location", "document", payload.script)({ href: page.url }, document);
    return Response.json({ value });
  });
  return async () => {
    const webdriver = await openWebDriver(4444, session);
    await webdriver.openPage(origin);
    return probes;
  };
}

test("accepts a ready storage module on the expected page", async t => {
  const open = pages(t, ready);
  assert.equal(await open(), 1);
});

test("waits through navigation and delayed storage module initialization", async t => {
  const open = pages(t, { url: "about:blank", marker: "true" }, { url, readyState: "loading" }, ready);
  assert.equal(await open(), 3);
});

test("rejects a different page even when it has the ready marker", async t => {
  const open = pages(t, { url: origin + "/error", marker: "true" }, ready);
  await assert.rejects(open(), /unexpected URL: .*webdriver; received .*\/error/);
});

test("times out with page diagnostics if the module marker is never true", { timeout: 5_000 }, async t => {
  const open = pages(t, { url, marker: "false" });
  await assert.rejects(open(), /storage test page did not load: .*webdriver; last probe .*"readyState":"complete","marker":"false"/);
});
