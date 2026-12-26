const HOST_NAME = "org.torconnect.torchrome";
const PROXY_PORT = 9050;
// The minimum helper version required for the extension's native behavior.
// Keep this aligned with the helper version so older helpers surface an update.
const MIN_HELPER_VERSION = "1.20.8";

function isHelperOutdated(result) {
  const v = result?.helperVersion;
  // No helperVersion means a pre-versioning helper — treat it as outdated.
  if (!v) return true;
  const parse = (s) => s.split(".").map(Number);
  const [ma, mi, pa] = parse(v);
  const [mb, mib, pb] = parse(MIN_HELPER_VERSION);
  if (ma !== mb) return ma < mb;
  if (mi !== mib) return mi < mib;
  return pa < pb;
}
let nativePort;
let pending = new Map();
let nextId = 1;
let lastLoggedStatus;
let actionUpdateQueue = Promise.resolve();
let connectivityGeneration = 0;
let connectivityCheckConnectionId;
let connectivityCheckState = "";
let connectivityCheckPromise;
let connectivitySiteResults = [];
let connectivityCheckAttempt = 0;
let connectivityCheckNextAt = 0;
let connectivityCheckCompletedAt = 0;
let actionSiteCheckState = "";
let actionRetryingAfterSiteFailure = false;
const CONNECTIVITY_CHECK_RETRY_DELAY_MS = 30_000;
const DEFAULT_SITE_CHECK_INTERVAL_MINUTES = 5;
let connectivityCheckRecheckIntervalMs = DEFAULT_SITE_CHECK_INTERVAL_MINUTES * 60_000;
const BRIDGE_SUCCESS_HISTORY_KEY = "torConnectBridgeSuccessHistory";
const BRIDGE_SUCCESS_HISTORY_LIMIT = 30;
const FOLLOW_X_PROMPT_CONNECTION_COUNT_KEY = "torConnectFollowXVerifiedConnectionCount";
const FOLLOW_X_PROMPT_LAST_CONNECTION_KEY = "torConnectFollowXLastVerifiedConnection";
let bridgeSuccessWriteQueue = Promise.resolve();
let followXConnectionCountWriteQueue = Promise.resolve();
let bridgeAttemptStorageQueue = Promise.resolve();
let bridgeConnectionAttemptSequence = 0;
let bridgeAttemptRevision = 0;
let activeBridgeConnectionAttemptId;
let activeBridgeConnectionAttemptLoaded = false;

function bridgeOutcomeIdentity(result) {
  const transport = String(result?.bridgeTransport || "").trim().toLowerCase();
  const address = String(result?.bridgeAddress || "").trim().toLowerCase();
  const fingerprintValue = String(result?.bridgeFingerprint || "").trim().toLowerCase();
  const fingerprint = /^[a-f\d]{40}$/.test(fingerprintValue) ? fingerprintValue : "";
  return transport && address ? JSON.stringify([transport, address, fingerprint]) : "";
}

function appendBridgeOutcome(result, id, success) {
  const identity = bridgeOutcomeIdentity(result);
  if (!identity || !id) return Promise.resolve(false);
  bridgeSuccessWriteQueue = bridgeSuccessWriteQueue.catch(() => {}).then(() => new Promise((resolve) => {
    chrome.storage.local.get(BRIDGE_SUCCESS_HISTORY_KEY, (stored) => {
      if (chrome.runtime.lastError) { resolve(false); return; }
      const history = { ...(stored?.[BRIDGE_SUCCESS_HISTORY_KEY] || {}) };
      const entry = { ...(history[identity] || {}) };
      const outcomes = Array.isArray(entry.outcomes) ? entry.outcomes : [];
      const existingIndex = outcomes.findIndex((outcome) => outcome.id === id);
      if (existingIndex >= 0) {
        if (!success || outcomes[existingIndex].success === true) { resolve(true); return; }
        history[identity] = {
          outcomes: outcomes.map((outcome, index) => index === existingIndex
            ? { ...outcome, success: true } : outcome)
        };
        chrome.storage.local.set({ [BRIDGE_SUCCESS_HISTORY_KEY]: history }, () => resolve(!chrome.runtime.lastError));
        return;
      }
      history[identity] = {
        outcomes: [...outcomes, { id, success: Boolean(success) }].slice(-BRIDGE_SUCCESS_HISTORY_LIMIT)
      };
      chrome.storage.local.set({ [BRIDGE_SUCCESS_HISTORY_KEY]: history }, () => resolve(!chrome.runtime.lastError));
    });
  }));
  return bridgeSuccessWriteQueue;
}

