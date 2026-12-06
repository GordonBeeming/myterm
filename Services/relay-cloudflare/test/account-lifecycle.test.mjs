import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, randomUUID } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const day = 24 * 60 * 60 * 1000;
const anchor = "a".repeat(64);
const client = { id: "d".repeat(64), kind: "client", relayEnabled: true };
const proof = (reconnect, endpoint = client) => ({ kind: "contact", reconnect, endpoint });
const origin = "https://lifecycle.example";
const bundle = build({
  bundle: true, format: "esm", platform: "browser", write: false,
  stdin: { resolveDir: process.cwd(), contents: `
    import * as lifecycle from "./src/account-lifecycle";
    export default { async fetch(request, env) {
      const { command, args, fault } = await request.json();
      const { CONTROL } = env;
      const earlierTimestamp = object => new Proxy(object, {
        get(target, property) {
          if (property === "uploaded") return new Date(args[1].registeredAt - 1);
          const value = Reflect.get(target, property, target);
          return typeof value === "function" ? value.bind(target) : value;
        },
      });
      const bucket = fault ? {
        get: async key => {
          const object = await CONTROL.get(key);
          return object && fault === "initial-provider-skew" ? earlierTimestamp(object) : object;
        },
        head: key => {
          if (fault === "ledger-offline" && key.startsWith("relay-suppression/")) throw new Error("ledger offline");
          return CONTROL.head(key);
        },
        put: async (...args) => {
          const result = await CONTROL.put(...args);
          if (fault === "lost-reply") throw new Error("write reply lost");
          return result && fault === "first-provider-skew" ? earlierTimestamp(result) : result;
        },
        delete: key => CONTROL.delete(key),
      } : CONTROL;
      try { return Response.json((await lifecycle[command](bucket, ...args)) ?? null); }
      catch (error) { return Response.json({ error: error.message }, { status: 409 }); }
    } };
  ` },
});

async function fixture(t, { persist = false } = {}) {
  const { outputFiles: [worker] } = await bundle;
  const storage = persist ? await mkdtemp(join(tmpdir(), "myterm-lifecycle-")) : false;
  const createRelay = () => new Miniflare(convertV4MiniflareOptions({
    modules: [{ type: "ESModule", path: "test/lifecycle-probe.js", contents: worker.text }],
    compatibilityDate: "2026-11-27", r2Buckets: { CONTROL: "account-lifecycle" }, resourcePersistencePath: storage || undefined,
  }));
  let relay = createRelay();
  t.after(async () => {
    await relay.dispose();
    if (storage) await rm(storage, { recursive: true, force: true });
  });
  async function request(command, args, fault) {
    const response = await relay.dispatchFetch(origin, { method: "POST", body: JSON.stringify({ command, args, fault }) });
    const result = await response.json();
    if (!response.ok) throw new Error(result.error);
    return result;
  }
  return {
    get relay() { return relay; },
    call: (command, ...args) => request(command, args),
    request,
    async restart() {
      await relay.dispose();
      relay = createRelay();
    },
  };
}

function dormant(registeredAt) {
  return { registeredAt, anchor: null, lastContact: null, graceDeadline: null,
    settings: [], suspended: false, move: null, closureAt: null };
}

test("backfill preserves the absolute deadline and restores a dormant personal account", async t => {
  const { call } = await fixture(t);
  const id = randomUUID();
  const registeredAt = Date.now() - 89 * day;
  await assert.rejects(call("requireLifecycleForRestore", id), /relay_lifecycle_unavailable/);
  await call("initializeLifecycle", id, dormant(registeredAt));
  await call("initializeLifecycle", id, dormant(registeredAt));
  await assert.rejects(call("initializeLifecycle", id, dormant(Date.now())), /relay_lifecycle_evidence_invalid/);
  const restored = await call("requireLifecycleForRestore", id);
  assert.deepEqual(restored.state, dormant(registeredAt));
  const pending = await call("claimLifecycleClosure", id, restored, registeredAt + 90 * day - 1);
  assert.equal(pending.status, "denied");
});

