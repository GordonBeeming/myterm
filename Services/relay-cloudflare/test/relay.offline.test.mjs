// offline: relay
import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { action, connect, Endpoint, newAnchor, nextWebSocketEvent } from "./endpoint-fixture.mjs";
import { migrate } from "./migrations.mjs";
import { VirtualAuthenticator } from "./virtual-authenticator.mjs";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import {
  origin, passkeyRateLimits, cleanupCron, fixture, inboxFixture, post, registerUser, signedAccountStatement, routingAuthorityBinary, measuredFrame,
} from "./relay-fixture.mjs";

/** Fails when the relay takes longer than it promises. */
async function within(milliseconds, result) {
  const limit = new AbortController();
  const late = delay(milliseconds, undefined, { signal: limit.signal }).then(() => assert.fail("Took over " + milliseconds + " ms"));
  try { return await Promise.race([result, late]); } finally { limit.abort(); late.catch(() => {}); }
}

async function allowTimeForRateLimitAssertions() {
  // Miniflare resets all 60-second buckets on the wall-clock minute.
  const remaining = 60_000 - Date.now() % 60_000;
  if (remaining < 10_000) await delay(remaining + 100);
}

test("managed D1 restore pauses routing and rejects a database from an older generation", { timeout: 120_000 }, async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const anchor = newAnchor();
  const endpoint = new Endpoint();
  const db = await relay.getD1Database("ACCOUNT_DB");
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  const marker = "relay-restore-interlock/v1";
  const generation = "a".repeat(64);
  const ready = () => relay.dispatchFetch(origin + "/v1/capabilities");
  assert.equal((await action(relay, origin, accountId, anchor, endpoint, "genesis", {
    anchor, signingKey: endpoint.publicKey,
  }, session)).status, 201);
  const socket = await connect(relay, origin, accountId, anchor, endpoint);

  const closed = within(45_000, nextWebSocketEvent(socket, "close"));
  const paused = await control.put(marker, JSON.stringify({ generation, state: "paused" }));
  const denied = await action(relay, origin, accountId, anchor, endpoint, "state-write", {
    expectedRevision: 0, ciphertext: Buffer.from("uncommitted").toString("base64url"),
  });
  assert.equal(denied.status, 503);
  assert.deepEqual(await denied.json(), { error: "relay_restore_unavailable" });
  await db.prepare("INSERT INTO passkey_challenges (challenge, purpose, expires_at) VALUES (?, 'login', ?)")
    .bind("paused-cleanup", Date.now() - 1_000).run();
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: cleanupCron })).outcome, "ok");
  assert.ok(await db.prepare("SELECT 1 FROM passkey_challenges WHERE challenge = 'paused-cleanup'").first());
  await closed;
  assert.equal(await db.prepare("SELECT revision FROM opaque_account_state WHERE account_id = ?").bind(accountId).first(), null);

  await db.prepare("INSERT INTO relay_restore_control VALUES (1, ?)").bind(generation).run();
  assert.equal((await ready()).status, 503);
  const opened = await control.put(marker, JSON.stringify({ generation, state: "ready" }), { onlyIf: { etagMatches: paused.etag } });
  assert.ok(opened);
  assert.notEqual(opened.etag, paused.etag);
  assert.equal(await control.put(marker, JSON.stringify({ generation: "b".repeat(64), state: "paused" }),
    { onlyIf: { etagMatches: paused.etag } }), null);
  assert.equal((await ready()).status, 200);
  assert.equal((await action(relay, origin, accountId, anchor, endpoint, "connect")).status, 200);
  await db.prepare("DELETE FROM relay_restore_control").run();
  assert.equal((await ready()).status, 503);
  await db.prepare("INSERT INTO relay_restore_control VALUES (1, ?)").bind(generation).run();
  await control.delete(marker);
  assert.equal((await ready()).status, 503);
});

test("public registration throttles new challenges while a previously issued passkey can finish once", async () => {
  const relay = fixture({ RELAY_OPERATOR_BOOTSTRAP: Buffer.alloc(32).toString("base64url") });
  await migrate(relay);
  const authenticator = new VirtualAuthenticator();
  const ip = "192.0.2.1";
  await allowTimeForRateLimitAssertions();
  for (let attempt = 0; attempt < 19; attempt++) {
    const response = await post(relay, "/v1/passkeys/register/options", {}, { "CF-Connecting-IP": ip });
    assert.equal(response.status, 200);
  }
  const options = await post(relay, "/v1/passkeys/register/options", {}, { "CF-Connecting-IP": ip });
  assert.equal(options.status, 200);
  const { publicKey } = await options.json();
  const body = { challenge: publicKey.challenge, credential: authenticator.register(publicKey, origin) };
  const limited = await post(relay, "/v1/passkeys/register/options", {}, {
    "CF-Connecting-IP": ip,
    "X-Forwarded-For": "198.51.100.5",
  });
  assert.equal(limited.status, 429);
  assert.equal(limited.headers.get("Retry-After"), "60");
  assert.deepEqual(await limited.json(), { error: "registration_rate_limited" });

  const db = await relay.getD1Database("ACCOUNT_DB");
  assert.equal(await db.prepare("SELECT count(*) FROM passkey_challenges WHERE purpose = 'register'").first("count(*)"), 20);
  const finished = await post(relay, "/v1/passkeys/register/finish", body, { "CF-Connecting-IP": ip });
  assert.equal(finished.status, 201);
  assert.equal((await post(relay, "/v1/passkeys/register/finish", body, { "CF-Connecting-IP": ip })).status, 401);
  assert.equal((await post(relay, "/v1/passkeys/login/options", {}, { "CF-Connecting-IP": ip })).status, 200);
  assert.equal((await post(relay, "/v1/operator/bootstrap/options", {}, {
    "CF-Connecting-IP": ip,
    Authorization: "Bearer " + Buffer.alloc(32).toString("base64url"),
  })).status, 200);
});

