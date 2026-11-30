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
  assert.equal(new Set(original.ratelimits.map(binding => binding.namespace_id)).size, 2);
  assert.equal(original.secrets.required.includes("RELAY_REGISTRATION_RATE_KEY"), true);
});

test("self-hosted invitation registration requires only the bootstrap secret and still schedules cleanup", (t) => {
  const prepared = deploymentManifest(t)("12345678-1234-4000-8000-000000000001");
  assert.equal(prepared.vars.RELAY_REGISTRATION, "invitation");
  assert.deepEqual(prepared.ratelimits, []);
  assert.deepEqual(prepared.secrets.required, ["RELAY_OPERATOR_BOOTSTRAP"]);
  assert.deepEqual(prepared.triggers.crons, ["* * * * *"]);
});