test("registration retries an initial publication written before its recorded creation time", async t => {
  const { call, request } = await fixture(t);
  const id = randomUUID();
  const state = dormant(Date.now());
  await assert.rejects(request("initializeLifecycle", [id, state], "first-provider-skew"), /relay_lifecycle_evidence_invalid/);
  const repaired = await request("initializeLifecycle", [id, state], "initial-provider-skew");
  assert.deepEqual(repaired.state, state);
  assert.equal((await call("readLifecycle", id)).etag, repaired.etag);
});

test("reconnect clears grace once while ordinary authenticated activity preserves it", async t => {
  const { call } = await fixture(t);
  const id = randomUUID();
  const server = { endpointId: "b".repeat(64), enabled: true, revision: 0 };
  const now = Date.now();
  const initial = { ...dormant(now - day), anchor, lastContact: now - 1000, settings: [server] };
  const before = await call("initializeLifecycle", id, initial);
  const optOut = await call("updateLifecycle", id, before, {
    kind: "setting", setting: { ...server, enabled: false, revision: 1 },
  }, now);
  assert.equal(optOut.status, "applied");
  assert.equal(optOut.head.state.graceDeadline, now + 30 * day);
  assert.equal(optOut.head.state.lastContact, now);

  const proofAt = Date.now();
  const continued = await call("updateLifecycle", id, optOut.head, proof(false), proofAt);
  assert.equal(continued.head.state.graceDeadline, now + 30 * day);
  const disabled = { id: server.endpointId, kind: "server", relayEnabled: true };
  assert.equal((await call("updateLifecycle", id, continued.head, proof(true, disabled), Date.now())).status, "denied");
  const reconnect = await call("updateLifecycle", id, continued.head, proof(true), Date.now());
  assert.equal(reconnect.status, "applied");
  const retry = await call("updateLifecycle", id, reconnect.head, {
    kind: "setting", setting: { ...server, enabled: false, revision: 1 },
  }, Date.now());
  assert.equal(retry.status, "unchanged");
  assert.equal((await call("requireLifecycleForRestore", id)).state.graceDeadline, null);
});

test("expiry beats a late provider write and closing retries retain the original inactivity deadline", async t => {
  const { call } = await fixture(t);
  const id = randomUUID();
  const deadline = Date.now() - 1000;
  const recent = { ...dormant(deadline - 90 * day), anchor, lastContact: deadline - 90 * day };
  const head = await call("initializeLifecycle", id, recent);
  const late = await call("updateLifecycle", id, head, proof(true), deadline - 1);
  assert.equal(late.status, "expired");
  assert.equal((await call("requireLifecycleForRestore", id)).state.lastContact, recent.lastContact);
  const equal = await call("updateLifecycle", id, late.head, proof(true), deadline);
  assert.equal(equal.status, "expired");

  const claimed = await call("claimLifecycleClosure", id, late.head, Date.now());
  assert.equal(claimed.status, "applied");
  assert.equal(claimed.head.state.closureAt, deadline);
  await assert.rejects(call("requireLifecycleForRestore", id), /relay_lifecycle_unavailable/);
  const retry = await call("claimLifecycleClosure", id, claimed.head, Date.now());
  assert.equal(retry.status, "unchanged");
  assert.equal(retry.head.state.closureAt, deadline);
  assert.equal((await call("updateLifecycle", id, retry.head, proof(true), Date.now())).status, "denied");
});

test("a fast caller clock cannot claim early closure, and stale evidence cannot close an active account", async t => {
  const { call } = await fixture(t);
  const id = randomUUID();
  const now = Date.now();
  const future = now + day;
  const head = await call("initializeLifecycle", id, {
    ...dormant(now - 89 * day), anchor, lastContact: now - 89 * day,
  });
  const fastClock = await call("claimLifecycleClosure", id, head, future);
  assert.equal(fastClock.status, "expired");
  const contact = await call("updateLifecycle", id, fastClock.head, proof(true), Date.now());
  assert.equal(contact.status, "applied");
  const stale = await call("claimLifecycleClosure", id, fastClock.head, future);
  assert.equal(stale.status, "conflict");
  assert.equal(stale.head.state.lastContact, contact.head.state.lastContact);
  assert.equal(stale.head.state.closureAt, null);
});