function beginBridgeConnectionAttempt() {
  const id = `${Date.now()}-${++bridgeConnectionAttemptSequence}`;
  bridgeAttemptRevision += 1;
  activeBridgeConnectionAttemptId = id;
  activeBridgeConnectionAttemptLoaded = true;
  bridgeAttemptStorageQueue = bridgeAttemptStorageQueue.then(() => new Promise((resolve) => {
    chrome.storage.local.set({ torConnectActiveBridgeConnectionAttempt: id }, resolve);
  }));
  return bridgeAttemptStorageQueue.then(() => id);
}

async function loadActiveBridgeConnectionAttempt() {
  if (activeBridgeConnectionAttemptLoaded) return activeBridgeConnectionAttemptId;
  await bridgeAttemptStorageQueue;
  if (activeBridgeConnectionAttemptLoaded) return activeBridgeConnectionAttemptId;
  const revision = bridgeAttemptRevision;
  return new Promise((resolve) => {
    chrome.storage.local.get("torConnectActiveBridgeConnectionAttempt", (stored) => {
      if (!chrome.runtime.lastError && !activeBridgeConnectionAttemptLoaded
          && bridgeAttemptRevision === revision) {
        activeBridgeConnectionAttemptId = stored?.torConnectActiveBridgeConnectionAttempt || undefined;
        activeBridgeConnectionAttemptLoaded = true;
      }
      resolve(activeBridgeConnectionAttemptId);
    });
  });
}

function clearBridgeConnectionAttempt(id) {
  const clearAnyAttempt = arguments.length === 0;
  if (!clearAnyAttempt && (!id || activeBridgeConnectionAttemptId && activeBridgeConnectionAttemptId !== id)) {
    return Promise.resolve(false);
  }
  bridgeAttemptRevision += 1;
  if (clearAnyAttempt || activeBridgeConnectionAttemptId === id) {
    activeBridgeConnectionAttemptId = undefined;
    activeBridgeConnectionAttemptLoaded = true;
  }
  bridgeAttemptStorageQueue = bridgeAttemptStorageQueue.then(() => new Promise((resolve) => {
    if (clearAnyAttempt) {
      chrome.storage.local.remove("torConnectActiveBridgeConnectionAttempt", () => resolve(!chrome.runtime.lastError));
      return;
    }
    chrome.storage.local.get("torConnectActiveBridgeConnectionAttempt", (stored) => {
      if (chrome.runtime.lastError || stored?.torConnectActiveBridgeConnectionAttempt !== id) {
        resolve(false);
        return;
      }
      chrome.storage.local.remove("torConnectActiveBridgeConnectionAttempt", () => resolve(!chrome.runtime.lastError));
    });
  }));
  return bridgeAttemptStorageQueue;
}

async function recordBridgeFailureIfReported(result, id) {
  if (!id || activeBridgeConnectionAttemptId !== id || result?.state === "connected") return;
  const currentIndex = Number(result?.currentBridgeIndex) || 0;
  const bridgeFailed = result?.bridgeActivity === "failed" || result?.bridgeActivity === "closed";
  const connectionFailed = result?.state === "failed";
  if (!bridgeFailed && !connectionFailed) return;
  const outcomeId = `${id}:${currentIndex || "bridge"}`;
  const recorded = await appendBridgeOutcome(result, outcomeId, false);
  if (connectionFailed && recorded) await clearBridgeConnectionAttempt(id);
}

