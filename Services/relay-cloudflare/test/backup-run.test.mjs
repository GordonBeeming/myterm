import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";
import { migrate } from "./migrations.mjs";

const account = "12345678-1234-4567-8000-000000000001";
const deleted = "12345678-1234-4567-8000-000000000002";
const hour = 1_795_334_400_000;
const generation = "c".repeat(64);

const source = `
  import { DurableObject } from "cloudflare:workers";
  import { backupPublicationGeneration, initializeBackupPublication, publishedBackup,
    writeAccountDeletionForBackup } from "./src/backup-publication";
  import { recordEndpointRevocation } from "./src/account-suppression";
  import { verifyRestoreArchive } from "./src/backup-verification";
  import { verifyBackup } from "./src/backup-archive";
  import { completePendingLifecycleRegistration } from "./src/lifecycle-registration";
  import { initializeBackupRunStorage, stepBackupRun } from "./src/backup-run";
  import { routerBackupStamp, routerBackupSourcePage, restoreRouterSourcePage } from "./src/backup-router-source";

  import { readyRestoreGate, withLiveRestoreEvidence } from "./src/restore-interlock";
  import { stageNextRestoreChunk, applyNextRestoreChunk, reconcileNextRestoredAccount, acceptRestoredRelay } from "./src/restore-import";
  import { purgeExpiredSourceRecords } from "./src/deleted-account-cleanup";
  import { putStateWitness, stateSnapshot } from "./src/state-write-witness";

  const generation = "${generation}";
  const policy = { hour: ${hour}, revision: "local", schema: 11, protocol: 1, deployment: "https://relay.example", retentionDays: 30 };
  const now = policy.hour + 1000;
  function archive(env) {
    return { exports: env.EXPORTS, keys: env.KEYS, wrappingKey: env.WRAPPING_KEY };
  }

  export class BackupJob extends DurableObject {
    constructor(ctx, env) {
      super(ctx, env);
      initializeBackupRunStorage(ctx.storage);
    }
    async step() {
      return stepBackupRun({ ...archive(this.env), db: this.env.ACCOUNT_DB,
        control: this.env.CONTROL, quiesceOnRetry: this.env.QUIESCE, routerByName: name => this.env.ROUTERS.getByName(name),
      }, this.ctx.storage, policy, now);
    }
  }

  export class Router extends DurableObject {
    constructor(ctx, env) {
      super(ctx, env);
      ctx.storage.sql.exec(${JSON.stringify(`
        CREATE TABLE IF NOT EXISTS account_state (singleton INTEGER PRIMARY KEY, anchor TEXT, suspended INTEGER,
          last_contact INTEGER, grace_deadline INTEGER);
        CREATE TABLE IF NOT EXISTS account_approver (singleton INTEGER PRIMARY KEY, endpoint_id TEXT);
        CREATE TABLE IF NOT EXISTS endpoints (id TEXT PRIMARY KEY, signing_key TEXT, kind TEXT, relay_enabled INTEGER, revision INTEGER);
        CREATE TABLE IF NOT EXISTS canonical_routing_checkpoint (singleton INTEGER PRIMARY KEY, location_digest TEXT,
          location_sequence INTEGER, sequence INTEGER, digest TEXT);
        CREATE TABLE IF NOT EXISTS canonical_routing_tombstones (endpoint_id TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS pending_endpoint_suppressions (endpoint_id TEXT PRIMARY KEY);
      `)});
    }
    async seed(endpoint, mutateAtVerification) {
      this.ctx.storage.sql.exec("INSERT INTO endpoints VALUES (?, 'fixture-public-key', 'server', 1, 0)", endpoint);
      if (mutateAtVerification) this.ctx.storage.kv.put("fixture-mutate", true);
    }
    async restore(table, encoded) {
      restoreRouterSourcePage(this.ctx.storage, generation, table, JSON.parse(encoded));
    }
    async backupSourceStamp() {
      const accountId = this.ctx.storage.kv.get("fixture-write-during-validation");
      if (accountId) {
        this.ctx.storage.kv.delete("fixture-write-during-validation");
        await this.env.ACCOUNT_DB.prepare("UPDATE opaque_account_state SET revision = 2, ciphertext = 'after-checkpoint' WHERE account_id = ?")
          .bind(accountId).run();
      }
      if (this.ctx.storage.kv.delete("fixture-mutate")) {
        this.ctx.storage.sql.exec("UPDATE endpoints SET revision = 1");
      }
      return routerBackupStamp(this.ctx.storage);
    }
    async insertAccountDuringNextCapture(id) {
      this.ctx.storage.kv.put("fixture-insert-account", id);
    }
    async writeDuringNextValidation(accountId) {
      this.ctx.storage.kv.put("fixture-write-during-validation", accountId);
    }
    async backupSourcePage(table, cursor) {
      const lateAccount = this.ctx.storage.kv.get("fixture-insert-account");
      if (lateAccount) {
        this.ctx.storage.kv.delete("fixture-insert-account");
        await this.env.ACCOUNT_DB.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)")
          .bind(lateAccount, lateAccount).run();
      }
      return JSON.stringify(routerBackupSourcePage(this.ctx.storage, table, cursor));
    }
  }

  export class RestoredRouter extends Router {}

  export default { async fetch(request, env) {
    const { action, account, endpoint, mutate, requestedHour, approvedPin } = await request.json();
    switch (action) {
      case "initialize": return Response.json(await initializeBackupPublication(env.CONTROL));
      case "retire-source": {
        await env.CONTROL.put("relay-write-leases/source-fence/v1/" + account, JSON.stringify({
          account: "a".repeat(64), previous: "b".repeat(64), requestId: "c".repeat(64),
          ticketDigest: "d".repeat(64), finishDigest: "e".repeat(64), state: "retired", revision: 1,
          forwardingExpiresAt: now,
        }));
        return Response.json(true);
      }
      case "purge-source-before":
      case "purge-source":
      case "purge-source-retry": {
        const expiry = action === "purge-source-before" ? now - 1 : now;
        try {
          return Response.json(await purgeExpiredSourceRecords({ db: env.ACCOUNT_DB, control: env.CONTROL }, account, expiry, async () => {
            if (action === "purge-source-retry") throw new Error("private partition unavailable");
          }));
        } catch (error) {
          return Response.json(error.message);
        }
      }
      case "current-witness": {
        const current = await stateSnapshot({ revision: 2, ciphertext: "newer-ciphertext" });
        return Response.json(!!await putStateWitness(env.CONTROL, account, { state: "committed", current }));
      }
      case "pause": {
        await env.CONTROL.put("relay-restore-interlock/v1", JSON.stringify({ generation, state: "paused" }));
        return Response.json(true);
      }
      case "resume-source-fixture":
        await env.CONTROL.delete("relay-restore-interlock/v1");
        return Response.json(true);
      case "uncertain-evidence":
      case "confirmed-evidence": {
        try {
          await withLiveRestoreEvidence({ db: env.ACCOUNT_DB, control: env.CONTROL }, null, "same-exact-evidence", async () => {
            if (action === "uncertain-evidence") throw new Error("lost replies are ambiguous");
          });
          return Response.json(true);
        } catch (cause) {
          return Response.json({ error: cause.code ?? cause.message });
        }
      }
      case "reserve-deletion": {
        const control = {
          get: (...args) => env.CONTROL.get(...args),
          head: (...args) => env.CONTROL.head(...args),
          put: (key, ...args) => {
            if (key.startsWith("relay-suppression/deletion/v1/")) throw new Error("fixture interrupted deletion");
            return env.CONTROL.put(key, ...args);
          },
        };
        try {
          await writeAccountDeletionForBackup(control, account, now);
          return Response.json(false);
        } catch (cause) {
          return Response.json(cause.message === "fixture interrupted deletion");
        }
      }
      case "deletion-marker":
        return Response.json(await env.CONTROL.head("relay-suppression/deletion/v1/" + account) !== null);
      case "gate": return Response.json(await readyRestoreGate({ control: env.CONTROL, db: env.TARGET_DB }));
      case "stage": case "restore-next": case "reconcile-next": case "accept": case "accept-with-late-deletion": {
        let lateDeletionBlocked = false;
        const control = action === "accept-with-late-deletion" ? {
          get: (...args) => env.CONTROL.get(...args),
          list: (...args) => env.CONTROL.list(...args),
          put: async (key, value, options) => {
            if (key === "relay-restore-interlock/v1" && value.includes('"state":"ready"')) {
              try {
                await writeAccountDeletionForBackup(env.CONTROL, account, now);
              } catch (cause) {
                lateDeletionBlocked = cause.message === "relay_backup_publication_unavailable";
              }
            }
            return env.CONTROL.put(key, value, options);
          },
        } : env.CONTROL;
        const store = { ...archive(env), control, target: env.TARGET_DB };
        const hour = requestedHour ?? policy.hour;
        try {
          if (action === "stage") return Response.json(await stageNextRestoreChunk(store, generation, hour, policy, () => now));
          if (action === "restore-next") return Response.json(await applyNextRestoreChunk(store, generation, hour, () => now,
            chunk => env.RESTORED_ROUTERS.getByName(chunk.router.name).restore(chunk.table, JSON.stringify(chunk.rows))));
          if (action === "reconcile-next") return Response.json(await reconcileNextRestoredAccount(store, generation, hour,
            async () => {}, async () => {}, async (id, pin) => id === account &&
              pin.challenge === approvedPin?.challenge && pin.locationDigest === approvedPin?.locationDigest &&
              pin.locationSequence === approvedPin?.locationSequence, Date.now() + 6_000));
          await acceptRestoredRelay(store, generation, hour, now);
          return Response.json(action === "accept-with-late-deletion" ? { lateDeletionBlocked } : true);
        } catch (cause) {
          return Response.json({ error: cause.code ?? cause.message });
        }
      }
      case "restored-endpoints":
        return Response.json(JSON.parse(await env.RESTORED_ROUTERS.getByName(account).backupSourcePage("endpoints", null)).rows);
      case "delete": return Response.json(await writeAccountDeletionForBackup(env.CONTROL, account, now));
      case "revoke": return Response.json(await recordEndpointRevocation(env.CONTROL, account, endpoint, now));
      case "verify-restore": {
        const rows = [];
        await verifyRestoreArchive({ ...archive(env), control: env.CONTROL }, policy.hour, policy, () => now,
          chunk => rows.push(chunk));
        return Response.json(rows);
      }
      case "insert-during-next-capture":
        await env.ROUTERS.getByName(account).insertAccountDuringNextCapture(endpoint);
        return Response.json(true);
      case "write-during-next-validation":
        await env.ROUTERS.getByName(account).writeDuringNextValidation(account);
        return Response.json(true);
      case "complete-registration":
        return Response.json(await completePendingLifecycleRegistration(env.ACCOUNT_DB, env.CONTROL, account));
      case "seed":
        await env.ROUTERS.getByName(account).seed(endpoint, mutate);
        return Response.json(true);
      case "step": {
        const job = env.JOB.getByName("scheduled");
        let result;
        for (let i = 0; i < 5; i++) {
          result = await job.step();
          if (result !== "continue") break;
        }
        return Response.json(result);
      }
      case "verify": {
        const receipt = await publishedBackup(env.CONTROL, policy.hour, now);
        if (!receipt) return Response.json(null);
        const chunks = [];
        await verifyBackup(archive(env), receipt, now, chunk => { chunks.push(chunk); });
        return Response.json(chunks);
      }
    }
  } };
`;

async function fixture(t, quiesce = false, persistence) {
  const { outputFiles } = await build({
    stdin: { resolveDir: process.cwd(), contents: source },
    external: ["cloudflare:workers"], bundle: true, platform: "node", format: "esm", write: false,
  });
  const options = convertV4MiniflareOptions({
    compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
    modules: true, script: outputFiles[0].text, d1Databases: { ACCOUNT_DB: "backup-run", TARGET_DB: "isolated-restore" },
    r2Buckets: { EXPORTS: "export", KEYS: "keys", CONTROL: "control" },
    durableObjects: { JOB: { className: "BackupJob", useSQLite: true }, ROUTERS: { className: "Router", useSQLite: true },
      RESTORED_ROUTERS: { className: "RestoredRouter", useSQLite: true } },
    bindings: { WRAPPING_KEY: randomBytes(32).toString("base64url"), QUIESCE: quiesce },
    ...(persistence ? { resourcePersistencePath: join(persistence, "resources"),
      isolatedResourcePersistencePath: join(persistence, "workers") } : {}),
  });
  let relay = new Miniflare(options);
  t.after(() => relay.dispose());
  await migrate(relay);
  await migrate(relay, "TARGET_DB");
  const db = await relay.getD1Database("ACCOUNT_DB");
  const call = async (action, options = {}) => {
    const response = await relay.dispatchFetch("https://relay.example", {
      method: "POST", body: JSON.stringify({ action, account, ...options }),
    });
    const body = await response.text();
    assert.equal(response.status, 200, body);
    return JSON.parse(body);
  };
  await call("initialize");
  return {
    db, call, target: await relay.getD1Database("TARGET_DB"), control: await relay.getR2Bucket("CONTROL"),
    async restart() {
      assert.ok(persistence);
      await relay.dispose();
      relay = new Miniflare(options);
      return relay.getD1Database("TARGET_DB");
    },
  };
}

async function finish(call) {
  for (let i = 0; i < 85; i++) {
    const result = await call("step");
    if (result !== "continue") return result;
  }
  assert.fail("backup did not finish within the local step budget");
}

test("a resumable backup includes D1 and router state at the same checkpoint, excluding a suppressed account", async t => {
  const { db, call } = await fixture(t);
  for (const id of [account, deleted]) {
    await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(id, id).run();
  }
  await call("seed", { endpoint: "active-server" });
  await call("seed", { account: deleted, endpoint: "deleted-server" });
  await call("delete", { account: deleted });
  assert.equal(await call("step"), "continue");
  assert.equal(await call("verify"), null);
  assert.equal(await finish(call), "complete");
  const chunks = await call("verify");
  assert.deepEqual(chunks.map(chunk => chunk.table), ["endpoints", "accounts"]);
  assert.equal(chunks[0].rows[0].row.id, "active-server");
  assert.equal(chunks[1].rows[0].id, account);
  assert.doesNotMatch(JSON.stringify(chunks), new RegExp(deleted));
  assert.equal(await call("step"), "complete");
});

test("a router mutation between its export and final checkpoint prevents publication", async t => {
  const { db, call } = await fixture(t);
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
  await call("seed", { endpoint: "new-server", mutate: true });
  assert.equal(await finish(call), "retry-hour");
  assert.equal(await call("verify"), null);
  assert.equal(await finish(call), "complete");
  const chunks = await call("verify");
  assert.equal(chunks[0].rows[0].row.revision, 1);
});

test("an old backup rechecks current deletion and revocation before emitting isolated restore records", async t => {
  const { db, call } = await fixture(t);
  const revokedEndpoint = "a".repeat(64);
  const deletedEndpoint = "b".repeat(64);
  for (const id of [account, deleted]) {
    await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(id, id).run();
  }
  await call("seed", { endpoint: revokedEndpoint });
  await call("seed", { account: deleted, endpoint: deletedEndpoint });
  await db.prepare("INSERT INTO login_sessions VALUES (?, ?, ?)").bind("session", account, hour + 1000).run();
  assert.equal(await finish(call), "complete");
  await call("revoke", { endpoint: revokedEndpoint });
  await call("delete", { account: deleted });
  const restored = await call("verify-restore");
  assert.equal(restored.find(chunk => chunk.table === "endpoints").rows[0].row.relay_enabled, 0);
  assert.deepEqual(restored.find(chunk => chunk.table === "accounts").rows.map(row => row.id), [account]);
  assert.equal(restored.some(chunk => chunk.table === "login_sessions"), false);
  assert.doesNotMatch(JSON.stringify(restored), new RegExp(deletedEndpoint));
});

async function advanceRestore(call, action, result) {
  for (let i = 0; i < 100; i++) {
    const state = await call(action);
    assert.equal(typeof state, "string", JSON.stringify(state));
    if (state === result) return;
  }
  assert.fail("restore did not complete within the step budget");
}

test("a verified archive imports into a fresh D1 and account router namespace before acceptance", async t => {
  const { db, call, target } = await fixture(t);
  const endpoint = "a".repeat(64);
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
  await db.prepare("INSERT INTO passkeys VALUES ('archived-passkey', ?, ?, 0)").bind(account, [0, 255, 128]).run();
  await call("seed", { endpoint });
  assert.equal(await finish(call), "complete");
  await call("revoke", { endpoint });
  await call("pause");
  assert.equal(await call("gate"), null);
  assert.deepEqual(await call("accept"), { error: "relay_restore_verification_failed" });
  await advanceRestore(call, "stage", "staged");
  assert.equal(await call("gate"), null);
  assert.deepEqual(await call("restore-next", { requestedHour: hour + 3_600_000 }), { error: "relay_restore_verification_failed" });
  await advanceRestore(call, "restore-next", "done");
  assert.equal(await call("gate"), null);
  assert.deepEqual(await call("reconcile-next", { requestedHour: hour + 3_600_000 }), { error: "relay_restore_verification_failed" });
  await advanceRestore(call, "reconcile-next", "verified");
  assert.equal(await call("gate"), null);
  assert.deepEqual(await call("accept", { requestedHour: hour + 3_600_000 }), { error: "relay_restore_verification_failed" });
  assert.deepEqual(await call("accept-with-late-deletion"), { lateDeletionBlocked: true });
  assert.deepEqual(await call("gate"), { generation });
  assert.deepEqual(await call("accept", { requestedHour: hour + 3_600_000 }), { error: "relay_restore_verification_failed" });
  assert.equal(await call("accept"), true);
  assert.equal(await call("deletion-marker"), false);
  assert.equal((await call("restored-endpoints"))[0].row.relay_enabled, 0);
  assert.deepEqual(await target.prepare("SELECT hex(public_key) AS public_key FROM passkeys").first(), { public_key: "00FF80" });
});

for (const phase of ["stage", "restore-next"]) test("a partial restore requires fresh storage after deletion during " + phase, async t => {
  const { db, call } = await fixture(t);
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
  await call("seed", { endpoint: "a".repeat(64) });
  assert.equal(await finish(call), "complete");
  await call("pause");
  if (phase === "restore-next") await advanceRestore(call, "stage", "staged");
  assert.equal(await call(phase), phase === "stage" ? "checked" : "applied");
  assert.equal(await call("reserve-deletion"), true);
  assert.equal(await call("deletion-marker"), false);
  assert.deepEqual(await call(phase), { error: "relay_restore_fresh_target_required" });
  assert.equal(await call("deletion-marker"), true);
  assert.equal(await call("gate"), null);
});

test("paused restore waits for ambiguous live evidence until the exact source retry confirms it", async t => {
  const { db, call } = await fixture(t);
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
  assert.equal(await finish(call), "complete");
  assert.deepEqual(await call("uncertain-evidence"), { error: "lost replies are ambiguous" });
  await call("pause");
  assert.deepEqual(await call("stage"), { error: "relay_restore_live_evidence_pending" });
  assert.deepEqual(await call("confirmed-evidence"), { error: "relay_restore_unavailable" });
  assert.deepEqual(await call("stage"), { error: "relay_restore_live_evidence_pending" });
  await call("resume-source-fixture");
  assert.equal(await call("confirmed-evidence"), true);
  await call("pause");
  await advanceRestore(call, "stage", "staged");
  assert.equal(await call("gate"), null);
});

test("restore requires the canonical router pin for an otherwise current lease adoption", async t => {
  const { db, call, control } = await fixture(t);
  const anchor = "a".repeat(64);
  const authority = "fixture-authority";
  const pin = { challenge: "fixture-challenge", locationDigest: "b".repeat(64), locationSequence: 1 };
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
  await db.prepare(`INSERT INTO account_write_leases (account_id, anchor, authority_key, relay_origin,
    location_digest, location_sequence, adoption_challenge, adopted_at) VALUES (?, ?, ?, ?, ?, ?, ?, 1000)`)
    .bind(account, anchor, authority, "https://relay.example", pin.locationDigest, pin.locationSequence, pin.challenge).run();
  const adoption = JSON.stringify({ account: anchor, adoptedAt: 1000, challenge: pin.challenge, leaseProtocol: 1,
    locationDigest: pin.locationDigest, locationSequence: pin.locationSequence, relayAccountId: account, relayOrigin: "https://relay.example" });
  const adoptionDigest = createHash("sha256").update("myterm-account-v1:relay-write-lease-adoption\0").update(adoption).digest("hex");
  await control.put("relay-write-leases/adopted/v1/" + account, "", { customMetadata: { adoptionDigest, authority } });
  assert.equal(await finish(call), "complete");
  await call("pause");
  await advanceRestore(call, "stage", "staged");
  await advanceRestore(call, "restore-next", "done");
  const leaseFailure = { error: "relay_restore_newer_lease_missing" };
  assert.deepEqual(await call("reconcile-next"), leaseFailure);
  assert.deepEqual(await call("reconcile-next", { approvedPin: { ...pin, locationSequence: 2 } }), leaseFailure);
  assert.equal(await call("gate"), null);
  assert.equal(await call("reconcile-next", { approvedPin: pin }), "checked");
  await advanceRestore(call, "reconcile-next", "verified");
  assert.equal(await call("accept"), true);
});

test("an older backup without newer witnessed directory ciphertext never opens the isolated target", async t => {
  const { db, call, target } = await fixture(t);
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
  await db.prepare("INSERT INTO opaque_account_state VALUES (?, 1, 'archived-ciphertext')").bind(account).run();
  assert.equal(await finish(call), "complete");
  await call("current-witness");
  await call("pause");
  assert.deepEqual(await call("stage"), { error: "relay_restore_newer_state_missing" });
  assert.equal(await call("gate"), null);
  assert.deepEqual(await call("accept"), { error: "relay_restore_verification_failed" });
  assert.equal(await target.prepare("SELECT 1 FROM opaque_account_state").first(), null);
});

test("continuous D1 mutations across sixteen accounts defer only during the bounded retry checkpoint", async t => {
  const { db, call } = await fixture(t, true);
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
  await db.prepare("INSERT INTO opaque_account_state VALUES (?, 1, 'ciphertext')").bind(account).run();
  const identities = [account];
  for (let index = 2; index <= 16; index++) {
    const id = "12345678-1234-4567-8000-" + index.toString(16).padStart(12, "0");
    identities.push(id);
    await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(id, id).run();
    await db.prepare("INSERT INTO opaque_account_state VALUES (?, 1, 'ciphertext')").bind(id).run();
  }
  let running = true;
  let allowed = 0;
  let deferred = 0;
  let firstDeferral;
  let lastDeferral;
  const background = (async () => {
    while (running) {
      try {
        const id = identities[(allowed + deferred) % identities.length];
        await db.prepare("UPDATE opaque_account_state SET revision = revision + 1 WHERE account_id = ?").bind(id).run();
        allowed++;
      } catch (cause) {
        if (!String(cause).includes("relay_backup_write_quiesced")) throw cause;
        const deferredAt = performance.now();
        firstDeferral ??= deferredAt;
        lastDeferral = deferredAt;
        deferred++;
      }
    }
  })();
  const started = performance.now();
  try {
    assert.equal(await finish(call), "retry-hour");
    assert.equal(await call("verify"), null);
    assert.equal(await finish(call), "complete");
    assert.ok((await call("verify")).some(chunk => chunk.table === "opaque_account_state"));
    assert.ok(allowed > 0);
    assert.ok(deferred > 0);
    assert.equal(await db.prepare("SELECT owner FROM relay_backup_write_lease").first(), null);
  } finally {
    running = false;
    await background;
  }
  await db.prepare("UPDATE opaque_account_state SET revision = revision + 1").run();
  assert.ok(lastDeferral - firstDeferral < 30_000);
  t.diagnostic(JSON.stringify({
    allowed, deferred, durationMs: Math.round(performance.now() - started),
    observedDeferralMs: Math.round(lastDeferral - firstDeferral), accounts: identities.length,
  }));
});

test("expired forwarding permanently fences and purges only the retired source, even from an older archive", async t => {
  const { db, call } = await fixture(t);
  for (const id of [account, deleted]) {
    await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(id, id).run();
  }
  assert.equal(await finish(call), "complete");
  await call("retire-source");
  assert.equal(await call("purge-source-before"), false);
  assert.ok(await db.prepare("SELECT id FROM accounts WHERE id = ?").bind(account).first());
  const restored = await call("verify-restore");
  assert.deepEqual(restored.find(chunk => chunk.table === "accounts").rows.map(row => row.id), [deleted]);
  assert.equal(await call("purge-source-retry"), "private partition unavailable");
  assert.ok(await db.prepare("SELECT id FROM accounts WHERE id = ?").bind(account).first());
  assert.equal(await call("purge-source"), true);
  assert.equal(await db.prepare("SELECT id FROM accounts WHERE id = ?").bind(account).first(), null);
  assert.ok(await db.prepare("SELECT id FROM accounts WHERE id = ?").bind(deleted).first());
  assert.deepEqual(await call("verify-restore"), restored);
});

test("a real persisted archive restores the same protected records after replacing the Workerd process", async t => {
  const directory = await mkdtemp(join(tmpdir(), "myterm-relay-backup-restart-"));
  try {
    const { db, call, restart } = await fixture(t, false, directory);
    const endpoint = "a".repeat(64);
    await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
    await db.prepare("INSERT INTO passkeys VALUES ('persisted-passkey', ?, ?, 0)").bind(account, [255, 128, 0]).run();
    await call("seed", { endpoint });
    assert.equal(await finish(call), "complete");
    const before = await call("verify");
    const target = await restart();
    assert.deepEqual(await call("verify"), before);
    await call("pause");
    await advanceRestore(call, "stage", "staged");
    await advanceRestore(call, "restore-next", "done");
    await advanceRestore(call, "reconcile-next", "verified");
    assert.equal(await call("gate"), null);
    assert.equal(await call("accept"), true);
    assert.deepEqual(await call("gate"), { generation });
    assert.equal(await target.prepare("SELECT hex(public_key) FROM passkeys").first("hex(public_key)"), "FF8000");
    assert.equal((await call("restored-endpoints"))[0].row.id, endpoint);
  } finally {
    t.after(() => rm(directory, { recursive: true, force: true }));
  }
});

test("a router roster change during optimistic precapture aborts before publishing the frozen D1 checkpoint", async t => {
  const { db, call } = await fixture(t, true);
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
  await call("seed", { endpoint: "current-router" });
  assert.equal(await call("step"), "continue");
  await db.prepare("UPDATE accounts SET user_handle = ? WHERE id = ?").bind("changed-after-start", account).run();
  assert.equal(await finish(call), "retry-hour");

  // This account sorts before the router whose snapshot creates it, so the
  // precapture traversal will not discover it. The frozen roster must catch it.
  const earlier = "12345678-1234-4567-8000-000000000000";
  await call("insert-during-next-capture", { endpoint: earlier });
  assert.equal(await finish(call), "retry-hour");
  assert.equal(await call("verify"), null);
  assert.equal(await db.prepare("SELECT owner FROM relay_backup_write_lease").first(), null);

  assert.equal(await finish(call), "complete");
  const records = await call("verify");
  assert.deepEqual(records.filter(chunk => chunk.table === "accounts").flatMap(chunk => chunk.rows).map(row => row.id),
    [account, earlier]);
});

test("fallback releases the write lease before router validation and publishes the earlier D1 checkpoint", async t => {
  const { db, call } = await fixture(t, true);
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account).run();
  await db.prepare("INSERT INTO opaque_account_state VALUES (?, 1, 'frozen-checkpoint')").bind(account).run();
  assert.equal(await call("step"), "continue");
  await db.prepare("UPDATE accounts SET user_handle = ? WHERE id = ?").bind("changed-after-start", account).run();
  assert.equal(await finish(call), "retry-hour");

  await call("write-during-next-validation");
  assert.equal(await finish(call), "complete");
  assert.equal(await db.prepare("SELECT owner FROM relay_backup_write_lease").first(), null);
  assert.deepEqual(await db.prepare("SELECT revision, ciphertext FROM opaque_account_state").first(),
    { revision: 2, ciphertext: "after-checkpoint" });
  const state = (await call("verify")).find(chunk => chunk.table === "opaque_account_state");
  assert.deepEqual(state.rows, [{ account_id: account, revision: 1, ciphertext: "frozen-checkpoint" }]);
});

