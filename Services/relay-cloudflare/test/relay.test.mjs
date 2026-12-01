import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { readFile, readdir } from "node:fs/promises";
import { action, connect, Endpoint, newAnchor, nextWebSocketEvent } from "./endpoint-fixture.mjs";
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
              return env.SECURITY_CONTROL[method](key, ...args);
            }
            super(state, { ...env, SECURITY_CONTROL: {
              head: (...args) => gated("head", ...args),
              put: (...args) => gated("put", ...args),
            } });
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
  const supported = await relay.dispatchFetch(origin + "/v1/capabilities");
  assert.equal(supported.status, 200);
  assert.equal((await supported.json()).protocol, 1);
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

async function migrate(relay) {
  const db = await relay.getD1Database("ACCOUNT_DB");
  for (const migration of (await readdir("migrations")).sort()) {
    const sql = await readFile("migrations/" + migration, "utf8");
    await db.batch(sql.split(";").map((statement) => statement.trim()).filter(Boolean).map((statement) => db.prepare(statement)));
  }
}

test("scheduled authentication cleanup drains expired rows in bounded passes and preserves live state", async () => {
  const relay = fixture();
  const worker = await relay.getWorker();
  assert.equal((await worker.scheduled({ cron: cleanupCron })).outcome, "exception");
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
  const invites = await Promise.all(requests.map(options => {
    return request("/v1/passkeys/register/finish", {
      challenge: options.challenge,
      credential: new VirtualAuthenticator().register(options, selfOrigin),
    });
  }));
  assert.deepEqual(invites.map(({ status }) => status).sort(), [201, 403]);
  assert.equal((await request("/v1/passkeys/register/options", { invitation: token })).status, 403);
  const db = await relay.getD1Database("ACCOUNT_DB");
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
