export function expose(openSession, invokeSession, closeSession, provideCredential, rejectCredential) {
  const events = new Map();
  window.newimH5 = {
    open(account, origin = location.origin) {
      const rows = [];
      const id = openSession(origin, account, (handle, type, json) => {
        rows.push({ handle, type, event: JSON.parse(json) });
      });
      events.set(id, rows);
      return id;
    },
    invoke(id, method, args) {
      return new Promise(resolve => invokeSession(id, method, JSON.stringify(args), resolve));
    },
    next(id, type) {
      const rows = events.get(id) ?? [];
      const index = rows.findIndex(row => row.type === type);
      if (index === -1) return null;
      const [row] = rows.splice(index, 1);
      if (row.handle !== id || row.event.type !== type) throw new Error("Event envelope differs from the callback");
      return row.event;
    },
    count(id) { return (events.get(id) ?? []).length; },
    types(id) { return (events.get(id) ?? []).map(row => row.type); },
    close: closeSession,
    provide: provideCredential,
    reject: rejectCredential,
  };
}