test("the registration page retries initial throttling and reuses an unconsumed challenge after cancellation", async (t) => {
  const relay = fixture({}, {
    ...passkeyRateLimits,
    PUBLIC_REGISTRATION_SOURCE_RATE: { namespace_id: "1001", simple: { limit: 1, period: 60 } },
  });
  await migrate(relay);
  const moduleSource = async (path) => {
    const response = await relay.dispatchFetch(origin + path);
    assert.equal(response.status, 200);
    return response.text();
  };
  const moduleUrl = (source) => "data:text/javascript;base64," + Buffer.from(source).toString("base64");
  const webAuthn = moduleUrl(await moduleSource("/auth/webauthn.js"));
  const page = (await moduleSource("/auth/passkey.js")).replace('"/auth/webauthn.js"', JSON.stringify(webAuthn));
  const callback = "myterm-companion://auth/callback";
  const query = new URLSearchParams({
    redirect_uri: callback,
    code_challenge: Buffer.alloc(32, 10).toString("base64url"),
    state: Buffer.alloc(32, 11).toString("base64url"),
  });
  let click;
  const button = { disabled: true, textContent: "Create passkey", addEventListener: (_, handle) => { click = handle; } };
  const status = { textContent: "" };
  const optionsStatuses = [];
  const finishStatuses = [];
  const prompts = [];
  let source = "192.0.2.1";
  let completedCallback;
  const authenticator = new VirtualAuthenticator();
  const browser = {
    document: { querySelector: (selector) => selector === "button" ? button : status },
    location: { pathname: "/auth/register", search: "?" + query, hash: "", assign: (url) => { completedCallback = url; } },
    window: { PublicKeyCredential: true },
    navigator: { credentials: { create: async ({ publicKey }) => {
      const challenge = Buffer.from(publicKey.challenge).toString("base64url");
      prompts.push(challenge);
      if (prompts.length === 1) return null;
      const userId = Buffer.from(publicKey.user.id).toString("base64url");
      const signingOrigin = prompts.length === 2 ? "https://wrong.example" : origin;
      const proof = authenticator.register({ ...publicKey, challenge, user: { id: userId } }, signingOrigin);
      return {
        ...proof,
        rawId: Buffer.from(proof.rawId, "base64url"),
        response: Object.fromEntries(Object.entries(proof.response).map(([key, value]) => [key, Buffer.from(value, "base64url")])),
      };
    } } },
    fetch: async (path, request) => {
      const isOptions = path.endsWith("/options");
      const response = isOptions && optionsStatuses.length === 0
        ? Response.json({ error: "registration_rate_limited" }, { status: 429, headers: { "Retry-After": "60" } })
        : await relay.dispatchFetch(origin + path, {
          ...request,
          headers: { ...request.headers, "CF-Connecting-IP": source },
        });
      if (isOptions) optionsStatuses.push(response.status);
      else finishStatuses.push(response.status);
      return response;
    },
  };
  for (const [name, value] of Object.entries(browser)) {
    const existing = Object.getOwnPropertyDescriptor(globalThis, name);
    t.after(() => existing ? Object.defineProperty(globalThis, name, existing) : Reflect.deleteProperty(globalThis, name));
    Object.defineProperty(globalThis, name, { configurable: true, value });
  }

  await import(moduleUrl(page));
  assert.equal(button.disabled, false);
  assert.match(status.textContent, /wait a minute/i);
  assert.deepEqual(prompts, []);

  await allowTimeForRateLimitAssertions();
  await click();
  assert.equal(button.textContent, "Create passkey");
  assert.deepEqual(prompts, []);
  await click();
  assert.deepEqual(optionsStatuses, [429, 200, 429]);
  assert.equal(button.disabled, false);
  assert.match(status.textContent, /current passkey request/i);

  await click();
  assert.deepEqual(prompts, [prompts[0], prompts[0]]);
  assert.deepEqual(finishStatuses, [401]);
  assert.deepEqual(optionsStatuses, [429, 200, 429, 429]);
  assert.equal(button.disabled, false);
  assert.equal(button.textContent, "Retry passkey request");
  assert.match(status.textContent, /wait a minute/i);

  // A fresh source bucket lets the test retry without waiting for the rate limit window to roll over.
  source = "192.0.2.2";
  await click();
  assert.equal(button.textContent, "Create passkey");
  assert.equal(prompts.length, 2);
  await click();
  assert.notEqual(prompts[2], prompts[0]);
  assert.deepEqual(finishStatuses, [401, 201]);
  assert.equal(completedCallback?.protocol, "myterm-companion:");
  assert.equal(completedCallback?.searchParams.get("state"), query.get("state"));
  assert.equal(completedCallback?.searchParams.get("code")?.length, 43);
});

test("request admission shares one source limit for Worker subrequests and caps all direct sources at the edge", async () => {
  const limits = {
    PUBLIC_REGISTRATION_SOURCE_RATE: { namespace_id: "1001", simple: { limit: 2, period: 60 } },
    PUBLIC_REGISTRATION_EDGE_RATE: { namespace_id: "1002", simple: { limit: 4, period: 60 } },
  };
  const relay = fixture({}, limits);
  await migrate(relay);
  const options = (ip, extraHeaders) => post(relay, "/v1/passkeys/register/options", {}, {
    "CF-Connecting-IP": ip,
    ...extraHeaders,
  });
  const subrequest = { "CF-Worker": "gordonbeeming.dev" };
  await allowTimeForRateLimitAssertions();
  assert.equal((await options("192.0.2.1", subrequest)).status, 200);
  assert.equal((await options("192.0.2.2", subrequest)).status, 200);
  assert.equal((await options("192.0.2.3", subrequest)).status, 429);
  assert.equal((await options("invalid-address")).status, 429);
  assert.equal((await options("192.0.2.3")).status, 200);
  assert.equal((await options("192.0.2.4")).status, 200);
  assert.equal((await options("192.0.2.5")).status, 429);
});

test("registration groups alternative IPv6 forms and addresses within the same /64", async () => {
  const relay = fixture({}, {
    ...passkeyRateLimits,
    PUBLIC_REGISTRATION_SOURCE_RATE: { namespace_id: "1001", simple: { limit: 1, period: 60 } },
  });
  await migrate(relay);
  const options = (ip) => post(relay, "/v1/passkeys/register/options", {}, { "CF-Connecting-IP": ip });
  await allowTimeForRateLimitAssertions();
  assert.equal((await options("2001:DB8:0000:000A:0:0:0:5")).status, 200);
  assert.equal((await options("2001:db8:0:a::5")).status, 429);
  assert.equal((await options("2001:db8:0:a:12:34:56:78")).status, 429);
  assert.equal((await options("2001:db8:0:b::5")).status, 200);
  assert.equal((await options("192.0.2.8")).status, 200);
  assert.equal((await options("::ffff:192.0.2.8")).status, 429);
  assert.equal((await options("::ffff:c000:209")).status, 200);
});

test("local public registration ignores caller-supplied Cloudflare IP metadata", async () => {
  const localOrigin = "http://localhost:8787";
  const relay = fixture({
    RELAY_CHANNEL: "local",
    RELAY_ORIGIN: localOrigin,
    RELAY_RP_ID: "localhost",
    RELAY_REVISION: "local",
  }, {
    ...passkeyRateLimits,
    PUBLIC_REGISTRATION_SOURCE_RATE: { namespace_id: "1001", simple: { limit: 1, period: 60 } },
  });
  await migrate(relay);
  const options = (ip) => relay.dispatchFetch(localOrigin + "/v1/passkeys/register/options", {
    method: "POST",
    headers: { "Content-Type": "application/json", "CF-Connecting-IP": ip },
    body: "{}",
  });
  await allowTimeForRateLimitAssertions();
  assert.equal((await options("192.0.2.1")).status, 200);
  assert.equal((await options("192.0.2.2")).status, 429);
});

