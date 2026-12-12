import { connectDebugger } from "./browser-socket.mjs";

export async function openFirefox(port, { acceptInsecureCerts = false } = {}) {
  const { request, close } = await connectDebugger("ws://127.0.0.1:" + port + "/session");
  try {
    await request("session.new", { capabilities: { alwaysMatch: { acceptInsecureCerts } } });
  } catch (error) {
    close();
    throw error;
  }
  return {
    async openPage(origin) {
      const { context } = await request("browsingContext.create", { type: "tab" });
      await request("browsingContext.navigate", { context, url: origin, wait: "complete" });
      return {
        evaluate: async expression => {
          const reply = await request("script.evaluate", {
            target: { context }, awaitPromise: true,
            expression: "Promise.resolve(" + expression + ").then(value => JSON.stringify([value]))",
          });
          if (reply.type === "exception") throw new Error(reply.exceptionDetails.text);
          return JSON.parse(reply.result.value)[0];
        },
        setOffline: offline => request("emulation.setNetworkConditions", {
          contexts: [context],
          networkConditions: offline ? { type: "offline" } : null,
        }),
        close: () => request("browsingContext.close", { context }),
      };
    },
    close,
  };
}