function updateSiteCheckInterval(value) {
  const minutes = Number(value);
  const normalizedMinutes = Number.isInteger(minutes) && minutes >= 1 && minutes <= 60
    ? minutes : DEFAULT_SITE_CHECK_INTERVAL_MINUTES;
  const nextInterval = normalizedMinutes * 60_000;
  if (nextInterval === connectivityCheckRecheckIntervalMs) return;
  connectivityCheckRecheckIntervalMs = nextInterval;
  if (connectivityCheckState === "passed" && connectivityCheckCompletedAt) {
    connectivityCheckNextAt = connectivityCheckCompletedAt + nextInterval;
  }
}

function resetConnectivityCheck() {
  connectivityGeneration += 1;
  connectivityCheckConnectionId = undefined;
  connectivityCheckState = "";
  connectivityCheckPromise = undefined;
  connectivitySiteResults = [];
  connectivityCheckAttempt += 1;
  connectivityCheckNextAt = 0;
  connectivityCheckCompletedAt = 0;
}

function trackConnectivityConnection(result) {
  if (!result?.ok || result.state !== "connected") {
    resetConnectivityCheck();
    return connectivityGeneration;
  }

  const connectionId = result.connectedAt || "connected";
  const currentStartedAt = Number(connectivityCheckConnectionId);
  const incomingStartedAt = Number(connectionId);
  if (Number.isFinite(currentStartedAt) && Number.isFinite(incomingStartedAt) && incomingStartedAt < currentStartedAt) {
    return connectivityGeneration;
  }
  if (connectivityCheckConnectionId !== connectionId) {
    connectivityGeneration += 1;
    connectivityCheckConnectionId = connectionId;
    connectivityCheckState = "";
    connectivityCheckPromise = undefined;
    connectivitySiteResults = [];
    connectivityCheckAttempt += 1;
    connectivityCheckNextAt = 0;
    connectivityCheckCompletedAt = 0;
  }
  return connectivityGeneration;
}

const CONNECTIVITY_SITES = [
  { site: "torproject.org", url: "https://www.torproject.org/" },
  { site: "tor-connect.github.io", url: "https://tor-connect.github.io/" }
];

async function checkSiteReachability({ site, url }) {
  const controller = new AbortController();
  const startedAt = Date.now();
  const timeout = setTimeout(() => controller.abort(), 8000);
  try {
    const response = await fetch(url, {
      method: "GET",
      mode: "no-cors",
      cache: "no-store",
      credentials: "omit",
      referrerPolicy: "no-referrer",
      signal: controller.signal
    });
    // With no-cors the response is opaque (status is always 0, ok is always false).
    // A resolved fetch — without throwing — means the server responded, which is
    // sufficient to confirm reachability. Firefox does not relax CORS for service
    // workers even with host_permissions, so no-cors is required to avoid a CORS
    // error being thrown for sites like torproject.org that omit CORS headers.
    try { await response.body?.cancel(); } catch { /* ignore */ }
    return { site, state: "passed", latencyMs: Date.now() - startedAt };
  } catch {
    return { site, state: "failed", latencyMs: null };
  } finally {
    clearTimeout(timeout);
  }
}

async function checkSitesReachability() {
  return Promise.all(CONNECTIVITY_SITES.map(checkSiteReachability));
}

