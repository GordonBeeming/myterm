import assert from "node:assert/strict";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";
import { migrate } from "./migrations.mjs";

const endpoint = "https://otlp-gateway-fixture.aws-mock-1.grafana.net/otlp/v1/logs";
const authorization = "Basic " + Buffer.from("123456:synthetic-write-token").toString("base64");
const betaOrigin = "https://myterm-relay-beta.gordonbeeming.dev";

async function fixture(t, { bindings = {}, receive = () => Response.json({}), migrations = true,
  handleStructuredLogs } = {}) {
  const requests = [];
  const relay = new Miniflare(convertV4MiniflareOptions({
    modules: true,
    scriptPath: "dist/index.js",
    compatibilityDate: "2026-11-27",
    compatibilityFlags: ["nodejs_compat"],
    handleStructuredLogs,
    d1Databases: { ACCOUNT_DB: "telemetry-test-db" },
    r2Buckets: { SECURITY_CONTROL: "telemetry-test-control" },
    durableObjects: { ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true } },
    ratelimits: {
      RELAY_CAPABILITIES_TELEMETRY_RATE: { namespace_id: "1005", simple: { limit: 1, period: 60 } },
    },
    bindings: {
      RELAY_CHANNEL: "beta",
      RELAY_ORIGIN: betaOrigin,
      RELAY_RP_ID: new URL(betaOrigin).hostname,
      RELAY_REGISTRATION: "public",
      RELAY_REVISION: "0123456789012345678901234567890123456789",
      RELAY_OTLP_LOGS_ENDPOINT: endpoint,
      RELAY_OTLP_AUTHORIZATION: authorization,
      ...bindings,
    },
    async outboundService(request) {
      requests.push({ url: request.url, method: request.method, headers: Object.fromEntries(request.headers),
        body: await request.text() });
      return receive(request);
    },
  }));
  t.after(() => relay.dispose());
  if (migrations) {
    await migrate(relay);
  } else {
    const db = await relay.getD1Database("ACCOUNT_DB");
    await db.prepare("CREATE TABLE relay_restore_control (singleton INTEGER PRIMARY KEY, generation TEXT)").run();
  }
  return { relay, requests };
}

function unpack(request) {
  const envelope = JSON.parse(request.body);
  assert.deepEqual(Object.keys(envelope), ["resourceLogs"]);
  assert.equal(envelope.resourceLogs.length, 1);
  const [group] = envelope.resourceLogs;
  assert.equal(group.scopeLogs.length, 1);
  assert.equal(group.scopeLogs[0].logRecords.length, 1);
  const [record] = group.scopeLogs[0].logRecords;
  assert.match(record.timeUnixNano, /^\d{19}$/);
  return {
    resource: Object.fromEntries(group.resource.attributes.map(({ key, value }) => [key, value.stringValue])),
    record,
    fields: Object.fromEntries(record.attributes.map(({ key, value }) => [key, Object.values(value)[0]])),
  };
}

test("scheduled cleanup exports one bounded OTLP log with the hosted QA resource identity", async t => {
  const { relay, requests } = await fixture(t);
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal(requests.length, 1);
  const [request] = requests;
  assert.equal(request.url, endpoint);
  assert.equal(request.method, "POST");
  assert.equal(request.headers.authorization, authorization);
  assert.equal(request.headers["content-type"], "application/json");
  assert.ok(Buffer.byteLength(request.body) < 2048);
  const { resource, record, fields } = unpack(request);
  assert.deepEqual(resource, { "service.name": "myterm-relay", "deployment.environment.name": "staging" });
  assert.equal(record.body.stringValue, "relay.cleanup");
  assert.equal(fields["event.outcome"], "success");
  assert.match(fields["duration_ms"], /^\d{1,7}$/);
});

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

test("a cleanup failure keeps its scheduled outcome and exports a fixed production error", async t => {
  const origin = "https://myterm-relay.gordonbeeming.dev";
  const { relay, requests } = await fixture(t, {
    migrations: false,
    bindings: { RELAY_CHANNEL: "live", RELAY_ORIGIN: origin, RELAY_RP_ID: new URL(origin).hostname },
  });
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "exception");
  assert.equal(requests.length, 1);
  const { resource, record, fields } = unpack(requests[0]);
  assert.equal(resource["deployment.environment.name"], "production");
  assert.equal(record.severityNumber, 17);
  assert.equal(fields["event.outcome"], "failure");
  assert.equal(fields["error.type"], "relay_cleanup_failed");
  assert.doesNotMatch(requests[0].body, /no such table|D1_ERROR|stack|passkey_challenges/i);
});

test("self-hosted deployments without operator telemetry settings emit nothing", async t => {
  const origin = "https://relay-no-export.example.test";
  const { relay, requests } = await fixture(t, {
    bindings: { RELAY_CHANNEL: "self-hosted", RELAY_ORIGIN: origin, RELAY_RP_ID: new URL(origin).hostname,
      RELAY_REGISTRATION: "invitation", RELAY_OTLP_LOGS_ENDPOINT: "", RELAY_OTLP_AUTHORIZATION: "" },
  });
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal((await relay.dispatchFetch(origin + "/v1/capabilities")).status, 200);
  assert.equal(requests.length, 0);
});

test("the OTLP Authorization header never follows a redirect", async t => {
  const { relay, requests } = await fixture(t, {
    receive: () => new Response(null, { status: 307, headers: { Location: "https://redirect-fixture.example.test/v1/logs" } }),
  });
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal(requests.length, 1);
  assert.equal(requests[0].url, endpoint);
  assert.equal(requests[0].headers.authorization, authorization);
});

test("a relay in the Grafana Cloud zone cannot export to that zone", async t => {
  const origin = "https://relay-fixture.grafana.net";
  const { relay, requests } = await fixture(t, {
    bindings: { RELAY_CHANNEL: "self-hosted", RELAY_ORIGIN: origin, RELAY_RP_ID: new URL(origin).hostname,
      RELAY_REGISTRATION: "invitation", RELAY_OTLP_ENVIRONMENT: "test" },
  });
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal(requests.length, 0);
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
