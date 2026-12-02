import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, randomBytes, randomUUID, sign, verify } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";
import { action, Endpoint } from "./endpoint-fixture.mjs";
import { migrate } from "./migrations.mjs";
import { VirtualAuthenticator } from "./virtual-authenticator.mjs";

const origin = "https://relay.example";
const sourceOrigin = "https://source.example";
const requiredFeatures = ["opaque-account-state-v1", "pending-operation-inbox-v1"];
const hash = (bytes) => createHash("sha256").update(bytes).digest("hex");
const transcript = (purpose, bytes) => Buffer.concat([Buffer.from("myterm-account-v1:" + purpose + "\0"), bytes]);

function signed(purpose, body, issuer) {
  const bytes = Buffer.from(JSON.stringify(body));
  return {
    statement: bytes.toString("base64url"),
    signature: sign(null, transcript(purpose, bytes), issuer.keys.privateKey).toString("base64url"),
  };
}

async function fixture(t) {
  const manifest = JSON.parse(await readFile("wrangler.jsonc", "utf8"));
  const relay = new Miniflare(convertV4MiniflareOptions({
    modules: [
      { type: "ESModule", path: "test/move-reservation-probe.js", contents: `
        import worker, { AccountRouter as Router } from "../dist/index.js";
        export default worker;
        export class AccountRouter extends Router {
          hasTransferKeyForTest() {
            return this.ctx.storage.kv.get("destination-move-reservation-v1")?.transferPrivateKey instanceof ArrayBuffer;
          }
        }
      ` },
      { type: "ESModule", path: "dist/index.js" },
    ],
    compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
    d1Databases: { ACCOUNT_DB: "move-test" }, r2Buckets: { SECURITY_CONTROL: "move-test" },
    durableObjects: { ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true } },
    ratelimits: Object.fromEntries(manifest.ratelimits.map(({ name, ...binding }) => [name, binding])),
    bindings: {
      RELAY_CHANNEL: "self-hosted", RELAY_ORIGIN: origin, RELAY_RP_ID: "relay.example", RELAY_REGISTRATION: "public",
      RELAY_REVISION: "0".repeat(40), RELAY_REGISTRATION_RATE_KEY: Buffer.alloc(32, 42).toString("base64url"),
    },
  }));
  t.after(() => relay.dispose());
  await migrate(relay);
  return relay;
}

function request(relay, path, body, session) {
  return relay.dispatchFetch(origin + path, body === undefined ? {} : {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(session ? { Authorization: "Bearer " + session } : {}) },
    body: JSON.stringify(body),
  });
}

async function register(relay) {
  const response = await request(relay, "/v1/passkeys/register/options", {});
  assert.equal(response.status, 200);
  const { publicKey } = await response.json();
  const result = await request(relay, "/v1/passkeys/register/finish", {
    challenge: publicKey.challenge, credential: new VirtualAuthenticator().register(publicKey, origin),
  });
  assert.equal(result.status, 201);
  return result.json();
}

async function input(t) {
  const founder = new Endpoint();
  const authority = new Endpoint();
  const binary = process.env.MYTERM_RELAY_ROUTING_AUTHORITY_BINARY;
  const root = binary ? await mkdtemp(join(tmpdir(), "myterm-move-authority-")) : undefined;
  if (root) t.after(() => rm(root, { recursive: true, force: true }));
  const run = binary && root ? (operation, value) => JSON.parse(execFileSync(binary,
    ["enrollment", operation, join(root, "authority")], { input: JSON.stringify(value), encoding: "utf8" })) : undefined;
  const genesis = signed("genesis", {
    authority: run ? run("authority-identity") : authority.publicKey,
    firstClient: founder.publicKey, nonce: randomBytes(32).toString("base64url"),
  }, founder);
  const account = hash(transcript("genesis", Buffer.from(genesis.statement, "base64url")));
  const location = { account, relayAccountId: randomUUID(), relayOrigin: sourceOrigin };
  if (run) assert.equal(run("configure-authority", { anchor: account, genesis }), account);
  const sourceLocation = run
    ? run("authority-request", { operation: "initialize-relay-location", request: signed("initialize-relay-location", location, founder) })
    : signed("relay-location", { account, previous: account, ...location, sequence: 0 }, authority);
  return { founder, account, run, body: { expiresAt: Date.now() + 300_000, genesis,
    requestNonce: randomBytes(32).toString("base64url"), requiredFeatures, sourceLocation } };
}