test("restoring an old server setting uses the latest journal and independent revocation", async t => {
  const { call, relay, request } = await fixture(t);
  const id = randomUUID();
  const { publicKey } = generateKeyPairSync("ed25519");
  const rawKey = Buffer.from(publicKey.export({ format: "jwk" }).x, "base64url");
  const serverId = createHash("sha256").update(rawKey).digest("hex");
  const oldServer = { id: serverId, signing_key: rawKey.toString("base64url"), revision: 0, relay_enabled: 1 };
  const oldSetting = { endpointId: serverId, enabled: true, revision: 0 };
  const newSetting = { ...oldSetting, enabled: false, revision: 2 };
  const now = Date.now();
  const initial = await call("initializeLifecycle", id, {
    ...dormant(now - day), anchor, lastContact: now - 1000, settings: [oldSetting],
  });
  const update = { kind: "setting", setting: newSetting };
  await assert.rejects(request("updateLifecycle", [id, initial, update, now], "lost-reply"), /write reply lost/);
  const restored = await call("requireLifecycleForRestore", id);
  assert.deepEqual(await call("reconcileLifecycleSettings", id, restored, [oldServer]), {
    settings: [newSetting], suppressed: [],
  });
  await assert.rejects(call("reconcileLifecycleSettings", id, restored, []), /relay_lifecycle_restore_mismatch/);
  await assert.rejects(call("reconcileLifecycleSettings", id, restored, [
    { ...oldServer, signing_key: Buffer.alloc(32).toString("base64url") },
  ]), /relay_lifecycle_restore_mismatch/);
  await assert.rejects(request("requireLifecycleForRestore", [id], "ledger-offline"), /ledger offline/);

  const control = await relay.getR2Bucket("CONTROL");
  await control.put("relay-suppression/revocation/v1/" + id + "/" + serverId, "", {
    customMetadata: { action: "revoke", epoch: "1", timestamp: String(now) },
  });
  assert.deepEqual(await call("reconcileLifecycleSettings", id, restored, [oldServer]), {
    settings: [], suppressed: [serverId],
  });
});

test("a committed server admission can supply the endpoint missing from the archived router", async t => {
  const { call, request } = await fixture(t);
  const id = randomUUID();
  const { publicKey } = generateKeyPairSync("ed25519");
  const key = publicKey.export({ format: "jwk" }).x;
  const endpointId = createHash("sha256").update(Buffer.from(key, "base64url")).digest("hex");
  const now = Date.now();
  const baseline = await call("initializeLifecycle", id, { ...dormant(now - day), anchor, lastContact: now - 1_000 });
  const setting = { endpointId, enabled: true, revision: 0, admissionKey: key };
  const admission = { kind: "admit-server", setting };
  assert.equal((await call("updateLifecycle", id, baseline, admission, now, now)).status, "expired");
  await assert.rejects(request("updateLifecycle", [id, baseline, admission, now, now + 5_000], "lost-reply"), /write reply lost/);
  const restored = await call("requireLifecycleForRestore", id);
  assert.deepEqual(await call("reconcileLifecycleSettings", id, restored, []), { settings: [setting], suppressed: [] });
  const disabled = await call("updateLifecycle", id, restored,
    { kind: "setting", setting: { endpointId, enabled: false, revision: 1 } }, Date.now());
  assert.equal(disabled.head.state.settings[0].admissionKey, key);
  assert.ok(disabled.head.state.graceDeadline);
});

