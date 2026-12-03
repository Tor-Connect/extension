import assert from "node:assert/strict";
import test from "node:test";
import { loadSourceSlice } from "./helpers/load-source-slice.mjs";

const backgroundVersionLogic = await loadSourceSlice(
  new URL("../extension/background.js", import.meta.url),
  "const MIN_HELPER_VERSION =",
  "\nlet nativePort"
);
const setupVersionLogic = await loadSourceSlice(
  new URL("../extension/setup.js", import.meta.url),
  "const SETUP_MIN_HELPER_VERSION =",
  "\nconst macInstallerDownloadUrl"
);

test("background helper gate treats old and unversioned helpers as outdated", () => {
  assert.equal(backgroundVersionLogic.isHelperOutdated({}), true);
  assert.equal(backgroundVersionLogic.isHelperOutdated({ helperVersion: "1.20.7" }), true);
  assert.equal(backgroundVersionLogic.isHelperOutdated({ helperVersion: "1.20.8" }), false);
  assert.equal(backgroundVersionLogic.isHelperOutdated({ helperVersion: "1.21.0" }), false);
  assert.equal(backgroundVersionLogic.isHelperOutdated({ helperVersion: "2.0.0" }), false);
});

test("setup update gate accepts the minimum and newer helper versions", () => {
  assert.equal(setupVersionLogic.setupVersionOk(undefined), false);
  assert.equal(setupVersionLogic.setupVersionOk("1.20.7"), false);
  assert.equal(setupVersionLogic.setupVersionOk("1.20.8"), true);
  assert.equal(setupVersionLogic.setupVersionOk("1.21.0"), true);
  assert.equal(setupVersionLogic.setupVersionOk("2.0.0"), true);
});