function recordFollowXVerifiedConnection(connectionId) {
  if (!connectionId || connectionId === "connected") return Promise.resolve(false);
  followXConnectionCountWriteQueue = followXConnectionCountWriteQueue.catch(() => {}).then(() => new Promise((resolve) => {
    chrome.storage.local.get([FOLLOW_X_PROMPT_CONNECTION_COUNT_KEY, FOLLOW_X_PROMPT_LAST_CONNECTION_KEY], (stored) => {
      if (chrome.runtime.lastError) { resolve(false); return; }
      if (stored?.[FOLLOW_X_PROMPT_LAST_CONNECTION_KEY] === connectionId) { resolve(true); return; }
      const currentCount = Number(stored?.[FOLLOW_X_PROMPT_CONNECTION_COUNT_KEY]);
      const nextCount = (Number.isSafeInteger(currentCount) && currentCount > 0 ? currentCount : 0) + 1;
      chrome.storage.local.set({
        [FOLLOW_X_PROMPT_CONNECTION_COUNT_KEY]: nextCount,
        [FOLLOW_X_PROMPT_LAST_CONNECTION_KEY]: connectionId
      }, () => resolve(!chrome.runtime.lastError));
    });
  }));
  return followXConnectionCountWriteQueue;
}

function checkConnectivityAfterConnect(result, generation, { force = false } = {}) {
  if (generation !== connectivityGeneration || !result?.ok || result.state !== "connected") return;
  if (result.bridgeActivity === "trying") return;

  const connectionId = result.connectedAt || "connected";
  if (connectivityCheckConnectionId !== connectionId) return;
  if (connectivityCheckPromise) return connectivityCheckPromise;
  if (!force && Date.now() < connectivityCheckNextAt) return;
  connectivityCheckConnectionId = connectionId;
  const bridgeConnectionAttemptId = activeBridgeConnectionAttemptId;
  const attempt = ++connectivityCheckAttempt;
  connectivityCheckState = "pending";
  connectivityCheckPromise = checkSitesReachability().then(async (siteResults) => {
    if (connectivityCheckConnectionId === connectionId && connectivityCheckAttempt === attempt) {
      connectivitySiteResults = siteResults;
      connectivityCheckState = siteResults.every((site) => site.state === "passed") ? "passed" : "failed";
      const failedCount = siteResults.filter((site) => site.state === "failed").length;
      actionSiteCheckState = failedCount >= siteResults.length ? "failed" : failedCount ? "limited" : "passed";
      actionRetryingAfterSiteFailure = false;
      connectivityCheckCompletedAt = Date.now();
      connectivityCheckNextAt = connectivityCheckCompletedAt + (connectivityCheckState === "passed"
        ? connectivityCheckRecheckIntervalMs
        : CONNECTIVITY_CHECK_RETRY_DELAY_MS);
      connectivityCheckPromise = undefined;
      const connectionVerified = siteResults.every((site) => site.state === "passed");
      if (connectionVerified && result.connectedAt) await recordFollowXVerifiedConnection(String(connectionId));
      if (result.connectedAt) {
        const recorded = await appendBridgeOutcome(result, `connected:${connectionId}`, connectionVerified);
        if (recorded && bridgeConnectionAttemptId) await clearBridgeConnectionAttempt(bridgeConnectionAttemptId);
      }
      if (generation !== connectivityGeneration || connectivityCheckConnectionId !== connectionId
          || connectivityCheckAttempt !== attempt) return;
      await setActionConnected(true);
    }
  });
  return connectivityCheckPromise;
}

function addConnectivityCheck(result, { checkHelperVersion = false } = {}) {
  if (result?.ok && result.state === "connected") {
    const connectionId = result.connectedAt || "connected";
    const hasCurrentCheck = connectivityCheckConnectionId === connectionId;
    const checkIsPending = hasCurrentCheck && Boolean(connectivityCheckPromise);
    result.connectivityCheck = hasCurrentCheck && !checkIsPending
      ? connectivityCheckState || "pending"
      : "pending";
    result.connectivityCheckCompletedAt = hasCurrentCheck && !checkIsPending
      ? connectivityCheckCompletedAt
      : 0;
    result.siteChecks = hasCurrentCheck && !checkIsPending && connectivitySiteResults.length
      ? connectivitySiteResults
      : CONNECTIVITY_SITES.map(({ site }) => ({ site, state: "pending", latencyMs: null }));
    result.connectivityCheckNextAt = connectivityCheckNextAt;
  }
  if (checkHelperVersion && result?.state && isHelperOutdated(result)) result.helperOutdated = true;
  return result;
}

