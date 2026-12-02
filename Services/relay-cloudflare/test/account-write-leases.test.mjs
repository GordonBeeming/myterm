import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, randomBytes, randomUUID, sign, verify } from "node:crypto";
import { test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";
import { migrate } from "./migrations.mjs";

const origin = "https://relay.example";
const purposes = {
  request: "relay-write-lease-adoption-request",
  adoption: "relay-write-lease-adoption",
  offer: "relay-write-lease-offer",
  grant: "relay-write-lease",
};
const message = (purpose, text) => Buffer.concat([Buffer.from("myterm-account-v1:" + purpose + "\0"), Buffer.from(text)]);
const publicKey = (pair) => pair.publicKey.export({ format: "der", type: "spki" }).subarray(-32).toString("base64url");
const token = () => randomBytes(32).toString("base64url");
const digest = (purpose, statement) => createHash("sha256")
  .update(message(purpose, Buffer.from(statement.statement, "base64url"))).digest("hex");
function signed(purpose, fields, pair) {
  const text = JSON.stringify(fields);
  return {
    statement: Buffer.from(text).toString("base64url"),
    signature: sign(null, message(purpose, text), pair.privateKey).toString("base64url"),
  };
}
function unpack(purpose, proof, key) {
  const text = Buffer.from(proof.statement, "base64url");
  const der = Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(key, "base64url")]);
  assert.ok(verify(null, message(purpose, text), { key: der, format: "der", type: "spki" },
    Buffer.from(proof.signature, "base64url")));
  return JSON.parse(text);
}

