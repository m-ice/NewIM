import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { openPage } from "./chromium.mjs";

const [debugPort, origin] = process.argv.slice(2);
const fixture = JSON.parse(readFileSync(0, "utf8"));
const tab = await openPage(debugPort, origin);
try {
  const checks = await tab.evaluate(
    "import('/gateway-page.mjs').then(module => module.run(" + JSON.stringify(fixture) + "))",
  );
  const expected = ["open timeout", "account proof", "live delivery", "same session recovery", "persisted replay", "revocation",
    "friend cache restart", "conversation settings"];
  if (fixture.gatewayRestart) expected.push("gateway process replacement");
  if (fixture.nativeRoom) expected.push("desktop device replay", "pinned conversation paging");
  assert.deepEqual(checks, expected);
  for (const label of checks) console.log("PASS browser gateway " + label);
} finally {
  tab.close();
}