test("invitation-only login limits new challenges and lets an issued assertion finish once", async () => {
  const invitationOrigin = "https://relay.example.test";
  const relay = fixture({
    RELAY_CHANNEL: "self-hosted",
    RELAY_ORIGIN: invitationOrigin,
    RELAY_RP_ID: new URL(invitationOrigin).hostname,
    RELAY_REGISTRATION: "invitation",
    RELAY_OPERATOR_BOOTSTRAP: Buffer.alloc(32).toString("base64url"),
  }, {
    LOGIN_SOURCE_RATE: { namespace_id: "1003", simple: { limit: 1, period: 60 } },
    LOGIN_EDGE_RATE: { namespace_id: "1004", simple: { limit: 2, period: 60 } },
  });
  await migrate(relay);
  const request = (route, body, headers = {}) => relay.dispatchFetch(invitationOrigin + route, {
    method: "POST",
    headers: { "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
  });
  const authenticator = new VirtualAuthenticator();
  const headers = { Authorization: "Bearer " + Buffer.alloc(32).toString("base64url") };
  const { publicKey: bootstrap } = await (await request("/v1/operator/bootstrap/options", {}, headers)).json();
  const registered = await request("/v1/operator/bootstrap/finish", {
    challenge: bootstrap.challenge, credential: authenticator.register(bootstrap, invitationOrigin),
  }, headers);
  assert.equal(registered.status, 201);
  const { accountId } = await registered.json();
  await allowTimeForRateLimitAssertions();
  const options = (address) => request("/v1/passkeys/login/options", {}, { "CF-Connecting-IP": address });
  const issued = await options("2001:db8:1:2::1");
  assert.equal(issued.status, 200);
  const { publicKey } = await issued.json();

  const limited = await options("2001:db8:1:2::2");
  assert.equal(limited.status, 429);
  assert.equal(limited.headers.get("Retry-After"), "60");
  assert.deepEqual(await limited.json(), { error: "login_rate_limited" });
  assert.equal((await options("192.0.2.1")).status, 200);
  assert.equal((await options("192.0.2.2")).status, 429);

  const body = { challenge: publicKey.challenge, credential: authenticator.authenticate(publicKey, invitationOrigin) };
  const verified = await request("/v1/passkeys/login/finish", body);
  assert.equal(verified.status, 200);
  assert.equal((await verified.json()).accountId, accountId);
  assert.equal((await request("/v1/passkeys/login/finish", body)).status, 401);
});

test("write lease routing fails closed on expiry and partial restore while live terminal traffic and opt-out continue", async () => {
  let pauseSchedule;
  const relay = fixture({ RELAY_WRITE_LEASES_READY: "1" }, passkeyRateLimits, {
    modules: [
      { type: "ESModule", path: "test/write-lease-wrapper.js", contents: `
        import worker, { AccountRouter as Router } from "../dist/index.js";
        export default {
          async fetch(request, env, ctx) {
            const url = new URL(request.url);
            if (url.pathname === "/fixture/lose-lease-pin") {
              await env.ACCOUNT_ROUTER.getByName(url.searchParams.get("account")).loseLeasePin();
              return new Response(null, { status: 204 });
            }
            return worker.fetch(request, env, ctx);
          },
        };
        export class AccountRouter extends Router {
          constructor(state, env) {
            super(state, env);
            this.fixtureStorage = state.storage;
            this.fixtureSchedule = env.LEASE_SCHEDULE_GATE;
          }
          async schedule(...args) {
            await this.fixtureSchedule.fetch("https://schedule.test/");
            return super.schedule(...args);
          }
          loseLeasePin() {
            this.fixtureStorage.kv.delete("account-write-lease-adoption-v1");
          }
        }
      ` },
      { type: "ESModule", path: "dist/index.js" },
    ],
    serviceBindings: {
      LEASE_SCHEDULE_GATE: async () => {
        if (pauseSchedule) await pauseSchedule();
        return new Response(null, { status: 204 });
      },
    },
  });
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const founder = new Endpoint();
  const authority = new Endpoint();
  const server = new Endpoint();
  const other = new Endpoint();
  const genesis = signedAccountStatement(founder, "genesis", {
    authority: authority.publicKey, firstClient: founder.publicKey, nonce: randomBytes(32).toString("base64url"),
  });
  const account = genesis.digest;
  const location = signedAccountStatement(authority, "relay-location", {
    account, previous: account, relayAccountId: accountId, relayOrigin: origin, sequence: 0,
  });
  const signed = (actor, purpose, body, sessionToken) => action(relay, origin, accountId, account, actor, purpose, body, sessionToken);
  const admit = (endpoint) => signed(founder, "admit", {
    targetEndpointId: endpoint.id, signingKey: endpoint.publicKey, kind: "server", relayEnabled: true,
  });
  const write = (expectedRevision) => signed(founder, "state-write", {
    expectedRevision, ciphertext: Buffer.from("private work").toString("base64url"),
  });
  assert.equal((await signed(founder, "genesis", { anchor: account, signingKey: founder.publicKey }, session)).status, 201);
  assert.equal((await admit(server)).status, 201);
  assert.equal((await write(0)).status, 200);
  const adoption = signedAccountStatement(authority, "relay-write-lease-adoption-request", {
    account, challenge: randomBytes(32).toString("base64url"), expiresAt: Date.now() + 45_000, leaseProtocol: 1,
    locationDigest: location.digest, locationSequence: 0, relayAccountId: accountId, relayOrigin: origin,
  });
  const adopt = () => signed(founder, "write-lease-adopt", {
    genesis: genesis.receipt, location: location.receipt, proof: adoption.receipt,
  });
  const adopted = await adopt();
  assert.equal(adopted.status, 200);
  const adoptionReceipt = await adopted.json();
  const repeatedAdoption = await adopt();
  assert.equal(repeatedAdoption.status, 200);
  assert.deepEqual(await repeatedAdoption.json(), adoptionReceipt);
  const replayed = await write(0);
  assert.deepEqual({ status: replayed.status, body: await replayed.json() }, { status: 200, body: { revision: 1 } });
  assert.equal((await write(1)).status, 409);
  assert.equal((await admit(other)).status, 409);

  const offerResponse = await signed(founder, "write-lease-offer", {});
  assert.equal(offerResponse.status, 200);
  const { offer } = await offerResponse.json();
  const offerText = Buffer.from(offer.statement, "base64url").toString();
  const { leaseExpiresAt } = JSON.parse(offerText);
  const offerDigest = createHash("sha256").update("myterm-account-v1:relay-write-lease-offer\0").update(offerText).digest("hex");
  const grant = signedAccountStatement(authority, "relay-write-lease", {
    account, expiresAt: leaseExpiresAt, locationDigest: location.digest, locationSequence: 0, offerDigest,
    relayAccountId: accountId, relayOrigin: origin, renewal: 1,
  });
  const install = () => signed(founder, "write-lease-install", { proof: grant.receipt });
  assert.equal((await install()).status, 200);
  assert.equal((await write(1)).status, 200);
  const prematureMove = await post(relay, "/v1/accounts/" + accountId + "/move-source/finish", {}, {
    Authorization: "Bearer " + session,
  });
  assert.equal(prematureMove.status, 401);
  assert.deepEqual(await prematureMove.json(), { error: "move_source_authorization_invalid" });
  const operationId = randomBytes(16).toString("base64url");
  const freshOperationId = randomBytes(16).toString("base64url");
  for (const queuedId of [operationId, freshOperationId]) {
    assert.equal((await signed(founder, "inbox-enqueue", {
      operationId: queuedId, targetEndpointId: server.id, expiresAt: Date.now() + 60_000,
      ciphertext: Buffer.from("pending request").toString("base64url"),
    })).status, 201);
  }
  const acknowledge = (id) => signed(server, "inbox-ack", { issuerEndpointId: founder.id, operationId: id });
  assert.equal((await acknowledge(operationId)).status, 200);
  const fromClient = await connect(relay, origin, accountId, account, founder);
  const fromServer = await connect(relay, origin, accountId, account, server);
  const db = await relay.getD1Database("ACCOUNT_DB");
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  const witnessKey = "relay-write-leases/installed/v1/" + accountId;
  const firstWitness = await (await control.get(witnessKey)).json();
  const secondOffer = (await (await signed(founder, "write-lease-offer", {})).json()).offer;
  const freshOfferText = Buffer.from(secondOffer.statement, "base64url").toString();
  const secondGrant = signedAccountStatement(authority, "relay-write-lease", {
    account, expiresAt: JSON.parse(freshOfferText).leaseExpiresAt, locationDigest: location.digest, locationSequence: 0,
    offerDigest: createHash("sha256").update("myterm-account-v1:relay-write-lease-offer\0").update(freshOfferText).digest("hex"),
    relayAccountId: accountId, relayOrigin: origin, renewal: 2,
  });
  const installSecond = () => signed(founder, "write-lease-install", { proof: secondGrant.receipt });
  assert.equal((await installSecond()).status, 200);
  const witness = await (await control.get(witnessKey)).json();
  const restoreLease = ({ renewal, expiresAt, offerDigest }) => db.prepare(
    "UPDATE account_write_leases SET renewal = ?, expires_at = ?, offer_digest = ? WHERE account_id = ?",
  ).bind(renewal, expiresAt, offerDigest, accountId).run();
  await restoreLease(firstWitness);
  assert.equal((await write(2)).status, 409);
  assert.equal((await installSecond()).status, 409);
  await restoreLease(witness);

  await control.put(witnessKey, JSON.stringify(firstWitness));
  assert.equal((await write(2)).status, 409);
  assert.equal((await installSecond()).status, 200);
  assert.deepEqual(await (await control.get(witnessKey)).json(), witness);
  const deadline = Date.now() + 4_000;
  await db.prepare("UPDATE account_write_leases SET expires_at = ? WHERE account_id = ?").bind(deadline, accountId).run();
  await control.put(witnessKey, JSON.stringify({ ...witness, expiresAt: deadline }));
  const inSchedule = Promise.withResolvers();
  const resume = Promise.withResolvers();
  pauseSchedule = async () => { inSchedule.resolve(); await resume.promise; };
  const enable = signed(server, "relay-setting", { revision: 1, enabled: true });
  try {
    await Promise.race([inSchedule.promise, enable.then(response => {
      throw new Error("Enable never entered the scheduled step: " + response.status);
    })]);
    assert.ok(Date.now() < deadline);
    await delay(Math.max(deadline - Date.now(), 0) + 10);
  } finally {
    pauseSchedule = undefined;
    resume.resolve();
  }
  const tooLate = await enable;
  assert.equal(tooLate.status, 409);
  assert.deepEqual(await tooLate.json(), { error: "relay_write_lease_required" });
  assert.equal((await write(2)).status, 409);
  assert.equal((await acknowledge(operationId)).status, 200);
  assert.equal((await acknowledge(freshOperationId)).status, 409);
  const arrived = nextWebSocketEvent(fromServer, "message");
  const payload = Buffer.from([1, 2, 3]);
  fromClient.send(Buffer.concat([Buffer.from(server.id, "hex"), payload]));
  assert.deepEqual(Buffer.from((await arrived).data).subarray(48), payload);

  const losePin = await relay.dispatchFetch(origin + "/fixture/lose-lease-pin?account=" + accountId);
  assert.equal(losePin.status, 204);
  assert.equal((await adopt()).status, 409);
  assert.equal((await install()).status, 409);
  assert.equal((await admit(other)).status, 409);
  await db.prepare("DELETE FROM account_write_leases WHERE account_id = ?").bind(accountId).run();
  assert.equal((await write(2)).status, 409);
  assert.equal((await signed(founder, "state-read", {})).status, 200);
  const closed = nextWebSocketEvent(fromServer, "close");
  const disabled = await signed(server, "relay-setting", { revision: 1, enabled: false });
  assert.equal(disabled.status, 200);
  assert.equal((await disabled.json()).revision, 1);
  assert.equal((await closed).code, 4403);
  fromClient.close();
});

test("pending operations are target-bound, expire and stay acknowledged after restoring an old D1 row", async () => {
  let failAcknowledgment = false;
  let delayedRetry;
  const relay = inboxFixture(async (request) => {
    if (delayedRetry && (await request.text()).endsWith("/" + delayedRetry.operationId)) {
      await delay(Math.max(0, delayedRetry.expiresAt - Date.now() + 20));
    }
    return new Response(null, { status: failAcknowledgment && new URL(request.url).pathname === "/put" ? 503 : 204 });
  });
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const anchor = newAnchor();
  const sender = new Endpoint();
  const recipient = new Endpoint();
  const otherServer = new Endpoint();
  const signed = (endpoint, purpose, fields = {}) => action(relay, origin, accountId, anchor, endpoint, purpose, fields);
  assert.equal((await action(relay, origin, accountId, anchor, sender, "genesis", {
    anchor, signingKey: sender.publicKey,
  }, session)).status, 201);
  for (const endpoint of [recipient, otherServer]) {
    assert.equal((await signed(sender, "admit", {
      targetEndpointId: endpoint.id, signingKey: endpoint.publicKey, kind: "server", relayEnabled: true,
    })).status, 201);
  }

  const operationId = randomBytes(16).toString("base64url");
  const ciphertext = randomBytes(6000).toString("base64url");
  const expiresAt = Date.now() + 60_000;
  const operation = { operationId, targetEndpointId: recipient.id, expiresAt, ciphertext };
  assert.equal((await signed(sender, "inbox-enqueue", { ...operation, expiresAt: Date.now() - 1 })).status, 400);
  assert.equal((await signed(sender, "inbox-enqueue", { ...operation, expiresAt: Date.now() + 8 * 86_400_000 })).status, 400);
  assert.equal((await signed(sender, "inbox-enqueue", operation)).status, 201);
  assert.equal((await signed(sender, "inbox-enqueue", operation)).status, 200);
  assert.equal((await signed(recipient, "relay-setting", { revision: 1, enabled: false })).status, 200);
  assert.equal((await signed(sender, "inbox-enqueue", operation)).status, 200);
  assert.equal((await signed(sender, "inbox-enqueue", { ...operation, operationId: randomBytes(16).toString("base64url") })).status, 404);
  assert.equal((await signed(recipient, "relay-setting", { revision: 2, enabled: true })).status, 200);
  assert.equal((await signed(sender, "inbox-enqueue", { ...operation, expiresAt: expiresAt + 1 })).status, 409);
  assert.equal((await signed(sender, "inbox-list")).status, 403);
  assert.deepEqual((await (await signed(otherServer, "inbox-list")).json()).operations, []);
  assert.deepEqual((await (await signed(recipient, "inbox-list")).json()).operations, [
    { operationId, expiresAt, ciphertext, issuerEndpointId: sender.id },
  ]);

  const acknowledgment = { operationId, issuerEndpointId: sender.id };
  assert.equal((await signed(otherServer, "inbox-ack", acknowledgment)).status, 404);
  failAcknowledgment = true;
  assert.equal((await signed(recipient, "inbox-ack", acknowledgment)).status, 503);
  failAcknowledgment = false;
  assert.equal((await (await signed(recipient, "inbox-list")).json()).operations.length, 1);
  assert.equal((await signed(recipient, "inbox-ack", acknowledgment)).status, 200);
  assert.equal((await signed(recipient, "inbox-ack", acknowledgment)).status, 200);
  assert.deepEqual((await (await signed(recipient, "inbox-list")).json()).operations, []);

  const db = await relay.getD1Database("ACCOUNT_DB");
  await db.prepare("INSERT INTO pending_operations VALUES (?, ?, ?, ?, ?, ?)")
    .bind(accountId, sender.id, operationId, recipient.id, expiresAt, ciphertext).run();
  assert.deepEqual((await (await signed(recipient, "inbox-list")).json()).operations, []);
  assert.equal((await signed(sender, "inbox-enqueue", operation)).status, 409);
  const expiredId = randomBytes(16).toString("base64url");
  await db.prepare("INSERT INTO pending_operations VALUES (?, ?, ?, ?, ?, ?)")
    .bind(accountId, sender.id, expiredId, recipient.id, Date.now() - 1, ciphertext).run();
  assert.deepEqual((await (await signed(recipient, "inbox-list")).json()).operations, []);

  const expiring = { ...operation, operationId: randomBytes(16).toString("base64url"), expiresAt: Date.now() + 4000 };
  assert.equal((await signed(sender, "inbox-enqueue", expiring)).status, 201);
  delayedRetry = expiring;
  const lateRetry = await signed(sender, "inbox-enqueue", expiring);
  assert.equal(lateRetry.status, 400);
  assert.deepEqual(await lateRetry.json(), { error: "invalid_pending_operation" });
});

test("flow control defers a frame until the receiver can accept it without disconnecting", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const client = new Endpoint(), server = new Endpoint(), anchor = newAnchor();
  assert.equal((await action(relay, origin, accountId, anchor, client, "genesis", {
    anchor, signingKey: client.publicKey,
  }, session)).status, 201);
  assert.equal((await action(relay, origin, accountId, anchor, client, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  const source = await connect(relay, origin, accountId, anchor, server, true);
  const receiver = await connect(relay, origin, accountId, anchor, client, true);
  const payload = Buffer.concat([Buffer.from(client.id, "hex"), randomBytes(64 * 1024)]);
  const send = async () => {
    const reply = nextWebSocketEvent(source, "message");
    source.send(payload);
    return JSON.parse((await reply).data);
  };
  const receipts = [];
  for (let frame = 0; frame < 3; frame++) {
    const incoming = nextWebSocketEvent(receiver, "message");
    assert.deepEqual(await send(), { queued: client.id });
    receipts.push(Buffer.from((await incoming).data).subarray(32, 48).toString("base64url"));
  }
  assert.deepEqual(await send(), { deferred: client.id });
  const resumed = nextWebSocketEvent(receiver, "message");
  receiver.send(JSON.stringify({ ack: receipts.shift() }));
  let reply;
  for (let poll = 0; poll < 10; poll++) {
    reply = await send();
    if (reply.queued) break;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  assert.deepEqual(reply, { queued: client.id });
  assert.deepEqual(Buffer.from((await resumed).data).subarray(48), payload.subarray(32));
  source.close();
  receiver.close();
});

test("measurement: local quiet sockets, signed renewal and active round-trips", {
  skip: process.env.MYTERM_RELAY_MEASURE !== "1",
  timeout: 150_000,
}, async (test) => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const client = new Endpoint();
  const server = new Endpoint();
  const anchor = newAnchor();
  assert.equal((await action(relay, origin, accountId, anchor, client, "genesis", {
    anchor, signingKey: client.publicKey,
  }, session)).status, 201);
  assert.equal((await action(relay, origin, accountId, anchor, client, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  const [clientSocket, serverSocket] = await Promise.all(
    [client, server].map((endpoint) => connect(relay, origin, accountId, anchor, endpoint)),
  );

  const quietStart = performance.now();
  const rounds = process.env.MYTERM_RELAY_MEASURE_LONG === "1" ? 4 : 1;
  for (let round = 0; round < rounds; round++) {
    await Promise.all([[client, clientSocket], [server, serverSocket]].map(async ([endpoint, socket]) => {
      const { data } = await within(40_000, nextWebSocketEvent(socket, "message"));
      const challenge = JSON.parse(data);
      assert.equal(challenge.challenge, "liveness");
      socket.send(JSON.stringify({
        nonce: challenge.nonce, proof: endpoint.signature(origin, anchor, "liveness", challenge.nonce),
      }));
    }));
  }
  const quietMilliseconds = performance.now() - quietStart;

  const ciphertext = randomBytes(512);
  const outgoing = Buffer.concat([Buffer.from(server.id, "hex"), ciphertext]);
  const incoming = Buffer.concat([Buffer.from(client.id, "hex"), ciphertext]);
  const measures = [];
  const activeStart = performance.now();
  for (let sequence = 0; sequence < 240; sequence++) {
    const start = performance.now();
    await measuredFrame(clientSocket, serverSocket, outgoing, ciphertext);
    await measuredFrame(serverSocket, clientSocket, incoming, ciphertext);
    measures.push(performance.now() - start);
  }
  const activeMilliseconds = performance.now() - activeStart;
  measures.sort((lhs, rhs) => lhs - rhs);
  test.diagnostic(JSON.stringify({
    runtime: "local workerd via Miniflare",
    connections: 2,
    quietMilliseconds,
    signedRenewalsPerConnection: rounds,
    activeMilliseconds,
    roundTrips: measures.length,
    ciphertextBytesPerFrame: ciphertext.length,
    latencyP50Milliseconds: measures[Math.floor(measures.length * .50)],
    latencyP95Milliseconds: measures[Math.floor(measures.length * .95)],
  }));
  clientSocket.close();
  serverSocket.close();
});

test("the hourly trigger publishes an archive while authenticated relay sockets remain online", { timeout: 45000 }, async () => {
  const relay = fixture({
    RELAY_LIFECYCLE_MODE: "enforce", RELAY_BACKUP_RETENTION_DAYS: "30",
    RELAY_BACKUP_WRAPPING_KEY: Buffer.alloc(32, 7).toString("base64url"),
  }, passkeyRateLimits, {
    r2Buckets: { SECURITY_CONTROL: "backup-e2e-source", BACKUP_EXPORTS: "backup-e2e-exports", BACKUP_KEYS: "backup-e2e-keys" },
    durableObjects: {
      ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true },
      BACKUP_JOB: { className: "RelayBackupJob", useSQLite: true },
    },
  });
  await migrate(relay);
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  await control.put("relay-lifecycle-baseline/v1", JSON.stringify({ version: 1, origin }));
  const publicationKey = "relay-backup-publication/v1";
  await control.put(publicationKey, JSON.stringify({
    version: 1, generation: "12345678-1234-4567-8abc-0123456789ab",
    revision: "12345678-1234-4567-8abc-9876543210ba", pendingDeletion: null, published: [],
  }));
  const { accountId, session } = await registerUser(relay);
  const endpoint = new Endpoint();
  const anchor = newAnchor();
  assert.equal((await action(relay, origin, accountId, anchor, endpoint, "genesis", {
    anchor, signingKey: endpoint.publicKey,
  }, session)).status, 201);
  const socket = await connect(relay, origin, accountId, anchor, endpoint);
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: "0 * * * *" })).outcome, "ok");
  let archive;
  for (let i = 0; i < 85; i++) {
    const marker = await (await control.get(publicationKey)).json();
    archive = marker.published[0];
    if (archive) break;
    await delay(250);
  }
  assert.ok(archive);
  assert.equal(socket.readyState, WebSocket.OPEN);
  const exports = await relay.getR2Bucket("BACKUP_EXPORTS");
  assert.ok((await exports.list()).objects.some(({ key }) => key.endsWith("/manifest")));
  assert.equal((await (await relay.getR2Bucket("BACKUP_KEYS")).list()).objects.length, 1);
  socket.close();
});

test("restored private move alarms enforce the original expiry and preserve prepared and committed moves", async () => {
  const generation = "a".repeat(64);
  const relay = fixture({ RELAY_RESTORE_GENERATION: generation, RELAY_LIFECYCLE_MODE: "enforce" }, passkeyRateLimits, {
    modules: [
      { type: "ESModule", path: "test/restore-move-wrapper.js", contents: `
        import worker, { AccountRouter as Router } from "../dist/index.js";
        export default worker;
        export class AccountRouter extends Router {
          moveAlarm() { return this.ctx.storage.getAlarm(); }
          async runMoveAlarm() {
            await this.ctx.storage.deleteAlarm();
            await super.alarm();
          }
        }
      ` },
      { type: "ESModule", path: "dist/index.js" },
    ],
  });
  await migrate(relay);
  const db = await relay.getD1Database("ACCOUNT_DB");
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  const gate = "relay-restore-interlock/v1";
  await control.put(gate, JSON.stringify({ generation, state: "paused" }));
  const routers = await relay.getDurableObjectNamespace("ACCOUNT_ROUTER");
  const leasedAccount = crypto.randomUUID();
  const leasedRouter = routers.getByName(leasedAccount);
  const pin = { challenge: "fixture-challenge", locationDigest: "b".repeat(64), locationSequence: 1 };
  assert.equal(await leasedRouter.restoredLeasePinMatches(leasedAccount, generation, pin), false);
  await leasedRouter.mountRestorePage(generation, "move_metadata", JSON.stringify([
    { cursor: "account-write-lease-adoption-v1", row: pin },
  ]));
  assert.equal(await leasedRouter.restoredLeasePinMatches(leasedAccount, generation, pin), true);
  assert.equal(await leasedRouter.restoredLeasePinMatches(leasedAccount, generation, { ...pin, locationSequence: 2 }), false);
  const reserve = "destination-move-reservation-v1";
  const stage = "destination-move-stage-v1";
  const chunk = "destination-move-chunk-v1/0";
  const marker = "destination-move-private-partition";
  const registeredAt = Date.now() - 1_000;
  const index = account => db.prepare("SELECT account_id FROM backup_move_partitions WHERE account_id = ?").bind(account).first();
  const rows = async (partition, table) => JSON.parse(await partition.backupSourcePage(table, null)).rows;
  const mount = async (expiresAt, retained) => {
    const account = crypto.randomUUID();
    await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, ?)").bind(account, account, registeredAt).run();
    await db.prepare("INSERT INTO backup_move_partitions VALUES (?)").bind(account).run();
    await control.put("relay-lifecycle/v1/" + account, JSON.stringify({
      version: 1, accountId: account, revision: crypto.randomUUID(), prior: null,
      next: { registeredAt, anchor: null, lastContact: null, graceDeadline: null, suspended: false, settings: [], move: null, closureAt: null },
      validUntil: null, validFrom: null,
    }));
    const canonical = routers.getByName(account);
    const partition = routers.getByName(reserve + "/" + account);
    const transferPrivateKey = { backupBuffer: "AQID" };
    const metadata = [
      { cursor: marker, row: true },
      { cursor: reserve, row: { requestId: "fixture", expiresAt, ticket: {}, transferPrivateKey } },
      { cursor: stage, row: { phase: "staged" } },
      ...(retained ? [{ cursor: retained, row: true }] : []),
    ];
    await partition.mountRestorePage(generation, "move_metadata", JSON.stringify(metadata));
    await partition.mountRestorePage(generation, "move_chunks", JSON.stringify([{ cursor: chunk, row: transferPrivateKey }]));
    assert.equal(await partition.moveAlarm(), null);
    await canonical.reconcileRestoredLifecycle(account, generation);
    return { account, partition };
  };
  const expectPurged = async ({ account, partition }) => {
    assert.deepEqual(await rows(partition, "move_metadata"), [{ cursor: marker, row: true }]);
    assert.deepEqual(await rows(partition, "move_chunks"), []);
    assert.equal(await index(account), null);
  };
  const expectRetained = async ({ account, partition }, expiresAt) => {
    const reservation = (await rows(partition, "move_metadata")).find(row => row.cursor === reserve);
    assert.equal(reservation?.row.expiresAt, expiresAt);
    assert.deepEqual(reservation.row.transferPrivateKey, { backupBuffer: "AQID" });
    assert.equal((await rows(partition, "move_chunks")).length, 1);
    assert.ok(await index(account));
  };

  const past = Date.now() - 100;
  await expectPurged(await mount(past));
  const preparedKey = "destination-move-prepared-v1";
  const committedKey = "destination-move-commit-v1";
  const prepared = await mount(past, preparedKey);
  const committed = await mount(past, committedKey);
  const expiry = Date.now() + 10_000;
  const pending = await mount(expiry);
  assert.equal(await pending.partition.moveAlarm(), expiry);
  await delay(Math.max(0, expiry - Date.now()) + 25);
  await pending.partition.runMoveAlarm();
  assert.ok(await pending.partition.moveAlarm() > expiry);
  await expectRetained(pending, expiry);

  await db.prepare("INSERT INTO relay_restore_control VALUES (1, ?)").bind(generation).run();
  await control.put(gate, JSON.stringify({ generation, state: "ready" }));
  await pending.partition.runMoveAlarm();
  assert.equal(await pending.partition.moveAlarm(), null);
  await expectPurged(pending);
  for (const [protectedMove, proof] of [[prepared, preparedKey], [committed, committedKey]]) {
    await protectedMove.partition.runMoveAlarm();
    assert.equal(await protectedMove.partition.moveAlarm(), null);
    assert.ok((await rows(protectedMove.partition, "move_metadata")).some(row => row.cursor === proof));
    await expectRetained(protectedMove, past);
  }
});