test("retained acknowledgement history keeps a restored destination occupied", async t => {
  const relay = await fixture(t);
  const owner = await register(relay);
  const { founder, account, body } = await input(t);
  const db = await relay.getD1Database("ACCOUNT_DB");
  const expiry = Date.now() + 60_000;
  // Preserve the D1 journal while the destination router still looks newly initialized.
  await db.batch([
    db.prepare(`INSERT INTO account_write_leases (account_id, anchor, authority_key, relay_origin, location_digest,
      location_sequence, adoption_challenge, adopted_at, expires_at) VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?)`)
      .bind(owner.accountId, account, founder.publicKey, origin, hash("fixture location"), "fixture", Date.now(), expiry),
    db.prepare("INSERT INTO pending_operations VALUES (?, 'issuer', 'operation', 'target', ?, 'fixture')").bind(owner.accountId, expiry),
    db.prepare("INSERT INTO inbox_acknowledgements VALUES (?, 'issuer', 'operation', 'target', ?)").bind(owner.accountId, expiry),
  ]);
  assert.equal(await db.prepare("SELECT 1 FROM pending_operations WHERE account_id = ?").bind(owner.accountId).first(), null);
  const response = await request(relay, "/v1/accounts/" + owner.accountId + "/move-reservation", body, owner.session);
  assert.equal(response.status, 409);
  assert.equal((await response.json()).error, "move_destination_unavailable");
  const genesis = await action(relay, origin, owner.accountId, account, founder, "genesis", {
    anchor: account, signingKey: founder.publicKey,
  }, owner.session);
  assert.equal(genesis.status, 409);
  assert.equal((await genesis.json()).error, "move_destination_unavailable");
});