async function applyProxyForConnectedResult(result, generation, { forceCheck = false } = {}) {
  let proxyApplied;
  try {
    proxyApplied = await setTorProxy();
  } catch (error) {
    if (generation === connectivityGeneration) await setActionConnected(false);
    throw error;
  }

  if (!proxyApplied) {
    if (generation === connectivityGeneration) await setActionConnected(false);
    return {
      ...result,
      ok: false,
      state: "failed",
      error: "Firefox did not apply Tor's proxy settings. Another extension may control the proxy settings."
    };
  }
  if (generation !== connectivityGeneration) return result;

  await setActionConnected(true, result.bridgeActivity === "trying");
  if (forceCheck) {
    connectivityCheckState = "";
    connectivitySiteResults = [];
    connectivityCheckNextAt = 0;
    connectivityCheckCompletedAt = 0;
  }
  if (generation === connectivityGeneration) {
    const check = checkConnectivityAfterConnect(result, generation, { force: forceCheck });
    if (forceCheck) await check;
  }
  return result;
}

function logHelperResult(command, result) {
  const entry = {
    command,
    state: result?.state,
    message: result?.message,
    error: result?.error,
    helperVersion: result?.helperVersion,
    bridgeCount: result?.bridgeCount,
    builtCircuitCount: result?.builtCircuitCount,
    controlMonitorState: result?.controlMonitorState,
    controlMonitorError: result?.controlMonitorError,
    controlSnapshotCount: result?.controlSnapshotCount,
    currentBridgeIndex: result?.currentBridgeIndex,
    bridgeTransport: result?.bridgeTransport,
    hasBridgeAddress: Boolean(result?.bridgeAddress),
    hasBridgeFingerprint: Boolean(result?.bridgeFingerprint),
    hasBridgeCountryCode: Boolean(result?.bridgeCountryCode),
    bridgeActivity: result?.bridgeActivity,
    hasExitRelayIp: Boolean(result?.exitRelayIp),
    hasExitRelayCountryCode: Boolean(result?.exitRelayCountryCode),
    exitRelayDebug: result?.exitRelayDebug,
    diagnostics: Array.isArray(result?.diagnostics) ? result.diagnostics : []
  };
  const signature = JSON.stringify({
    ...entry,
    diagnostics: entry.diagnostics.map((line) => line.replace(/\bPID\s+\d+\b/g, "PID [pid]"))
  });
  if (signature === lastLoggedStatus) return;
  lastLoggedStatus = signature;
  console.info("[Tor extension] helper status", entry);
}

let nativePortError; // set synchronously by onDisconnect before pending map is populated

function connectHost() {
  if (nativePort) return nativePort;
  nativePortError = undefined;
  nativePort = chrome.runtime.connectNative(HOST_NAME);
  nativePort.onMessage.addListener((message) => {
    if (!message || typeof message.id !== "number") return;
    if (message.id === 0) {
      logHelperResult("heartbeat", message);
      const connected = message.ok && message.state === "connected";
      const generation = trackConnectivityConnection(message);
      if (connected) {
        applyProxyForConnectedResult(message, generation).catch(() => {});
      } else {
        checkConnectivityAfterConnect(message, generation);
        setActionConnected(false).catch(() => {});
      }
      return;
    }
    const resolve = pending.get(message.id);
    if (resolve) {
      pending.delete(message.id);
      resolve(message);
    }
  });
  nativePort.onDisconnect.addListener(() => {
    const hostError = chrome.runtime.lastError?.message;
    const errorMessage = hostError
      ? `Native helper unavailable: ${hostError}. Check its installation and restart your browser.`
      : "Native helper disconnected. Check its installation and restart your browser.";
    console.warn("[Tor extension] native helper disconnected", errorMessage);
    nativePortError = errorMessage;
    nativePort = undefined;
    resetConnectivityCheck();
    setActionConnected(false).catch(() => {});
    chrome.alarms.clear("nativeHeartbeat");
    for (const resolve of pending.values()) resolve({ ok: false, error: errorMessage });
    pending.clear();
    // Keep an already configured proxy on helper failure so Chrome fails closed
    // instead of silently sending requests directly.
  });
  chrome.alarms.create("nativeHeartbeat", { periodInMinutes: 0.5 });
  return nativePort;
}

