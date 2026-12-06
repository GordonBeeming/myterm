import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const hour = 1_795_334_400_000;
const policy = { hour, revision: "0123456789012345678901234567890123456789", schema: 11,
  protocol: 1, deployment: "https://relay.example", retentionDays: 30 };

async function fixture(t) {
  const { outputFiles } = await build({
    stdin: { resolveDir: process.cwd(), contents: `
      import { startBackup, appendBackupChunk, stageBackupManifest, verifyBackup, pruneBackupPage } from "./src/backup-archive";
      export default { async fetch(request, env) {
        const { step, policy, attempt, position, chunks, now, rotated, keepPrevious } = await request.json();
        const store = { exports: env.EXPORTS, keys: env.KEYS,
          wrappingKey: rotated ? env.NEW_WRAPPING_KEY : env.WRAPPING_KEY,
          previousWrappingKey: keepPrevious ? env.WRAPPING_KEY : undefined };
        try {
          switch (step) {
            case "start": return Response.json(await startBackup(store, policy, now));
            case "append": return Response.json(await appendBackupChunk(store, attempt, position, chunks, now));
            case "publish": return Response.json(await stageBackupManifest(store, attempt, position, policy.hour, now));
            case "prune": return Response.json(await pruneBackupPage(store.keys, now));
            case "verify": {
              const records = [];
              const manifest = await verifyBackup(store, attempt, now, data => records.push(data));
              return Response.json({ manifest, records });
            }
          }
        } catch {
          return new Response(null, { status: 409 });
        }
        return new Response(null, { status: 404 });
      } };
    ` },
    bundle: true, platform: "node", format: "esm", write: false,
  });
  const relay = new Miniflare(convertV4MiniflareOptions({
    compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
    modules: true, script: outputFiles[0].text,
    r2Buckets: { EXPORTS: "backup-archive", KEYS: "backup-keys" },
    bindings: { WRAPPING_KEY: randomBytes(32).toString("base64url"), NEW_WRAPPING_KEY: randomBytes(32).toString("base64url") },
  }));
  t.after(() => relay.dispose());
  return {
    archive: await relay.getR2Bucket("EXPORTS"), keys: await relay.getR2Bucket("KEYS"),
    async step(step, args = {}) {
      const response = await relay.dispatchFetch("https://relay.example", {
        method: "POST", body: JSON.stringify({ step, policy, now: hour + 10, ...args }),
      });
      return { status: response.status, value: response.ok ? await response.json() : null };
    },
  };
}

test("a partial archive stays undiscoverable and the published archive needs its separate key", async (t) => {
  const { archive, keys, step } = await fixture(t);
  const { value: attempt } = await step("start");
  assert.ok(attempt);
  const records = [{ table: "accounts", rows: [{ id: "fixture-sensitive-payload" }] }];
  const { value: position } = await step("append", { attempt, position: null, chunks: records });
  assert.ok(position);
  assert.equal((await step("verify", { attempt })).status, 409);
  assert.equal((await step("publish", { attempt, position })).status, 200);
  const { status, value } = await step("verify", { attempt });
  assert.equal(status, 200);
  assert.equal(value.manifest.version, 1);
  assert.equal(value.manifest.revision, policy.revision);
  assert.equal(value.manifest.expiresAt, hour + 29 * 86_400_000);
  assert.deepEqual(value.records, [records]);

  const dataObjects = (await archive.list()).objects;
  assert.equal(dataObjects.length, 2);
  for (const object of dataObjects) {
    const contents = Buffer.from(await (await archive.get(object.key)).arrayBuffer());
    assert.equal(contents.includes("fixture-sensitive-payload"), false);
  }
  const [key] = (await keys.list()).objects;
  assert.ok(key);
  await keys.delete(key.key);
  assert.equal((await step("verify", { attempt })).status, 409);
});

test("a committed chunk can resume only with its original data", async (t) => {
  const { step } = await fixture(t);
  const { value: attempt } = await step("start");
  const args = { attempt, position: null, chunks: [{ value: 1 }] };
  const original = await step("append", args);
  assert.equal(original.status, 200);
  assert.deepEqual(await step("append", args), original);
  assert.equal((await step("append", { ...args, chunks: [{ value: 2 }] })).status, 409);
});

test("an expired key or corrupted ciphertext prevents verification", async (t) => {
  const { archive, keys, step } = await fixture(t);
  const { value: attempt } = await step("start");
  const { value: position } = await step("append", { attempt, position: null, chunks: [{ value: 1 }] });
  assert.equal((await step("publish", { attempt, position })).status, 200);
  assert.equal((await step("verify", { attempt, now: attempt.expiresAt - 1 })).status, 200);
  assert.equal((await step("verify", { attempt, now: attempt.expiresAt })).status, 409);
  assert.equal((await keys.list()).objects.length, 1);
  const chunk = (await archive.list()).objects.find(({ key }) => key.includes("/chunks/"));
  assert.ok(chunk);
  const contents = new Uint8Array(await (await archive.get(chunk.key)).arrayBuffer());
  contents[contents.length - 1] ^= 1;
  await archive.put(chunk.key, contents);
  assert.equal((await step("verify", { attempt })).status, 409);
});

test("expiry cleanup removes the usable key before the deadline", async (t) => {
  const { keys, step } = await fixture(t);
  const { value: attempt } = await step("start");
  assert.equal((await step("publish", { attempt, position: null })).status, 200);
  assert.equal((await step("prune", { now: hour + 29 * 86_400_000 - 1 })).status, 200);
  assert.equal((await keys.list()).objects.length, 1);
  assert.equal((await step("prune", { now: hour + 29 * 86_400_000 })).status, 200);
  assert.equal((await keys.list()).objects.length, 0);
  assert.equal((await step("verify", { attempt, now: hour + 29 * 86_400_000 })).status, 409);
});

test("rotating the wrapping key preserves existing archives only while the previous key is configured", async (t) => {
  const { step } = await fixture(t);
  const { value: attempt } = await step("start");
  const { value: position } = await step("append", { attempt, position: null, chunks: [{ value: 1 }] });
  assert.equal((await step("publish", { attempt, position })).status, 200);
  assert.equal((await step("verify", { attempt, rotated: true })).status, 409);
  assert.equal((await step("verify", { attempt, rotated: true, keepPrevious: true })).status, 200);
});
