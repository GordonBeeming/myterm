import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

test("the operator restore driver requires its own secret and rejects untrusted phase inputs", async t => {
  const token = randomBytes(32).toString("base64url");
  const { outputFiles } = await build({
    stdin: { resolveDir: process.cwd(), contents: `
      import driver from "./script/restore-driver-worker.mjs";
      export default { fetch(request, env) {
        return driver.fetch(request, { ...env, RELAY_RESTORE_OPERATOR: {
          initializeFreshControl: async () => {},
          step: async (_, __, action) => action === "apply" ? "done" : "checked",
        } });
      } };
    ` },
    platform: "node", format: "esm", bundle: true, write: false,
  });
  const relay = new Miniflare(convertV4MiniflareOptions({
    compatibilityDate: "2026-11-27", modules: true, script: outputFiles[0].text,
    bindings: { RELAY_RESTORE_DRIVER_TOKEN: token },
  }));
  t.after(() => relay.dispose());

  const phase = { action: "apply", generation: "f".repeat(64), hour: 1_795_334_400_000 };
  async function call(data, authorization) {
    const headers = { "Content-Type": "application/json" };
    if (authorization) headers.Authorization = "Bearer " + authorization;
    const response = await relay.dispatchFetch("https://operator.example/recovery", {
      method: "POST", headers, body: JSON.stringify(data),
    });
    return { status: response.status, body: await response.json() };
  }
  assert.deepEqual(await call(phase), { status: 403, body: { error: "relay_restore_operator_required" } });
  assert.equal((await call({ ...phase, action: "unknown" }, token)).status, 400);
  assert.equal((await call({ ...phase, extra: "x".repeat(1024) }, token)).status, 409);
  assert.deepEqual(await call(phase, token), { status: 200, body: { result: "done" } });
});