async function setup(t) {
  // Exercise storage directly. Endpoint authentication is tested by the normal router.
  const { outputFiles } = await build({
    stdin: { resolveDir: process.cwd(), contents: `
      import { adoptWriteLeases, offerWriteLease, installWriteLease, witnessedLeaseEnded, writeLeaseGate } from "./src/account-write-leases";
      import { acknowledgeOperation, enqueueOperation, listOperations, readState, writeState } from "./src/account-storage";
      import { sourceMoveStorage, sourceRelayStorageDigests } from "./src/move-source-storage";
      import { sourceFence } from "./src/move-source";
      export default { async fetch(request, env) {
        const { scope, body } = await request.json();
        const store = { db: env.ACCOUNT_DB, control: env.SECURITY_CONTROL };
        const path = new URL(request.url).pathname;
        if (path === "/ack-unpublished" || path === "/install-unpublished") {
          const bucket = store.control;
          store.control = new Proxy(bucket, { get(object, name) {
            if (name === "put") return async () => null;
            return object[name].bind(object);
          } });
        }
        if (path === "/state-unpublished" || path === "/leased-enqueue-unpublished") {
          const bucket = store.control;
          store.control = new Proxy(bucket, { get(object, name) {
            if (name === "put") return async (key, value, options) => JSON.parse(value).state === "committed"
              ? null : bucket.put(key, value, options);
            return object[name].bind(object);
          } });
        }
        const inbox = { ...store, accountId: scope.accountId, actorId: body?.actorId };
        switch (path) {
          case "/adopt": return adoptWriteLeases(store, scope, body, () => true);
          case "/offer": return offerWriteLease(store, scope);
          case "/gate": {
            const lease = await writeLeaseGate(store, scope);
            return Response.json({ renewal: lease?.renewal ?? null }, { status: lease ? 200 : 409 });
          }
          case "/ended": {
            const lease = await writeLeaseGate(store, scope);
            return Response.json(!!lease && await witnessedLeaseEnded(store.db, lease, body.deadline));
          }
          case "/write-after-restore": {
            const lease = await writeLeaseGate(store, scope);
            if (!lease) return Response.json(null, { status: 409 });
            const { renewal, expiresAt, offerDigest } = body.restore;
            await store.db.prepare("UPDATE account_write_leases SET renewal = ?, expires_at = ?, offer_digest = ? WHERE account_id = ?")
              .bind(renewal, expiresAt, offerDigest, scope.accountId).run();
            return writeState(store.db, store.control, scope.accountId, body, () => {}, lease);
          }
          case "/write-after-generation": {
            const lease = await writeLeaseGate(store, scope);
            if (!lease) return Response.json(null, { status: 409 });
            await store.db.prepare("INSERT INTO relay_restore_control VALUES (1, ?)").bind(body.generation).run();
            return writeState(store.db, store.control, scope.accountId, body, () => {}, lease);
          }
          case "/state": return readState(store.db, store.control, scope.accountId);
          case "/state-write":
          case "/state-unpublished": {
            const lease = await writeLeaseGate(store, scope);
            if (!lease) return Response.json(null, { status: 409 });
            return writeState(store.db, store.control, scope.accountId, body, () => {}, lease);
          }
          case "/install-unpublished":
          case "/install": return installWriteLease(store, scope, body);
          case "/enqueue": return enqueueOperation(inbox, body, Date.now(), () => true, () => false, () => {});
          case "/leased-enqueue":
          case "/leased-enqueue-unpublished":
          case "/leased-ack": {
            const lease = await writeLeaseGate(store, scope);
            if (!lease) return Response.json(null, { status: 409 });
            return path === "/leased-ack" ? acknowledgeOperation({ ...inbox, lease }, body, () => {})
              : enqueueOperation({ ...inbox, lease }, body, Date.now(), () => true, () => false, () => {});
          }
          case "/inbox-list": {
            const response = await listOperations(inbox, body, Date.now(), () => true, () => {});
            return typeof response === "function" ? response() : response;
          }
          case "/ack":
          case "/ack-unpublished": return acknowledgeOperation(inbox, body, () => {});
          case "/source": return sourceMoveStorage(store.db, store.control, scope.accountId, body.actorId,
            { endpointId: body.actorId, requestId: body.requestId, ticketDigest: body.ticketDigest, section: "inboxAcknowledgements",
              ...body.after && { after: body.after } }, () => {}, () => Response.error());
          case "/digest": {
            const fence = await sourceFence(store.db, scope.accountId);
            const digests = await sourceRelayStorageDigests(store.db, store.control, scope.accountId, fence, body.count);
            return Response.json(digests ?? null);
          }
        }
        return new Response(null, { status: 404 });
      } };
    ` },
    bundle: true, platform: "node", format: "esm", write: false,
  });
  const relay = new Miniflare(convertV4MiniflareOptions({
    compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
    modules: true, script: outputFiles[0].text,
    d1Databases: { ACCOUNT_DB: "leases" }, r2Buckets: { SECURITY_CONTROL: "leases" },
  }));
  t.after(() => relay.dispose());
  await migrate(relay);
  return {
    db: await relay.getD1Database("ACCOUNT_DB"),
    control: await relay.getR2Bucket("SECURITY_CONTROL"),
    async action(path, scope, body) {
      const result = await relay.dispatchFetch(origin + path, {
        method: "POST", body: JSON.stringify({ scope, body }),
      });
      return { status: result.status, body: await result.json() };
    },
  };
}

async function location(db) {
  const relayAccountId = randomUUID();
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, ?)").bind(relayAccountId, token(), Date.now()).run();
  const founder = generateKeyPairSync("ed25519");
  const authority = generateKeyPairSync("ed25519");
  const founderKey = publicKey(founder);
  const genesis = signed("genesis", { authority: publicKey(authority), firstClient: founderKey, nonce: token() }, founder);
  const account = digest("genesis", genesis);
  const receipt = signed("relay-location", {
    account, previous: account, relayAccountId, relayOrigin: origin, sequence: 0,
  }, authority);
  const binding = {
    locationDigest: digest("relay-location", receipt), locationSequence: 0, relayAccountId, relayOrigin: origin,
  };
  const challenge = token();
  return {
    binding, account, authority,
    scope: { anchor: account, founderKey, origin, accountId: relayAccountId,
      location: { digest: binding.locationDigest, sequence: binding.locationSequence } },
    adopt(expiresAt = Date.now() + 30_000) {
      return { endpointId: token(), genesis, location: receipt, proof: signed(purposes.request, {
        account, challenge, expiresAt, leaseProtocol: 1, ...binding,
      }, authority) };
    },
    grant(offer, expiresAt, renewal) {
      return { endpointId: token(), proof: signed(purposes.grant, {
        account, expiresAt, locationDigest: binding.locationDigest, locationSequence: binding.locationSequence,
        offerDigest: digest(purposes.offer, offer), relayAccountId, relayOrigin: origin, renewal,
      }, authority) };
    },
  };
}