test("production backup alarms finish a bounded D1 fallback under continuous writes across sixteen accounts",
  { timeout: 210_000 }, async t => {
    const remainingHour = 3_600_000 - Date.now() % 3_600_000;
    if (remainingHour < 220_000) {
      t.skip("The live alarm test needs an uninterrupted current export hour.");
      return;
    }
    const relay = fixture({
      RELAY_LIFECYCLE_MODE: "enforce", RELAY_BACKUP_RETENTION_DAYS: "30", RELAY_BACKUP_D1_QUIESCENCE: "1",
      RELAY_BACKUP_WRAPPING_KEY: Buffer.alloc(32, 7).toString("base64url"),
    }, passkeyRateLimits, {
      r2Buckets: { SECURITY_CONTROL: "scheduled-pressure-control", BACKUP_EXPORTS: "scheduled-pressure-exports",
        BACKUP_KEYS: "scheduled-pressure-keys" },
      durableObjects: {
        ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true },
        BACKUP_JOB: { className: "RelayBackupJob", useSQLite: true },
      },
    });
    await migrate(relay);
    const db = await relay.getD1Database("ACCOUNT_DB");
    const control = await relay.getR2Bucket("SECURITY_CONTROL");
    const publicationKey = "relay-backup-publication/v1";
    await control.put("relay-lifecycle-baseline/v1", JSON.stringify({ version: 1, origin }));
    await control.put(publicationKey, JSON.stringify({
      version: 1, generation: "12345678-1234-4567-8abc-0123456789ab",
      revision: "12345678-1234-4567-8abc-9876543210ba", pendingDeletion: null, published: [],
    }));
    const accounts = [];
    for (let i = 0; i < 16; i++) {
      const { accountId, session } = await registerUser(relay);
      const endpoint = new Endpoint();
      const anchor = newAnchor();
      assert.equal((await action(relay, origin, accountId, anchor, endpoint, "genesis", {
        anchor, signingKey: endpoint.publicKey,
      }, session)).status, 201);
      await db.prepare("INSERT INTO opaque_account_state VALUES (?, 1, ?)").bind(accountId, "fixture-state").run();
      accounts.push(accountId);
    }

    let running = true;
    let writes = 0;
    let deferrals = 0;
    let firstDeferral = null;
    let lastDeferral = null;
    const writer = (async () => {
      while (running) {
        const accountId = accounts[(writes + deferrals) % accounts.length];
        try {
          await db.prepare("UPDATE opaque_account_state SET revision = revision + 1 WHERE account_id = ?").bind(accountId).run();
          writes++;
        } catch (cause) {
          if (!String(cause).includes("relay_backup_write_quiesced")) throw cause;
          lastDeferral = performance.now();
          firstDeferral ??= lastDeferral;
          deferrals++;
        }
        await delay(50);
      }
    })();
    const started = performance.now();
    try {
      const worker = await relay.getWorker();
      assert.equal((await worker.scheduled({ cron: "0 * * * *" })).outcome, "ok");
      let archive;
      let owner;
      for (let i = 0; i < 1_000; i++) {
        const marker = await (await control.get(publicationKey)).json();
        archive = marker.published[0];
        if (archive) break;
        const active = await db.prepare("SELECT owner, expires_at FROM relay_backup_write_lease").first();
        if (active) {
          owner ??= active.owner;
          assert.equal(active.owner, owner, "A second lease was needed before the archive published.");
          assert.ok(active.expires_at > Date.now(), "The production fallback reached the end of its 30-second lease.");
        }
        await delay(200);
      }
      assert.ok(archive, "The production alarms did not publish an archive.");
      assert.equal(archive.id, owner, "The archive must come from the actual D1 fallback attempt.");
      assert.ok(writes > 100 && deferrals > 0, "Continuous D1 writes must force the fallback and observe deferrals.");
      assert.ok(lastDeferral - firstDeferral < 30_000);
      t.diagnostic(JSON.stringify({ accounts: accounts.length, writes, deferrals,
        elapsedMs: Math.round(performance.now() - started), deferralMs: Math.round(lastDeferral - firstDeferral) }));
    } finally {
      running = false;
      await writer;
    }
  });