test("neither optimistic nor fallback backup publishes a registration with unfinished lifecycle evidence", async t => {
  const { db, call } = await fixture(t, true);
  await db.batch([
    db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, 1000)").bind(account, account),
    db.prepare("INSERT INTO passkeys VALUES ('pending-passkey', ?, ?, 0)").bind(account, [255, 128, 0]),
    db.prepare("INSERT INTO relay_pending_lifecycle_registration VALUES (?, 1000, NULL)").bind(account),
  ]);
  for (let attempt = 0; attempt < 2; attempt++) {
    assert.equal(await finish(call), "retry-hour");
    assert.equal(await call("verify"), null);
    assert.equal(await db.prepare("SELECT owner FROM relay_backup_write_lease").first(), null);
  }

  const lifecycle = await call("complete-registration");
  assert.equal(lifecycle.state.registeredAt, 1000);
  assert.equal(await db.prepare("SELECT account_id FROM relay_pending_lifecycle_registration").first(), null);
  assert.equal(await finish(call), "complete");
  const chunks = await call("verify");
  assert.deepEqual(chunks.map(chunk => chunk.table), ["passkeys", "accounts"]);
  assert.equal(chunks[0].rows[0].account_id, account);
  assert.equal(chunks[1].rows[0].id, account);
});