test("adoption and monotonic renewal protect the SQL write, and a restored gate cannot be recreated", async (t) => {
  const { db, action } = await setup(t);
  const { scope, adopt, grant, binding, account } = await location(db);
  const other = await location(db);
  const insertState = (accountId) => db.prepare("INSERT INTO opaque_account_state VALUES (?, 1, 'legacy')").bind(accountId).run();
  await insertState(other.scope.accountId);
  const adoptionRequest = adopt();
  assert.equal((await action("/adopt", other.scope, adoptionRequest)).status, 401);
  const adopted = await action("/adopt", scope, adoptionRequest);
  assert.equal(adopted.status, 200);
  const adoption = unpack(purposes.adoption, adopted.body.adoption, adopted.body.signingKey);
  assert.equal(adoption.account, account);
  assert.equal(adoption.leaseProtocol, 1);
  assert.equal(adoption.locationDigest, binding.locationDigest);
  assert.deepEqual(await action("/adopt", scope, adoptionRequest), adopted);
  assert.equal((await action("/ended", scope, { deadline: Date.now() - 60_000 })).body, true);
  assert.equal((await action("/ended", scope, { deadline: Date.now() + 60_000 })).body, false);
  await assert.rejects(insertState(scope.accountId), /relay_write_lease_required/);

  const offered = await action("/offer", scope);
  assert.equal(offered.status, 200);
  assert.equal(offered.body.renewal, 0);
  assert.equal(offered.body.expiresAt, null);
  assert.deepEqual(await action("/offer", scope), offered);
  const fields = unpack(purposes.offer, offered.body.offer, offered.body.signingKey);
  assert.equal(fields.expiresAt - fields.issuedAt, 60_000);
  assert.equal(fields.leaseExpiresAt - fields.issuedAt, 600_000);
  assert.equal((await action("/install", scope, grant(offered.body.offer, fields.leaseExpiresAt + 1, 2))).status, 409);
  const grantRequest = grant(offered.body.offer, fields.leaseExpiresAt, 2);
  const installed = await action("/install", scope, grantRequest);
  assert.deepEqual(installed, { status: 200, body: { expiresAt: fields.leaseExpiresAt, renewal: 2 } });
  assert.deepEqual(await action("/install", scope, grantRequest), installed);
  assert.equal((await action("/ended", scope, { deadline: Date.now() - 60_000 })).body, false);
  await insertState(scope.accountId);
  const beforeExpiry = await action("/offer", scope);
  const next = unpack(purposes.offer, beforeExpiry.body.offer, beforeExpiry.body.signingKey);
  assert.equal((await action("/install", scope, grant(beforeExpiry.body.offer, next.leaseExpiresAt, 1))).status, 409);

  const stateWrite = db.prepare("UPDATE opaque_account_state SET revision = 2 WHERE account_id = ?").bind(scope.accountId);
  await db.prepare("UPDATE account_write_leases SET expires_at = CAST(unixepoch('subsec') * 1000 AS INTEGER) WHERE account_id = ?")
    .bind(scope.accountId).run();
  await assert.rejects(stateWrite.run(), /relay_write_lease_required/);
  await assert.rejects(db.prepare("INSERT INTO pending_operations VALUES (?, 'issuer', 'op', 'target', ?, 'data')")
    .bind(scope.accountId, Date.now() + 1_000).run(), /relay_write_lease_required/);
  await db.prepare("DELETE FROM account_write_leases WHERE account_id = ?").bind(scope.accountId).run();
  assert.equal((await action("/adopt", scope, adoptionRequest)).status, 409);
  assert.equal((await action("/offer", scope)).status, 409);
});

test("a queued leased write cannot cross a D1 restore generation", async t => {
  const { db, control, action } = await setup(t);
  const { scope, adopt, grant } = await location(db);
  assert.equal((await action("/adopt", scope, adopt())).status, 200);
  const offered = await action("/offer", scope);
  const { leaseExpiresAt } = unpack(purposes.offer, offered.body.offer, offered.body.signingKey);
  assert.equal((await action("/install", scope, grant(offered.body.offer, leaseExpiresAt, 1))).status, 200);
  const generation = "f".repeat(64);
  const result = await action("/write-after-generation", scope, { generation, expectedRevision: 0, ciphertext: "YQ" });
  assert.deepEqual(result, { status: 409, body: { error: "relay_write_lease_required" } });
  assert.equal(await db.prepare("SELECT revision FROM opaque_account_state WHERE account_id = ?").bind(scope.accountId).first(), null);
  await control.put("relay-restore-interlock/v1", JSON.stringify({ generation, state: "ready" }));
  assert.deepEqual(await action("/gate", scope), { status: 200, body: { renewal: 1 } });
});

