import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { createHash, randomBytes, sign } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { action, connect, connectWithNonce, Endpoint, newAnchor, nextWebSocketEvent } from "./endpoint-fixture.mjs";
import { migrate } from "./migrations.mjs";
import { VirtualAuthenticator } from "./virtual-authenticator.mjs";
import { after, test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const origin = "https://myterm-relay-beta.gordonbeeming.dev";
const bindings = {
  RELAY_CHANNEL: "beta",
  RELAY_ORIGIN: origin,
  RELAY_RP_ID: "myterm-relay-beta.gordonbeeming.dev",
  RELAY_REGISTRATION: "public",
  RELAY_REVISION: "0123456789012345678901234567890123456789",
  RELAY_OPERATOR_BOOTSTRAP: "fixture-only",
  RELAY_REGISTRATION_RATE_KEY: Buffer.alloc(32, 8).toString("base64url"),
};

const localManifest = JSON.parse(await readFile(new URL("../wrangler.jsonc", import.meta.url), "utf8"));
const passkeyRateLimits = Object.fromEntries(localManifest.ratelimits.map(({ name, ...binding }) => [name, binding]));
const [cleanupCron] = localManifest.triggers.crons;
assert.ok(cleanupCron);
const fixtures = [];
after(async () => Promise.all(fixtures.map((fixture) => fixture.dispose())));

function fixture(overrides = {}, ratelimits = passkeyRateLimits, options = {}) {
  const instance = new Miniflare(convertV4MiniflareOptions({
    modules: true,
    scriptPath: "dist/index.js",
    compatibilityDate: "2026-11-27",
    compatibilityFlags: ["nodejs_compat"],
    d1Databases: { ACCOUNT_DB: "relay-test-db" },
    r2Buckets: { SECURITY_CONTROL: "relay-test-control" },
    durableObjects: { ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true } },
    ratelimits,
    bindings: { ...bindings, ...overrides },
    ...options,
  }));
  fixtures.push(instance);
  return instance;
}

function inboxFixture(gate, overrides) {
  return fixture(overrides, passkeyRateLimits, {
    modules: [
      { type: "ESModule", path: "test/relay-storage-wrapper.js", contents: `
        import worker, { AccountRouter as Router } from "../dist/index.js";
        export default worker;
        export class AccountRouter extends Router {
          constructor(state, env) {
            async function gated(method, key, ...args) {
              const gate = await env.INBOX_TEST_GATE.fetch("http://inbox.test/" + method, { method: "POST", body: key });
              if (!gate.ok) throw new Error("Test storage failure");
              const result = await env.SECURITY_CONTROL[method](key, ...args);
              if (gate.status === 208) throw new Error("Test storage reply lost after commit");
              return result;
            }
            super(state, { ...env, SECURITY_CONTROL: {
              get: (...args) => gated("get", ...args),
              head: (...args) => gated("head", ...args),
              put: (...args) => gated("put", ...args),
              list: (...args) => env.SECURITY_CONTROL.list(...args),
              delete: (...args) => env.SECURITY_CONTROL.delete(...args),
            } });
            this.testStorage = state.storage;
          }
          restoreLegacyEndpoint(endpointId) {
            this.testStorage.sql.exec("UPDATE endpoints SET relay_enabled = 1 WHERE id = ?", endpointId);
          }
          async runRoutingRecoveryAlarm() {
            const scheduled = await this.testStorage.getAlarm();
            if (scheduled === null) throw new Error("Missing routing recovery alarm");
            await this.testStorage.deleteAlarm();
            await super.alarm();
            const checkpoint = this.testStorage.sql.exec("SELECT sequence, digest FROM canonical_routing_checkpoint").one();
            return JSON.stringify({ scheduled, checkpoint, nextAlarm: await this.testStorage.getAlarm() });
          }
        }
      ` },
      { type: "ESModule", path: "dist/index.js" },
    ],
    serviceBindings: { INBOX_TEST_GATE: gate },
  });
}

test("preflight reports the version and rejects crossed beta origins and passkey RP IDs", async () => {
  const relay = fixture();
  assert.equal((await relay.dispatchFetch(origin + "/v1/capabilities")).status, 503);
  await migrate(relay);
  const supported = await relay.dispatchFetch(origin + "/v1/capabilities");
  assert.equal(supported.status, 200);
  const capabilities = await supported.json();
  assert.equal(capabilities.protocol, 1);
  assert.equal(capabilities.schema, 16);
  const crossed = await relay.dispatchFetch("https://myterm-relay.gordonbeeming.dev/v1/capabilities");
  assert.equal(crossed.status, 421);
  const unsafe = await fixture({ RELAY_RP_ID: "gordonbeeming.dev" }).dispatchFetch(origin + "/v1/capabilities");
  assert.equal(unsafe.status, 503);
  const privateDevelopment = await fixture({
    RELAY_ORIGIN: "https://myterm-relay-dev.gordonbeeming.dev",
    RELAY_RP_ID: "myterm-relay-dev.gordonbeeming.dev",
  }).dispatchFetch("https://myterm-relay-dev.gordonbeeming.dev/v1/capabilities");
  assert.equal(privateDevelopment.status, 503);
});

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

  const closed = nextWebSocketEvent(socket, "close", 45_000);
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

test("an admitted legacy inbox write cannot cross a restore while waiting on storage", { timeout: 120_000 }, async () => {
  const operationId = randomBytes(16).toString("base64url");
  let markWaiting;
  let release;
  const waiting = new Promise(resolve => { markWaiting = resolve; });
  const held = new Promise(resolve => { release = resolve; });
  const relay = inboxFixture(async request => {
    if (new URL(request.url).pathname === "/head" && (await request.text()).endsWith("/" + operationId)) {
      markWaiting();
      await held;
    }
    return new Response(null, { status: 204 });
  });
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const anchor = newAnchor();
  const writer = new Endpoint();
  const recipient = new Endpoint();
  const invoke = (purpose, fields, token) => action(relay, origin, accountId, anchor, writer, purpose, fields, token);
  assert.equal((await invoke("genesis", { anchor, signingKey: writer.publicKey }, session)).status, 201);
  assert.equal((await invoke("admit", {
    targetEndpointId: recipient.id, signingKey: recipient.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  const unusedChallenge = await post(relay, "/v1/accounts/" + accountId + "/endpoint-challenge", {
    endpointId: writer.id, purpose: "state-write",
  });
  assert.equal(unusedChallenge.status, 200);
  const { nonce } = await unusedChallenge.json();
  const reservedSocket = await invoke("connect", {});
  assert.equal(reservedSocket.status, 200);
  const { ticket: oldSocketTicket } = await reservedSocket.json();

  const input = { operationId, targetEndpointId: recipient.id, expiresAt: Date.now() + 120_000, ciphertext: "YQ" };
  const pending = invoke("inbox-enqueue", input);
  const db = await relay.getD1Database("ACCOUNT_DB");
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  try {
    await Promise.race([waiting, pending.then(response => {
      assert.fail("inbox write completed before the held storage lookup: " + response.status);
    })]);
    const generation = "b".repeat(64);
    const key = "relay-restore-interlock/v1";
    await control.put(key, JSON.stringify({ generation, state: "paused" }));
    await db.prepare("INSERT INTO relay_restore_control VALUES (1, ?)").bind(generation).run();
    await control.put(key, JSON.stringify({ generation, state: "ready" }));
  } finally {
    release();
  }
  const rejected = await pending;
  assert.equal(rejected.status, 503);
  assert.deepEqual(await rejected.json(), { error: "relay_restore_unavailable" });
  assert.equal(await db.prepare("SELECT 1 FROM pending_operations WHERE account_id = ? AND operation_id = ?")
    .bind(accountId, operationId).first(), null);
  const oldBody = JSON.stringify({ endpointId: writer.id, expectedRevision: 0, ciphertext: "YQ" });
  const replay = await relay.dispatchFetch(origin + "/v1/accounts/" + accountId + "/actions/state-write", {
    method: "POST", body: oldBody,
    headers: { "Content-Type": "application/json", "MyTerm-Nonce": nonce,
      "MyTerm-Signature": writer.signature(origin, anchor, "state-write", nonce, oldBody) },
  });
  assert.equal(replay.status, 401);
  assert.deepEqual(await replay.json(), { error: "endpoint_proof_invalid" });
  const upgrade = await relay.dispatchFetch(origin + "/v1/accounts/" + accountId + "/socket", {
    headers: { Upgrade: "websocket", Authorization: "Bearer " + oldSocketTicket },
  });
  assert.equal(upgrade.status, 401);
  assert.deepEqual(await upgrade.json(), { error: "connect_ticket_invalid" });
  assert.equal((await invoke("inbox-enqueue", input)).status, 201);
});

test("scheduled authentication cleanup drains expired rows in bounded passes and preserves live state", async () => {
  const relay = fixture();
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: cleanupCron })).outcome, "ok");
  await migrate(relay);
  const cutoff = Date.now();
  const db = await relay.getD1Database("ACCOUNT_DB");
  await db.prepare("INSERT INTO accounts(id, role, user_handle, created_at) VALUES ('account', 'personal', 'handle', ?)")
    .bind(cutoff - 1000).run();
  const authTables = [
    ["passkey_challenges", "challenge, purpose, expires_at", "id, 'login', expiry"],
    ["login_sessions", "token_hash, account_id, expires_at", "id, 'account', expiry"],
    ["registration_invitations", "token_hash, expires_at", "id, expiry"],
    ["passkey_authorization_codes", "code_hash, account_id, code_challenge, redirect_uri, expires_at",
      "id, 'account', 'challenge', 'myterm-companion://auth/callback', expiry"],
  ];
  for (const [table, columns, values] of authTables) {
    await db.prepare(
      `WITH RECURSIVE rows(id, expiry) AS (
        VALUES (0, ?) UNION ALL SELECT id + 1, expiry FROM rows WHERE id < 500
      )
      INSERT INTO ${table}(${columns}) SELECT ${values} FROM rows UNION ALL SELECT ${values}
        FROM (SELECT 'live' AS id, ? AS expiry)`,
    ).bind(cutoff, cutoff + 60_000).run();
  }
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  const marker = "registration-invitations/consumed/v1/0";
  await control.put(marker, "account");
  const runCleanup = () => worker.scheduled({ cron: cleanupCron, scheduledTime: new Date(cutoff) });

  assert.equal((await runCleanup()).outcome, "ok");
  for (const [table] of authTables) {
    assert.deepEqual((await db.prepare(`SELECT expires_at FROM ${table} ORDER BY expires_at`).all()).results,
      [{ expires_at: cutoff }, { expires_at: cutoff + 60_000 }]);
  }

  assert.equal((await runCleanup()).outcome, "ok");
  assert.equal((await runCleanup()).outcome, "ok");
  for (const [table] of authTables) {
    assert.deepEqual((await db.prepare(`SELECT expires_at FROM ${table}`).all()).results,
      [{ expires_at: cutoff + 60_000 }]);
  }
  assert.ok(await db.prepare("SELECT id FROM accounts WHERE id = 'account'").first());
  assert.ok(await control.head(marker));
});

const post = (relay, route, body, extraHeaders = {}) => relay.dispatchFetch(origin + route, {
  method: "POST",
  headers: { "content-type": "application/json", ...extraHeaders },
  body: JSON.stringify(body),
});

