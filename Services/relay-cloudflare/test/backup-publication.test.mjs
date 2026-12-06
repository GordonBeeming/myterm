import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const hour = 1_795_334_400_000;
const now = hour + 1000;
const account = randomUUID();

async function fixture(t) {
  const { outputFiles } = await build({
    stdin: { resolveDir: process.cwd(), contents: `
      import { initializeBackupPublication, backupPublicationGeneration, acceptBackupPublication,
        writeAccountDeletionForBackup, publishedBackup } from "./src/backup-publication";
      import { accountDeletion } from "./src/account-suppression";
      export default { async fetch(request, env) {
        const { action, account, stamp, entry, hour, now, fault } = await request.json();
        const real = env.CONTROL;
        const control = fault ? new Proxy(real, { get(target, name) {
          return name === "put" ? async (key, ...args) => {
            if (key.startsWith("relay-suppression/deletion/")) throw new Error("injected");
            return real.put(key, ...args);
          } : target[name].bind(target);
        } }) : real;
        try {
          switch (action) {
            case "init": return Response.json(await initializeBackupPublication(control));
            case "stamp": return Response.json(await backupPublicationGeneration(control));
            case "publish": return Response.json(await acceptBackupPublication(control, stamp, entry, now));
            case "find": return Response.json(await publishedBackup(control, hour, now));
            case "delete": return Response.json(await writeAccountDeletionForBackup(control, account, now));
            case "suppressed": return Response.json(await accountDeletion(control, account));
          }
        } catch {
          return new Response(null, { status: 503 });
        }
        return new Response(null, { status: 404 });
      } };
    ` },
    bundle: true, platform: "node", format: "esm", write: false,
  });
  const relay = new Miniflare(convertV4MiniflareOptions({
    compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
    modules: true, script: outputFiles[0].text, r2Buckets: { CONTROL: "backup-publication" },
  }));
  t.after(() => relay.dispose());
  return async (action, args = {}) => {
    const response = await relay.dispatchFetch("https://relay.example", {
      method: "POST", body: JSON.stringify({ action, account, hour, now, ...args }),
    });
    return { status: response.status, value: response.ok ? await response.json() : null };
  };
}

function candidate() {
  return { hour, id: randomUUID(), expiresAt: hour + 29 * 86_400_000 };
}

test("a deletion acknowledged before finalization excludes the stale attempt", async (t) => {
  const action = await fixture(t);
  assert.equal((await action("stamp")).status, 503);
  await action("init");
  const { value: stamp } = await action("stamp");
  assert.ok(stamp);
  assert.deepEqual(await action("delete"), { status: 200, value: now });
  assert.deepEqual(await action("publish", { stamp, entry: candidate() }), { status: 200, value: false });
  assert.deepEqual(await action("suppressed"), { status: 200, value: now });

  const { value: newStamp } = await action("stamp");
  const entry = candidate();
  assert.notEqual(stamp, newStamp);
  assert.deepEqual(await action("publish", { stamp: newStamp, entry }), { status: 200, value: true });
  assert.deepEqual(await action("find"), { status: 200, value: entry });
  assert.deepEqual(await action("publish", { stamp: newStamp, entry }), { status: 200, value: true });
  assert.deepEqual(await action("find", { now: entry.expiresAt }), { status: 200, value: null });
});

test("an unsuccessful deletion write blocks publication until the original record can be verified", async (t) => {
  const action = await fixture(t);
  await action("init");
  const { value: stamp } = await action("stamp");
  assert.equal((await action("delete", { fault: true })).status, 503);
  assert.equal((await action("stamp")).status, 503);
  assert.equal((await action("publish", { stamp, entry: candidate() })).value, false);
  assert.deepEqual(await action("delete", { now: now + 1000 }), { status: 200, value: now });
  assert.deepEqual(await action("suppressed"), { status: 200, value: now });
});
