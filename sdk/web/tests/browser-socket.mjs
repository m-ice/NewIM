export async function connectDebugger(url) {
  const socket = new WebSocket(url);
  const calls = new Map();
  let nextId = 0;
  socket.addEventListener("message", ({ data }) => {
    const { id, result, error, message } = JSON.parse(data);
    const call = calls.get(id);
    if (!call) return;
    calls.delete(id);
    if (error) call.reject(new Error(message ?? error.message ?? error));
    else call.resolve(result);
  });
  socket.addEventListener("close", () => {
    for (const call of calls.values()) call.reject(new Error("Browser debugging connection closed"));
    calls.clear();
  });
  await new Promise((resolve, reject) => {
    socket.addEventListener("open", resolve, { once: true });
    socket.addEventListener("error", reject, { once: true });
  });
  return {
    request(method, params = {}) {
      return new Promise((resolve, reject) => {
        const id = ++nextId;
        try {
          socket.send(JSON.stringify({ id, method, params }));
          calls.set(id, { resolve, reject });
        } catch (error) {
          reject(error);
        }
      });
    },
    close: () => socket.close(),
  };
}
