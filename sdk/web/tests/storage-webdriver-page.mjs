import * as storage from "./storage-page.mjs";

document.addEventListener("newim-storage-call", event => {
  const marker = event.target;
  Promise.resolve().then(() => {
    const [method, parameters] = JSON.parse(marker.dataset.command);
    if (!Object.hasOwn(storage, method)) throw new Error("Unknown storage test method");
    return storage[method](...parameters);
  }).then(value => JSON.stringify({ value }))
    .catch(error => JSON.stringify({ error: String(error) }))
    .then(result => { marker.dataset.result = result; });
});
document.documentElement.dataset.newimStorageReady = "true";