test("a committed move keeps its original forwarding deadline and fences old source jobs", async t => {
  const { call, relay } = await fixture(t);
  const id = randomUUID();
  const now = Date.now();
  const archived = await call("initializeLifecycle", id, {
    ...dormant(now - 91 * day), anchor, lastContact: now - 91 * day, suspended: true,
  });
  const move = { role: "source", generation: "c".repeat(64), forwardingExpiresAt: now + day };
  const transition = { kind: "source-move", move };
  assert.equal((await call("updateLifecycle", id, archived, transition, now)).status, "denied");
  const control = await relay.getR2Bucket("CONTROL");
  const key = "relay-write-leases/source-fence/v1/" + id;
  const fenced = { account: anchor, previous: "a".repeat(64), requestId: "b".repeat(64), ticketDigest: "e".repeat(64),
    finishDigest: move.generation, state: "fenced", revision: 1 };
  await control.put(key, JSON.stringify(fenced));
  assert.equal((await call("claimLifecycleClosure", id, archived, Date.now())).status, "denied");
  await control.put(key, JSON.stringify({
    ...fenced, state: "retired", revision: 2, forwardingExpiresAt: move.forwardingExpiresAt,
  }));
  const moved = await call("updateLifecycle", id, archived, transition, Date.now());
  assert.equal(moved.status, "applied");
  assert.equal((await call("claimLifecycleClosure", id, archived, now + 95 * day)).status, "conflict");
  assert.equal((await call("claimLifecycleClosure", id, moved.head, now + 95 * day)).status, "denied");
  const retry = { kind: "source-move", move: { ...move, forwardingExpiresAt: now + 2 * day } };
  assert.equal((await call("updateLifecycle", id, moved.head, retry, Date.now())).status, "denied");
  assert.deepEqual((await call("requireLifecycleForRestore", id)).state.move, move);
});

test("cleanup requires committed independent deletion evidence and is safe to repeat", async t => {
  const { call, relay } = await fixture(t);
  const id = randomUUID();
  const registeredAt = Date.now() - 91 * day;
  const original = await call("initializeLifecycle", id, dormant(registeredAt));
  const closure = await call("claimLifecycleClosure", id, original, Date.now());
  assert.equal(closure.head.state.closureAt, registeredAt + 90 * day);
  await assert.rejects(call("purgeDeletedLifecycle", id), /relay_lifecycle_unavailable/);

  const control = await relay.getR2Bucket("CONTROL");
  await control.put("relay-suppression/deletion/v1/" + id, "", {
    customMetadata: { action: "delete", epoch: "1", timestamp: String(closure.head.state.closureAt) },
  });
  assert.equal(await call("purgeDeletedLifecycle", id), null);
  assert.equal(await call("purgeDeletedLifecycle", id), null);
  await assert.rejects(call("requireLifecycleForRestore", id), /relay_lifecycle_unavailable/);
  await assert.rejects(call("initializeLifecycle", id, dormant(registeredAt)), /relay_lifecycle_unavailable/);
});

test("restore refuses corrupted or cross-account evidence", async t => {
  const { call, relay } = await fixture(t);
  const id = randomUUID();
  await call("initializeLifecycle", id, dormant(Date.now()));
  const control = await relay.getR2Bucket("CONTROL");
  const { objects: [record] } = await control.list();
  const other = randomUUID();
  const original = await control.get(record.key);
  await control.put(record.key.replace(id, other), await original.text());
  await assert.rejects(call("requireLifecycleForRestore", other), /relay_lifecycle_evidence_invalid/);
  await control.put(record.key, "{");
  await assert.rejects(call("requireLifecycleForRestore", id), /relay_lifecycle_evidence_invalid/);
});

