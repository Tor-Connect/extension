import assert from "node:assert/strict";
import test from "node:test";
import { loadSourceSlice } from "./helpers/load-source-slice.mjs";

const connectivityStateLogic = await loadSourceSlice(
  new URL("../extension/background.js", import.meta.url),
  "let connectivityGeneration = 0;",
  "\nconst CONNECTIVITY_SITES = ["
);

test("connectivity tracking ignores stale connections and resets on disconnect", () => {
  const track = connectivityStateLogic.trackConnectivityConnection;
  assert.equal(track({ ok: true, state: "connected", connectedAt: 1000 }), 1);
  assert.equal(track({ ok: true, state: "connected", connectedAt: 1000 }), 1);
  assert.equal(track({ ok: true, state: "connected", connectedAt: 999 }), 1);
  assert.equal(track({ ok: true, state: "connected", connectedAt: 1001 }), 2);
  assert.equal(track({ ok: true, state: "disconnected" }), 3);
  assert.equal(track({ ok: true, state: "connected", connectedAt: 1002 }), 4);
});
