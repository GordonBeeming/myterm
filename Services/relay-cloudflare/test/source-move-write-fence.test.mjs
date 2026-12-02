import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const hash = text => createHash("sha256").update(text).digest("hex");

test("the independent source fence cannot be undone by a stale abort or conditional write", async t => {
  const bundle = await build({
    stdin: {
      resolveDir: process.cwd(),
      contents: `
        import { abortSourceMoveWriteFence, persistSourceMoveWriteFence, retireRecoveredSource, retireSourceMoveWriteFence,
          sourceMoveBlocksWrites, sourceMoveRetired, sourceMoveWriteFenceMatches } from "./src/source-move-write-fence";
        export default { async fetch(request, env) {
          const { id, account, previous, fence, binding, expiresAt, retirement } = await request.json();
          const path = new URL(request.url).pathname;
          const operations = {
            "/blocked": () => sourceMoveBlocksWrites(env.CONTROL, id, account, previous),
            "/persist": () => persistSourceMoveWriteFence(env.CONTROL, id, fence),
            "/matches": () => sourceMoveWriteFenceMatches(env.CONTROL, id, fence),
            "/abort": () => abortSourceMoveWriteFence(env.CONTROL, id, account, binding),
            "/retire": async () => await retireSourceMoveWriteFence(env.CONTROL, id, fence, retirement) ?? null,
            "/retired": () => sourceMoveRetired(env.CONTROL, id),
            "/retire-recovery": async () => await retireRecoveredSource(env.CONTROL, id, { account, ...binding }, expiresAt) ?? null,
          };
          return Response.json(await operations[path]());
        } };`,
    },
    bundle: true,
    platform: "node",
    format: "esm",
    write: false,
  });
  const worker = new Miniflare(convertV4MiniflareOptions({
    modules: true,
    script: bundle.outputFiles[0].text,
    compatibilityDate: "2026-11-27",
    compatibilityFlags: ["nodejs_compat"],
    r2Buckets: ["CONTROL"],
  }));
  t.after(() => worker.dispose());
  const bucket = await worker.getR2Bucket("CONTROL");
  const id = randomUUID();
  const account = hash("account anchor");
  const previous = hash("selected location");
  const scope = number => ({
    id, account, previous,
    binding: { previous, requestId: hash("request " + number), ticketDigest: hash("ticket " + number) },
    fence: {
      account_anchor: account, location_digest: previous, request_id: hash("request " + number),
      ticket_digest: hash("ticket " + number), finish_digest: hash("finish " + number),
    },
  });
  const action = async (path, body) => {
    const response = await worker.dispatchFetch("http://localhost/" + path, {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
    });
    assert.equal(response.status, 200, await response.clone().text());
    return response.json();
  };
  const first = scope(1);
  const second = scope(2);
  const third = scope(3);
  assert.equal(await action("blocked", first), false);
  assert.equal(await action("abort", first), true);
  assert.equal(await action("persist", first), false);
  assert.equal(await action("persist", second), true);
  assert.equal(await action("persist", second), true);
  assert.equal(await action("matches", second), true);
  assert.equal(await action("blocked", second), true);

  const markerKey = "relay-write-leases/source-fence/v1/" + id;
  const fenced = await bucket.head(markerKey);
  assert.equal(await action("abort", first), false);
  assert.equal(await action("abort", second), true);
  assert.notEqual((await bucket.head(markerKey)).etag, fenced.etag);
  assert.equal(await bucket.put(markerKey, "stale write", { onlyIf: { etagMatches: fenced.etag } }), null);
  assert.equal(await action("blocked", second), false);

  const expiry = Date.now() + 60_000;
  const retirement = { expiresAt: expiry, digest: hash("live forwarding"), requireFence: true };
  assert.equal(await action("persist", third), true);
  assert.equal(await action("retire", { ...second, retirement }), null);
  assert.equal(await action("retire", { ...third, retirement }), expiry);
  assert.equal(await action("retire", { ...third, retirement: { ...retirement, expiresAt: expiry + 30_000 } }), expiry);
  assert.equal(await action("retire", { ...third, retirement: { ...retirement, digest: hash("different forwarding") } }), null);
  assert.equal(await action("retired", third), true);
  assert.equal(await action("abort", third), false);
  assert.equal(await action("persist", first), false);
  assert.equal(await action("blocked", third), true);
  assert.equal(await action("blocked", { ...third, id: randomUUID() }), false);
  const recovered = { ...scope(4), id: randomUUID() };
  recovered.binding.commitDigest = hash("recovery commit");
  assert.equal(await action("retire-recovery", { ...recovered, expiresAt: expiry }), expiry);
  assert.equal(await action("retire-recovery", { ...recovered, expiresAt: expiry + 30_000 }), expiry);
  assert.equal(await action("retire-recovery", { ...recovered, expiresAt: expiry,
    binding: { ...recovered.binding, commitDigest: hash("other commit") } }), null);
  assert.equal(await action("blocked", recovered), true);
  assert.equal(await action("abort", recovered), false);

  const legacy = { ...scope(5), id: randomUUID() };
  assert.equal(await action("retire", { ...legacy, retirement }), null);
  assert.equal(await action("retire", { ...legacy, retirement: { ...retirement, requireFence: false } }), expiry);
  assert.equal(await action("retired", legacy), true);

  const old = { ...scope(6), id: randomUUID() };
  const oldKey = "relay-write-leases/source-fence/v1/" + old.id;
  await bucket.put(oldKey, JSON.stringify({ account, previous, requestId: old.binding.requestId,
    ticketDigest: old.binding.ticketDigest, finishDigest: old.fence.finish_digest, state: "retired", revision: 2 }));
  assert.equal(await action("retired", old), true);
  assert.equal(await action("retire", { ...old, retirement }), null);
  const olderExpiry = expiry - 30_000;
  assert.equal(await action("retire", { ...old, retirement: { ...retirement, priorExpiry: olderExpiry } }), olderExpiry);
});
