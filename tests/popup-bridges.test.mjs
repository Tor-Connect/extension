import assert from "node:assert/strict";
import test from "node:test";
import { loadSourceSlice } from "./helpers/load-source-slice.mjs";

const popupBridgeLogic = await loadSourceSlice(
  new URL("../extension/popup.js", import.meta.url),
  "const BRIDGE_TRANSPORT_TYPES =",
  "\nfunction rememberManualBridgeAttempt(line)"
);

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
