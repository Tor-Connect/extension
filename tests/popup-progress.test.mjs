import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";

const popupSource = await readFile(new URL("../extension/popup.js", import.meta.url), "utf8");
const pollingStart = popupSource.indexOf("async function recoverRouteStatus(");
const pollingEnd = popupSource.indexOf("\nasync function connectWithSavedPreferences()", pollingStart);
assert.notEqual(pollingStart, -1, "recoverRouteStatus must exist in popup.js");
assert.notEqual(pollingEnd, -1, "connectWithSavedPreferences must follow the polling functions");

function createPollingHarness({ responses, initialState = "starting" }) {
  const timers = [];
  let nextTimerId = 0;
  let context;
  const renderResult = (result) => {
    context.currentResult = result;
    if (["starting", "connected"].includes(result.state)) context.pollForProgress();
  };
  context = {
    currentResult: { state: initialState },
    pollTimer: undefined,
    siteCheckFailoverInProgress: false,
    siteCheckFailoverStatusGeneration: 1,
    send: async () => responses.shift(),
    renderResult,
    setTimeout(callback, delay) {
      const timer = { id: ++nextTimerId, callback, delay, cancelled: false };
      timers.push(timer);
      return timer.id;
    },
    clearTimeout(id) {
      const timer = timers.find((candidate) => candidate.id === id);
      if (timer) timer.cancelled = true;
    }
  };
  vm.createContext(context);
  vm.runInContext(popupSource.slice(pollingStart, pollingEnd), context);

  return {
    context,
    timers,
    async runNextTimer() {
      const timer = timers.find((candidate) => !candidate.cancelled && !candidate.ran);
      assert.ok(timer, "expected a progress poll to be scheduled");
      timer.ran = true;
      await timer.callback();
    }
  };
}

test("keeps polling through missing replies before and after a starting reply", async () => {
  const harness = createPollingHarness({
    responses: [
      undefined,
      { state: "starting" },
      undefined,
      { state: "connected" }
    ]
  });
  const { context } = harness;

  context.pollForProgress();
  await harness.runNextTimer();
  assert.equal(context.currentResult.state, "starting");
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 1);

  await harness.runNextTimer();
  assert.equal(context.currentResult.state, "starting");
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 1);

  await harness.runNextTimer();
  assert.equal(context.currentResult.state, "starting");
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 1);

  await harness.runNextTimer();
  assert.equal(context.currentResult.state, "connected");
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 1);
});

test("continues recovery through disconnected and unavailable status until connected", async () => {
  const harness = createPollingHarness({
    initialState: "connected",
    responses: [
      undefined,
      { state: "disconnected" },
      undefined,
      { state: "connected" }
    ]
  });
  const { context } = harness;
  const deadline = Date.now() + 60_000;

  await context.recoverRouteStatus(context.siteCheckFailoverStatusGeneration, deadline);
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 1);

  await harness.runNextTimer();
  assert.equal(context.currentResult.state, "disconnected");
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 1);

  await harness.runNextTimer();
  assert.equal(context.currentResult.state, "disconnected");
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 1);

  await harness.runNextTimer();
  assert.equal(context.currentResult.state, "connected");
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 1);
});

test("ignores an in-flight status reply after failover generation changes", async () => {
  let resolveStatus;
  const harness = createPollingHarness({ responses: [] });
  harness.context.send = () => new Promise((resolve) => { resolveStatus = resolve; });
  harness.context.pollForProgress();

  const runningPoll = harness.runNextTimer();
  await Promise.resolve();
  harness.context.siteCheckFailoverStatusGeneration += 1;
  resolveStatus({ state: "connected" });
  await runningPoll;

  assert.equal(harness.context.currentResult.state, "starting");
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 0);
});

test("stops progress polling after a state-bearing terminal failure", async () => {
  const harness = createPollingHarness({ responses: [{ state: "failed" }] });

  harness.context.pollForProgress();
  await harness.runNextTimer();

  assert.equal(harness.context.currentResult.state, "failed");
  assert.equal(harness.timers.filter((timer) => !timer.cancelled && !timer.ran).length, 0);
});