async function allowTimeForRateLimitAssertions() {
  // Miniflare resets all 60-second buckets on the wall-clock minute.
  const remaining = 60_000 - Date.now() % 60_000;
  if (remaining < 10_000) await delay(remaining + 100);
}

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

test("missing passkey limiter settings fail closed before issuing a challenge", async () => {
  const withoutKey = fixture({ RELAY_REGISTRATION_RATE_KEY: "" });
  const withoutBindings = fixture({}, {});
  await Promise.all([withoutKey, withoutBindings].map(async relay => {
    await migrate(relay);
    const result = await post(relay, "/v1/passkeys/register/options", {});
    assert.equal(result.status, 503);
    assert.deepEqual(await result.json(), { error: "registration_unavailable" });
    const login = await post(relay, "/v1/passkeys/login/options", {});
    assert.equal(login.status, 503);
    assert.deepEqual(await login.json(), { error: "login_unavailable" });
  }));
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

test("passkey registration and sign-in require verified exact-origin WebAuthn responses", async () => {
  const relay = fixture();
  await migrate(relay);
  const authenticator = new VirtualAuthenticator();
  const options = await post(relay, "/v1/passkeys/register/options", {});
  assert.equal(options.status, 200);
  const { publicKey } = await options.json();
  assert.equal(publicKey.authenticatorSelection.userVerification, "required");
  const body = { challenge: publicKey.challenge, credential: authenticator.register(publicKey, origin) };
  const registration = await post(relay, "/v1/passkeys/register/finish", body);
  assert.equal(registration.status, 201);
  const registered = await registration.json();
  assert.equal(typeof registered.accountId, "string");
  assert.equal(typeof registered.session, "string");
  assert.equal((await post(relay, "/v1/passkeys/register/finish", body)).status, 401);

  const login = await post(relay, "/v1/passkeys/login/options", {});
  const loginOptions = (await login.json()).publicKey;
  const signed = authenticator.authenticate(loginOptions, origin);
  const loginBody = { challenge: loginOptions.challenge, credential: signed };
  const verified = await post(relay, "/v1/passkeys/login/finish", loginBody);
  assert.equal(verified.status, 200);
  assert.equal((await verified.json()).accountId, registered.accountId);
  assert.equal((await post(relay, "/v1/passkeys/login/finish", loginBody)).status, 401);

  const wrong = await post(relay, "/v1/passkeys/login/options", {});
  const wrongOptions = (await wrong.json()).publicKey;
  assert.equal((await post(relay, "/v1/passkeys/login/finish", {
    challenge: wrongOptions.challenge,
    credential: authenticator.authenticate(wrongOptions, "https://attacker.example"),
  })).status, 401);
});

test("authenticated operator bootstrap issues a single-use invitation without granting endpoint trust", async () => {
  const relay = fixture({
    RELAY_CHANNEL: "self-hosted",
    RELAY_ORIGIN: "https://relay.example",
    RELAY_RP_ID: "relay.example",
    RELAY_REGISTRATION: "invitation",
    RELAY_REGISTRATION_RATE_KEY: "",
    RELAY_OPERATOR_BOOTSTRAP: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  });
  await migrate(relay);
  const selfOrigin = "https://relay.example";
  const request = (route, body, secret) => relay.dispatchFetch(selfOrigin + route, {
    method: "POST",
    headers: { "content-type": "application/json", ...(secret ? { authorization: "Bearer " + secret } : {}) },
    body: JSON.stringify(body),
  });
  assert.equal((await request("/v1/passkeys/register/options", {})).status, 403);
  assert.equal((await request("/v1/operator/bootstrap/options", {})).status, 401);
  const bootstrap = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
  const options = (await (await request("/v1/operator/bootstrap/options", {}, bootstrap)).json()).publicKey;
  const operator = await request("/v1/operator/bootstrap/finish", {
    challenge: options.challenge,
    credential: new VirtualAuthenticator().register(options, selfOrigin),
  }, bootstrap);
  assert.equal(operator.status, 201);
  assert.equal((await request("/v1/operator/bootstrap/options", {}, bootstrap)).status, 409);

  const invitation = await request("/v1/operator/invitations", { lifetimeSeconds: 600 }, (await operator.json()).session);
  assert.equal(invitation.status, 201);
  const { token } = await invitation.json();
  const optionsResponses = await Promise.all([0, 1].map(() =>
    request("/v1/passkeys/register/options", { invitation: token }),
  ));
  const requests = await Promise.all(optionsResponses.map(async response => {
    assert.equal(response.status, 200);
    return (await response.json()).publicKey;
  }));
  const proofs = requests.map(options => ({
    challenge: options.challenge,
    credential: new VirtualAuthenticator().register(options, selfOrigin),
  }));
  const db = await relay.getD1Database("ACCOUNT_DB");
  await db.prepare("INSERT INTO relay_backup_write_lease VALUES (1, 'backup-owner', unixepoch('subsec') * 1000 + 30_000)").run();
  const invites = await Promise.all(proofs.map(proof => request("/v1/passkeys/register/finish", proof)));
  assert.deepEqual(invites.map(({ status }) => status).sort(), [403, 503]);
  const deferred = invites.findIndex(response => response.status === 503);
  assert.equal((await invites[deferred].json()).error, "relay_backup_write_deferred");
  assert.equal(await db.prepare("SELECT 1 FROM accounts WHERE role = 'personal'").first(), null);
  const continuation = await db.prepare("SELECT expires_at FROM passkey_challenges WHERE challenge = ?")
    .bind(proofs[deferred].challenge).first("expires_at");
  assert.ok(continuation - Date.now() > 23 * 60 * 60 * 1000);
  await db.prepare("DELETE FROM relay_backup_write_lease").run();
  await db.prepare("UPDATE registration_invitations SET expires_at = ?").bind(Date.now() - 1_000).run();
  assert.equal((await request("/v1/passkeys/register/finish", proofs[1 - deferred])).status, 403);
  assert.equal((await request("/v1/passkeys/register/finish", {
    ...proofs[deferred], credential: new VirtualAuthenticator().register(requests[deferred], selfOrigin),
  })).status, 401);
  assert.equal((await request("/v1/passkeys/register/finish", proofs[deferred])).status, 201);
  assert.equal((await request("/v1/passkeys/register/finish", proofs[deferred])).status, 401);
  assert.equal((await request("/v1/passkeys/register/options", { invitation: token })).status, 403);
  const { token_hash: tokenHash } = await db.prepare("SELECT token_hash FROM registration_invitations").first();
  await db.prepare("UPDATE registration_invitations SET expires_at = ?").bind(Date.now()).run();
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: cleanupCron })).outcome, "ok");
  assert.equal(await db.prepare("SELECT token_hash FROM registration_invitations").first(), null);
  // Restoring a pre-consumption D1 snapshot must not restore the ability to use the invitation.
  await db.prepare("INSERT INTO registration_invitations(token_hash, expires_at) VALUES (?, ?)")
    .bind(tokenHash, Date.now() + 60_000).run();
  assert.equal((await request("/v1/passkeys/register/options", { invitation: token })).status, 403);
});

async function registerUser(relay, bootstrap) {
  const mode = bootstrap ? "/v1/operator/bootstrap" : "/v1/passkeys/register";
  const headers = bootstrap ? { Authorization: "Bearer " + bootstrap } : {};
  const { publicKey } = await (await post(relay, mode + "/options", {}, headers)).json();
  const response = await post(relay, mode + "/finish", {
    challenge: publicKey.challenge,
    credential: new VirtualAuthenticator().register(publicKey, origin),
  }, headers);
  assert.equal(response.status, 201);
  return response.json();
}

test("deletion evidence blocks verified requests without exposing the ledger to invalid proofs", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const base = "/v1/accounts/" + accountId;
  const client = new Endpoint();
  const anchor = newAnchor();
  assert.equal((await action(relay, origin, accountId, anchor, client, "genesis", {
    anchor, signingKey: client.publicKey,
  }, session)).status, 201);
  const headers = { Authorization: "Bearer " + session };
  assert.equal((await post(relay, base + "/deletion", {}, headers)).status, 404);
  const request = await post(relay, base + "/endpoint-challenge", { endpointId: client.id, purpose: "connect" });
  assert.equal(request.status, 200);
  const { nonce } = await request.json();
  const payload = JSON.stringify({ endpointId: client.id });
  const connectProof = (signature) => relay.dispatchFetch(origin + base + "/actions/connect", {
    method: "POST", headers: { "Content-Type": "application/json", "MyTerm-Nonce": nonce, "MyTerm-Signature": signature },
    body: payload,
  });
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  const key = "relay-suppression/deletion/v1/" + accountId;
  await control.put(key, "malformed");
  const unknown = await post(relay, base + "/endpoint-challenge", { endpointId: newAnchor(), purpose: "connect" });
  assert.equal(unknown.status, 401);
  const invalid = await connectProof(Buffer.alloc(64).toString("base64url"));
  assert.deepEqual(await invalid.json(), { error: "endpoint_proof_invalid" });

  await control.put(key, "", {
    customMetadata: { action: "delete", epoch: "1", timestamp: String(Date.now()) },
  });
  assert.equal((await connectProof(client.signature(origin, anchor, "connect", nonce, payload))).status, 401);
  const previousSession = await post(relay, base + "/endpoint-challenge", { endpointId: client.id, purpose: "genesis" }, headers);
  assert.equal(previousSession.status, 403);
});