test("an offline configured server prevents grace until independent suppression removes it", async t => {
  const { call, relay } = await fixture(t);
  const id = randomUUID();
  const now = Date.now();
  const online = { endpointId: "b".repeat(64), enabled: true, revision: 0 };
  const other = { endpointId: "c".repeat(64), enabled: true, revision: 0 };
  const first = await call("initializeLifecycle", id, {
    ...dormant(now - day), anchor, lastContact: now - 1000, settings: [online, other],
  });
  const disabled = { kind: "setting", setting: { ...online, enabled: false, revision: 1 } };
  const optedOut = await call("updateLifecycle", id, first, disabled, now);
  assert.equal(optedOut.head.state.graceDeadline, null);
  const enabled = { ...disabled, setting: { ...online, revision: 2 } };
  const enabledAgain = await call("updateLifecycle", id, optedOut.head, enabled, Date.now());
  assert.equal((await call("updateLifecycle", id, enabledAgain.head, {
    kind: "remove-server", endpointId: other.endpointId,
  }, Date.now())).status, "denied");

  const control = await relay.getR2Bucket("CONTROL");
  await control.put("relay-suppression/revocation/v1/" + id + "/" + other.endpointId, "", {
    customMetadata: { action: "revoke", epoch: "1", timestamp: String(now) },
  });
  const contact = Date.now();
  const final = await call("updateLifecycle", id, enabledAgain.head, {
    ...disabled, setting: { ...disabled.setting, revision: 3 },
  }, contact);
  assert.equal(final.head.state.graceDeadline, contact + 30 * day);
});

test("durable journal reconciliation survives replacing the Workerd process", async t => {
  const { call, restart } = await fixture(t, { persist: true });
  const id = randomUUID();
  const now = Date.now();
  const archived = await call("initializeLifecycle", id, {
    ...dormant(now - 40 * day), anchor, lastContact: now - day, graceDeadline: now + 5 * day,
  });
  const contact = await call("updateLifecycle", id, archived, proof(true), now);
  assert.equal(contact.status, "applied");
  await restart();
  const current = await call("requireLifecycleForRestore", id);
  assert.equal(current.state.lastContact, now);
  assert.equal(current.state.graceDeadline, null);
});

test("future worker timestamps cannot extend activity or create a new inactivity baseline", async t => {
  const { call } = await fixture(t);
  const id = randomUUID();
  const now = Date.now();
  const prior = await call("initializeLifecycle", id, {
    ...dormant(now - day), anchor, lastContact: now - 1000,
  });
  const result = await call("updateLifecycle", id, prior, proof(true), now + 42 * day);
  assert.equal(result.status, "expired");
  assert.equal((await call("requireLifecycleForRestore", id)).state.lastContact, now - 1000);
  await assert.rejects(call("initializeLifecycle", randomUUID(), dormant(now + 42 * day)),
    /relay_lifecycle_evidence_invalid/);
});

test("re-enabling and a later opt-out preserve the original grace until verified reconnect", async t => {
  const { call } = await fixture(t);
  const id = randomUUID();
  const now = Date.now();
  const server = { endpointId: "b".repeat(64), enabled: true, revision: 0 };
  const prior = await call("initializeLifecycle", id, {
    ...dormant(now - day), anchor, lastContact: now - 1000, settings: [server],
  });
  const set = (enabled, revision) => ({ kind: "setting", setting: { ...server, enabled, revision } });
  const first = await call("updateLifecycle", id, prior, set(false, 1), now);
  const enabled = await call("updateLifecycle", id, first.head, set(true, 2), Date.now());
  const again = await call("updateLifecycle", id, enabled.head, set(false, 3), Date.now());
  assert.equal(again.head.state.graceDeadline, now + 30 * day);
});

test("suspension leaves the absolute inactivity deadline in force", async t => {
  const { call } = await fixture(t);
  const id = randomUUID();
  const deadline = Date.now() - day;
  const registeredAt = deadline - 90 * day;
  const original = await call("initializeLifecycle", id, {
    ...dormant(registeredAt), anchor, lastContact: registeredAt, suspended: true,
  });
  assert.equal((await call("updateLifecycle", id, original, { kind: "suspend", suspended: false }, Date.now())).status,
    "expired");
  const ended = await call("claimLifecycleClosure", id, original, Date.now());
  assert.equal(ended.status, "applied");
  assert.equal(ended.head.state.closureAt, deadline);
});
