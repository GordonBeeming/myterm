import assert from "node:assert/strict";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";
import { migrate } from "./migrations.mjs";

export const endpoint = "https://otlp-gateway-fixture.aws-mock-1.grafana.net/otlp/v1/logs";
export const authorization = "Basic " + Buffer.from("123456:synthetic-write-token").toString("base64");
export const betaOrigin = "https://myterm-relay-beta.gordonbeeming.dev";
export async function fixture(t, { bindings = {}, receive = () => Response.json({}), migrations = true,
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
export function unpack(request) {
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