test("destination passkey reserves exactly one empty account and signs a stable move ticket", async t => {
  const relay = await fixture(t);
  const destination = await register(relay);
  const other = await register(relay);
  const { body, account, founder, run } = await input(t);
  const reserve = (value, session = destination.session) =>
    request(relay, "/v1/accounts/" + destination.accountId + "/move-reservation", value, session);
  const capabilities = await request(relay, "/v1/capabilities");
  assert.ok(!(await capabilities.json()).features.includes("account-move-v1"));
  assert.equal((await request(relay, "/v1/move-identity")).status, 404);
  assert.equal((await reserve(body, other.session)).status, 403);
  assert.equal((await reserve({ ...body, expiresAt: Date.now() - 1 })).status, 400);
  assert.equal((await reserve({ ...body, requiredFeatures: ["unknown"] })).status, 400);
  assert.equal((await reserve({ ...body, sourceLocation: { ...body.sourceLocation,
    signature: Buffer.alloc(64).toString("base64url") } })).status, 400);

  const alternate = { ...body, requestNonce: randomBytes(32).toString("base64url") };
  const [first, retry, competition] = await Promise.all([reserve(body), reserve(body), reserve(alternate)]);
  // Requests may arrive in either order. Both exact callers must agree with each other.
  assert.ok(([first.status, retry.status].sort().join(",") === "200,201" && competition.status === 409) ||
    (first.status === 409 && retry.status === 409 && competition.status === 201));
  const winner = first.ok ? await first.json() : await competition.json();
  if (retry.ok) assert.deepEqual(await retry.json(), winner);
  const same = await reserve(first.ok ? body : alternate);
  assert.equal(same.status, 200);
  assert.deepEqual(await same.json(), winner);
  const identity = await (await request(relay, "/v1/move-identity")).json();
  assert.equal(identity.origin, origin);
  const bytes = Buffer.from(winner.statement, "base64url");
  assert.ok(verify(null, transcript("relay-move-ticket", bytes),
    { key: { kty: "OKP", crv: "Ed25519", x: identity.signingKey }, format: "jwk" },
    Buffer.from(winner.signature, "base64url")));
  const ticket = JSON.parse(bytes);
  assert.deepEqual(Object.keys(ticket).sort(), [
    "account", "destinationAccountId", "destinationOrigin", "expiresAt", "previous", "requestId",
    "requiredFeatures", "signingKey", "sourceOrigin", "transferKey", "transferSuite",
  ]);
  assert.equal(ticket.account, account);
  assert.equal(ticket.previous, hash(transcript("relay-location", Buffer.from(body.sourceLocation.statement, "base64url"))));
  assert.equal(ticket.sourceOrigin, sourceOrigin);
  assert.equal(ticket.destinationOrigin, origin);
  assert.equal(ticket.destinationAccountId, destination.accountId);
  assert.equal(ticket.signingKey, identity.signingKey);
  assert.equal(ticket.expiresAt, body.expiresAt);
  assert.deepEqual(ticket.requiredFeatures, requiredFeatures);
  const requestNonce = first.ok ? body.requestNonce : alternate.requestNonce;
  const requestId = hash(transcript("relay-move-request", Buffer.from(JSON.stringify({
    account, destinationAccountId: destination.accountId, destinationOrigin: origin, expiresAt: body.expiresAt,
    previous: ticket.previous, requestNonce, requiredFeatures, sourceOrigin,
  }))));
  assert.equal(ticket.requestId, requestId);
  if (run) assert.deepEqual(run("authority-request", { operation: "verify-relay-move-ticket", ticket: winner,
    destination: { origin: identity.origin, relayAccountId: destination.accountId, signingKey: identity.signingKey,
      requestId, requiredFeatures } }), ticket);
  const key = Buffer.from(ticket.transferKey, "base64url");
  assert.equal(key.length, 65);
  assert.equal(key[0], 4);

  assert.equal((await action(relay, origin, destination.accountId, account, founder, "state-read")).status, 401);
  assert.equal((await action(relay, origin, destination.accountId, account, founder, "genesis", {
    anchor: account, signingKey: founder.publicKey,
  }, destination.session)).status, 409);
  assert.equal((await action(relay, origin, other.accountId, account, founder, "genesis", {
    anchor: account, signingKey: founder.publicKey,
  }, other.session)).status, 201);
  assert.equal((await request(relay, "/v1/accounts/" + other.accountId + "/move-reservation", body, other.session)).status, 409);

  const replacement = await register(relay);
  const forReplacement = (value) =>
    request(relay, "/v1/accounts/" + replacement.accountId + "/move-reservation", value, replacement.session);
  const short = { ...body, expiresAt: Date.now() + 10_000 };
  const shortly = await forReplacement(short);
  assert.equal(shortly.status, 201);
  const shortTicket = JSON.parse(Buffer.from((await shortly.json()).statement, "base64url"));
  assert.equal(shortTicket.signingKey, identity.signingKey);
  assert.notEqual(shortTicket.transferKey, ticket.transferKey);
  const routers = await relay.getDurableObjectNamespace("ACCOUNT_ROUTER");
  const privateStore = routers.getByName("destination-move-reservation-v1/" + replacement.accountId);
  assert.equal(await privateStore.hasTransferKeyForTest(), true);
  await delay(Math.max(0, short.expiresAt - Date.now()) + 10);
  const cleanupDeadline = Date.now() + 5_000;
  while (await privateStore.hasTransferKeyForTest() && Date.now() < cleanupDeadline) await delay(50);
  assert.equal(await privateStore.hasTransferKeyForTest(), false);
  assert.equal((await forReplacement(short)).status, 400);
  const renewal = { ...short, requestNonce: randomBytes(32).toString("base64url"), expiresAt: Date.now() + 300_000 };
  const renewed = await forReplacement(renewal);
  assert.equal(renewed.status, 201);
  const renewedReceipt = await renewed.json();
  const renewedTicket = JSON.parse(Buffer.from(renewedReceipt.statement, "base64url"));
  assert.equal(renewedTicket.destinationAccountId, shortTicket.destinationAccountId);
  assert.equal(renewedTicket.destinationOrigin, shortTicket.destinationOrigin);
  assert.equal(renewedTicket.signingKey, shortTicket.signingKey);
  assert.equal(renewedTicket.previous, shortTicket.previous);
  assert.deepEqual(renewedTicket.requiredFeatures, shortTicket.requiredFeatures);
  assert.notEqual(renewedTicket.requestId, shortTicket.requestId);
  assert.notEqual(renewedTicket.transferKey, shortTicket.transferKey);
  const repeatedRenewal = await forReplacement(renewal);
  assert.equal(repeatedRenewal.status, 200);
  assert.deepEqual(await repeatedRenewal.json(), renewedReceipt);

  const contest = await register(relay);
  const [reservation, genesis] = await Promise.all([
    request(relay, "/v1/accounts/" + contest.accountId + "/move-reservation", body, contest.session),
    action(relay, origin, contest.accountId, account, founder, "genesis", {
      anchor: account, signingKey: founder.publicKey,
    }, contest.session),
  ]);
  assert.deepEqual([reservation.status, genesis.status].sort(), [201, 409]);

  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  const identityKey = "relay-move/deployment-signing/v1/" + hash(origin);
  await control.put(identityKey, "malformed fixture");
  assert.equal((await request(relay, "/v1/move-identity")).status, 503);
  const unaffiliated = await register(relay);
  assert.equal((await request(relay, "/v1/accounts/" + unaffiliated.accountId + "/move-reservation",
    body, unaffiliated.session)).status, 503);
  assert.equal(await (await control.get(identityKey)).text(), "malformed fixture");
});
