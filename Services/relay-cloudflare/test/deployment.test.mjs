import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { readFileSync, rmSync } from "node:fs";
import { test } from "node:test";

function deploymentManifest(t) {
  const name = "relay-acceptance-" + randomBytes(6).toString("hex");
  const path = ".wrangler/deploy/" + name + ".json";
  t.after(() => rmSync(path, { force: true }));

  return (databaseId, extraArgs = []) => {
    execFileSync(process.execPath, [
      "script/prepare-deployment.mjs", "--channel", "self-hosted",
      "--name", name, "--origin", "https://relay.example.test",
      "--revision", "0123456789012345678901234567890123456789",
      "--account-id", "0123456789abcdef0123456789abcdef",
      "--database-id", databaseId, ...extraArgs,
    ]);
    return JSON.parse(readFileSync(path, "utf8"));
  };
}

test("public rate counter namespaces survive replacing the deployment database", (t) => {
  const prepare = deploymentManifest(t);
  const publicRegistration = ["--registration", "public"];
  const original = prepare("12345678-1234-4000-8000-000000000001", publicRegistration);
  const restored = prepare("98765432-4321-4000-8000-000000000002", publicRegistration);
  assert.notEqual(original.d1_databases[0].database_id, restored.d1_databases[0].database_id);
  assert.deepEqual(original.ratelimits, restored.ratelimits);
  assert.deepEqual(restored.triggers.crons, ["* * * * *"]);
  assert.equal(new Set(original.ratelimits.map(binding => binding.namespace_id)).size, 4);
  assert.equal(original.secrets.required.includes("RELAY_REGISTRATION_RATE_KEY"), true);
});

test("self-hosted invitation registration preserves login limits and their namespaces in either registration mode", (t) => {
  const prepare = deploymentManifest(t);
  const databaseId = "12345678-1234-4000-8000-000000000001";
  const prepared = prepare(databaseId);
  const open = prepare(databaseId, ["--registration", "public"]);
  assert.equal(prepared.vars.RELAY_REGISTRATION, "invitation");
  assert.deepEqual(prepared.ratelimits.map(binding => binding.name), ["LOGIN_SOURCE_RATE", "LOGIN_EDGE_RATE"]);
  assert.deepEqual(prepared.ratelimits, open.ratelimits.filter(binding => binding.name.startsWith("LOGIN_")));
  assert.deepEqual(prepared.secrets.required, ["RELAY_OPERATOR_BOOTSTRAP", "RELAY_REGISTRATION_RATE_KEY"]);
  assert.deepEqual(prepared.triggers.crons, ["* * * * *"]);
});

test("forwarding defaults to fourteen days and a self-hosted operator can set a different duration", (t) => {
  const prepare = deploymentManifest(t);
  const databaseId = "12345678-1234-4000-8000-000000000001";
  assert.equal(prepare(databaseId).vars.RELAY_MOVE_FORWARDING_SECONDS, "1209600");
  assert.equal(prepare(databaseId, ["--forwarding-days", "3"]).vars.RELAY_MOVE_FORWARDING_SECONDS, "259200");
});

test("acceptance telemetry adds only its explicit destination, tier and required secret name", t => {
  const prepare = deploymentManifest(t);
  const databaseId = "12345678-1234-4000-8000-000000000001";
  const endpoint = "https://otlp-gateway-fixture.grafana.net/otlp/v1/logs";
  const defaults = prepare(databaseId);
  assert.equal(defaults.vars.RELAY_OTLP_LOGS_ENDPOINT, undefined);
  assert.equal(defaults.secrets.required.includes("RELAY_OTLP_AUTHORIZATION"), false);
  const configured = prepare(databaseId, ["--otlp-logs-endpoint", endpoint, "--otlp-environment", "test"]);
  assert.equal(configured.vars.RELAY_OTLP_LOGS_ENDPOINT, endpoint);
  assert.equal(configured.vars.RELAY_OTLP_ENVIRONMENT, "test");
  assert.equal(configured.vars.RELAY_OTLP_AUTHORIZATION, undefined);
  assert.equal(configured.secrets.required.includes("RELAY_OTLP_AUTHORIZATION"), true);
  assert.equal(configured.ratelimits.some(({ name }) => name === "RELAY_CAPABILITIES_TELEMETRY_RATE"), true);
  assert.deepEqual(configured.observability, { enabled: false });
  assert.throws(() => prepare(databaseId, ["--otlp-logs-endpoint", endpoint]));
  assert.throws(() => prepare(databaseId, ["--otlp-logs-endpoint", endpoint + "?secret=synthetic", "--otlp-environment", "test"]));
  assert.throws(() => prepare(databaseId, ["--otlp-logs-endpoint", "https://collector.example.test/otlp/v1/logs",
    "--otlp-environment", "test"]));
});