test("approval rendezvous completes real native PAKE, private TLS, and canonical admission", {
  skip: !process.env.MYTERM_APPROVAL_SWIFT_PACKAGE || !process.env.MYTERM_ENROLLMENT_RUST_BINARY,
}, async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId } = await registerUser(relay);
  const db = await relay.getD1Database("ACCOUNT_DB");
  const code = randomBytes(32).toString("base64url");
  const base = "/v1/accounts/" + accountId;
  const paths = new Set(["/v1/passkeys/session", ...["endpoint-challenge", "actions/genesis", "actions/approval-applicant",
    "actions/approval-approver", "actions/canonical-route-removals", "actions/canonical-route-admit", "actions/connect"]
    .map(path => base + "/" + path)]);
  const bridge = createServer(async (request, response) => {
    if (request.method !== "POST" || !paths.has(request.url)) { response.writeHead(404).end(); return; }
    try {
      const chunks = [];
      let size = 0;
      for await (const chunk of request) {
        size += chunk.length;
        if (size > 100_000) { response.writeHead(413).end(); return; }
        chunks.push(chunk);
      }
      const body = Buffer.concat(chunks);
      if (request.url === "/v1/passkeys/session") {
        const { code: received, codeVerifier, redirectUri } = JSON.parse(body);
        assert.equal(received, code);
        await db.prepare("INSERT INTO passkey_authorization_codes VALUES (?, ?, ?, ?, ?)").bind(
          createHash("sha256").update(code).digest("hex"), accountId,
          createHash("sha256").update(codeVerifier).digest("base64url"), redirectUri, Date.now() + 60_000,
        ).run();
      }
      const headers = new Headers();
      for (const field of ["authorization", "content-type", "myterm-nonce", "myterm-signature"]) {
        if (typeof request.headers[field] === "string") headers.set(field, request.headers[field]);
      }
      if (request.url.endsWith("/approval-applicant") || request.url.endsWith("/approval-approver")) {
        assert.ok(!Object.hasOwn(JSON.parse(body), "code"));
      }
      const result = await relay.dispatchFetch(origin + request.url, { method: request.method, headers, body });
      response.writeHead(result.status, { "content-type": "application/json" })
        .end(Buffer.from(await result.arrayBuffer()));
    } catch (cause) { response.destroy(cause); }
  });
  await new Promise((resolve, reject) => bridge.once("error", reject).listen(0, "127.0.0.1", resolve));
  try {
    const address = bridge.address();
    assert.ok(address && typeof address === "object");
    const seed = randomBytes(32).toString("base64url");
    const fixtureConfig = { origin, accountId, anchor: newAnchor(), bridgeOrigin: `http://127.0.0.1:${address.port}`,
      writerSeed: seed, readerSeed: seed, recipientSeed: seed };
    const build = process.env.MYTERM_RELAY_SWIFT_PREBUILT === "1" ? ["--skip-build"] : [];
    await promisify(execFile)("swift", ["test", "--package-path", process.env.MYTERM_APPROVAL_SWIFT_PACKAGE,
      ...build, "--filter", "nativeSwiftApprovalInteroperatesWithWorkerd"], { timeout: 300_000,
      env: { ...process.env, MYTERM_WORKER_APPROVAL_AUTHORIZATION_CODE: code, MYTERM_WORKER_STORAGE_FIXTURE: JSON.stringify(fixtureConfig) } });
  } finally {
    await new Promise((resolve, reject) => bridge.close(error => error ? reject(error) : resolve()));
  }
});