function request(command, fields = {}, timeoutMs = 15000) {
  return new Promise((resolve, reject) => {
    let port;
    try { port = connectHost(); } catch (error) { reject(error); return; }
    // If the host disconnected synchronously (e.g. "forbidden"), nativePortError is
    // already set but the id hasn't been added to pending yet — detect it here.
    if (nativePortError) {
      resolve({ ok: false, error: nativePortError });
      return;
    }
    const id = nextId++;
    pending.set(id, resolve);
    port.postMessage({ id, command, ...fields });
    setTimeout(() => {
      if (!pending.has(id)) return;
      pending.delete(id);
      resolve({ ok: false, error: nativePortError || "The helper did not respond in time." });
    }, timeoutMs);
  });
}

async function clearProxy() {
  if (globalThis.TOR_CONNECT_FIREFOX) {
    await browser.proxy.settings.clear({});
    return;
  }
  await chrome.proxy.settings.clear({ scope: "regular" });
}

async function setActionConnected(connected, reconnecting = false) {
  const retainCheckState = connected || actionRetryingAfterSiteFailure;
  const variant = retainCheckState && actionSiteCheckState === "failed" ? "site-failed"
    : retainCheckState && actionSiteCheckState === "limited" ? "site-limited"
      : reconnecting ? "reconnecting" : connected ? "connected-pearl" : "disconnected";
  const title = reconnecting ? "Reconnecting to Tor" : connected ? "Connected to Tor" : "Tor connection";
  const update = actionUpdateQueue.then(async () => {
    await chrome.action.setIcon({
      path: {
        16: `icons/${variant}-16.png`,
        32: `icons/${variant}-32.png`,
        48: `icons/${variant}-48.png`
      }
    });
    await chrome.action.setTitle({ title });
  });
  actionUpdateQueue = update.catch(() => {});
  return update;
}

// Start with the disconnected icon until a fresh helper status confirms Tor is connected.
setActionConnected(false).catch(() => {});

async function setTorProxy() {
  if (globalThis.TOR_CONNECT_FIREFOX) {
    return browser.proxy.settings.set({
      value: {
        proxyType: "manual",
        socks: `127.0.0.1:${PROXY_PORT}`,
        socksVersion: 5,
        proxyDNS: true
      }
    });
  }
  await chrome.proxy.settings.set({
    value: {
      mode: "fixed_servers",
      rules: { singleProxy: { scheme: "socks5", host: "127.0.0.1", port: PROXY_PORT } }
    },
    scope: "regular"
  });
  return true;
}

chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  (async () => {
    if (!message || typeof message.type !== "string") throw new Error("Invalid request.");
    if (message.type === "status") {
      const attemptId = await loadActiveBridgeConnectionAttempt();
      const result = await request("status");
      logHelperResult("status", result);
      await recordBridgeFailureIfReported(result, attemptId);
      const connected = result.ok && result.state === "connected";
      const generation = trackConnectivityConnection(result);
      if (connected) {
        const appliedResult = await applyProxyForConnectedResult(result, generation);
        sendResponse(addConnectivityCheck(appliedResult, { checkHelperVersion: true }));
        return;
      } else {
        checkConnectivityAfterConnect(result, generation);
      }
      await setActionConnected(false);
      sendResponse(addConnectivityCheck(result, { checkHelperVersion: true }));
      return;
    }
    if (message.type === "retestSites") {
      const result = await request("status");
      const generation = trackConnectivityConnection(result);
      if (result.ok && result.state === "connected") {
        const appliedResult = await applyProxyForConnectedResult(result, generation, { forceCheck: true });
        sendResponse(addConnectivityCheck(appliedResult, { checkHelperVersion: true }));
        return;
      }
      await setActionConnected(false);
      sendResponse(addConnectivityCheck(result, { checkHelperVersion: true }));
      return;
    }
    if (message.type === "pingBridges") {
      const result = await request("ping", { bridges: message.bridges }, 45000);
      sendResponse(result);
      return;
    }
    if (message.type === "bridgeCountries") {
      const result = await request("countries", { bridges: message.bridges });
      sendResponse(result);
      return;
    }
    if (message.type === "connect") {
      const attemptId = await beginBridgeConnectionAttempt();
      if (!actionRetryingAfterSiteFailure) actionSiteCheckState = "";
      const result = await request("start", {
        mode: message.mode,
        bridges: message.bridges,
        bridgeIndices: message.bridgeIndices,
        selectedBridgeIndex: message.selectedBridgeIndex,
        recoveryBridges: message.recoveryBridges,
        recoveryIndices: message.recoveryIndices,
        exitCountry: message.exitCountry || ""
      });
      logHelperResult("start", result);
      await recordBridgeFailureIfReported(result, attemptId);
      const connected = result.ok && result.state === "connected";
      const generation = trackConnectivityConnection(result);
      if (connected) {
        const appliedResult = await applyProxyForConnectedResult(result, generation);
        sendResponse(addConnectivityCheck(appliedResult));
        return;
      } else {
        checkConnectivityAfterConnect(result, generation);
      }
      await setActionConnected(false);
      sendResponse(addConnectivityCheck(result));
      return;
    }
    if (message.type === "disconnect" || message.type === "stopTorForRouteChange") {
      if (message.type === "disconnect") {
        resetConnectivityCheck();
        actionSiteCheckState = "";
        actionRetryingAfterSiteFailure = false;
        await clearBridgeConnectionAttempt();
        await clearProxy();
      } else {
        actionRetryingAfterSiteFailure = ["failed", "limited"].includes(actionSiteCheckState);
      }
      await setActionConnected(false);
      const result = await request("stop");
      logHelperResult("stop", result);
      sendResponse(result);
      return;
    }
    throw new Error("Unsupported request.");
  })().catch((error) => sendResponse({ ok: false, error: error.message || "Request failed." }));
  return true;
});

// On every background script start (re-enable, install, service worker restart):
// clear the proxy unless the user has enabled the kill switch, which intentionally
// keeps the proxy alive so traffic is blocked rather than leaking direct.
chrome.storage.local.get("torConnectionPreferences", (stored) => {
  if (chrome.runtime.lastError) return;
  const preferences = stored?.torConnectionPreferences || {};
  updateSiteCheckInterval(preferences.siteCheckIntervalMinutes);
  const killSwitch = preferences.killSwitch === true;
  if (!killSwitch) clearProxy().catch(() => {});
});

chrome.storage.onChanged.addListener((changes, areaName) => {
  if (areaName !== "local" || !changes.torConnectionPreferences) return;
  updateSiteCheckInterval(changes.torConnectionPreferences.newValue?.siteCheckIntervalMinutes);
});

// Clear any leftover extension setting on first install. On browser restart,
// retain an existing Tor proxy so requests fail instead of going direct until reconnect.
chrome.runtime.onInstalled.addListener(() => {
  clearProxy().catch(() => {});
  setActionConnected(false).catch(() => {});
});
chrome.runtime.onStartup.addListener(() => setActionConnected(false).catch(() => {}));
chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === "nativeHeartbeat" && nativePort) {
    nativePort.postMessage({ id: 0, command: "status" });
  }
});
