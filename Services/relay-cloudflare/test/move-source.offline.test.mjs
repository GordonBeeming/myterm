// offline: relay
import assert from "node:assert/strict";
import { createHash, randomBytes, sign, verify } from "node:crypto";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";
import { action, Endpoint } from "./endpoint-fixture.mjs";
import { migrate } from "./migrations.mjs";
import { VirtualAuthenticator } from "./virtual-authenticator.mjs";

const sourceOrigin = "https://source.example";
const destinationOrigin = "https://destination.example";
const token = (count) => randomBytes(count).toString("base64url");
const hash = (bytes) => createHash("sha256").update(bytes).digest("hex");
const message = (purpose, bytes) => Buffer.concat([Buffer.from("myterm-account-v1:" + purpose + "\0"), bytes]);
const digest = (purpose, signed) => hash(message(purpose, Buffer.from(signed.statement, "base64url")));
function signed(purpose, fields, signer) {
  const bytes = Buffer.from(JSON.stringify(fields));
  return { statement: bytes.toString("base64url"),
    signature: sign(null, message(purpose, bytes), signer.keys.privateKey).toString("base64url") };
}

async function fixture(t, origin, overlay = {}) {
  const manifest = JSON.parse(await readFile("wrangler.jsonc", "utf8"));
  const { bindings, ...runtime } = overlay;
  const relay = new Miniflare(convertV4MiniflareOptions({
    modules: true, scriptPath: "dist/index.js", compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
    d1Databases: { ACCOUNT_DB: "move-source-test" }, r2Buckets: { SECURITY_CONTROL: "move-source-test" },
    durableObjects: { ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true } },
    ratelimits: Object.fromEntries(manifest.ratelimits.map(({ name, ...binding }) => [name, binding])),
    bindings: {
      RELAY_CHANNEL: "self-hosted", RELAY_ORIGIN: origin, RELAY_RP_ID: new URL(origin).hostname,
      RELAY_REGISTRATION: "public", RELAY_REVISION: "0".repeat(40),
      RELAY_REGISTRATION_RATE_KEY: Buffer.alloc(32, 8).toString("base64url"),
      ...bindings,
    },
    ...runtime,
  }));
  t.after(() => relay.dispose());
  await migrate(relay);
  return relay;
}

function post(relay, origin, path, body, session) {
  return relay.dispatchFetch(origin + path, {
    method: "POST", headers: { "Content-Type": "application/json",
      ...(session ? { Authorization: "Bearer " + session } : {}) }, body: JSON.stringify(body),
  });
}

async function register(relay, origin) {
  const authenticator = new VirtualAuthenticator();
  const options = await post(relay, origin, "/v1/passkeys/register/options", {});
  assert.equal(options.status, 200);
  const { publicKey } = await options.json();
  const result = await post(relay, origin, "/v1/passkeys/register/finish", {
    challenge: publicKey.challenge, credential: authenticator.register(publicKey, origin),
  });
  assert.equal(result.status, 201);
  return { ...await result.json(), authenticator };
}

