// offline: relay
import assert from "node:assert/strict";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import {
  fixture, unpack,
} from "./telemetry-fixture.mjs";

test("an empty Grafana HTTP 204 succeeds and an HTTP 503 emits a failure diagnostic", async t => {
  let status = 204;
  let signalFailure;
  const failureLogged = new Promise(resolve => { signalFailure = resolve; });
  const failures = [];
  const { relay, requests } = await fixture(t, {
    receive: () => new Response(null, { status }),
    handleStructuredLogs(log) {
      if (log.message.includes("relay_telemetry_export_failed")) {
        failures.push(log.message);
        signalFailure(true);
      }
    },
  });
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal(requests.length, 1);
  status = 503;
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal(requests.length, 2);
  assert.equal(await Promise.race([failureLogged, delay(5_000, false, { ref: false })]), true);
  assert.equal(failures.length, 1);
});

test("OTLP rejection counts and oversized responses emit only a fixed diagnostic", async t => {
  const collectorDetails = "collector details must stay private";
  let collectorResponse = () => Response.json({ partialSuccess: { rejectedLogRecords: "0", errorMessage: collectorDetails } });
  const failures = [];
  const { relay } = await fixture(t, {
    receive: () => collectorResponse(),
    handleStructuredLogs(log) {
      if (log.message.includes("relay_telemetry_export_failed")) failures.push(log.message);
    },
  });
  const worker = await relay.getWorker();
  const run = async () => assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  await run();
  for (const rejectedLogRecords of [1, "1"]) {
    collectorResponse = () => Response.json({ partialSuccess: { rejectedLogRecords, errorMessage: collectorDetails } });
    await run();
  }
  collectorResponse = () => Response.json({ extra: collectorDetails.repeat(512) });
  await run();
  for (let retry = 0; failures.length < 3 && retry < 50; retry++) await delay(20);
  assert.deepEqual(failures, Array(3).fill(JSON.stringify({ event: "relay_telemetry_export_failed" })));
});

test("a collector that never responds cannot hold the scheduled cleanup open", async t => {
  let release;
  const held = new Promise(resolve => { release = resolve; });
  const { relay, requests } = await fixture(t, { receive: () => held });
  try {
    const worker = await relay.getWorker();
    const result = await Promise.race([
      worker.scheduled({ cron: "* * * * *" }),
      delay(7_000, null, { ref: false }),
    ]);
    assert.equal(result?.outcome, "ok");
    assert.equal(requests.length, 1);
  } finally {
    release(Response.json({}));
  }
});

test("an explicit self-hosted QA deployment emits bounded public measurements without request data", async t => {
  const origin = "https://qa-relay.example.test";
  const { relay, requests } = await fixture(t, {
    bindings: { RELAY_CHANNEL: "self-hosted", RELAY_ORIGIN: origin, RELAY_RP_ID: new URL(origin).hostname,
      RELAY_REGISTRATION: "invitation", RELAY_OTLP_ENVIRONMENT: "test" },
  });
  const intoMinute = Date.now() % 60_000;
  if (intoMinute > 58_000) await delay(60_010 - intoMinute);
  const privateInput = "sensitive-synthetic-value";
  const headers = { Authorization: "Bearer " + privateInput, Cookie: "private-session=" + privateInput,
    "CF-Connecting-IP": "192.0.2.25", "X-Environment": "production" };
  const url = origin + "/v1/capabilities?private=" + privateInput;
  for (let count = 0; count < 3; count++) assert.equal((await relay.dispatchFetch(url, { headers })).status, 200);
  for (let retry = 0; requests.length === 0 && retry < 100; retry++) await delay(20);
  await delay(100);
  assert.equal(requests.length, 1);
  const [request] = requests;
  const { resource, record, fields } = unpack(request);
  assert.equal(resource["deployment.environment.name"], "test");
  assert.equal(record.body.stringValue, "relay.capabilities");
  assert.equal(fields["http.response.status_code"], "200");
  assert.deepEqual(Object.keys(fields).sort(), ["duration_ms", "event.outcome", "http.response.status_code", "relay.revision"]);
  assert.equal(request.headers["x-real-ip"], undefined);
  assert.equal(request.headers["cf-connecting-ip"], undefined);
  assert.doesNotMatch(JSON.stringify(request), /sensitive-synthetic-value|192\.0\.2\.25|private-session|qa-relay\.example\.test|production/);
});
