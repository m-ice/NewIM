export async function openWebDriver(port, sessionPath) {
  const base = "http://127.0.0.1:" + port + sessionPath;
  async function request(method, path, payload) {
    const response = await fetch(base + path, {
      method,
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
      signal: AbortSignal.timeout(45_000),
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
      await send("POST", "/url", { url: origin + "/webdriver" });
      const ready = await send("POST", "/execute/sync", {
        args: [],
        script: 'return document.documentElement.dataset.newimStorageReady === "true";',
      });
      if (!ready) throw new Error("WebDriver storage test page did not load");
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
