import { setTimeout as delay } from "node:timers/promises";

async function waitForStoragePage(request, url) {
  // Navigation can return before the fixture module installs its handler.
  const deadline = performance.now() + 12_000;
  const probe = { args: [], script: `
return {
  url: location.href,
  readyState: document.readyState,
  marker: document.documentElement?.dataset.newimStorageReady ?? null,
};
` };
  let page = null;
  while (performance.now() < deadline) {
    const remaining = Math.max(1, Math.ceil(deadline - performance.now()));
    try {
      page = await request("POST", "/execute/sync", probe, remaining);
    } catch (error) {
      if (error.name !== "TimeoutError") throw error;
      break;
    }
    if (page?.url === url && page.marker === "true") return;
    if (page?.url !== url && page?.url !== "about:blank") {
      throw new Error(`WebDriver storage test page opened an unexpected URL: expected ${url}; received ${JSON.stringify(page)}`);
    }
    const timeLeft = deadline - performance.now();
    if (timeLeft > 0) await delay(Math.min(25, timeLeft));
  }
  throw new Error(`WebDriver storage test page did not load: expected ${url}; last probe ${JSON.stringify(page)}`);
}

export async function openWebDriver(port, sessionPath) {
  const base = "http://127.0.0.1:" + port + sessionPath;
  async function request(method, path, payload, timeout = 45_000) {
    const response = await fetch(base + path, {
      method,
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
      signal: AbortSignal.timeout(timeout),
    });
    const { value } = await response.json();
    if (!response.ok) throw new Error("WebDriver " + method + " " + path + ": " + (value.message || value.error));
    return value;
  }

  const initialTab = await request("GET", "/window");
  let queued = Promise.resolve();
  let nextId = 0;
  function inTab(handle, action) {
    const command = queued.then(async () => {
      await request("POST", "/window", { handle });
      return action();
    });
    queued = command.catch(() => {});
    return command;
  }

  return {
    async openPage(origin) {
      const { handle } = await inTab(initialTab, () => request("POST", "/window/new", { type: "tab" }));
      const send = (method, path, payload) => inTab(handle, () => request(method, path, payload));
      const url = origin + "/webdriver";
      await inTab(handle, async () => {
        await request("POST", "/url", { url });
        await waitForStoragePage(request, url);
      });
      return {
        close: () => send("DELETE", "/window"),
        async call(method, ...parameters) {
          const id = "newim-storage-call-" + ++nextId;
          // Start the page promises before waiting so transactions in two tabs can overlap.
          await send("POST", "/execute/sync", { args: [id, method, parameters], script: `
const [id, method, parameters] = arguments;
const marker = document.createElement("meta");
marker.id = id;
marker.dataset.command = JSON.stringify([method, parameters]);
document.head.append(marker);
marker.dispatchEvent(new Event("newim-storage-call", { bubbles: true }));
` });
          const result = await send("POST", "/execute/async", { args: [id], script: `
const [id, done] = arguments;
const marker = document.getElementById(id);
function finish() {
  if (marker.dataset.result === undefined) return;
  observer.disconnect();
  const result = JSON.parse(marker.dataset.result);
  marker.remove();
  done(result);
}
const observer = new MutationObserver(finish);
observer.observe(marker, { attributes: true, attributeFilter: ["data-result"] });
finish();
` });
          if (result.error) throw new Error(result.error);
          return result.value;
        },
      };
    },
  };
}
