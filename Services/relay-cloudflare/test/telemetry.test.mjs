import assert from "node:assert/strict";
import { test } from "node:test";
import {
  endpoint, authorization, fixture, unpack,
} from "./telemetry-fixture.mjs";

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
