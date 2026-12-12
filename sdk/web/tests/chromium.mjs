import { setTimeout as delay } from "node:timers/promises";
import { connectDebugger } from "./browser-socket.mjs";

export async function openPage(debugPort, origin) {
  const debug = "http://127.0.0.1:" + debugPort;
  const response = await fetch(debug + "/json/new?about:blank", { method: "PUT" });
  if (!response.ok) throw new Error("Could not create a Chromium tab");
  const { webSocketDebuggerUrl } = await response.json();
  const { request, close } = await connectDebugger(webSocketDebuggerUrl);
  const evaluate = async expression => {
    const reply = await request("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true });
    if (reply.exceptionDetails) {
      const { exception, text } = reply.exceptionDetails;
      throw new Error(exception?.description ?? text);
    }
    return reply.result.value;
  };
  try {
    const navigation = await request("Page.navigate", { url: origin });
    if (navigation.errorText) throw new Error(navigation.errorText);
    let ready = false;
    for (let tries = 0; tries < 100 && !ready; tries++) {
      try {
        ready = await evaluate("location.origin === " + JSON.stringify(origin) +
          " && document.readyState === 'complete'");
      } catch {
        // Navigation may replace the previous execution context.
      }
      if (!ready) await delay(20);
    }
    if (!ready) throw new Error("Chromium test page did not load");
    return { request, evaluate, close };
  } catch (error) {
    close();
    throw error;
  }
}