test("native Swift signed account storage interoperates with workerd", {
  skip: process.env.MYTERM_RELAY_NATIVE_STORAGE !== "1",
}, async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const anchor = newAnchor();
  const writer = new Endpoint();
  const reader = new Endpoint();
  const recipient = new Endpoint();
  assert.equal((await action(relay, origin, accountId, anchor, writer, "genesis", {
    anchor, signingKey: writer.publicKey,
  }, session)).status, 201);
  for (const [endpoint, kind] of [[reader, "client"], [recipient, "server"]]) {
    assert.equal((await action(relay, origin, accountId, anchor, writer, "admit", {
      targetEndpointId: endpoint.id, signingKey: endpoint.publicKey, kind, relayEnabled: true,
    })).status, 201);
  }

  // Keep the signed origin and exact request body while restricting the native client to loopback.
  const base = "/v1/accounts/" + accountId;
  const paths = new Set(["endpoint-challenge", "actions/state-read", "actions/state-write",
    "actions/inbox-enqueue", "actions/inbox-list", "actions/inbox-ack"].map(path => base + "/" + path));
  const bridge = createServer(async (request, response) => {
    if (request.method !== "POST" || !paths.has(request.url)) {
      response.writeHead(404).end();
      return;
    }
    try {
      const chunks = [];
      let size = 0;
      for await (const chunk of request) {
        size += chunk.length;
        if (size > 70 * 1024) {
          response.writeHead(413).end();
          return;
        }
        chunks.push(chunk);
      }
      const headers = new Headers();
      for (const field of ["content-type", "myterm-nonce", "myterm-signature"]) {
        if (typeof request.headers[field] === "string") headers.set(field, request.headers[field]);
      }
      const result = await relay.dispatchFetch(origin + request.url, {
        method: request.method, headers, body: Buffer.concat(chunks),
      });
      response.writeHead(result.status, { "content-type": "application/json" })
        .end(Buffer.from(await result.arrayBuffer()));
    } catch (cause) {
      response.destroy(cause);
    }
  });
  await new Promise((resolve, reject) => {
    bridge.once("error", reject).listen(0, "127.0.0.1", resolve);
  });
  try {
    const address = bridge.address();
    assert.ok(address && typeof address === "object");
    const fixtureConfig = {
      origin, accountId, anchor, bridgeOrigin: "http://127.0.0.1:" + address.port,
      writerSeed: writer.keys.privateKey.export({ format: "jwk" }).d,
      readerSeed: reader.keys.privateKey.export({ format: "jwk" }).d,
      recipientSeed: recipient.keys.privateKey.export({ format: "jwk" }).d,
    };
    const packagePath = fileURLToPath(new URL("../../../Packages/MyTermRemote", import.meta.url));
    const build = process.env.MYTERM_RELAY_SWIFT_PREBUILT === "1" ? ["--skip-build"] : [];
    await promisify(execFile)("swift", ["test", "--package-path", packagePath, "--jobs", "4",
      ...build, "--filter", "nativeSwiftStorageInteroperatesWithWorkerd"], {
      timeout: 300_000, env: { ...process.env, MYTERM_WORKER_STORAGE_FIXTURE: JSON.stringify(fixtureConfig) },
    });
    const db = await relay.getD1Database("ACCOUNT_DB");
    assert.equal(await db.prepare("SELECT revision FROM opaque_account_state WHERE account_id = ?")
      .bind(accountId).first("revision"), 1);
    const control = await relay.getR2Bucket("SECURITY_CONTROL");
    const entries = await control.list({ prefix: "pending-operations/acknowledged/v1/" + accountId + "/" + writer.id });
    assert.equal(entries.objects.length, 1);
  } finally {
    await new Promise((resolve, reject) => bridge.close(error => error ? reject(error) : resolve()));
  }
});

