import assert from "node:assert/strict";
import test from "node:test";
import { loadSourceSlice } from "./helpers/load-source-slice.mjs";

const settingsIntervalLogic = await loadSourceSlice(
  new URL("../extension/settings.js", import.meta.url),
  "function normalizeSiteCheckInterval(value)",
  "\nfunction send(type, extra = {})"
);
const popupIntervalLogic = await loadSourceSlice(
  new URL("../extension/popup.js", import.meta.url),
  "function normalizeSiteCheckIntervalMinutes(value)",
  "\n// Exit-country centers"
);

test("settings and popup clamp site-check intervals to the same range", () => {
  for (const normalize of [
    settingsIntervalLogic.normalizeSiteCheckInterval,
    popupIntervalLogic.normalizeSiteCheckIntervalMinutes
  ]) {
    assert.equal(normalize(1), 1);
    assert.equal(normalize("60"), 60);
    assert.equal(normalize(0), 5);
    assert.equal(normalize(61), 5);
    assert.equal(normalize(1.5), 5);
    assert.equal(normalize("invalid"), 5);
  }
});
