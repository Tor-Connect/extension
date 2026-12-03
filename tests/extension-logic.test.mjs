import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";

async function loadSlice(relativePath, startMarker, endMarker, globals = {}) {
  const source = await readFile(new URL(relativePath, import.meta.url), "utf8");
  const start = source.indexOf(startMarker);
  const end = source.indexOf(endMarker, start);
  assert.notEqual(start, -1, `missing source marker: ${startMarker}`);
  assert.notEqual(end, -1, `missing source marker: ${endMarker}`);
  const context = vm.createContext(globals);
  vm.runInContext(source.slice(start, end), context);
  return context;
}

const settingsBridgeLogic = await loadSlice(
  "../extension/settings.js",
  "const KNOWN_TRANSPORTS =",
  "\nfunction bridgeNumberForLine(line, index)"
);
const settingsBridgeParser = await loadSlice(
  "../extension/settings.js",
  "function parseBridgeLine(line)",
  "\nfunction bridgeSuccessIdentity(line)",
  {
    KNOWN_TRANSPORTS: new Set(["obfs4", "webtunnel", "snowflake", "meek_lite"]),
    VANILLA_ADDRESS_RE: /^[0-9.]+:[0-9]{1,5}$/i,
    URL
  }
);
const popupBridgeLogic = await loadSlice(
  "../extension/popup.js",
  "const BRIDGE_TRANSPORT_TYPES =",
  "\nfunction rememberManualBridgeAttempt(line)"
);
const backgroundVersionLogic = await loadSlice(
  "../extension/background.js",
  "const MIN_HELPER_VERSION =",
  "\nlet nativePort"
);
const setupVersionLogic = await loadSlice(
  "../extension/setup.js",
  "const SETUP_MIN_HELPER_VERSION =",
  "\nconst macInstallerDownloadUrl"
);
const settingsIntervalLogic = await loadSlice(
  "../extension/settings.js",
  "function normalizeSiteCheckInterval(value)",
  "\nfunction send(type, extra = {})"
);
const popupIntervalLogic = await loadSlice(
  "../extension/popup.js",
  "function normalizeSiteCheckIntervalMinutes(value)",
  "\n// Exit-country centers"
);
const connectivityStateLogic = await loadSlice(
  "../extension/background.js",
  "let connectivityGeneration = 0;",
  "\nconst CONNECTIVITY_SITES = ["
);

test("settings accept supported bridge formats and reject invalid vanilla ports", () => {
  const validObfs4 = `obfs4 192.0.2.10:443 ${"a".repeat(40)} cert=abc`;
  assert.equal(settingsBridgeLogic.isBridgeLineValid(validObfs4), true);
  assert.equal(settingsBridgeLogic.isBridgeLineValid(`Bridge ${validObfs4}`), true);
  assert.equal(settingsBridgeLogic.isBridgeLineValid("192.0.2.10:1"), true);
  assert.equal(settingsBridgeLogic.isBridgeLineValid("[2001:db8::1]:65535"), true);
  assert.equal(settingsBridgeLogic.isBridgeLineValid("192.0.2.10:0"), false);
  assert.equal(settingsBridgeLogic.isBridgeLineValid("192.0.2.10:65536"), false);
  assert.equal(settingsBridgeLogic.isBridgeLineValid("bridge.example:443"), false);
  assert.equal(settingsBridgeLogic.isBridgeLineValid("obfs4 192.0.2.10:443 bad;token"), false);
});

test("settings parse vanilla and transport bridge details", () => {
  assert.deepEqual(
    { ...settingsBridgeParser.parseBridgeLine("192.0.2.10:443") },
    { transport: "none", address: "192.0.2.10:443", fingerprint: "", iat: undefined, webtunnelHost: null }
  );
  const webtunnel = settingsBridgeParser.parseBridgeLine(
    "Bridge webtunnel 192.0.2.20:443 fingerprint url=https://bridge.example/path iat-mode=0"
  );
  assert.equal(webtunnel.transport, "webtunnel");
  assert.equal(webtunnel.address, "192.0.2.20:443");
  assert.equal(webtunnel.fingerprint, "fingerprint");
  assert.equal(webtunnel.iat, "0");
  assert.equal(webtunnel.webtunnelHost, "bridge.example");
});

test("popup bridge identity normalizes addresses and validates fingerprints", () => {
  const fingerprint = "abcdef0123456789abcdef0123456789abcdef01";
  const line = `Bridge obfs4 192.0.2.30:443 ${fingerprint} cert=abc`;

  assert.equal(popupBridgeLogic.isPopupBridgeLineValid(line), true);
  assert.equal(popupBridgeLogic.isPopupBridgeLineValid("192.0.2.30:65536"), false);
  assert.equal(popupBridgeLogic.bridgeAddress(line), "192.0.2.30:443");
  assert.equal(popupBridgeLogic.bridgeFingerprint(line), fingerprint);
  assert.equal(popupBridgeLogic.bridgeFingerprint("obfs4 192.0.2.30:443 short cert=abc"), "");
  assert.equal(popupBridgeLogic.bridgeIdentity(line), `obfs4|192.0.2.30:443|${fingerprint} cert=abc`);
});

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

test("connectivity tracking ignores stale connections and resets on disconnect", () => {
  const track = connectivityStateLogic.trackConnectivityConnection;
  assert.equal(track({ ok: true, state: "connected", connectedAt: 1000 }), 1);
  assert.equal(track({ ok: true, state: "connected", connectedAt: 1000 }), 1);
  assert.equal(track({ ok: true, state: "connected", connectedAt: 999 }), 1);
  assert.equal(track({ ok: true, state: "connected", connectedAt: 1001 }), 2);
  assert.equal(track({ ok: true, state: "disconnected" }), 3);
  assert.equal(track({ ok: true, state: "connected", connectedAt: 1002 }), 4);
});