test("canonical routing accepts a challenge-bound grant from the Rust authority", { skip: !routingAuthorityBinary }, async (t) => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const directory = await mkdtemp(join(tmpdir(), "myterm-relay-routing-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const run = (operation, data) => {
    const result = spawnSync(routingAuthorityBinary, ["enrollment", operation, directory], {
      input: data === undefined ? undefined : JSON.stringify(data), encoding: "utf8", timeout: 10_000,
    });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stderr);
    return JSON.parse(result.stdout);
  };
  const request = (operation, data) => run("authority-request", { operation, ...data });
  const authorityKey = run("authority-identity");
  const founder = new Endpoint();
  const delegate = new Endpoint();
  const server = new Endpoint();
  const { receipt: genesis, digest: anchor } = signedAccountStatement(founder, "genesis", {
    authority: authorityKey, firstClient: founder.publicKey, nonce: randomBytes(32).toString("base64url"),
  });
  assert.equal(run("configure-authority", { anchor, genesis }), anchor);
  const selected = signedAccountStatement(founder, "initialize-relay-location", {
    account: anchor, relayAccountId: accountId, relayOrigin: origin,
  }).receipt;
  const location = request("initialize-relay-location", { request: selected });
  const credential = request("issue", { request: signedAccountStatement(founder, "issue-enrollment-credential", {
    account: anchor, creator: founder.publicKey, holder: delegate.publicKey, mode: "reusable", operation: "1".repeat(32),
  }).receipt });
  const credentialId = JSON.parse(Buffer.from(credential.statement, "base64url")).id;
  const enrollment = signedAccountStatement(server, "server-enrollment-request", {
    account: anchor, credential: credentialId, name: "Private server name", relayAccess: false, server: server.publicKey,
  });
  const possession = signedAccountStatement(delegate, "server-enrollment-holder-proof", { enrollmentDigest: enrollment.digest }).receipt;
  const admission = request("redeem", { presentation: { credential, request: enrollment.receipt, possession } });
  assert.equal((await action(relay, origin, accountId, anchor, founder, "genesis", {
    anchor, signingKey: founder.publicKey,
  }, session)).status, 201);
  const base = `/v1/accounts/${accountId}`;
  const submitGrant = async (purpose) => {
    const challengeResponse = await post(relay, `${base}/endpoint-challenge`, { endpointId: server.id, purpose });
    assert.equal(challengeResponse.status, 200);
    const { nonce } = await challengeResponse.json();
    const authorization = request("authorize-relay-routing", { request: signedAccountStatement(server, "relay-routing-request", {
      account: anchor, challenge: nonce, endpoint: server.publicKey, relayAccountId: accountId, relayOrigin: origin,
    }).receipt });
    assert.ok(!Buffer.from(authorization.statement, "base64url").includes("Private server name"));
    const payload = { endpointId: server.id, signingKey: server.publicKey, genesis, location, authorization };
    return post(relay, `${base}/actions/${purpose}`, payload, {
      "MyTerm-Nonce": nonce,
      "MyTerm-Signature": server.signature(origin, anchor, purpose, nonce, JSON.stringify(payload)),
    });
  };
  const checked = await submitGrant("canonical-route-check");
  assert.equal(checked.status, 200);
  const result = await checked.json();
  assert.equal(result.membershipSequence, 2);
  assert.equal(result.membershipHead, createHash("sha256").update("myterm-account-v1:membership-event\0")
    .update(Buffer.from(admission.statement, "base64url")).digest("hex"));

  assert.equal((await submitGrant("canonical-route-admit")).status, 409);
  const project = (after) => action(relay, origin, accountId, anchor, founder, "canonical-route-removals", {
    genesis, location, page: request("relay-routing-removals", { after }),
  });
  const posted = await project({ digest: anchor, sequence: 0 });
  assert.equal(posted.status, 200);
  const prior = (await posted.json()).checkpoint;
  assert.equal((await submitGrant("canonical-route-admit")).status, 201);
  assert.equal((await action(relay, origin, accountId, anchor, server, "connect")).status, 401);
  assert.equal((await action(relay, origin, accountId, anchor, server, "relay-setting", { revision: 1, enabled: true })).status, 200);
  const socket = await connect(relay, origin, accountId, anchor, server);

  request("manage", { request: signedAccountStatement(founder, "manage-server-enrollment", {
    account: anchor, actor: founder.publicKey, change: { kind: "remove-identity", value: server.publicKey }, operation: "2".repeat(32),
  }).receipt });
  const closed = within(10_000, nextWebSocketEvent(socket, "close"));
  const removed = await project(prior);
  assert.equal(removed.status, 200);
  assert.equal((await closed).code, 4403);
  assert.equal((await removed.json()).checkpoint.sequence, 3);
  assert.equal((await action(relay, origin, accountId, anchor, founder, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 409);
});