test("witnessed opaque state rejects same-lease rollback and repairs only the exact interrupted write", async t => {
  const { db, control, action } = await setup(t);
  const { scope, adopt, grant } = await location(db);
  assert.equal((await action("/adopt", scope, adopt())).status, 200);
  const offered = await action("/offer", scope);
  const { leaseExpiresAt } = unpack(purposes.offer, offered.body.offer, offered.body.signingKey);
  assert.equal((await action("/install", scope, grant(offered.body.offer, leaseExpiresAt, 1))).status, 200);
  const first = { expectedRevision: 0, ciphertext: token() };
  assert.deepEqual(await action("/state-write", scope, first), { status: 200, body: { revision: 1 } });
  const second = { expectedRevision: 1, ciphertext: token() };
  assert.deepEqual(await action("/state-unpublished", scope, second),
    { status: 503, body: { error: "account_state_witness_unavailable" } });
  const key = "relay-write-leases/account-state/v1/" + scope.accountId;
  const pending = await (await control.get(key)).json();
  assert.equal(pending.state, "pending");
  assert.equal(pending.next.revision, 2);
  assert.equal(await db.prepare("SELECT revision FROM opaque_account_state WHERE account_id = ?").bind(scope.accountId).first("revision"), 2);
  assert.equal((await action("/state", scope)).status, 409);
  assert.equal((await action("/state-write", scope, { ...second, ciphertext: token() })).status, 409);
  assert.deepEqual(await action("/state-write", scope, second), { status: 200, body: { revision: 2 } });
  assert.deepEqual(await action("/state", scope), { status: 200, body: { revision: 2, ciphertext: second.ciphertext } });

  // Restore the opaque row alone while keeping the same valid lease and restore generation.
  await db.prepare("UPDATE opaque_account_state SET revision = 1, ciphertext = ? WHERE account_id = ?")
    .bind(first.ciphertext, scope.accountId).run();
  assert.deepEqual(await action("/gate", scope), { status: 200, body: { renewal: 1 } });
  assert.deepEqual(await action("/state", scope), { status: 409, body: { error: "account_state_witness_conflict" } });
  assert.equal((await action("/state-write", scope, second)).status, 409);
  assert.equal((await action("/state-write", scope, { expectedRevision: 1, ciphertext: token() })).status, 409);
  assert.equal(await db.prepare("SELECT revision FROM opaque_account_state WHERE account_id = ?").bind(scope.accountId).first("revision"), 1);
  await db.prepare("UPDATE opaque_account_state SET revision = 2 WHERE account_id = ?").bind(scope.accountId).run();
  assert.equal((await action("/state", scope)).status, 409);
  assert.equal((await action("/state-write", scope, { expectedRevision: 2, ciphertext: token() })).status, 409);
  assert.deepEqual(await (await control.get(key)).json(), { state: "committed", current: pending.next });
});

test("an expired adoption request and an expired offer cannot open a write window", async (t) => {
  const { db, action } = await setup(t);
  const { scope, adopt, grant } = await location(db);
  assert.equal((await action("/adopt", scope, adopt(Date.now() - 1))).status, 409);
  assert.equal((await action("/adopt", scope, adopt())).status, 200);
  const offered = await action("/offer", scope);
  const fields = unpack(purposes.offer, offered.body.offer, offered.body.signingKey);
  await db.prepare("UPDATE account_write_leases SET offer_issued_at = offer_issued_at - 60000 WHERE account_id = ?")
    .bind(scope.accountId).run();
  // Re-sign the corresponding expired offer via its canonical bytes to resolve
  // the exact stale SQL row, then present an otherwise valid grant for it.
  const expired = { ...fields, expiresAt: fields.expiresAt - 60_000,
    issuedAt: fields.issuedAt - 60_000, leaseExpiresAt: fields.leaseExpiresAt - 60_000 };
  const expiredOffer = { statement: Buffer.from(JSON.stringify(expired)).toString("base64url") };
  assert.equal((await action("/install", scope, grant(expiredOffer, expired.leaseExpiresAt, 1))).status, 409);
  assert.equal((await action("/offer", scope)).body.renewal, 0);
});

