import assert from "node:assert/strict";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

async function fixture(t) {
  const { outputFiles } = await build({
    stdin: { resolveDir: process.cwd(), contents: `
      import { DurableObject } from "cloudflare:workers";
      import { routerBackupSourcePage, putRouterBackupValue } from "./src/backup-router-source";
      export class RouterFixture extends DurableObject {
        constructor(ctx, env) {
          super(ctx, env);
          ctx.storage.sql.exec(`
          + JSON.stringify(`
            CREATE TABLE IF NOT EXISTS account_state (singleton INTEGER PRIMARY KEY, anchor TEXT,
              suspended INTEGER, last_contact INTEGER, grace_deadline INTEGER);
            CREATE TABLE IF NOT EXISTS account_approver (singleton INTEGER PRIMARY KEY, endpoint_id TEXT);
            CREATE TABLE IF NOT EXISTS endpoints (id TEXT PRIMARY KEY, signing_key TEXT, kind TEXT, relay_enabled INTEGER, revision INTEGER);
            CREATE TABLE IF NOT EXISTS canonical_routing_checkpoint (singleton INTEGER PRIMARY KEY, location_digest TEXT,
              location_sequence INTEGER, sequence INTEGER, digest TEXT);
            CREATE TABLE IF NOT EXISTS canonical_routing_tombstones (endpoint_id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS pending_endpoint_suppressions (endpoint_id TEXT PRIMARY KEY);
          `) + `
          );
        }
        async action(table, phase) {
          if (phase === "store") {
            this.ctx.storage.sql.exec("INSERT OR REPLACE INTO pending_endpoint_suppressions VALUES ('endpoint-a')");
            putRouterBackupValue(this.ctx.storage, "destination-move-activation-receipt-v1", { commitDigest: "fixture-commit" });
            this.ctx.storage.kv.put("endpoint-challenge-key", new Uint8Array([1, 2, 255]));
          }
          return routerBackupSourcePage(this.ctx.storage, table, null);
        }
      }
      export default { async fetch(request, env) {
        const { table, phase } = await request.json();
        return Response.json(await env.ROUTER.getByName("account-a").action(table, phase));
      } };
    ` },
    external: ["cloudflare:workers"], bundle: true, platform: "node", format: "esm", write: false,
  });
  const relay = new Miniflare(convertV4MiniflareOptions({
    compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
    modules: true, script: outputFiles[0].text,
    durableObjects: { ROUTER: { className: "RouterFixture", useSQLite: true } },
  }));
  t.after(() => relay.dispose());
  return async (table, phase) => {
    const response = await relay.dispatchFetch("https://relay.example", {
      method: "POST", body: JSON.stringify({ table, phase }),
    });
    assert.equal(response.status, 200);
    return response.json();
  };
}

test("an account router exports pending suppression and move receipts while dropping challenge keys", async (t) => {
  const read = await fixture(t);
  const initial = await read("pending_endpoint_suppressions");
  assert.deepEqual(initial.rows, []);
  const pending = await read("pending_endpoint_suppressions", "store");
  assert.notEqual(initial.stamp, pending.stamp);
  assert.deepEqual(pending.rows, [{ cursor: 1, row: { endpoint_id: "endpoint-a" } }]);
  const move = await read("move_metadata");
  assert.equal(move.stamp, pending.stamp);
  assert.deepEqual(move.rows, [
    { cursor: "destination-move-activation-receipt-v1", row: { commitDigest: "fixture-commit" } },
  ]);
});
