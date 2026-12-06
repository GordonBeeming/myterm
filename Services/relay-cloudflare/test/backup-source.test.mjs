import assert from "node:assert/strict";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";
import { migrate } from "./migrations.mjs";

async function fixture(t) {
  const { outputFiles } = await build({
    stdin: { resolveDir: process.cwd(), contents: `
      import { d1BackupStamp, d1BackupPage, registerMoveBackupPartition, backupAccountRouters } from "./src/backup-source";
      export default { async fetch(request, env) {
        const { table, after, register, routers } = await request.json();
        if (register) return Response.json(await registerMoveBackupPartition(env.ACCOUNT_DB, register));
        if (routers) return Response.json(await backupAccountRouters(env.ACCOUNT_DB, after ?? null));
        return Response.json(table
          ? await d1BackupPage(env.ACCOUNT_DB, table, after)
          : await d1BackupStamp(env.ACCOUNT_DB));
      } };
    ` },
    bundle: true, platform: "node", format: "esm", write: false,
  });
  const relay = new Miniflare(convertV4MiniflareOptions({
    compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
    modules: true, script: outputFiles[0].text, d1Databases: { ACCOUNT_DB: "backup-source" },
  }));
  t.after(() => relay.dispose());
  await migrate(relay);
  return {
    db: await relay.getD1Database("ACCOUNT_DB"),
    async read(data = {}) {
      const response = await relay.dispatchFetch("https://relay.example", {
        method: "POST", body: JSON.stringify(data),
      });
      assert.equal(response.status, 200);
      return response.json();
    },
  };
}

test("a committed D1 account change invalidates the checkpoint even if its content is reverted", async (t) => {
  const { db, read } = await fixture(t);
  const initial = await read();
  assert.match(initial, /^[a-f0-9]{64}$/);
  await db.prepare("INSERT INTO accounts VALUES (?, ?, ?, ?)").bind("account-a", "personal", "user-a", 1000).run();
  assert.notEqual(await read(), initial);
  await db.prepare("DELETE FROM accounts WHERE id = ?").bind("account-a").run();
  assert.notEqual(await read(), initial);
  const after = await read();
  await db.prepare("INSERT INTO passkey_challenges (challenge, purpose, expires_at) VALUES (?, ?, ?)")
    .bind("ephemeral", "login", 1000).run();
  assert.equal(await read(), after);
  await assert.rejects(db.batch([
    db.prepare("INSERT INTO accounts VALUES (?, ?, ?, ?)").bind("account-a", "personal", "user-a", 1000),
    db.prepare("INSERT INTO accounts VALUES (?, ?, ?, ?)").bind("account-a", "personal", "user-a", 1000),
  ]));
  assert.equal(await read(), after);
});

test("D1 checkpoint pages encode credentials losslessly and carry the account scope", async (t) => {
  const { db, read } = await fixture(t);
  await db.prepare("INSERT INTO accounts VALUES (?, ?, ?, ?)").bind("account-a", "personal", "user-a", 1000).run();
  await db.prepare("INSERT INTO passkeys VALUES (?, ?, ?, ?)").bind("passkey-a", "account-a", [255, 0, 170], 0).run();
  const page = await read({ table: "passkeys", after: null });
  assert.deepEqual(page, [
    { cursor: 1, accountId: "account-a", row: { id: "passkey-a", account_id: "account-a", public_key: "FF00AA", counter: 0 } },
  ]);
  assert.deepEqual(await read({ table: "passkeys", after: 1 }), []);
});

test("a private move partition is discoverable before its destination account exists", async (t) => {
  const { db, read } = await fixture(t);
  await db.prepare("INSERT INTO accounts VALUES (?, ?, ?, ?)").bind("personal-a", "personal", "user-a", 1000).run();
  await db.prepare("INSERT INTO accounts VALUES (?, ?, ?, ?)").bind("operator-a", "operator", "user-b", 1000).run();
  const before = await read();
  const moveAccount = "12345678-1234-4567-8000-000000000001";
  await read({ register: moveAccount });
  const after = await read();
  assert.notEqual(after, before);
  await read({ register: moveAccount });
  assert.equal(await read(), after);
  assert.deepEqual(await read({ routers: true }), [
    { name: "destination-move-reservation-v1/" + moveAccount, accountId: moveAccount },
    { name: "personal-a", accountId: "personal-a" },
  ]);
  assert.deepEqual(await read({ routers: true, after: "destination-move-reservation-v1/" + moveAccount }), [
    { name: "personal-a", accountId: "personal-a" },
  ]);
});