test("installed witness rejects an unexpired D1 rollback and permits only exact interrupted-publication repair", async (t) => {
  const { action, control, db } = await setup(t);
  const { scope, adopt, grant } = await location(db);
  const key = "relay-write-leases/installed/v1/" + scope.accountId;
  assert.equal((await action("/adopt", scope, adopt())).status, 200);
  assert.equal((await action("/offer", { ...scope, location: undefined })).status, 409);
  const nextGrant = async (ordinal) => {
    const offered = await action("/offer", scope);
    assert.equal(offered.status, 200);
    const { offer, signingKey } = offered.body;
    const { leaseExpiresAt } = unpack(purposes.offer, offer, signingKey);
    return grant(offer, leaseExpiresAt, ordinal);
  };
  const first = await nextGrant(1);
  assert.equal((await action("/install", scope, first)).status, 200);
  const firstWitness = await (await control.get(key)).json();
  assert.equal(firstWitness.renewal, 1);
  assert.ok(firstWitness.expiresAt > Date.now());
  const second = await nextGrant(2);
  assert.deepEqual(await action("/install-unpublished", scope, second),
    { status: 503, body: { error: "relay_write_lease_installation_unavailable" } });
  assert.deepEqual(await (await control.get(key)).json(), firstWitness);
  assert.equal(await db.prepare("SELECT renewal FROM account_write_leases WHERE account_id = ?").bind(scope.accountId).first("renewal"), 2);
  assert.equal((await action("/gate", scope)).status, 409);
  assert.equal((await action("/offer", scope)).status, 409);
  assert.equal((await action("/install", scope, first)).status, 409);
  assert.equal((await action("/install", scope, second)).status, 200);
  assert.deepEqual(await action("/gate", scope), { status: 200, body: { renewal: 2 } });
  const secondWitness = await (await control.get(key)).json();
  assert.equal(secondWitness.renewal, 2);
  assert.equal(secondWitness.locationDigest, scope.location.digest);
  assert.equal(secondWitness.adoptionDigest, firstWitness.adoptionDigest);

  // Restore an older lease which still has a valid expiry and the same adoption identity.
  assert.deepEqual(await action("/write-after-restore", scope, {
    restore: firstWitness, expectedRevision: 0, ciphertext: token(),
  }), { status: 409, body: { error: "relay_write_lease_required" } });
  assert.equal(await db.prepare("SELECT account_id FROM opaque_account_state WHERE account_id = ?").bind(scope.accountId).first(), null);
  assert.ok(firstWitness.expiresAt > Date.now());
  assert.equal((await action("/gate", scope)).status, 409);
  assert.equal((await action("/offer", scope)).status, 409);
  assert.equal((await action("/install", scope, first)).status, 409);
  assert.equal((await action("/install", scope, second)).status, 409);
  assert.deepEqual(await (await control.get(key)).json(), secondWitness);
});

test("the exact expired adoption proof recovers an earlier committed database gate", async (t) => {
  const { action, control, db } = await setup(t);
  const { scope, account, authority, binding, adopt } = await location(db);
  const expiresAt = Date.now() - 1_000;
  const request = adopt(expiresAt);
  const { challenge } = unpack(purposes.request, request.proof, publicKey(authority));
  const adoptedAt = expiresAt - 1_000;
  // Resume from the durable state after D1 committed and before R2 acknowledged it.
  await db.prepare(`INSERT INTO account_write_leases(account_id, anchor, authority_key, relay_origin,
    location_digest, location_sequence, adoption_challenge, adopted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`).bind(
    scope.accountId, account, publicKey(authority), origin, binding.locationDigest, binding.locationSequence, challenge, adoptedAt,
  ).run();
  const markerKey = "relay-write-leases/adopted/v1/" + scope.accountId;
  assert.equal(await control.head(markerKey), null);
  const recovered = await action("/adopt", scope, request);
  assert.equal(recovered.status, 200);
  assert.equal(unpack(purposes.adoption, recovered.body.adoption, recovered.body.signingKey).adoptedAt, adoptedAt);
  assert.deepEqual(await action("/adopt", scope, request), recovered);
  assert.ok(await control.head(markerKey));
});

