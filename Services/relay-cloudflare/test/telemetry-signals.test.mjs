import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const origin = "https://myterm-relay-beta.gordonbeeming.dev";
const referenceKey = Buffer.alloc(32, 203).toString("base64url");
const authorization = "Basic " + Buffer.from("123456:synthetic-write-token").toString("base64");
const collector = "https://otlp-gateway-fixture.aws-mock-1.grafana.net/otlp/v1/logs";
const privateValue = "synthetic-private-request-text";
const key = "c".repeat(64);
const bundle = build({
  bundle: true, format: "esm", platform: "browser", write: false,
  stdin: { resolveDir: process.cwd(), contents: `
    import { relayIdentity } from "./src/config";
    import { reportSecurityAudit, reportOperationalSignal } from "./src/telemetry-signals";
    export default { async fetch(request, env) {
      const { action, accountId, endpointId, signal } = await request.json();
      const config = relayIdentity(env.RELAY_CHANNEL, env.RELAY_ORIGIN, env.RELAY_RP_ID,
        env.RELAY_REGISTRATION, env.RELAY_REVISION);
      if (signal !== undefined) await reportOperationalSignal(env, config, Date.now(), signal);
      else await reportSecurityAudit(env, config, Date.now(), action, accountId, endpointId);
      return new Response(null, { status: 204 });
    } };
  ` },
});

async function fixture(t, bindings = {}) {
  const { outputFiles: [worker] } = await bundle;
  const envelopes = [];
  const relay = new Miniflare(convertV4MiniflareOptions({
    modules: [{ type: "ESModule", path: "test/telemetry-signals-probe.js", contents: worker.text }],
    compatibilityDate: "2026-11-27",
    ratelimits: {
      RELAY_CAPABILITIES_TELEMETRY_RATE: { namespace_id: "1005", simple: { limit: 1, period: 60 } },
    },
    bindings: {
      RELAY_CHANNEL: "beta", RELAY_ORIGIN: origin, RELAY_RP_ID: new URL(origin).hostname,
      RELAY_REGISTRATION: "public", RELAY_REVISION: "0".repeat(40), RELAY_OTLP_LOGS_ENDPOINT: collector,
      RELAY_OTLP_AUTHORIZATION: authorization, RELAY_TELEMETRY_REFERENCE_KEY: referenceKey, ...bindings,
    },
    async outboundService(request) {
      envelopes.push({ url: request.url, authorization: request.headers.get("Authorization"),
        trace: request.headers.get("X-Private-Trace"), body: await request.text() });
      return new Response(null, { status: 204 });
    },
  }));
  t.after(() => relay.dispose());
  return {
    envelopes,
    async emit(payload) {
      const response = await relay.dispatchFetch(origin + "/private/" + privateValue + "?query=" + privateValue, {
        method: "POST", headers: { "Authorization": privateValue, "X-Private-Trace": privateValue },
        body: JSON.stringify({ ...payload, error: privateValue, ip: "192.0.2.130", privateValue }),
      });
      assert.equal(response.status, 204, await response.text());
    },
  };
}

function decode(envelope) {
  const [group] = JSON.parse(envelope.body).resourceLogs;
  const [record] = group.scopeLogs[0].logRecords;
  assert.deepEqual(group.resource.attributes.map(field => field.key), ["service.name", "deployment.environment.name"]);
  assert.equal(envelope.url, collector);
  assert.equal(envelope.authorization, authorization);
  assert.equal(envelope.trace, null);
  assert.doesNotMatch(envelope.body, /synthetic-private-request-text|192\.0\.2\.130|synthetic-write-token/);
  return {
    name: record.body.stringValue,
    severity: record.severityNumber,
    fields: Object.fromEntries(record.attributes.map(({ key, value }) => [key, Object.values(value)[0]])),
  };
}

test("trusted deletion and revocation share only a deployment-scoped opaque account reference", async t => {
  const accountId = randomUUID();
  const differentAccountId = randomUUID();
  const { emit, envelopes } = await fixture(t);
  await emit({ action: "endpoint_revocation", accountId, endpointId: key });
  await emit({ action: "account_delete", accountId });
  await emit({ action: "endpoint_revocation", accountId: differentAccountId, endpointId: key });
  await emit({ action: "automatic_close", accountId });
  assert.equal(envelopes.length, 4);
  const [revoked, deleted, different, automatic] = envelopes.map(decode);
  for (const envelope of envelopes) {
    for (const privateField of [accountId, differentAccountId, key, referenceKey]) {
      assert.ok(!envelope.body.includes(privateField));
    }
  }
  assert.equal(revoked.name, "relay.security");
  assert.equal(revoked.fields["event.action"], "endpoint_revocation");
  assert.equal(deleted.fields["event.action"], "account_delete");
  assert.equal(automatic.fields["event.action"], "automatic_close");
  assert.equal(deleted.fields["event.outcome"], "success");
  assert.match(deleted.fields["account.ref"], /^[A-Za-z0-9_-]{43}$/);
  assert.equal(deleted.fields["account.ref"], revoked.fields["account.ref"]);
  assert.equal(automatic.fields["account.ref"], revoked.fields["account.ref"]);
  assert.notEqual(different.fields["account.ref"], revoked.fields["account.ref"]);
  assert.notEqual(different.fields["endpoint.ref"], revoked.fields["endpoint.ref"]);
  assert.equal(deleted.fields["endpoint.ref"], undefined);

  const production = "https://myterm-relay.gordonbeeming.dev";
  const isolated = await fixture(t, { RELAY_CHANNEL: "live", RELAY_ORIGIN: production, RELAY_RP_ID: new URL(production).hostname });
  await isolated.emit({ action: "account_delete", accountId });
  assert.notEqual(decode(isolated.envelopes[0]).fields["account.ref"], deleted.fields["account.ref"]);
});

test("invalid audit data is skipped and noisy operational families have independent bounded counters", async t => {
  const { emit, envelopes } = await fixture(t);
  const accountId = randomUUID();
  await emit({ action: privateValue, accountId });
  await emit({ action: "account_delete", accountId: privateValue });
  await emit({ action: "endpoint_revocation", accountId, endpointId: privateValue });
  await emit({ signal: privateValue });
  await emit({ signal: "auth_rate_limited" });
  await emit({ signal: "auth_rate_limited" });
  await emit({ signal: "storage_unavailable" });
  await emit({ signal: "backup_write_deferred" });
  assert.deepEqual(envelopes.map(decode).map(({ name, severity, fields }) => [
    name, severity, fields["event.action"], fields["event.outcome"], fields["account.ref"],
  ]), [
    ["relay.operation", 13, "auth_rate_limited", "limited", undefined],
    ["relay.operation", 17, "storage_unavailable", "failure", undefined],
    ["relay.operation", 13, "backup_write_deferred", "deferred", undefined],
  ]);

  const missingKey = await fixture(t, { RELAY_TELEMETRY_REFERENCE_KEY: "" });
  await missingKey.emit({ action: "account_delete", accountId });
  await missingKey.emit({ signal: "storage_unavailable" });
  assert.deepEqual(missingKey.envelopes.map(decode).map(entry => entry.name), ["relay.operation"]);
});
