import assert from "node:assert/strict";
import test from "node:test";
import { loadSourceSlice } from "./helpers/load-source-slice.mjs";

const bridgeValidation = await loadSourceSlice(
  new URL("../extension/settings.js", import.meta.url),
  "const KNOWN_TRANSPORTS =",
  "\nfunction bridgeNumberForLine(line, index)"
);
const bridgeParser = await loadSourceSlice(
  new URL("../extension/settings.js", import.meta.url),
  "function parseBridgeLine(line)",
  "\nfunction bridgeSuccessIdentity(line)",
  {
    KNOWN_TRANSPORTS: new Set(["obfs4", "webtunnel", "snowflake", "meek_lite"]),
    VANILLA_ADDRESS_RE: /^[0-9.]+:[0-9]{1,5}$/i,
    URL
  }
);

test("settings accept supported bridge formats and reject invalid vanilla ports", () => {
  const validObfs4 = `obfs4 192.0.2.10:443 ${"a".repeat(40)} cert=abc`;
  assert.equal(bridgeValidation.isBridgeLineValid(validObfs4), true);
  assert.equal(bridgeValidation.isBridgeLineValid(`Bridge ${validObfs4}`), true);
  assert.equal(bridgeValidation.isBridgeLineValid("192.0.2.10:1"), true);
  assert.equal(bridgeValidation.isBridgeLineValid("[2001:db8::1]:65535"), true);
  assert.equal(bridgeValidation.isBridgeLineValid("192.0.2.10:0"), false);
  assert.equal(bridgeValidation.isBridgeLineValid("192.0.2.10:65536"), false);
  assert.equal(bridgeValidation.isBridgeLineValid("bridge.example:443"), false);
  assert.equal(bridgeValidation.isBridgeLineValid("obfs4 192.0.2.10:443 bad;token"), false);
});

test("settings parse vanilla and transport bridge details", () => {
  assert.deepEqual(
    { ...bridgeParser.parseBridgeLine("192.0.2.10:443") },
    { transport: "none", address: "192.0.2.10:443", fingerprint: "", iat: undefined, webtunnelHost: null }
  );
  const webtunnel = bridgeParser.parseBridgeLine(
    "Bridge webtunnel 192.0.2.20:443 fingerprint url=https://bridge.example/path iat-mode=0"
  );
  assert.equal(webtunnel.transport, "webtunnel");
  assert.equal(webtunnel.address, "192.0.2.20:443");
  assert.equal(webtunnel.fingerprint, "fingerprint");
  assert.equal(webtunnel.iat, "0");
  assert.equal(webtunnel.webtunnelHost, "bridge.example");
});