test("adopted inbox detects rollback under the same lease and recovers an interrupted checkpoint publication", async (t) => {
  const { action, control, db } = await setup(t);
  const { scope, adopt, grant } = await location(db);
  assert.equal((await action("/adopt", scope, adopt())).status, 200);
  const offer = await action("/offer", scope);
  const { leaseExpiresAt } = unpack(purposes.offer, offer.body.offer, offer.body.signingKey);
  assert.equal((await action("/install", scope, grant(offer.body.offer, leaseExpiresAt, 1))).status, 200);

  const issuerEndpointId = "1".repeat(64);
  const targetEndpointId = "2".repeat(64);
  const operationId = randomBytes(16).toString("base64url");
  const expiresAt = Date.now() + 600_000;
  const ciphertext = token();
  const enqueue = { actorId: issuerEndpointId, targetEndpointId, operationId, expiresAt, ciphertext };
  const ack = { actorId: targetEndpointId, issuerEndpointId, operationId };
  const list = { actorId: targetEndpointId };
  const key = "relay-write-leases/inbox-mutation/v1/" + scope.accountId;
  const checkpoint = () => db.prepare("SELECT stamp FROM relay_inbox_mutation_checkpoint WHERE account_id = ?")
    .bind(scope.accountId).first("stamp");
  const denied = { status: 503, body: { error: "relay_inbox_checkpoint_unavailable" } };

  assert.deepEqual(await action("/leased-enqueue-unpublished", scope, enqueue), denied);
  const pending = await (await control.get(key)).json();
  assert.equal(pending.state, "pending");
  assert.equal(await checkpoint(), pending.next);
  assert.deepEqual(await action("/leased-enqueue", scope, enqueue), { status: 200, body: { queued: true } });
  assert.equal((await action("/inbox-list", scope, list)).body.operations.length, 1);
  assert.deepEqual(await (await control.get(key)).json(), { state: "committed", stamp: pending.next });
  assert.deepEqual(await action("/leased-ack", scope, ack), { status: 200, body: { acknowledged: true } });
  const afterAcknowledgement = await checkpoint();
  assert.notEqual(afterAcknowledgement, pending.next);
  assert.equal((await action("/inbox-list", scope, list)).body.operations.length, 0);

  // Simulate a crash after the next enqueue reserved R2 and before D1 ran.
  const abandoned = { state: "pending", prior: afterAcknowledgement, next: "a".repeat(64), intent: "b".repeat(64) };
  await control.put(key, JSON.stringify(abandoned));
  assert.deepEqual(await action("/inbox-list", scope, list), { status: 200, body: { operations: [], next: null } });
  assert.equal(await checkpoint(), abandoned.next);
  assert.deepEqual(await (await control.get(key)).json(), { state: "committed", stamp: abandoned.next });

  // Restore the inbox stamp from before the acknowledgement without changing the lease.
  await db.prepare("UPDATE relay_inbox_mutation_checkpoint SET stamp = ? WHERE account_id = ?")
    .bind(pending.next, scope.accountId).run();
  assert.equal((await action("/gate", scope)).status, 200);
  assert.deepEqual(await action("/inbox-list", scope, list), denied);
  assert.deepEqual(await action("/leased-ack", scope, ack), denied);
  assert.deepEqual(await action("/leased-enqueue", scope, enqueue), denied);
});