test("revocation fails without a ledger write and survives an older router", async () => {
  let storageFault = 503;
  let failedConfirmation = false;
  const relay = inboxFixture(async request => {
    const key = await request.text();
    const operation = new URL(request.url).pathname;
    let status = 204;
    if (key.startsWith("relay-suppression/revocation/")) {
      if (operation === "/put") status = storageFault;
      if (operation === "/head" && failedConfirmation && key.endsWith("/" + client.id)) status = 503;
    }
    return new Response(null, { status });
  });
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const founder = new Endpoint();
  const client = new Endpoint();
  const unconfirmed = new Endpoint();
  const server = new Endpoint();
  const anchor = newAnchor();
  const signed = (purpose, fields, token) => action(relay, origin, accountId, anchor, founder, purpose, fields, token);
  const challenge = (endpoint = client) => post(relay, "/v1/accounts/" + accountId + "/endpoint-challenge", {
    endpointId: endpoint.id, purpose: "connect",
  });
  assert.equal((await signed("genesis", { anchor, signingKey: founder.publicKey }, session)).status, 201);
  for (const endpoint of [client, unconfirmed]) {
    assert.equal((await signed("admit", {
      targetEndpointId: endpoint.id, signingKey: endpoint.publicKey, kind: "client", relayEnabled: true,
    })).status, 201);
  }
  assert.equal((await signed("admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  assert.equal((await action(relay, origin, accountId, anchor, client, "inbox-enqueue", {
    targetEndpointId: server.id, operationId: randomBytes(16).toString("base64url"),
    expiresAt: Date.now() + 60_000, ciphertext: "AQ",
  })).status, 201);
  const clientSocket = await connect(relay, origin, accountId, anchor, client);
  const serverSocket = await connect(relay, origin, accountId, anchor, server);
  const unconfirmedSocket = await connect(relay, origin, accountId, anchor, unconfirmed);
  const noCommitClosed = nextWebSocketEvent(unconfirmedSocket, "close");
  assert.equal((await signed("revoke", { targetEndpointId: unconfirmed.id })).status, 503);
  assert.equal((await noCommitClosed).code, 4403);
  assert.equal((await challenge(unconfirmed)).status, 401);
  assert.equal(clientSocket.readyState, WebSocket.OPEN);

  const reserved = await action(relay, origin, accountId, anchor, client, "connect");
  assert.equal(reserved.status, 200);
  const { ticket } = await reserved.json();
  const upgrade = () => relay.dispatchFetch(`${origin}/v1/accounts/${accountId}/socket`, {
    headers: { upgrade: "websocket", authorization: "Bearer " + ticket },
  });

  storageFault = 208;
  failedConfirmation = true;
  const closed = nextWebSocketEvent(clientSocket, "close");
  assert.equal((await signed("revoke", { targetEndpointId: client.id })).status, 503);
  assert.equal((await closed).code, 4403);
  assert.equal((await upgrade()).status, 503);
  const blocked = nextWebSocketEvent(serverSocket, "message");
  serverSocket.send(Buffer.concat([Buffer.from(client.id, "hex"), randomBytes(16)]));
  assert.deepEqual(JSON.parse((await blocked).data), { unavailable: client.id });
  assert.equal(serverSocket.readyState, WebSocket.OPEN);

  failedConfirmation = false;
  assert.equal((await upgrade()).status, 401);
  assert.equal((await challenge()).status, 401);
  storageFault = 204;
  assert.equal((await signed("revoke", { targetEndpointId: client.id })).status, 200);
  assert.equal((await signed("revoke", { targetEndpointId: unconfirmed.id })).status, 200);
  assert.equal((await challenge(unconfirmed)).status, 401);
  const router = (await relay.getDurableObjectNamespace("ACCOUNT_ROUTER")).getByName(accountId);
  await router.restoreLegacyEndpoint(client.id);
  const inbox = await action(relay, origin, accountId, anchor, server, "inbox-list");
  assert.deepEqual(await inbox.json(), { operations: [], next: null });
  assert.equal((await challenge()).status, 401);
  serverSocket.close();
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

test("approval rendezvous authorizes both lanes and bounds opaque attempts", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const unrelated = await registerUser(relay);
  const founder = new Endpoint();
  const otherApprover = new Endpoint();
  const applicant = new Endpoint();
  const stranger = new Endpoint();
  const anchor = newAnchor();
  const rendezvousId = randomBytes(32).toString("base64url");
  const hello = Buffer.from("opaque PAKE offer").toString("base64url");
  const otherHello = Buffer.from("opaque PAKE reply").toString("base64url");
  assert.equal((await action(relay, origin, accountId, anchor, founder, "genesis", { anchor, signingKey: founder.publicKey }, session)).status, 201);
  assert.equal((await action(relay, origin, accountId, anchor, founder, "admit", {
    targetEndpointId: otherApprover.id, signingKey: otherApprover.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  const candidate = (operation, fields = {}, token = session, endpoint = applicant) => action(relay, origin, accountId, anchor,
    endpoint, "approval-applicant", { rendezvousId, signingKey: endpoint.publicKey, operation, ...fields }, token);
  const approved = (endpoint, operation, fields = {}) => action(relay, origin, accountId, anchor,
    endpoint, "approval-approver", { rendezvousId, operation, ...fields });
  assert.equal((await candidate("open", { hello }, unrelated.session)).status, 403);
  assert.equal((await approved(stranger, "inspect")).status, 401);
  assert.equal((await candidate("open", { hello, code: "12345678" })).status, 400);
  const created = await candidate("open", { hello });
  assert.equal(created.status, 200);
  const initial = await created.json();
  assert.equal(initial.applicant, applicant.id);
  assert.equal(initial.attempt, 0);
  assert.equal((await (await candidate("open", { hello })).json()).expiresAt, initial.expiresAt);
  assert.equal((await candidate("inspect", {}, session, stranger)).status, 404);
  assert.equal((await (await approved(founder, "inspect")).json()).applicantHello, hello);
  assert.equal((await (await approved(founder, "join", { hello: otherHello })).json()).attempt, 1);
  assert.equal((await (await approved(founder, "join", { hello: otherHello })).json()).attempt, 1);
  assert.equal((await approved(otherApprover, "join", { hello: otherHello })).status, 409);
  assert.equal((await approved(otherApprover, "receive", { attempt: 1, sequence: 1 })).status, 404);
  const frame = Buffer.from([0, 1, 2, 3]).toString("base64url");
  assert.equal((await candidate("send", { attempt: 1, sequence: 2, frame })).status, 409);
  assert.equal((await candidate("send", { attempt: 1, sequence: 1, frame })).status, 200);
  assert.equal((await candidate("send", { attempt: 1, sequence: 1, frame })).status, 200);
  assert.equal((await candidate("send", { attempt: 1, sequence: 1, frame: otherHello })).status, 409);
  assert.deepEqual(await (await approved(founder, "receive", { attempt: 1, sequence: 1 })).json(), { sequence: 1, frame });
  assert.deepEqual(await (await candidate("receive", { attempt: 1, sequence: 1 })).json(), { sequence: 1, frame: null });
  assert.equal((await approved(founder, "send", { attempt: 1, sequence: 1, frame: otherHello })).status, 200);
  assert.deepEqual(await (await candidate("receive", { attempt: 1, sequence: 1 })).json(), { sequence: 1, frame: otherHello });
  assert.equal((await approved(founder, "finish", { attempt: 1 })).status, 403);
  assert.equal((await candidate("abandon", { attempt: 1 })).status, 200);
  for (let attempt = 2; attempt <= 5; attempt++) {
    assert.equal((await (await approved(founder, "join", { hello: otherHello })).json()).attempt, attempt);
    assert.equal((await candidate("receive", { attempt: 1, sequence: 1 })).status, 404);
    assert.deepEqual(await (await candidate("receive", { attempt, sequence: 1 })).json(), { sequence: 1, frame: null });
    assert.equal((await candidate("abandon", { attempt })).status, 200);
  }
  assert.equal((await approved(founder, "join", { hello: otherHello })).status, 429);
  assert.equal((await action(relay, origin, accountId, anchor, applicant, "connect")).status, 401);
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

function signedAccountStatement(signer, purpose, value) {
  const bytes = Buffer.from(typeof value === "string" ? value : JSON.stringify(value));
  const message = Buffer.concat([Buffer.from(`myterm-account-v1:${purpose}\0`), bytes]);
  return {
    receipt: { statement: bytes.toString("base64url"), signature: sign(null, message, signer.keys.privateKey).toString("base64url") },
    digest: createHash("sha256").update(message).digest("hex"),
  };
}

test("an approved endpoint can initialize the independently readable write lease deployment key", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const anchor = newAnchor();
  const founder = new Endpoint();
  const attacker = new Endpoint();
  const purpose = "write-lease-adoption-options";
  const identityURL = origin + "/v1/move-identity";
  assert.equal((await relay.dispatchFetch(identityURL)).status, 404);
  assert.equal((await action(relay, origin, accountId, anchor, founder, "genesis", {
    anchor, signingKey: founder.publicKey,
  }, session)).status, 201);
  assert.equal((await action(relay, origin, accountId, anchor, attacker, purpose)).status, 401);
  assert.equal((await action(relay, origin, accountId, anchor, founder, "write-lease-offer")).status, 401);
  assert.equal((await relay.dispatchFetch(identityURL)).status, 404);

  const first = await action(relay, origin, accountId, anchor, founder, purpose);
  assert.equal(first.status, 200);
  const identity = await first.json();
  assert.equal(identity.origin, origin);
  assert.equal(Buffer.from(identity.signingKey, "base64url").length, 32);
  assert.deepEqual(await (await relay.dispatchFetch(identityURL)).json(), identity);
  assert.deepEqual(await (await action(relay, origin, accountId, anchor, founder, purpose)).json(), identity);
  const db = await relay.getD1Database("ACCOUNT_DB");
  assert.equal(await db.prepare("SELECT account_id FROM account_write_leases WHERE account_id = ?").bind(accountId).first(), null);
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

test("canonical routing verifies scoped proofs and admits a disabled route at the applied checkpoint", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const { accountId: otherAccountId, session: otherSession } = await registerUser(relay);
  const founder = new Endpoint();
  const authority = new Endpoint();
  const server = new Endpoint();
  const { receipt: genesis, digest: anchor } = signedAccountStatement(founder, "genesis", {
    authority: authority.publicKey, firstClient: founder.publicKey, nonce: Buffer.alloc(32, 2).toString("base64url"),
  });
  const genesisFields = { anchor, signingKey: founder.publicKey };
  assert.equal((await action(relay, origin, accountId, anchor, founder, "genesis", genesisFields, session)).status, 201);
  assert.equal((await action(relay, origin, otherAccountId, anchor, founder, "genesis", genesisFields, otherSession)).status, 201);

  const { receipt: location, digest: locationDigest } = signedAccountStatement(authority, "relay-location", {
    account: anchor, previous: anchor, relayAccountId: accountId, relayOrigin: origin, sequence: 0,
  });
  const purpose = "canonical-route-check";
  const challenge = async (account, endpoint, actionPurpose = purpose) => {
    const response = await post(relay, `/v1/accounts/${account}/endpoint-challenge`, { endpointId: endpoint.id, purpose: actionPurpose });
    assert.equal(response.status, 200);
    return (await response.json()).nonce;
  };
  const fields = (nonce, options = {}) => ({
    locationDigest, locationSequence: 0, membershipHead: "d3".repeat(32), membershipSequence: 2,
    request: { account: anchor, challenge: nonce, endpoint: server.publicKey, relayAccountId: accountId, relayOrigin: origin, ...options },
    role: "server",
  });
  const submit = (account, endpoint, nonce, authorization, extra = {}, actionPurpose = purpose) => {
    const body = { endpointId: endpoint.id, signingKey: endpoint.publicKey, genesis, location, authorization, ...extra };
    return post(relay, `/v1/accounts/${account}/actions/${actionPurpose}`, body, {
      "MyTerm-Nonce": nonce,
      "MyTerm-Signature": endpoint.signature(origin, anchor, actionPurpose, nonce, JSON.stringify(body)),
    });
  };

  const nonce = await challenge(accountId, server);
  const proof = signedAccountStatement(authority, "relay-routing-authorization", fields(nonce)).receipt;
  const wrongAuthority = signedAccountStatement(founder, "relay-routing-authorization", fields(nonce)).receipt;
  const wrongPurpose = signedAccountStatement(authority, "relay-routing-request", fields(nonce)).receipt;
  const noncanonical = signedAccountStatement(authority, "relay-routing-authorization", JSON.stringify(fields(nonce), null, 1)).receipt;
  const wrongNonce = signedAccountStatement(authority, "relay-routing-authorization", fields(Buffer.alloc(32, 3).toString("base64url"))).receipt;
  for (const denied of [wrongAuthority, wrongPurpose, noncanonical, wrongNonce]) {
    assert.equal((await submit(accountId, server, nonce, denied)).status, 401);
  }
  assert.equal((await submit(accountId, server, nonce, proof, { membershipEvent: "Private metadata" })).status, 401);
  const otherNonce = await challenge(otherAccountId, server);
  const crossed = signedAccountStatement(authority, "relay-routing-authorization", fields(otherNonce)).receipt;
  assert.equal((await submit(otherAccountId, server, otherNonce, crossed)).status, 401);
  const received = await submit(accountId, server, nonce, proof);
  assert.equal(received.status, 200);
  assert.deepEqual(await received.json(), {
    endpointId: server.id, membershipSequence: 2, membershipHead: "d3".repeat(32), locationSequence: 0, locationDigest, role: "server",
  });
  assert.equal((await submit(accountId, server, nonce, proof)).status, 401);
  assert.equal((await action(relay, origin, accountId, anchor, server, "connect")).status, 401);

  const admitPurpose = "canonical-route-admit";
  const admit = async (overrides = {}, challengePurpose = admitPurpose) => {
    const nonce = await challenge(accountId, server, challengePurpose);
    const authorization = signedAccountStatement(authority, "relay-routing-authorization", { ...fields(nonce), ...overrides }).receipt;
    return submit(accountId, server, nonce, authorization, {}, admitPurpose);
  };
  assert.equal((await admit({}, purpose)).status, 401);
  const retryNonce = await challenge(accountId, server, admitPurpose);
  const retryProof = signedAccountStatement(authority, "relay-routing-authorization", fields(retryNonce)).receipt;
  const exactRetry = () => submit(accountId, server, retryNonce, retryProof, {}, admitPurpose);
  assert.equal((await exactRetry()).status, 409);
  const projection = signedAccountStatement(authority, "relay-routing-removal-page", {
    account: anchor, after: { digest: anchor, sequence: 0 }, locationDigest, locationSequence: 0, removals: [],
    through: { digest: "d3".repeat(32), sequence: 2 },
  }).receipt;
  assert.equal((await action(relay, origin, accountId, anchor, founder, "canonical-route-removals", { genesis, location, page: projection })).status, 200);
  assert.equal((await admit({ membershipHead: "18".repeat(32) })).status, 409);
  assert.equal((await admit({ membershipSequence: 1 })).status, 409);
  assert.equal((await exactRetry()).status, 201);
  assert.equal((await exactRetry()).status, 201);
  const replacement = signedAccountStatement(authority, "relay-routing-authorization", {
    ...fields(retryNonce), membershipHead: "18".repeat(32),
  }).receipt;
  assert.equal((await submit(accountId, server, retryNonce, replacement, {}, admitPurpose)).status, 401);
  assert.equal((await admit()).status, 200);
  assert.equal((await admit({ role: "client" })).status, 409);
  assert.equal((await action(relay, origin, accountId, anchor, server, "connect")).status, 401);
  assert.equal((await action(relay, origin, accountId, anchor, server, "relay-setting", { revision: 1, enabled: true })).status, 200);
  const socket = await connect(relay, origin, accountId, anchor, server);
  assert.equal((await admit()).status, 200);
  assert.equal(socket.readyState, WebSocket.OPEN);
  socket.close();
  const client = new Endpoint();
  const clientNonce = await challenge(accountId, client, admitPurpose);
  const clientProof = signedAccountStatement(authority, "relay-routing-authorization", {
    ...fields(clientNonce, { endpoint: client.publicKey }), role: "client",
  }).receipt;
  assert.equal((await submit(accountId, client, clientNonce, clientProof, {}, admitPurpose)).status, 201);
  const clientSocket = await connect(relay, origin, accountId, anchor, client);
  clientSocket.close();
});

const routingAuthorityBinary = process.env.MYTERM_RELAY_ROUTING_AUTHORITY_BINARY;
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
  const closed = nextWebSocketEvent(socket, "close", 10_000);
  const removed = await project(prior);
  assert.equal(removed.status, 200);
  assert.equal((await closed).code, 4403);
  assert.equal((await removed.json()).checkpoint.sequence, 3);
  assert.equal((await action(relay, origin, accountId, anchor, founder, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 409);
});

test("canonical routing removal pages fence only learned identities and recover ordered replay", async () => {
  let removalFault = false;
  const relay = inboxFixture(async request => {
    const key = await request.text();
    if (removalFault && key.startsWith("relay-suppression/routing-removal/") && key.endsWith("/" + removed.id)) {
      return new Response(null, { status: new URL(request.url).pathname === "/put" ? 208 : 503 });
    }
    return new Response(null, { status: 204 });
  });
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const founder = new Endpoint();
  const authority = new Endpoint();
  const removed = new Endpoint();
  const surviving = new Endpoint();
  const { receipt: genesis, digest: anchor } = signedAccountStatement(founder, "genesis", {
    authority: authority.publicKey, firstClient: founder.publicKey, nonce: randomBytes(32).toString("base64url"),
  });
  const { receipt: location, digest: locationDigest } = signedAccountStatement(authority, "relay-location", {
    account: anchor, previous: anchor, relayAccountId: accountId, relayOrigin: origin, sequence: 0,
  });
  const signed = (endpoint, purpose, fields) => action(relay, origin, accountId, anchor, endpoint, purpose, fields);
  assert.equal((await action(relay, origin, accountId, anchor, founder, "genesis", {
    anchor, signingKey: founder.publicKey,
  }, session)).status, 201);
  const admit = (endpoint) => signed(founder, "admit", {
    targetEndpointId: endpoint.id, signingKey: endpoint.publicKey, kind: "server", relayEnabled: true,
  });
  assert.equal((await admit(removed)).status, 201);
  assert.equal((await admit(surviving)).status, 201);
  const removedSocket = await connect(relay, origin, accountId, anchor, removed);
  const survivingSocket = await connect(relay, origin, accountId, anchor, surviving);

  const first = { digest: anchor, sequence: 0 };
  const second = { digest: "72".repeat(32), sequence: 1 };
  const third = { digest: "90".repeat(32), sequence: 2 };
  const removal = [{ endpointId: removed.id, sequence: 2 }];
  const page = (after, through, removals, issuer = authority) => signedAccountStatement(issuer, "relay-routing-removal-page", {
    account: anchor, after, locationDigest, locationSequence: 0, removals, through,
  }).receipt;
  const project = (page) => signed(founder, "canonical-route-removals", { genesis, location, page });
  const initial = await project(undefined);
  assert.equal(initial.status, 200);
  assert.deepEqual((await initial.json()).checkpoint, first);
  assert.equal((await project(page(second, third, removal, founder))).status, 401);
  const outOfOrder = await project(page(second, third, removal));
  assert.equal(outOfOrder.status, 409);
  assert.deepEqual((await outOfOrder.json()).checkpoint, first);
  assert.equal(removedSocket.readyState, WebSocket.OPEN);

  const progressed = await project(page(first, second, []));
  assert.equal(progressed.status, 200);
  assert.deepEqual((await progressed.json()).checkpoint, second);
  const fork = { ...second, digest: "56".repeat(32) };
  assert.equal((await project(page(fork, third, removal))).status, 409);
  assert.equal(removedSocket.readyState, WebSocket.OPEN);

  const closed = nextWebSocketEvent(removedSocket, "close");
  const finalPage = page(second, third, removal);
  removalFault = true;
  assert.equal((await project(finalPage)).status, 503);
  assert.equal((await closed).code, 4403);
  assert.equal(survivingSocket.readyState, WebSocket.OPEN);
  assert.deepEqual((await (await project(undefined)).json()).checkpoint, second);
  assert.equal((await signed(removed, "connect")).status, 503);
  const differentPage = await project(page(second, { digest: "91".repeat(32), sequence: third.sequence }, removal));
  assert.equal(differentPage.status, 409);
  assert.deepEqual(await differentPage.json(), { error: "canonical_routing_projection_pending", checkpoint: second });

  removalFault = false;
  assert.equal((await signed(removed, "connect")).status, 401);
  const projected = await project(finalPage);
  assert.equal(projected.status, 200);
  assert.deepEqual((await projected.json()).checkpoint, third);
  assert.equal(survivingSocket.readyState, WebSocket.OPEN);
  assert.deepEqual((await (await project(finalPage)).json()).checkpoint, third);
  assert.equal((await signed(removed, "relay-setting", { revision: 1, enabled: true })).status, 401);
  assert.equal((await admit(removed)).status, 409);
  survivingSocket.close();
});

test("an authenticated routing removal page can finish after revoking its only submitting endpoint", async () => {
  let failSubmitterRemoval = false;
  let failConfirmation = false;
  const relay = inboxFixture(async request => {
    const key = await request.text();
    if (failSubmitterRemoval && key.startsWith("relay-suppression/routing-removal/") && key.endsWith("/" + founder.id)) {
      const operation = new URL(request.url).pathname;
      if (operation === "/put") {
        failConfirmation = true;
        return new Response(null, { status: 208 });
      }
      if (operation === "/head" && failConfirmation) return new Response(null, { status: 503 });
    }
    return new Response(null, { status: 204 });
  });
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const founder = new Endpoint();
  const authority = new Endpoint();
  const removed = new Endpoint();
  const { receipt: genesis, digest: anchor } = signedAccountStatement(founder, "genesis", {
    authority: authority.publicKey, firstClient: founder.publicKey, nonce: randomBytes(32).toString("base64url"),
  });
  const { receipt: location, digest: locationDigest } = signedAccountStatement(authority, "relay-location", {
    account: anchor, previous: anchor, relayAccountId: accountId, relayOrigin: origin, sequence: 0,
  });
  const signed = (purpose, fields = {}, token) => action(relay, origin, accountId, anchor, founder, purpose, fields, token);
  assert.equal((await signed("genesis", { anchor, signingKey: founder.publicKey }, session)).status, 201);
  const founderSocket = await connect(relay, origin, accountId, anchor, founder);
  const initial = await signed("canonical-route-removals", { genesis, location });
  assert.equal(initial.status, 200);
  const { checkpoint: { digest, sequence } } = await initial.json();
  const after = { digest, sequence };
  const through = { digest: "90".repeat(32), sequence: 2 };
  const page = signedAccountStatement(authority, "relay-routing-removal-page", {
    account: anchor, after, locationDigest, locationSequence: 0,
    removals: [{ endpointId: founder.id, sequence: 1 }, { endpointId: removed.id, sequence: 2 }], through,
  }).receipt;
  const body = { endpointId: founder.id, genesis, location, page };
  const base = "/v1/accounts/" + accountId;
  const reservation = await post(relay, base + "/endpoint-challenge", {
    endpointId: founder.id, purpose: "canonical-route-removals",
  });
  assert.equal(reservation.status, 200);
  const { nonce } = await reservation.json();
  const closed = nextWebSocketEvent(founderSocket, "close");
  failSubmitterRemoval = true;
  const submitted = await post(relay, base + "/actions/canonical-route-removals", body, {
    "MyTerm-Nonce": nonce,
    "MyTerm-Signature": founder.signature(origin, anchor, "canonical-route-removals", nonce, JSON.stringify(body)),
  });
  assert.equal(submitted.status, 503);
  assert.equal((await closed).code, 4403);

  failSubmitterRemoval = false;
  assert.equal((await signed("canonical-route-removals", { genesis, location, page })).status, 401);
  assert.equal((await signed("connect")).status, 401);
  const router = (await relay.getDurableObjectNamespace("ACCOUNT_ROUTER")).getByName(accountId);
  assert.equal((await router.suspend(true)).status, 200);
  const paused = JSON.parse(await router.runRoutingRecoveryAlarm());
  assert.deepEqual(paused.checkpoint, after);
  assert.ok(paused.nextAlarm === null || paused.nextAlarm > Date.now() + 60_000);
  assert.equal((await router.suspend(false)).status, 200);
  const resumed = JSON.parse(await router.runRoutingRecoveryAlarm());
  assert.ok(resumed.scheduled <= Date.now() + 35_000);
  assert.deepEqual(resumed.checkpoint, through);
  assert.equal((await signed("connect")).status, 401);
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  assert.ok(await control.head("relay-suppression/routing-removal/v1/" + accountId + "/" + removed.id));
});

test("approved clients retrieve only their account's latest opaque state with its writer offline", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const other = await registerUser(relay);
  const anchor = newAnchor();
  const writer = new Endpoint();
  const reader = new Endpoint();
  const signed = (endpoint, purpose, fields = {}) => action(relay, origin, accountId, anchor, endpoint, purpose, fields);
  assert.equal((await action(relay, origin, accountId, anchor, writer, "genesis", {
    anchor, signingKey: writer.publicKey,
  }, session)).status, 201);
  assert.equal((await signed(writer, "admit", {
    targetEndpointId: reader.id, signingKey: reader.publicKey, kind: "client", relayEnabled: true,
  })).status, 201);

  const first = randomBytes(16_384).toString("base64url");
  const latest = randomBytes(48 * 1024 - 128).toString("base64url");
  assert.equal((await signed(reader, "state-read")).status, 404);
  assert.equal((await signed(writer, "state-write", { expectedRevision: 0, ciphertext: first })).status, 200);
  assert.equal((await signed(writer, "state-write", { expectedRevision: 1, ciphertext: latest })).status, 200);
  assert.equal((await signed(writer, "state-write", { expectedRevision: 1, ciphertext: first })).status, 409);
  assert.deepEqual(await (await signed(writer, "state-write", { expectedRevision: 1, ciphertext: latest })).json(), {
    revision: 2,
  });
  const latestResponse = await (await signed(reader, "state-read")).text();
  assert.ok(Buffer.byteLength(latestResponse) <= 64 * 1024);
  assert.deepEqual(JSON.parse(latestResponse), { revision: 2, ciphertext: latest });
  const oversized = randomBytes(48 * 1024).toString("base64url");
  assert.equal((await signed(writer, "state-write", { expectedRevision: 2, ciphertext: oversized })).status, 400);

  const competing = await Promise.all([first, latest].map(ciphertext =>
    signed(writer, "state-write", { expectedRevision: 2, ciphertext })));
  assert.deepEqual(competing.map(response => response.status).sort(), [200, 409]);

  assert.equal((await action(relay, origin, other.accountId, anchor, reader, "state-read")).status, 401);
  assert.equal((await signed(writer, "revoke", { targetEndpointId: reader.id })).status, 200);
  assert.equal((await signed(reader, "state-read")).status, 401);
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

test("slow inbox storage leaves sockets and suspension responsive and fences unsubmitted writes", async () => {
  const enteredStorage = Promise.withResolvers();
  const releaseStorage = Promise.withResolvers();
  const bootstrap = Buffer.alloc(32).toString("base64url");
  const operationId = randomBytes(16).toString("base64url");
  const relay = inboxFixture(async (request) => {
    if ((await request.text()).endsWith("/" + operationId)) {
      enteredStorage.resolve();
      await releaseStorage.promise;
    }
    return new Response(null, { status: 204 });
  }, { RELAY_OPERATOR_BOOTSTRAP: bootstrap });
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const operator = await registerUser(relay, bootstrap);
  const client = new Endpoint();
  const server = new Endpoint();
  const anchor = newAnchor();
  const signed = (endpoint, purpose, fields = {}, token) => action(relay, origin, accountId, anchor, endpoint, purpose, fields, token);
  const suspend = (suspended) => post(relay, "/v1/accounts/" + accountId + "/suspension", { suspended }, {
    Authorization: "Bearer " + operator.session,
  });
  assert.equal((await signed(client, "genesis", { anchor, signingKey: client.publicKey }, session)).status, 201);
  assert.equal((await signed(client, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  const clientSocket = await connect(relay, origin, accountId, anchor, client);
  const serverSocket = await connect(relay, origin, accountId, anchor, server);
  const pendingWrite = signed(client, "inbox-enqueue", {
    operationId, targetEndpointId: server.id, expiresAt: Date.now() + 60_000, ciphertext: "AQ",
  });
  try {
    await Promise.race([enteredStorage.promise, pendingWrite.then((response) => {
      assert.fail("The write ended before reaching storage with HTTP " + response.status);
    })]);
    const frame = nextWebSocketEvent(serverSocket, "message", 2000);
    clientSocket.send(Buffer.concat([Buffer.from(server.id, "hex"), Buffer.from([0x73])]));
    assert.equal(Buffer.from((await frame).data).at(-1), 0x73);
    const closed = nextWebSocketEvent(serverSocket, "close", 2000);
    assert.equal((await suspend(true)).status, 200);
    assert.equal((await closed).code, 4403);
    assert.equal((await suspend(false)).status, 200);
  } finally {
    releaseStorage.resolve();
  }
  assert.deepEqual(await (await pendingWrite).json(), { error: "endpoint_unauthorized" });
  assert.deepEqual(await (await signed(server, "inbox-list")).json(), { operations: [], next: null });
});

test("inbox pages maximum-size operations and recovers capacity without discarding revoked issuer evidence", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const client = new Endpoint();
  const issuer = new Endpoint();
  const server = new Endpoint();
  const anchor = newAnchor();
  const signed = (endpoint, purpose, fields = {}, token) => action(relay, origin, accountId, anchor, endpoint, purpose, fields, token);
  assert.equal((await signed(client, "genesis", { anchor, signingKey: client.publicKey }, session)).status, 201);
  assert.equal((await signed(client, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  assert.equal((await signed(client, "admit", {
    targetEndpointId: issuer.id, signingKey: issuer.publicKey, kind: "client", relayEnabled: true,
  })).status, 201);

  const db = await relay.getD1Database("ACCOUNT_DB");
  const ciphertext = randomBytes(8 * 1024).toString("base64url");
  const expiresAt = Date.now() + 120_000;
  const seededIds = Array.from({ length: 64 }, (_, index) => Buffer.alloc(16, index).toString("base64url"));
  await db.prepare(`INSERT INTO pending_operations(account_id, issuer_id, operation_id, target_id, expires_at, ciphertext)
    SELECT ?, ?, value, ?, CASE WHEN key = 0 THEN ? ELSE ? END, ? FROM json_each(?)`)
    .bind(accountId, issuer.id, server.id, Date.now() - 1, expiresAt, ciphertext, JSON.stringify(seededIds)).run();
  const operationId = Buffer.alloc(16, 64).toString("base64url");
  const operation = { operationId, targetEndpointId: server.id, expiresAt, ciphertext };
  assert.equal((await signed(issuer, "inbox-enqueue", operation)).status, 201);
  const otherOperation = { ...operation, operationId: randomBytes(16).toString("base64url") };
  const rejected = await signed(client, "inbox-enqueue", otherOperation);
  assert.equal(rejected.status, 429);
  assert.deepEqual(await rejected.json(), { error: "account_inbox_full" });

  const delivered = [];
  let after;
  for (let pageIndex = 0; pageIndex < 13; pageIndex++) {
    const response = await signed(server, "inbox-list", { after });
    assert.equal(response.status, 200);
    const raw = await response.text();
    assert.ok(Buffer.byteLength(raw) <= 64 * 1024);
    const { operations, next } = JSON.parse(raw);
    delivered.push(...operations.map(operation => operation.operationId));
    after = next;
    if (!after) break;
  }
  assert.equal(after, null);
  assert.deepEqual(delivered, [...seededIds.slice(1), operationId].sort());

  assert.equal((await signed(client, "revoke", { targetEndpointId: issuer.id })).status, 200);
  assert.equal((await signed(client, "inbox-enqueue", otherOperation)).status, 201);
  const { count } = await db.prepare("SELECT COUNT(*) AS count FROM pending_operations WHERE account_id = ? AND issuer_id = ?")
    .bind(accountId, issuer.id).first();
  assert.equal(count, 64);
});

test("approved peers exchange opaque binary frames and operator suspension fences existing sockets", async () => {
  const bootstrap = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
  const relay = fixture({ RELAY_OPERATOR_BOOTSTRAP: bootstrap });
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const other = await registerUser(relay);
  const operator = await registerUser(relay, bootstrap);
  const client = new Endpoint();
  const server = new Endpoint();
  const anchor = newAnchor();
  assert.equal((await action(relay, origin, accountId, anchor, client, "genesis", {
    anchor, signingKey: client.publicKey,
  }, other.session)).status, 403);
  assert.equal((await action(relay, origin, accountId, anchor, client, "genesis", {
    anchor, signingKey: client.publicKey,
  }, operator.session)).status, 403);
  assert.equal((await action(relay, origin, accountId, anchor, client, "genesis", {
    anchor, signingKey: client.publicKey,
  }, session)).status, 201);
  assert.equal((await action(relay, origin, accountId, anchor, server, "connect")).status, 401);
  assert.equal((await action(relay, origin, accountId, anchor, client, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  assert.equal((await action(relay, origin, other.accountId, anchor, client, "connect")).status, 401);

  const fromClient = await connect(relay, origin, accountId, anchor, client);
  const fromServer = await connect(relay, origin, accountId, anchor, server);
  const ciphertext = Buffer.from([0xcd, 0x01, 0xaf, 0x00]);
  const arriving = nextWebSocketEvent(fromServer, "message");
  fromClient.send(Buffer.concat([Buffer.from(server.id, "hex"), ciphertext]));
  const received = Buffer.from((await arriving).data);
  assert.equal(received.subarray(0, 32).toString("hex"), client.id);
  assert.deepEqual(received.subarray(48), ciphertext);
  const returning = nextWebSocketEvent(fromClient, "message");
  fromServer.send(Buffer.concat([Buffer.from(client.id, "hex"), ciphertext]));
  assert.deepEqual(Buffer.from((await returning).data).subarray(48), ciphertext);

  const clientClosed = nextWebSocketEvent(fromClient, "close");
  const serverClosed = nextWebSocketEvent(fromServer, "close");
  const suspend = await post(relay, "/v1/accounts/" + accountId + "/suspension", { suspended: true }, {
    Authorization: "Bearer " + operator.session,
  });
  assert.equal(suspend.status, 200);
  assert.equal((await clientClosed).code, 4403);
  assert.equal((await serverClosed).code, 4403);
  assert.equal((await action(relay, origin, accountId, anchor, client, "connect")).status, 401);
});

test("account expiry during alarm scheduling wins over a signed relay setting", async () => {
  const relay = fixture({}, passkeyRateLimits, {
    modules: [
      { type: "ESModule", path: "test/relay-setting-deadline-wrapper.js", contents: `
        import worker, { AccountRouter as Router } from "../dist/index.js";
        export default worker;
        export class AccountRouter extends Router {
          constructor(state, env) {
            super(state, env);
            this.fixtureSql = state.storage.sql;
          }
          expireDuringSchedule() {
            this.fixtureExpire = true;
          }
          async schedule(...args) {
            await super.schedule(...args);
            if (this.fixtureExpire) {
              this.fixtureExpire = false;
              this.fixtureSql.exec("UPDATE account_state SET grace_deadline = ? WHERE singleton = 1", Date.now());
            }
          }
          fixtureSetting(id) {
            return JSON.stringify(this.fixtureSql.exec("SELECT relay_enabled, revision FROM endpoints WHERE id = ?", id).one());
          }
        }
      ` },
      { type: "ESModule", path: "dist/index.js" },
    ],
  });
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const anchor = newAnchor();
  const client = new Endpoint();
  const server = new Endpoint();
  assert.equal((await action(relay, origin, accountId, anchor, client, "genesis", {
    anchor, signingKey: client.publicKey,
  }, session)).status, 201);
  assert.equal((await action(relay, origin, accountId, anchor, client, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);

  const namespace = await relay.getDurableObjectNamespace("ACCOUNT_ROUTER");
  const router = namespace.get(namespace.idFromName(accountId));
  const before = await router.fixtureSetting(server.id);
  await router.expireDuringSchedule();
  const rejected = await action(relay, origin, accountId, anchor, server, "relay-setting", { revision: 1, enabled: false });
  assert.equal(rejected.status, 401);
  assert.equal(await router.fixtureSetting(server.id), before);
});

test("signed server opt-out closes its live socket, blocks frame delivery and ignores a stale enable", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const anchor = newAnchor();
  const client = new Endpoint();
  const server = new Endpoint();
  const signed = (endpoint, purpose, fields = {}) => action(relay, origin, accountId, anchor, endpoint, purpose, fields);
  assert.equal((await action(relay, origin, accountId, anchor, client, "genesis", {
    anchor, signingKey: client.publicKey,
  }, session)).status, 201);
  assert.equal((await signed(client, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);

  const clientSocket = await connect(relay, origin, accountId, anchor, client);
  const serverSocket = await connect(relay, origin, accountId, anchor, server);
  const serverClosed = nextWebSocketEvent(serverSocket, "close");
  const stopped = await signed(server, "relay-setting", { revision: 2, enabled: false });
  assert.equal(stopped.status, 200);
  const { enabled, graceDeadline } = await stopped.json();
  assert.equal(enabled, false);
  assert.ok(graceDeadline > Date.now());
  assert.equal((await serverClosed).code, 4403);

  const unavailable = nextWebSocketEvent(clientSocket, "message");
  clientSocket.send(Buffer.concat([Buffer.from(server.id, "hex"), Buffer.from([42])]));
  assert.deepEqual(JSON.parse((await unavailable).data), { unavailable: server.id });
  assert.deepEqual(await (await signed(server, "relay-setting", { revision: 1, enabled: true })).json(), {
    revision: 2, enabled: false,
  });
  assert.equal((await signed(server, "connect")).status, 401);
  assert.equal((await signed(server, "relay-setting", { revision: 3, enabled: true })).status, 200);
  const resumed = await connect(relay, origin, accountId, anchor, server);
  clientSocket.close();
  resumed.close();
});

test("a native opt-out uses one authenticated live socket, consumes its nonce, and closes after the receipt", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const anchor = newAnchor();
  const approver = new Endpoint();
  const server = new Endpoint();
  const signed = (endpoint, purpose, fields = {}, credential) =>
    action(relay, origin, accountId, anchor, endpoint, purpose, fields, credential);
  assert.equal((await signed(approver, "genesis", { anchor, signingKey: approver.publicKey }, session)).status, 201);
  assert.equal((await signed(approver, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);

  const relaySetting = { endpointId: server.id, revision: 2, enabled: false };
  const notice = (nonce, purpose = "relay-setting") => JSON.stringify({
    relaySetting, nonce, proof: server.signature(origin, anchor, purpose, nonce, JSON.stringify(relaySetting)),
  });
  const first = await connectWithNonce(relay, origin, accountId, anchor, server);
  const wrongDomainClosed = nextWebSocketEvent(first.socket, "close");
  first.socket.send(notice(first.nonce, "liveness"));
  assert.equal((await wrongDomainClosed).code, 4401);

  const second = await connectWithNonce(relay, origin, accountId, anchor, server);
  const wrongConnectionClosed = nextWebSocketEvent(second.socket, "close");
  second.socket.send(notice(first.nonce));
  assert.equal((await wrongConnectionClosed).code, 4401);

  const live = await connectWithNonce(relay, origin, accountId, anchor, server);
  const messages = [];
  live.socket.addEventListener("message", event => messages.push(JSON.parse(event.data)));
  const closed = nextWebSocketEvent(live.socket, "close");
  const optedOut = notice(live.nonce);
  live.socket.send(optedOut);
  live.socket.send(optedOut);
  assert.equal((await closed).code, 4403);
  assert.deepEqual(messages, [{ relaySetting: { revision: 2, enabled: false } }]);
  assert.equal((await signed(server, "connect")).status, 401);
  assert.deepEqual(await (await signed(server, "relay-setting", { revision: 1, enabled: true })).json(),
    { revision: 2, enabled: false });
});

test("native passkey sign-in returns a code bound to its S256 verifier and exact callback", async () => {
  const relay = fixture();
  await migrate(relay);
  const authenticator = new VirtualAuthenticator();
  const redirectUri = "myterm-companion://auth/callback";
  const verifier = Buffer.alloc(32, 7).toString("base64url");
  const state = Buffer.alloc(32, 8).toString("base64url");
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier));
  const codeChallenge = Buffer.from(digest).toString("base64url");
  const query = new URLSearchParams({
    redirect_uri: redirectUri, state, code_challenge: codeChallenge, code_challenge_method: "S256",
  });
  const page = await relay.dispatchFetch(origin + "/auth/register?" + query);
  assert.equal(page.status, 200);
  assert.match(page.headers.get("content-type"), /text\/html/);
  assert.equal(page.headers.get("cache-control"), "no-store");
  query.set("redirect_uri", "myterm-companion://auth/callback?other=value");
  assert.equal((await relay.dispatchFetch(origin + "/auth/register?" + query)).status, 400);

  const authorization = { redirectUri, codeChallenge };
  const accepted = await post(relay, "/v1/passkeys/register/options", { authorization });
  assert.equal(accepted.status, 200);
  const options = (await accepted.json()).publicKey;
  const finish = await post(relay, "/v1/passkeys/register/finish", {
    challenge: options.challenge,
    credential: authenticator.register(options, origin),
  });
  assert.equal(finish.status, 201);
  const { code, session } = await finish.json();
  assert.equal(typeof code, "string");
  assert.equal(session, undefined);

  const exchange = (payload) => post(relay, "/v1/passkeys/session", payload);
  assert.equal((await exchange({ code, codeVerifier: "A".repeat(43), redirectUri })).status, 401);
  assert.equal((await exchange({ code, codeVerifier: verifier, redirectUri: "myterm://companion-auth/callback" })).status, 401);
  const payload = { code, codeVerifier: verifier, redirectUri };
  const expiredCode = Buffer.alloc(32, 23).toString("base64url");
  const expiredHash = createHash("sha256").update(expiredCode).digest("hex");
  const codeHash = createHash("sha256").update(code).digest("hex");
  const db = await relay.getD1Database("ACCOUNT_DB");
  const candidate = () => db.prepare(
    "SELECT account_id FROM passkey_authorization_codes WHERE code_hash = ?",
  ).bind(codeHash).first();
  const { account_id: accountId } = await candidate();
  const countSessions = () => db.prepare("SELECT COUNT(*) AS count FROM login_sessions WHERE account_id = ?")
    .bind(accountId).first("count");
  const previousSessions = await countSessions();
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  const deletionKey = "relay-suppression/deletion/v1/" + accountId;
  await control.put(deletionKey, "unreadable deletion evidence");
  assert.equal((await exchange(payload)).status, 503);
  assert.deepEqual(await candidate(), { account_id: accountId });
  assert.equal(await countSessions(), previousSessions);
  await control.delete(deletionKey);
  await db.prepare(
    "INSERT INTO passkey_authorization_codes(code_hash, account_id, code_challenge, redirect_uri, expires_at) " +
    "SELECT ?, account_id, code_challenge, redirect_uri, ? FROM passkey_authorization_codes WHERE code_hash = ?",
  ).bind(expiredHash, Date.now() - 1000, codeHash).run();
  const worker = await relay.getWorker();
  const [concurrent, expired, cleanup] = await Promise.all([
    Promise.all([exchange(payload), exchange(payload)]),
    exchange({ ...payload, code: expiredCode }),
    worker.scheduled({ cron: cleanupCron }),
  ]);
  assert.equal(cleanup.outcome, "ok");
  assert.equal(expired.status, 401);
  assert.equal(await db.prepare("SELECT code_hash FROM passkey_authorization_codes WHERE code_hash = ?").bind(expiredHash).first(), null);
  assert.deepEqual(concurrent.map(({ status }) => status).sort(), [200, 401]);
  const exchanged = await concurrent.find(({ status }) => status === 200).json();
  assert.equal(typeof exchanged.accountId, "string");
  assert.equal(typeof exchanged.session, "string");
  assert.ok(exchanged.expiresAt > Date.now());

  const login = await post(relay, "/v1/passkeys/login/options", { authorization });
  assert.equal(login.status, 200);
  const loginOptions = (await login.json()).publicKey;
  const nativeSignIn = await post(relay, "/v1/passkeys/login/finish", {
    challenge: loginOptions.challenge,
    credential: authenticator.authenticate(loginOptions, origin),
  });
  assert.equal(nativeSignIn.status, 200);
  const loginCode = await nativeSignIn.json();
  assert.equal(loginCode.session, undefined);
  const loggedIn = await exchange({ ...payload, code: loginCode.code });
  assert.equal(loggedIn.status, 200);
  assert.equal((await loggedIn.json()).accountId, exchanged.accountId);
});


test("one MyTerm server routes authenticated ciphertext independently to two approved clients", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const owner = new Endpoint();
  const server = new Endpoint();
  const iphone = new Endpoint();
  const ipad = new Endpoint();
  const anchor = newAnchor();
  assert.equal((await action(relay, origin, accountId, anchor, owner, "genesis", {
    anchor, signingKey: owner.publicKey,
  }, session)).status, 201);

  const fixtures = [[server, "server"], [iphone, "client"], [ipad, "client"]];
  for (const [candidate, kind] of fixtures) {
    assert.equal((await action(relay, origin, accountId, anchor, owner, "admit", {
      targetEndpointId: candidate.id, signingKey: candidate.publicKey, kind, relayEnabled: true,
    })).status, 201);
  }
  const [serverSocket, phoneSocket, tabletSocket] = await Promise.all(fixtures.map(([endpoint]) =>
    connect(relay, origin, accountId, anchor, endpoint),
  ));
  const phoneKey = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
  const tabletKey = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
  const sockets = [
    { endpoint: iphone, socket: phoneSocket, key: phoneKey, alternateKey: tabletKey, label: "iPhone" },
    { endpoint: ipad, socket: tabletSocket, key: tabletKey, alternateKey: phoneKey, label: "iPad" },
  ];
  for (const client of sockets) {
    await exchangeEncrypted(client.socket, serverSocket, client.endpoint.id, server.id, client.key, client.alternateKey,
      "input from " + client.label);
    await exchangeEncrypted(serverSocket, client.socket, server.id, client.endpoint.id, client.key, client.alternateKey,
      "output for " + client.label);
  }

  const denied = nextWebSocketEvent(phoneSocket, "message");
  phoneSocket.send(Buffer.concat([Buffer.from(ipad.id, "hex"), randomBytes(16)]));
  assert.deepEqual(JSON.parse((await denied).data), { unavailable: ipad.id });

  const unapproved = new Endpoint();
  assert.equal((await action(relay, origin, accountId, anchor, iphone, "admit", {
    targetEndpointId: unapproved.id, signingKey: unapproved.publicKey, kind: "client", relayEnabled: true,
  })).status, 403);
  assert.equal((await action(relay, origin, accountId, anchor, iphone, "revoke", {
    targetEndpointId: ipad.id,
  })).status, 403);

  const reserved = await action(relay, origin, accountId, anchor, iphone, "connect", {});
  assert.equal(reserved.status, 200);
  const { ticket } = await reserved.json();
  const closed = nextWebSocketEvent(phoneSocket, "close");
  for (let attempt = 0; attempt < 2; attempt++) {
    assert.equal((await action(relay, origin, accountId, anchor, owner, "revoke", {
      targetEndpointId: iphone.id,
    })).status, 200);
  }
  assert.equal((await closed).code, 4403);
  assert.equal((await relay.dispatchFetch(`${origin}/v1/accounts/${accountId}/socket`, {
    headers: { upgrade: "websocket", authorization: "Bearer " + ticket },
  })).status, 401);
  assert.equal((await post(relay, `/v1/accounts/${accountId}/endpoint-challenge`, {
    endpointId: iphone.id, purpose: "connect",
  })).status, 401);
  assert.equal((await action(relay, origin, accountId, anchor, owner, "admit", {
    targetEndpointId: iphone.id, signingKey: iphone.publicKey, kind: "client", relayEnabled: true,
  })).status, 409);
  await exchangeEncrypted(tabletSocket, serverSocket, ipad.id, server.id, tabletKey, phoneKey, "iPad remains paired");
  for (const socket of [serverSocket, tabletSocket]) socket.close();
});

async function exchangeEncrypted(source, recipient, sourceId, destinationId, key, alternateKey, message) {
  const iv = randomBytes(12);
  const additionalData = Buffer.from(sourceId + destinationId, "hex");
  const params = { name: "AES-GCM", iv, additionalData };
  const ciphertext = Buffer.from(await crypto.subtle.encrypt(params, key, Buffer.from(message)));
  const arrival = nextWebSocketEvent(recipient, "message");
  source.send(Buffer.concat([Buffer.from(destinationId, "hex"), iv, ciphertext]));
  const frame = Buffer.from((await arrival).data);
  assert.equal(frame.subarray(0, 32).toString("hex"), sourceId);
  assert.deepEqual(frame.subarray(48), Buffer.concat([iv, ciphertext]));
  assert.equal(Buffer.from(await crypto.subtle.decrypt(params, key, frame.subarray(60))).toString(), message);
  await assert.rejects(crypto.subtle.decrypt(params, alternateKey, frame.subarray(60)));
  recipient.send(JSON.stringify({ ack: frame.subarray(32, 48).toString("base64url") }));
}

test("a late older socket and a duplicate proof do not evict the active endpoint", async () => {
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

  const challengePath = `/v1/accounts/${accountId}/endpoint-challenge`;
  const intent = { endpointId: server.id, purpose: "connect" };
  const outstanding = await Promise.all(Array.from({ length: 12 }, () => post(relay, challengePath, intent)));
  assert.ok(outstanding.every(response => response.status === 200));
  const { nonce } = await (await post(relay, challengePath, intent)).json();
  const body = { endpointId: server.id };
  const proof = {
    "MyTerm-Nonce": nonce,
    "MyTerm-Signature": server.signature(origin, anchor, "connect", nonce, JSON.stringify(body)),
  };
  const connectPath = `/v1/accounts/${accountId}/actions/connect`;
  assert.equal((await post(relay, connectPath, body, proof)).status, 200);
  assert.equal((await post(relay, connectPath, body, proof)).status, 401);

  async function openClient() {
    const reservation = await action(relay, origin, accountId, anchor, client, "connect");
    assert.equal(reservation.status, 200);
    const { ticket } = await reservation.json();
    const response = await relay.dispatchFetch(`${origin}/v1/accounts/${accountId}/socket`, {
      headers: { upgrade: "websocket", authorization: "bEaReR " + ticket },
    });
    assert.equal(response.status, 101);
    const socket = response.webSocket;
    const challenge = nextWebSocketEvent(socket, "message");
    socket.accept();
    const { nonce } = JSON.parse((await challenge).data);
    return { socket, proof: JSON.stringify({ nonce, proof: client.signature(origin, anchor, "liveness", nonce) }) };
  }

  const older = await openClient(), newer = await openClient();
  const ready = nextWebSocketEvent(newer.socket, "message");
  newer.socket.send(newer.proof);
  assert.equal(JSON.parse((await ready).data).ready, true);
  newer.socket.send(newer.proof);
  const rejected = nextWebSocketEvent(older.socket, "close");
  older.socket.send(older.proof);
  assert.equal((await rejected).code, 4409);

  const host = await connect(relay, origin, accountId, anchor, server);
  const key = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
  const other = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
  await exchangeEncrypted(host, newer.socket, server.id, client.id, key, other, "active route survives");
  host.close();
  newer.socket.close();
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
      const { data } = await nextWebSocketEvent(socket, "message", 40_000);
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

async function measuredFrame(source, recipient, frame, ciphertext) {
  const arriving = nextWebSocketEvent(recipient, "message");
  source.send(frame);
  const received = Buffer.from((await arriving).data);
  assert.deepEqual(received.subarray(48), ciphertext);
  recipient.send(JSON.stringify({ ack: received.subarray(32, 48).toString("base64url") }));
}

test("personal account deletion requires fresh passkey and a trusted endpoint, then fences the existing socket", async () => {
  const relay = fixture();
  await migrate(relay);
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  await control.put("relay-backup-publication/v1", JSON.stringify({
    version: 1, generation: "12345678-1234-4567-8abc-0123456789ab",
    revision: "12345678-1234-4567-8abc-9876543210ba", pendingDeletion: null, published: [],
  }));
  const authenticator = new VirtualAuthenticator();
  const { publicKey: registration } = await (await post(relay, "/v1/passkeys/register/options", {})).json();
  const { accountId, session } = await (await post(relay, "/v1/passkeys/register/finish", {
    challenge: registration.challenge, credential: authenticator.register(registration, origin),
  })).json();
  const endpoint = new Endpoint();
  const anchor = newAnchor();
  assert.equal((await action(relay, origin, accountId, anchor, endpoint, "genesis", {
    anchor, signingKey: endpoint.publicKey,
  }, session)).status, 201);
  const socket = await connect(relay, origin, accountId, anchor, endpoint);
  const deletion = "/v1/accounts/" + accountId + "/deletion";
  const headers = { Authorization: "Bearer " + session };
  assert.equal((await post(relay, deletion + "/options", {})).status, 403);
  assert.equal((await post(relay, deletion + "/finish", {}, headers)).status, 401);
  const { publicKey } = await (await post(relay, deletion + "/options", {}, headers)).json();
  const credential = authenticator.authenticate(publicKey, origin);
  const signedBody = JSON.stringify({ accountId, challenge: publicKey.challenge });
  const outsider = new Endpoint();
  assert.equal((await post(relay, deletion + "/finish", {
    challenge: publicKey.challenge, credential, endpointId: outsider.id,
    endpointSignature: outsider.signature(origin, anchor, "account-delete", publicKey.challenge, signedBody),
  }, headers)).status, 401);
  const db = await relay.getD1Database("ACCOUNT_DB");
  await db.prepare("INSERT INTO relay_backup_write_lease VALUES (1, 'backup-owner', unixepoch('subsec') * 1000 + 30_000)").run();
  const closed = nextWebSocketEvent(socket, "close");
  const response = await post(relay, deletion + "/finish", {
    challenge: publicKey.challenge, credential, endpointId: endpoint.id,
    endpointSignature: endpoint.signature(origin, anchor, "account-delete", publicKey.challenge, signedBody),
  }, headers);
  assert.equal(response.status, 200);
  assert.equal((await closed).code, 4403);
  assert.equal(await db.prepare("SELECT owner FROM relay_backup_write_lease").first("owner"), "backup-owner");
  const { deletedAt } = await response.json();
  const marker = await control.head("relay-suppression/deletion/v1/" + accountId);
  assert.equal(marker.customMetadata.timestamp, String(deletedAt));
  assert.equal((await post(relay, deletion + "/options", {}, headers)).status, 403);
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

test("queued cron and backup alarms leave an isolated restore target alone", async () => {
  const generation = "a".repeat(64);
  const relay = fixture({
    RELAY_RESTORE_GENERATION: generation, RELAY_LIFECYCLE_MODE: "enforce", RELAY_BACKUP_RETENTION_DAYS: "30",
    RELAY_BACKUP_WRAPPING_KEY: Buffer.alloc(32, 7).toString("base64url"),
  }, passkeyRateLimits, {
    modules: [
      { type: "ESModule", path: "test/restore-scheduled-wrapper.js", contents: `
        import worker, { AccountRouter, RelayBackupJob } from "../dist/index.js";
        export default worker;
        export { AccountRouter };
        export class RestoreBackupProbe extends RelayBackupJob {
          kickoff() { throw new Error("Unexpected backup kickoff"); }
          maintenance() { throw new Error("Unexpected backup maintenance"); }
          async invokeQueuedAlarm() {
            await super.kickoff(Date.now());
            await this.ctx.storage.deleteAlarm();
            await super.alarm();
            return await this.ctx.storage.getAlarm();
          }
        }
      ` },
      { type: "ESModule", path: "dist/index.js" },
    ],
    r2Buckets: { SECURITY_CONTROL: "restore-target-control", BACKUP_EXPORTS: "restore-target-exports", BACKUP_KEYS: "restore-target-keys" },
    durableObjects: {
      ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true },
      BACKUP_JOB: { className: "RestoreBackupProbe", useSQLite: true },
    },
  });
  await migrate(relay);
  const db = await relay.getD1Database("ACCOUNT_DB");
  await db.prepare("INSERT INTO relay_restore_control VALUES (1, ?)").bind(generation).run();
  await db.prepare("INSERT INTO passkey_challenges (challenge, purpose, expires_at) VALUES ('staged-cleanup', 'login', 1)").run();
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  await control.put("relay-restore-interlock/v1", JSON.stringify({ generation, state: "ready" }));
  const worker = await relay.getWorker();
  for (const cron of localManifest.triggers.crons) {
    assert.equal((await worker.scheduled({ cron })).outcome, "ok");
  }
  assert.ok(await db.prepare("SELECT 1 FROM passkey_challenges WHERE challenge = 'staged-cleanup'").first());
  const backup = (await relay.getDurableObjectNamespace("BACKUP_JOB")).getByName("hourly");
  assert.equal(await backup.invokeQueuedAlarm(), null);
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

test("an owner-scoped D1 backup lease defers mutations while the relay continues forwarding ciphertext", async () => {
  const relay = fixture();
  await migrate(relay);
  const { accountId, session } = await registerUser(relay);
  const anchor = newAnchor();
  const client = new Endpoint();
  const server = new Endpoint();
  const signed = (endpoint, purpose, fields = {}, proof = undefined) =>
    action(relay, origin, accountId, anchor, endpoint, purpose, fields, proof);
  assert.equal((await signed(client, "genesis", { anchor, signingKey: client.publicKey }, session)).status, 201);
  assert.equal((await signed(client, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  const fromClient = await connect(relay, origin, accountId, anchor, client);
  const fromServer = await connect(relay, origin, accountId, anchor, server);
  const db = await relay.getD1Database("ACCOUNT_DB");
  await db.prepare("INSERT INTO relay_backup_write_lease VALUES (1, 'backup-owner', unixepoch('subsec') * 1000 + 30_000)").run();
  const payload = { expectedRevision: 0, ciphertext: Buffer.from("encrypted-state").toString("base64url") };
  const paused = await signed(client, "state-write", payload);
  assert.equal(paused.status, 503);
  assert.deepEqual(await paused.json(), { error: "relay_backup_write_deferred" });

  const ciphertext = Buffer.from([0xff, 0x03, 0x05]);
  const delivering = nextWebSocketEvent(fromServer, "message");
  fromClient.send(Buffer.concat([Buffer.from(server.id, "hex"), ciphertext]));
  assert.deepEqual(Buffer.from((await delivering).data).subarray(48), ciphertext);
  await db.prepare("UPDATE relay_backup_write_lease SET expires_at = unixepoch('subsec') * 1000 - 1").run();
  assert.equal((await signed(client, "state-write", payload)).status, 200);
  fromClient.close();
  fromServer.close();
});

test("scheduled lifecycle closes a dormant account at its original absolute deadline and removes active rows", async () => {
  const relay = fixture({ RELAY_LIFECYCLE_MODE: "enforce" }, passkeyRateLimits, {
    durableObjects: {
      ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true },
      BACKUP_JOB: { className: "RelayBackupJob", useSQLite: true },
    },
  });
  await migrate(relay);
  const accountId = "9b7a4af7-2fc2-419f-8e24-90d22b257b78";
  const registeredAt = Date.now() - 90 * 86_400_000 - 5000;
  const db = await relay.getD1Database("ACCOUNT_DB");
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, ?)").bind(accountId, "dormant-auth-handle", registeredAt).run();
  await db.prepare("INSERT INTO passkeys VALUES (?, ?, ?, ?)").bind("dormant-passkey", accountId, [3, 6, 9], 0).run();
  await control.put("relay-lifecycle-baseline/v1", JSON.stringify({ version: 1, origin }));
  await control.put("relay-lifecycle/v1/" + accountId, JSON.stringify({
    version: 1, accountId, revision: "12345678-1234-4567-8abc-0123456789ab", prior: null,
    next: { registeredAt, anchor: null, lastContact: null, graceDeadline: null, suspended: false, settings: [], move: null, closureAt: null },
    validUntil: null, validFrom: null,
  }));
  await control.put("relay-backup-publication/v1", JSON.stringify({
    version: 1, generation: "12345678-1234-4567-8abc-0123456789ab", revision: "12345678-1234-4567-8abc-9876543210ba",
    pendingDeletion: null, published: [],
  }));
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  const deletionKey = "relay-suppression/deletion/v1/" + accountId;
  assert.equal((await control.head(deletionKey)).customMetadata.timestamp, String(registeredAt + 90 * 86_400_000));
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal(await db.prepare("SELECT 1 FROM accounts WHERE id = ?").bind(accountId).first(), null);
  assert.equal(await db.prepare("SELECT 1 FROM passkeys WHERE account_id = ?").bind(accountId).first(), null);
  assert.equal(await control.head("relay-lifecycle/v1/" + accountId), null);
  assert.ok(await control.head(deletionKey));
});

test("a lost initialization response leaves only a scoped trusted registration receipt and a fresh login retries it", async () => {
  const relay = fixture({ RELAY_LIFECYCLE_MODE: "enforce" }, passkeyRateLimits, {
    modules: [
      { type: "ESModule", path: "test/lifecycle-registration-wrapper.js", contents: `
        import relay, { AccountRouter } from "../dist/index.js";
        export { AccountRouter };
        let failed = false;
        export default { fetch(request, env, ctx) {
          const control = env.SECURITY_CONTROL;
          const fault = {
            head: (...args) => control.head(...args),
            get: (...args) => control.get(...args),
            put: async (key, ...args) => {
              if (!failed && key.startsWith("relay-lifecycle/v1/")) {
                failed = true;
                throw new Error("fixture ordinary lifecycle outage");
              }
              return control.put(key, ...args);
            },
          };
          return relay.fetch(request, { ...env, SECURITY_CONTROL: fault }, ctx);
        } };
      ` },
      { type: "ESModule", path: "dist/index.js" },
    ],
  });
  await migrate(relay);
  const authenticator = new VirtualAuthenticator();
  const { publicKey } = await (await post(relay, "/v1/passkeys/register/options", {})).json();
  assert.equal((await post(relay, "/v1/passkeys/register/finish", {
    challenge: publicKey.challenge, credential: authenticator.register(publicKey, origin),
  })).status, 503);
  const db = await relay.getD1Database("ACCOUNT_DB");
  const receipt = await db.prepare("SELECT account_id FROM relay_pending_lifecycle_registration").first();
  assert.ok(receipt?.account_id);
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  assert.equal(await control.head("relay-lifecycle/v1/" + receipt.account_id), null);
  const { publicKey: assertion } = await (await post(relay, "/v1/passkeys/login/options", {})).json();
  const signed = await post(relay, "/v1/passkeys/login/finish", {
    challenge: assertion.challenge, credential: authenticator.authenticate(assertion, origin),
  });
  assert.equal(signed.status, 200);
  assert.equal((await signed.json()).accountId, receipt.account_id);
  assert.ok(await control.head("relay-lifecycle/v1/" + receipt.account_id));
  assert.equal(await db.prepare("SELECT account_id FROM relay_pending_lifecycle_registration").first(), null);
});

test("one invalid lifecycle record cannot block expired backup key pruning", async () => {
  const relay = fixture({
    RELAY_LIFECYCLE_MODE: "enforce", RELAY_BACKUP_RETENTION_DAYS: "30",
    RELAY_BACKUP_WRAPPING_KEY: Buffer.alloc(32, 7).toString("base64url"),
  }, passkeyRateLimits, {
    r2Buckets: { SECURITY_CONTROL: "fault-control", BACKUP_EXPORTS: "fault-exports", BACKUP_KEYS: "fault-keys" },
    durableObjects: {
      ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true },
      BACKUP_JOB: { className: "RelayBackupJob", useSQLite: true },
    },
  });
  await migrate(relay);
  const db = await relay.getD1Database("ACCOUNT_DB");
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  const keys = await relay.getR2Bucket("BACKUP_KEYS");
  const badAccount = "3be46bc0-29d8-4978-85c3-1614596b1c6f";
  await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, ?)").bind(badAccount, "faulted", Date.now()).run();
  await control.put("relay-lifecycle/v1/" + badAccount, "corrupted");
  await control.put("relay-backup-publication/v1", JSON.stringify({
    version: 1, generation: "12345678-1234-4567-8abc-0123456789ab", revision: "12345678-1234-4567-8abc-9876543210ba",
    pendingDeletion: null, published: [],
  }));
  const oldHour = Math.floor(Date.now() / 3_600_000) * 3_600_000 - 3_600_000;
  const expired = "relay-backups/v1/" + oldHour + "/12345678-1234-4567-8abc-0123456789ab/data-key";
  await keys.put(expired, "expired-test-key", { customMetadata: { expiresAt: String(Date.now() - 1) } });
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "exception");
  assert.equal(await keys.head(expired), null);
  assert.ok(await db.prepare("SELECT id FROM accounts WHERE id = ?").bind(badAccount).first());
});

test("a failed active purge leaves a durable ticket and cannot starve a later account", async () => {
  const poison = "12345678-1234-4567-8000-000000000001";
  const healthy = "12345678-1234-4567-8000-000000000002";
  const relay = fixture({ RELAY_LIFECYCLE_MODE: "enforce" }, passkeyRateLimits, {
    durableObjects: {
      ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true },
      BACKUP_JOB: { className: "RelayBackupJob", useSQLite: true },
    },
    modules: [
      { type: "ESModule", path: "test/deletion-flow-wrapper.js", contents: `
        import relay, { AccountRouter as Router, RelayBackupJob } from "../dist/index.js";
        export default relay;
        export { RelayBackupJob };
        export class AccountRouter extends Router {
          async purgeAfterAccountDeletion(accountId) {
            if (this.ctx.id.name === "${poison}" && !this.ctx.storage.kv.get("injected-failure")) {
              this.ctx.storage.kv.put("injected-failure", true);
              await this.ctx.storage.sync();
              throw new Error("fixture purge outage");
            }
            return super.purgeAfterAccountDeletion(accountId);
          }
        }
      ` },
      { type: "ESModule", path: "dist/index.js" },
    ],
  });
  await migrate(relay);
  const db = await relay.getD1Database("ACCOUNT_DB");
  const control = await relay.getR2Bucket("SECURITY_CONTROL");
  const now = Date.now();
  await control.put("relay-backup-publication/v1", JSON.stringify({
    version: 1, generation: "12345678-1234-4567-8abc-0123456789ab", revision: "12345678-1234-4567-8abc-9876543210ba",
    pendingDeletion: null, published: [],
  }));
  const queue = (id, at) => "relay-active-deletion-queue/v1/" + String(at).padStart(16, "0") + "/" + id;
  const suppression = (id) => "relay-suppression/deletion/v1/" + id;
  for (const [id, at] of [[poison, now - 100], [healthy, now - 50]]) {
    await db.prepare("INSERT INTO accounts VALUES (?, 'personal', ?, ?)").bind(id, id, now - 1000).run();
    await control.put(suppression(id), "", { customMetadata: { action: "delete", epoch: "1", timestamp: String(at) } });
    await control.put(queue(id, at), "", { customMetadata: { action: "active-delete", epoch: "1", timestamp: String(at) } });
  }

  const worker = await relay.getWorker();
  const storedAccount = id => db.prepare("SELECT id FROM accounts WHERE id = ?").bind(id).first();
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "exception");
  assert.ok(await storedAccount(poison));
  assert.ok(await control.head(queue(poison, now - 100)));
  assert.equal(await storedAccount(healthy), null);
  assert.equal(await control.head(queue(healthy, now - 50)), null);
  assert.equal((await worker.scheduled({ cron: "* * * * *" })).outcome, "ok");
  assert.equal(await storedAccount(poison), null);
  assert.equal(await control.head(queue(poison, now - 100)), null);
  assert.ok(await control.head(suppression(poison)));
  assert.ok(await control.head(suppression(healthy)));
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