for (const leased of [false, true]) test(
  leased ? "an adopted source fence survives D1 rollback and releases only on exact ordered abort" :
    "source fence waits for storage, requires all live proofs, and releases only on ordered abort",
  { timeout: 120_000 }, async t => {
  const destination = await fixture(t, destinationOrigin);
  let waitForStorage;
  let reportStorageWaiting;
  let reportIdentityRequest;
  let redirectIdentity = false;
  let wrongPin = false;
  const delayedOperationId = token(16);
  const source = await fixture(t, sourceOrigin, {
    bindings: leased ? { RELAY_WRITE_LEASES_READY: "1" } : undefined,
    scriptPath: undefined,
    modules: [
      { type: "ESModule", path: "test/move-source-storage-probe.js", contents: `
        import worker, { AccountRouter as Router } from "../dist/index.js";
        export default worker;
        export class AccountRouter extends Router {
          constructor(state, env) {
            super(state, { ...env, SECURITY_CONTROL: {
              head: async key => {
                await env.STORAGE_PROBE.fetch("https://probe.example/", { method: "POST", body: key });
                return env.SECURITY_CONTROL.head(key);
              },
              get: (...args) => env.SECURITY_CONTROL.get(...args),
              list: (...args) => env.SECURITY_CONTROL.list(...args),
              put: (...args) => env.SECURITY_CONTROL.put(...args),
              delete: (...args) => env.SECURITY_CONTROL.delete(...args),
            } });
          }
        }
      ` },
      { type: "ESModule", path: "dist/index.js" },
    ],
    serviceBindings: { STORAGE_PROBE: async request => {
      if ((await request.text()).endsWith("/" + delayedOperationId) && waitForStorage) {
        reportStorageWaiting();
        await waitForStorage;
      }
      return new Response(null, { status: 204 });
    } },
    outboundService: async request => {
      assert.equal(request.url, destinationOrigin + "/v1/move-identity");
      assert.equal(request.headers.get("authorization"), null);
      reportIdentityRequest?.();
      if (redirectIdentity) return Response.redirect("https://elsewhere.example/v1/move-identity");
      if (wrongPin) return Response.json({ origin: destinationOrigin, signingKey: new Endpoint().publicKey });
      return destination.dispatchFetch(request.url);
    },
  });

  const owner = await register(source, sourceOrigin);
  const outsider = await register(source, sourceOrigin);
  const empty = await register(destination, destinationOrigin);
  const sourceAccountId = owner.accountId;
  const founder = new Endpoint();
  const ordering = new Endpoint();
  const server = new Endpoint();
  const genesis = signed("genesis", { authority: ordering.publicKey, firstClient: founder.publicKey, nonce: token(32) }, founder);
  const account = digest("genesis", genesis);
  const location = signed("relay-location", {
    account, previous: account, relayAccountId: sourceAccountId, relayOrigin: sourceOrigin, sequence: 0,
  }, ordering);
  const fromEndpoint = (endpoint, purpose, fields = {}, session) =>
    action(source, sourceOrigin, sourceAccountId, account, endpoint, purpose, fields, session);
  assert.equal((await fromEndpoint(founder, "genesis", { anchor: account, signingKey: founder.publicKey }, owner.session)).status, 201);
  assert.equal((await fromEndpoint(founder, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  assert.equal((await fromEndpoint(founder, "state-write", { expectedRevision: 0, ciphertext: token(32) })).status, 200);
  const locationDigest = digest("relay-location", location);
  if (leased) {
    const adoption = signed("relay-write-lease-adoption-request", {
      account, challenge: token(32), expiresAt: Date.now() + 45_000, leaseProtocol: 1,
      locationDigest, locationSequence: 0, relayAccountId: sourceAccountId, relayOrigin: sourceOrigin,
    }, ordering);
    assert.equal((await fromEndpoint(founder, "write-lease-adopt", { genesis, location, proof: adoption })).status, 200);
    const offered = await fromEndpoint(founder, "write-lease-offer");
    assert.equal(offered.status, 200);
    const { offer } = await offered.json();
    const { leaseExpiresAt } = JSON.parse(Buffer.from(offer.statement, "base64url"));
    const active = signed("relay-write-lease", {
      account, expiresAt: leaseExpiresAt, locationDigest, locationSequence: 0, offerDigest: digest("relay-write-lease-offer", offer),
      relayAccountId: sourceAccountId, relayOrigin: sourceOrigin, renewal: 1,
    }, ordering);
    assert.equal((await fromEndpoint(founder, "write-lease-install", { proof: active })).status, 200);
  }
  const queue = (operationId) => fromEndpoint(founder, "inbox-enqueue", {
    operationId, targetEndpointId: server.id, expiresAt: Date.now() + 120_000, ciphertext: token(32),
  });
  const oldOperation = token(16);
  assert.equal((await queue(oldOperation)).status, 201);
  const acknowledgedOperation = token(16);
  assert.equal((await queue(acknowledgedOperation)).status, 201);
  assert.equal((await fromEndpoint(server, "inbox-ack", { issuerEndpointId: founder.id, operationId: acknowledgedOperation })).status, 200);
  const db = await source.getD1Database("ACCOUNT_DB");

  const reserved = await post(destination, destinationOrigin, "/v1/accounts/" + empty.accountId + "/move-reservation", {
    expiresAt: Date.now() + 300_000, genesis, requestNonce: token(32),
    requiredFeatures: ["opaque-account-state-v1", "pending-operation-inbox-v1"], sourceLocation: location,
  }, empty.session);
  assert.equal(reserved.status, 201);
  const ticket = await reserved.json();
  const ticketBody = JSON.parse(Buffer.from(ticket.statement, "base64url"));
  const { previous, requestId } = ticketBody;
  const membershipHead = hash("source membership head");
  const routingPage = signed("relay-routing-removal-page", {
    account, after: { digest: account, sequence: 0 }, locationDigest: previous, locationSequence: 0,
    removals: [], through: { digest: membershipHead, sequence: 1 },
  }, ordering);
  assert.equal((await fromEndpoint(founder, "canonical-route-removals", { genesis, location, page: routingPage })).status, 200);
  const ticketDigest = digest("relay-move-ticket", ticket);
  const binding = { previous, requestId, ticketDigest };
  const move = (part, body, session = owner.session) =>
    post(source, sourceOrigin, "/v1/accounts/" + sourceAccountId + "/move-source/" + part, body, session);
  assert.equal((await move("options", binding, outsider.session)).status, 403);
  const options = await move("options", binding);
  assert.equal(options.status, 200);
  const { publicKey, expiresAt } = await options.json();
  const { challenge } = publicKey;
  const sameOptions = await (await move("options", binding)).json();
  assert.equal(sameOptions.publicKey.challenge, publicKey.challenge);
  assert.equal(sameOptions.expiresAt, expiresAt);
  assert.equal((await move("options", { ...binding, previous: "f".repeat(64) })).status, 409);
  const grant = signed("relay-move-export", { account, challenge, expiresAt, issuerEndpointId: founder.id,
    previous, requestId, sourceAccountId, sourceOrigin, ticketDigest }, founder);
  const envelope = { account, challenge, expiresAt, grantDigest: digest("relay-move-export", grant),
    issuerEndpointId: founder.id, issuerKey: founder.publicKey, membershipHead, membershipSequence: 1,
    previous, requestId, sourceAccountId, sourceOrigin, ticketDigest };
  const authorization = signed("relay-move-source-authorization", envelope, ordering);
  const credential = owner.authenticator.authenticate(publicKey, sourceOrigin);
  const finish = { authorization, credential, genesis, grant, location, ticket };
  assert.equal((await move("finish", { ...finish, authorization: signed("relay-move-source-authorization", envelope, server) })).status, 401);
  assert.equal((await move("finish", { ...finish, authorization: signed("relay-move-source-authorization",
    { ...envelope, expiresAt: Date.now() - 1 }, ordering) })).status, 401);
  assert.equal((await move("finish", { ...finish, location: signed("relay-location", {
    account, previous: "a".repeat(64), relayAccountId: sourceAccountId, relayOrigin: sourceOrigin, sequence: 1,
  }, ordering) })).status, 401);
  assert.equal((await move("finish", { ...finish, credential: outsider.authenticator.authenticate(publicKey, sourceOrigin) })).status, 401);
  wrongPin = true;
  assert.equal((await move("finish", finish)).status, 401);
  wrongPin = false;
  redirectIdentity = true;
  assert.equal((await move("finish", finish)).status, 401);
  redirectIdentity = false;
  assert.equal(await db.prepare("SELECT count(*) FROM source_move_fences").first("count(*)"), 0);
  assert.equal(await db.prepare("SELECT counter FROM passkeys WHERE account_id = ?").bind(sourceAccountId).first("counter"), 0);

  const waiting = new Promise(resolve => { reportStorageWaiting = resolve; });
  let release;
  waitForStorage = new Promise(resolve => { release = resolve; });
  t.after(() => release());
  const queued = queue(delayedOperationId);
  await Promise.race([waiting, queued.then(async response => assert.fail("Storage did not pause: " + await response.clone().text()))]);
  const sawPin = new Promise(resolve => { reportIdentityRequest = resolve; });
  const fencing = move("finish", finish);
  await Promise.race([sawPin, fencing.then(async response => assert.fail("Pin was not requested: " + await response.clone().text()))]);
  assert.equal(await Promise.race([fencing.then(() => "returned"), delay(150, "waiting")]), "waiting");
  const oldExpiry = Date.now() + 5_000;
  await db.prepare("UPDATE pending_operations SET expires_at = ? WHERE operation_id = ?")
    .bind(oldExpiry, oldOperation).run();
  release();
  assert.equal((await queued).status, 201);
  const fenced = await fencing;
  assert.equal(fenced.status, 201, await fenced.clone().text());
  const watermark = { requestId, ticketDigest, stateRevision: 1, pendingOperations: 2 };
  const { receipt, ...watermarkResponse } = await fenced.json();
  assert.deepEqual(watermarkResponse, watermark);
  const sourceIdentity = await (await source.dispatchFetch(sourceOrigin + "/v1/move-identity")).json();
  assert.equal(sourceIdentity.origin, sourceOrigin);
  const receiptBytes = Buffer.from(receipt.statement, "base64url");
  assert.ok(verify(null, message("relay-move-source-fence", receiptBytes),
    { key: { kty: "OKP", crv: "Ed25519", x: sourceIdentity.signingKey }, format: "jwk" },
    Buffer.from(receipt.signature, "base64url")));
  assert.deepEqual(JSON.parse(receiptBytes), { account, authorizationDigest: digest("relay-move-source-authorization", finish.authorization),
    pendingOperations: 2, previous, requestId, sourceAccountId, sourceOrigin, stateRevision: 1, ticketDigest });
  const retry = await move("finish", finish);
  assert.equal(retry.status, 200);
  assert.deepEqual(await retry.json(), { ...watermark, receipt });
  const storage = (actor, section, extra = {}) => fromEndpoint(actor, "move-source-storage", { requestId, ticketDigest, section, ...extra });
  assert.equal((await storage(server, "currentState")).status, 409);
  assert.equal((await storage(founder, "currentState", { ticketDigest: hash("other ticket") })).status, 409);
  assert.equal((await storage(founder, "pendingOperations", { after: "nonsense" })).status, 400);
  const statePage = await (await storage(founder, "currentState")).json();
  assert.equal(statePage.version, 1);
  assert.equal(statePage.record.revision, 1);
  const inboxPage = await (await storage(founder, "pendingOperations")).json();
  assert.deepEqual(inboxPage.records.map(record => record.operationId).sort(), [oldOperation, delayedOperationId].sort());
  assert.equal(inboxPage.next, null);
  const acknowledgments = await (await storage(founder, "inboxAcknowledgements")).json();
  assert.equal(acknowledgments.records.length, 1);
  assert.deepEqual({ ...acknowledgments.records[0], expiresAt: 0 }, { issuerEndpointId: founder.id,
    operationId: acknowledgedOperation, targetEndpointId: server.id, expiresAt: 0 });
  const routing = await (await storage(founder, "routingProjection")).json();
  assert.deepEqual(routing.checkpoint, { locationDigest: previous, locationSequence: 0, membershipDigest: membershipHead, membershipSequence: 1 });
  assert.deepEqual(routing.records.map(row => row.endpointId), [founder.id, server.id].sort());
  assert.deepEqual(routing.tombstones, []);
  assert.equal(routing.next, null);
  const sourceControl = await source.getR2Bucket("SECURITY_CONTROL");
  const controlFenceKey = "relay-write-leases/source-fence/v1/" + sourceAccountId;
  if (leased) {
    const controlFence = await sourceControl.get(controlFenceKey);
    assert.ok(controlFence);
    assert.equal((await controlFence.json()).state, "fenced");
  } else {
    assert.equal(await sourceControl.head(controlFenceKey), null);
  }
  const sourceIdentityRecord = "relay-move/deployment-signing/v1/" + hash(sourceOrigin);
  await sourceControl.delete(sourceIdentityRecord);
  assert.equal((await move("finish", finish)).status, 503);
  assert.equal(await sourceControl.head(sourceIdentityRecord), null);
  assert.equal((await fromEndpoint(founder, "state-write", { expectedRevision: 1, ciphertext: token(32) })).status, 409);
  assert.equal((await fromEndpoint(server, "inbox-list")).status, 409);
  assert.equal((await fromEndpoint(founder, "state-read")).status, 200);
  await assert.rejects(db.prepare("DELETE FROM pending_operations WHERE operation_id = ?").bind(oldOperation).run(), /move fenced/);
  await assert.rejects(db.prepare("UPDATE opaque_account_state SET revision = 9 WHERE account_id = ?").bind(sourceAccountId).run(), /move fenced/);
  await delay(Math.max(0, oldExpiry - Date.now()) + 10);
  const worker = await source.getWorker();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal(await db.prepare("SELECT count(*) FROM pending_operations WHERE account_id = ?")
    .bind(sourceAccountId).first("count(*)"), 2);

  const abortBody = { account, previous, requestId, sourceAccountId, sourceOrigin, ticketDigest };
  assert.equal((await move("abort", { abort: signed("relay-move-source-abort", abortBody, founder), genesis })).status, 401);
  assert.equal((await move("abort", { abort: signed("relay-move-source-abort",
    { ...abortBody, previous: "c".repeat(64) }, ordering), genesis })).status, 409);
  if (leased) {
    await db.prepare("DELETE FROM source_move_fences WHERE account_id = ?").bind(sourceAccountId).run();
    assert.equal(await db.prepare("SELECT account_id FROM source_move_fences WHERE account_id = ?").bind(sourceAccountId).first(), null);
    assert.equal((await move("finish", finish)).status, 409);
    assert.equal((await storage(founder, "currentState")).status, 409);
    assert.equal((await fromEndpoint(server, "inbox-list")).status, 409);
    assert.equal((await fromEndpoint(founder, "state-write", { expectedRevision: 1, ciphertext: token(32) })).status, 409);
    assert.equal((await fromEndpoint(founder, "write-lease-offer")).status, 409);
    const newcomer = new Endpoint();
    assert.equal((await fromEndpoint(founder, "admit", {
      targetEndpointId: newcomer.id, signingKey: newcomer.publicKey, kind: "server", relayEnabled: true,
    })).status, 409);
  }
  const abort = { abort: signed("relay-move-source-abort", abortBody, ordering), genesis };
  assert.equal((await move("abort", abort)).status, 200);
  assert.equal((await move("abort", abort)).status, 200);
  assert.equal((await storage(founder, "currentState")).status, 409);
  assert.equal((await move("options", binding)).status, 409);
  assert.equal((await move("finish", finish)).status, 401);
  assert.equal((await fromEndpoint(founder, "state-write", { expectedRevision: 1, ciphertext: token(32) })).status, 200);
  if (leased) {
    const ended = await sourceControl.get(controlFenceKey);
    assert.equal((await ended.json()).state, "aborted");
    await db.prepare("DELETE FROM source_move_aborts WHERE account_id = ? AND request_id = ?")
      .bind(sourceAccountId, requestId).run();
    assert.deepEqual(await (await move("options", binding)).json(), { error: "move_source_aborted" });
  }
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal(await db.prepare("SELECT count(*) FROM pending_operations WHERE account_id = ?")
    .bind(sourceAccountId).first("count(*)"), 1);

  const cancelled = { ...binding, requestId: hash("second move") };
  assert.equal((await move("options", cancelled)).status, 200);
  const earlyAbort = { abort: signed("relay-move-source-abort",
    { ...abortBody, requestId: cancelled.requestId }, ordering), genesis };
  assert.equal((await move("abort", earlyAbort)).status, 200);
  assert.equal((await move("options", cancelled)).status, 409);
});