test("an acknowledged inbox item is fenced in SQL and exports identically before and after late R2 publication", async (t) => {
  const { action, control, db } = await setup(t);
  const { scope, adopt, grant, binding } = await location(db);
  const issuerEndpointId = "1".repeat(64);
  const actorId = "2".repeat(64);
  const operationId = randomBytes(16).toString("base64url");
  const expiresAt = Date.now() + 600_000;
  const acknowledgement = { actorId, issuerEndpointId, operationId };
  const queue = { actorId: issuerEndpointId, targetEndpointId: actorId, expiresAt,
    ciphertext: Buffer.from("private pending").toString("base64url") };
  assert.equal((await action("/adopt", scope, adopt())).status, 200);
  const offered = await action("/offer", scope);
  const fields = unpack(purposes.offer, offered.body.offer, offered.body.signingKey);
  assert.equal((await action("/install", scope, grant(offered.body.offer, fields.leaseExpiresAt, 1))).status, 200);
  assert.equal((await action("/enqueue", scope, { ...queue, operationId })).status, 201);
  assert.equal((await action("/ack", scope, { ...acknowledgement, actorId: issuerEndpointId })).status, 404);
  assert.equal((await action("/ack-unpublished", scope, acknowledgement)).status, 503);

  const prefix = "pending-operations/acknowledged/v1/" + scope.accountId + "/";
  const key = prefix + issuerEndpointId + "/" + operationId;
  assert.equal(await control.head(key), null);
  assert.equal(await db.prepare("SELECT count(*) AS count FROM pending_operations").first("count"), 0);
  assert.equal((await action("/enqueue", scope, { ...queue, operationId })).status, 409);

  const rejectedOperation = randomBytes(16).toString("base64url");
  assert.equal((await action("/enqueue", scope, { ...queue, operationId: rejectedOperation })).status, 201);
  await db.prepare("UPDATE account_write_leases SET expires_at = CAST(unixepoch('subsec') * 1000 AS INTEGER) WHERE account_id = ?")
    .bind(scope.accountId).run();
  assert.deepEqual(await action("/ack", scope, { ...acknowledgement, operationId: rejectedOperation }),
    { status: 409, body: { error: "relay_write_lease_required" } });
  assert.equal(await db.prepare("SELECT count(*) AS count FROM pending_operations").first("count"), 1);
  await assert.rejects(db.prepare("UPDATE inbox_acknowledgements SET expires_at = expires_at + 1 WHERE account_id = ?")
    .bind(scope.accountId).run(), /inbox_acknowledgement_immutable/);
  await assert.rejects(db.prepare("DELETE FROM inbox_acknowledgements WHERE account_id = ?")
    .bind(scope.accountId).run(), /inbox_acknowledgement_immutable/);

  const historical = Array.from({ length: 64 }, (_, index) => ({
    expiresAt, issuerEndpointId: index.toString(16).padStart(64, "0"), operationId: randomBytes(16).toString("base64url"),
    targetEndpointId: actorId,
  }));
  await Promise.all(historical.map(({ issuerEndpointId, operationId }) => control.put(prefix + issuerEndpointId + "/" + operationId, "", {
    customMetadata: { targetEndpointId: actorId, expiresAt: String(expiresAt) },
  })));
  const requestId = "a".repeat(64);
  const ticketDigest = "b".repeat(64);
  await db.prepare(`INSERT INTO source_move_fences VALUES (?, ?, ?, 'authorization', 'finish', ?, ?, 'key', ?,
    'authority', ?, 0, 'head', ?, 0, 1)`)
    .bind(scope.accountId, requestId, ticketDigest, scope.anchor, origin, binding.locationDigest, actorId, expiresAt).run();
  const source = { actorId, requestId, ticketDigest };
  const before = await action("/source", scope, source);
  const last = historical.at(-1);
  assert.deepEqual(before, { status: 200, body: { records: historical, version: 1,
    next: last.issuerEndpointId + "/" + last.operationId } });
  const nextSource = { ...source, after: before.body.next };
  const second = await action("/source", scope, nextSource);
  assert.deepEqual(second, { status: 200, body: { records: [
    { expiresAt, issuerEndpointId, operationId, targetEndpointId: actorId }], version: 1, next: null } });
  const computed = await action("/digest", scope, { count: 65 });
  assert.match(computed.body.inboxAcknowledgements, /^[a-f0-9]{64}$/);

  assert.deepEqual(await action("/ack", scope, acknowledgement), { status: 200, body: { acknowledged: true } });
  assert.equal((await control.head(key)).customMetadata.targetEndpointId, actorId);
  assert.deepEqual(await action("/ack", scope, acknowledgement), { status: 200, body: { acknowledged: true } });
  assert.deepEqual(await action("/source", scope, source), before);
  assert.deepEqual(await action("/source", scope, nextSource), second);
  assert.deepEqual(await action("/digest", scope, { count: 65 }), computed);
  assert.equal(await db.prepare("SELECT count(*) AS count FROM pending_operations").first("count"), 1);
});
