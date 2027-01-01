// Runs the account commands of a real myterm-server against the Worker. Set
// MYTERM_ENROLLMENT_RUST_BINARY to a non-production build; only that honours the test relay address.
import assert from "node:assert/strict";
import { execFile, execFileSync, spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readdir, readFile, rm, stat, writeFile } from "node:fs/promises";
import { createServer as createPlainServer, request as httpRequest } from "node:http";
import { createServer } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createDecipheriv, createHash, randomBytes } from "node:crypto";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { inflateSync } from "node:zlib";
import { migrate } from "./migrations.mjs";
import { VirtualAuthenticator } from "./virtual-authenticator.mjs";
import { after, test } from "node:test";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const binary = process.env.MYTERM_ENROLLMENT_RUST_BINARY;
// The Mac app's and the phone's halves. Build it first: swift build --build-tests.
const swiftPackage = fileURLToPath(new URL("../../../Packages/MyTermRemote", import.meta.url));
const withoutSwift = !binary || process.env.MYTERM_ACCOUNT_SWIFT !== "1";
const host = "myterm-relay-beta.gordonbeeming.dev";
const origin = "https://" + host;
const manifest = JSON.parse(await readFile(new URL("../wrangler.jsonc", import.meta.url), "utf8"));
const cleanups = [];
after(async () => { for (const cleanup of cleanups.reverse()) await cleanup(); });

async function setUp() {
  const relay = new Miniflare(convertV4MiniflareOptions({
    modules: true,
    scriptPath: "dist/index.js",
    compatibilityDate: "2026-11-27",
    compatibilityFlags: ["nodejs_compat"],
    d1Databases: { ACCOUNT_DB: "relay-account-db" },
    r2Buckets: { SECURITY_CONTROL: "relay-account-control" },
    durableObjects: { ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true } },
    ratelimits: Object.fromEntries(manifest.ratelimits.map(({ name, ...binding }) => [name, binding])),
    bindings: {
      RELAY_CHANNEL: "beta", RELAY_ORIGIN: origin, RELAY_RP_ID: host, RELAY_REGISTRATION: "public",
      RELAY_REVISION: "0123456789012345678901234567890123456789",
      RELAY_OPERATOR_BOOTSTRAP: "fixture-only",
      RELAY_REGISTRATION_RATE_KEY: Buffer.alloc(32, 8).toString("base64url"),
    },
  }));
  cleanups.push(() => relay.dispose());
  await migrate(relay);
  const root = await mkdtemp(join(tmpdir(), "myterm-account-"));
  cleanups.push(() => rm(root, { recursive: true, force: true }));

  // The server only speaks https to the relay, so the Worker is served behind a throwaway authority.
  const openssl = (...args) => execFileSync("openssl", args, { cwd: root, stdio: "pipe" });
  const curve = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes"];
  openssl("req", "-x509", ...curve, "-keyout", "ca.key", "-out", "ca.pem", "-days", "2", "-subj", "/CN=test-ca");
  openssl("req", "-x509", ...curve, "-keyout", "leaf.key", "-out", "leaf.pem", "-days", "2", "-subj", "/CN=" + host,
    "-CA", "ca.pem", "-CAkey", "ca.key", "-addext", "subjectAltName=DNS:" + host,
    "-addext", "basicConstraints=critical,CA:FALSE", "-addext", "extendedKeyUsage=serverAuth");
  const requests = [];
  const world = {};
  // Sign-in codes handed to the Swift side, stored when it exchanges them.
  const codes = new Map();
  const forward = async (request, response) => {
    try {
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const received = Buffer.concat(chunks);
      if (request.url === "/v1/passkeys/session") {
        const { code, codeVerifier, redirectUri } = JSON.parse(received);
        if (codes.has(code)) {
          const db = await relay.getD1Database("ACCOUNT_DB");
          await db.prepare("INSERT INTO passkey_authorization_codes VALUES (?, ?, ?, ?, ?)").bind(
            createHash("sha256").update(code).digest("hex"), codes.get(code),
            createHash("sha256").update(codeVerifier).digest("base64url"), redirectUri, Date.now() + 60_000,
          ).run();
          codes.delete(code);
        }
      }
      if (world.intercept && world.intercept(request, response, received) === false) return;
      if (request.url.endsWith("/actions/inbox-enqueue") && world.enqueue) {
        // A test stands in the way of this one message.
        if (world.enqueue(response) === false) return;
      }
      const headers = new Headers();
      for (const field of ["authorization", "content-type", "myterm-nonce", "myterm-signature"]) {
        if (typeof request.headers[field] === "string") headers.set(field, request.headers[field]);
      }
      const result = await relay.dispatchFetch(origin + request.url, {
        method: request.method, headers,
        body: request.method === "POST" ? received : undefined,
      });
      const body = Buffer.from(await result.arrayBuffer());
      requests.push({ url: request.url, status: result.status,
        error: result.status >= 400 ? body.toString() : undefined });
      response.writeHead(result.status, { "content-type": "application/json" }).end(body);
    } catch (cause) { response.destroy(cause); }
  };
  const listen = async (server) => {
    await new Promise((resolve, reject) => server.once("error", reject).listen(0, "127.0.0.1", resolve));
    cleanups.push(() => new Promise(resolve => { server.closeAllConnections(); server.close(resolve); }));
    return server.address().port;
  };
  const port = await listen(createServer(
    { key: await readFile(join(root, "leaf.key")), cert: await readFile(join(root, "leaf.pem")) }, forward));
  const plainPort = await listen(createPlainServer(forward));

  const env = Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith("MYTERM")));
  Object.assign(env, {
    MYTERM_TEST_RELAY_ADDRESS: "127.0.0.1:" + port,
    MYTERM_TEST_RELAY_CA: join(root, "ca.pem"),
    MYTERM_TEST_NO_BROWSER: "1",
  });
  return Object.assign(world, {
    relay, root, env, requests, codes, bridge: "http://127.0.0.1:" + plainPort,
    authenticator: new VirtualAuthenticator(),
  });
}

// Starts `myterm-server enrollment …`, handing back its JSON lines as they arrive.
function command(world, args, input) {
  const child = spawn(binary, ["enrollment", ...args], { env: world.env, stdio: ["pipe", "pipe", "pipe"] });
  let stdout = "";
  let stderr = "";
  const waiting = [];
  const wake = () => waiting.splice(0).forEach(check => check());
  child.stdout.on("data", data => { stdout += data; wake(); });
  child.stderr.on("data", data => { stderr += data; wake(); });
  if (input !== undefined) child.stdin.end(input);
  else child.stdin.end();
  const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
  const exited = new Promise(resolve => child.on("close", status => { clearTimeout(timer); resolve(status); wake(); }));
  const until = (read) => new Promise((resolve, reject) => {
    const check = () => {
      const found = read();
      if (found !== undefined) resolve(found);
      else if (child.exitCode !== null || child.signalCode) reject(new Error(args[0] + " ended early: " + stderr));
      else waiting.push(check);
    };
    check();
  });
  return {
    kill: () => child.kill("SIGKILL"),
    exited,
    line: () => until(() => stdout.includes("\n") ? JSON.parse(stdout.slice(0, stdout.indexOf("\n"))) : undefined),
    signInAddress: () => until(() => stderr.match(/Sign in to continue: (\S+)/)?.[1]),
    async result() {
      const status = await exited;
      const failures = world.requests.filter(request => request.status >= 400);
      assert.equal(status, 0, args[0] + ": " + stderr + JSON.stringify(failures.slice(-4)));
      return JSON.parse(stdout.trim().split("\n").at(-1));
    },
    async failure() {
      assert.notEqual(await exited, 0, args[0] + " should have failed: " + stdout);
      return stderr;
    },
  };
}

const run = (world, args, input) => command(world, args, input).result();

// A relay account with nothing in it yet, as registering in the app leaves one.
async function register(world) {
  const post = async (path, body) => (await world.relay.dispatchFetch(origin + "/v1/passkeys/register" + path, {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
  })).json();
  const { publicKey } = await post("/options", {});
  return post("/finish", {
    challenge: publicKey.challenge, credential: world.authenticator.register(publicKey, origin),
  });
}

// What the person's browser does with the printed address.
async function signIn(world, running) {
  const address = new URL(await running.signInAddress());
  const registering = address.pathname === "/auth/register";
  assert.equal((await world.relay.dispatchFetch(address)).status, 200);
  const route = origin + (registering ? "/v1/passkeys/register" : "/v1/passkeys/login");
  const post = async (path, body) => {
    const response = await world.relay.dispatchFetch(route + path, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
    });
    assert.ok(response.ok, path + " " + response.status);
    return response.json();
  };
  const redirectUri = address.searchParams.get("redirect_uri");
  const { publicKey } = await post("/options", {
    authorization: { redirectUri, codeChallenge: address.searchParams.get("code_challenge") },
  });
  const credential = registering ? world.authenticator.register(publicKey, origin)
    : world.authenticator.authenticate(publicKey, origin);
  const { code } = await post("/finish", { challenge: publicKey.challenge, credential });
  const callback = new URL(redirectUri);
  callback.searchParams.set("code", code);
  callback.searchParams.set("state", address.searchParams.get("state"));
  assert.equal((await fetch(callback)).status, 200);
}

test("a server creates an account, enrols itself and adopts an existing account", {
  skip: !binary, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const first = join(world.root, "first");
  const creating = command(world, ["create-account", first, "--relay", origin, "--name", "First server"]);
  await signIn(world, creating);
  const ready = await creating.result();
  assert.equal(ready.state, "ready");
  const status = await run(world, ["status", first]);
  assert.deepEqual(status, {
    state: "ready", relayURL: origin, serverEndpointID: ready.serverEndpointID, name: "First server",
  });
  assert.equal((await run(world, ["enroll-self", first])).serverEndpointID, ready.serverEndpointID);
  for (const file of ["founder-signing.key", "authority/authority-signing.key", "layout-key.json", "account.json"]) {
    assert.equal((await stat(join(first, file))).mode & 0o077, 0, file);
  }

  // The Mac app's account: an authority folder that stays where it is, and the founder's seed.
  const record = JSON.parse(await readFile(join(first, "account.json"), "utf8"));
  const second = join(world.root, "second");
  const adoption = JSON.stringify({
    relayURL: origin, accountID: record.accountID, anchor: record.anchor,
    authorityDirectory: record.authorityDirectory,
    founderSeed: (await readFile(join(first, "founder-signing.key"))).toString("base64url"),
    name: "Adopted server",
  });
  assert.equal((await run(world, ["adopt-account", second], adoption)).state, "enrolling");
  assert.equal((await run(world, ["adopt-account", second], adoption)).state, "enrolling");
  assert.equal((await run(world, ["enroll-self", second])).state, "ready");
  // Two commands on one authority folder at the same moment, as with the Mac app open.
  const [adopted, again] = await Promise.all([
    run(world, ["enroll-self", second]), run(world, ["enroll-self", first]),
  ]);
  assert.equal(adopted.state, "ready");
  assert.equal(again.serverEndpointID, ready.serverEndpointID);
  assert.notEqual(adopted.serverEndpointID, ready.serverEndpointID);
});

// One of the Swift halves, signed in to a relay account.
function swift(world, name, accountId, variables) {
  const code = randomBytes(32).toString("base64url");
  world.codes.set(code, accountId);
  return promisify(execFile)("swift", ["test", "--package-path", swiftPackage, "--skip-build", "--filter", name], {
    timeout: 120_000, maxBuffer: 8 * 1024 * 1024,
    env: { ...world.env, MYTERM_ENROLLMENT_RUST_BINARY: binary, MYTERM_FIXTURE_ORIGIN: origin,
      MYTERM_FIXTURE_BRIDGE: world.bridge, MYTERM_FIXTURE_CODE: code, ...variables },
  }).then(({ stdout }) => {
    // A filter that matches nothing, or a disabled test, still exits successfully.
    assert.match(stdout, /with 1 test.* passed/, stdout);
  }, cause => { throw new Error(cause.stdout + cause.stderr.slice(-2000) + JSON.stringify(world.requests.filter(r => r.status >= 400).slice(-4))); });
}

// Back to what the first release wrote: its tables and nothing added since.
async function asFirstReleaseWroteIt(authorityDirectory) {
  const state = join(authorityDirectory, "authority");
  const database = join(state, "enrollment.sqlite3");
  const sqlite = (sql) => execFileSync("sqlite3", [database, sql]).toString();
  const original = new Set(["account", "credentials", "admissions", "tombstones", "events", "operations"]);
  const added = sqlite("SELECT name FROM sqlite_master WHERE type = 'table'").split("\n")
    .filter(name => name && !original.has(name));
  assert.ok(added.length > 0);
  sqlite("PRAGMA foreign_keys = OFF; " + added.map(name => `DROP TABLE ${name};`).join(" "));
  for (const file of await readdir(state)) {
    if (file !== "enrollment.sqlite3") await rm(join(state, file), { recursive: true });
  }
}

for (const early of [false, true]) {
  test("a server adopts " + (early ? "an account from the first release" : "the account the Mac app made"), {
    skip: withoutSwift, timeout: 240_000,
  }, async () => {
    const world = await setUp();
    const { accountId } = await register(world);
    const output = join(world.root, "mac.json");
    await swift(world, "macAppAccountForServerAdoption", accountId, {
      MYTERM_ACCOUNT_FIXTURE_OUTPUT: output, ...(early ? { MYTERM_ACCOUNT_FIXTURE_EARLY: "1" } : {}),
    });
    const { adoption, devices } = JSON.parse(await readFile(output, "utf8"));
    if (early) await asFirstReleaseWroteIt(adoption.authorityDirectory);
    const server = join(world.root, "server-account");
    await run(world, ["adopt-account", server], JSON.stringify(adoption));
    const ready = await run(world, ["enroll-self", server]);
    assert.equal(ready.state, "ready");
    const listed = (await run(world, ["devices", server])).devices.map(device => device.id);
    assert.ok(listed.includes(devices.kept), "kept device");
    assert.ok(!listed.includes(devices.removed), "removed device");
    assert.ok(listed.includes(ready.serverEndpointID), "this server");
  });
}

test("an account turns conversations on until their owner turns them off", {
  skip: !binary, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const server = join(world.root, "server-account");
  const switches = join(world.root, "conversation-switches");
  const kept = async () => (await readdir(switches)).sort();
  const creating = command(world, ["create-account", server, "--relay", origin, "--name", "First server"]);
  await signIn(world, creating);
  await creating.result();
  assert.deepEqual(await kept(), ["conversations.enabled"]);

  assert.deepEqual(await run(world, ["conversations", server, "off"]), { conversations: "off" });
  assert.deepEqual(await kept(), ["conversations.disabled"]);
  assert.equal(await readFile(join(switches, "conversations.disabled"), "utf8"), "stop\n");
  // Running the account commands again changes nothing the owner chose.
  await run(world, ["enroll-self", server]);
  assert.deepEqual(await kept(), ["conversations.disabled"]);

  await run(world, ["conversations", server, "on"]);
  assert.deepEqual(await kept(), ["conversations.enabled"]);
});

test("a server approves the phone", { skip: withoutSwift, timeout: 240_000 }, async () => {
  const world = await setUp();
  const first = join(world.root, "first");
  const creating = command(world, ["create-account", first, "--relay", origin, "--name", "First server"]);
  await signIn(world, creating);
  const ready = await creating.result();
  const { accountID } = JSON.parse(await readFile(join(first, "account.json"), "utf8"));
  const output = join(world.root, "phone.json");
  let failed;
  const phone = swift(world, "phoneApplicantForServerApproval", accountID, {
    MYTERM_APPLICANT_FIXTURE_OUTPUT: output,
  }).catch(cause => { failed = cause; });
  let request;
  while (!request) {
    assert.ifError(failed);
    request = await readFile(output, "utf8").then(JSON.parse, () => undefined);
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  const [approved] = await Promise.all([
    run(world, ["approve", first, request.requestID], request.code + "\n"), phone,
  ]);
  assert.ifError(failed);
  const devices = (await run(world, ["devices", first])).devices;
  assert.ok(devices.some(device => device.id === approved.device && device.kind === "client" && device.name === "Test phone"));
  assert.equal(approved.name, "Test phone");
  assert.ok(devices.some(device => device.id === ready.serverEndpointID && device.current));
  const before = await layoutKey(first);
  const removed = await run(world, ["remove-device", first, approved.device]);
  assert.equal(removed.layoutKeyGeneration, before.generation + 1);
  assert.notEqual((await layoutKey(first)).key, before.key);
  const after = (await run(world, ["devices", first])).devices;
  assert.ok(!after.some(device => device.id === approved.device));
  // A repeat finishes rather than failing, and an unknown device is refused.
  await run(world, ["remove-device", first, approved.device]);
  assert.match(await command(world, ["remove-device", first, "0".repeat(64)]).failure(), /No device/);
  assert.match(await command(world, ["remove-device", first, ready.serverEndpointID]).failure(), /itself/);
});

test("a wrong code admits nothing", { skip: !binary, timeout: 240_000 }, async () => {
  const world = await setUp();
  const first = join(world.root, "first");
  const creating = command(world, ["create-account", first, "--relay", origin, "--name", "First server"]);
  await signIn(world, creating);
  await creating.result();
  const joining = command(world, ["join-account", join(world.root, "second"), "--relay", origin, "--name", "Second"]);
  await signIn(world, joining);
  const request = await joining.line();
  const wrong = String((Number(request.code) + 1) % 100_000_000).padStart(8, "0");
  assert.match(await command(world, ["approve", first, request.requestID], wrong + "\n").failure(), /code does not match/);
  joining.kill();
  await joining.exited;
  assert.equal((await run(world, ["devices", first])).devices.length, 1);
});

// A second server asking to be let in, approved on the server that holds the authority.
async function joinAccount(world, holder, folder, name) {
  const joining = command(world, ["join-account", folder, "--relay", origin, "--name", name]);
  await signIn(world, joining);
  const request = await joining.line();
  assert.match(request.code, /^[0-9]{8}$/);
  const [approved, ready] = await Promise.all([
    run(world, ["approve", holder, request.requestID], request.code + "\n"), joining.result(),
  ]);
  assert.equal(approved.name, name);
  assert.equal(approved.device, ready.serverEndpointID);
  return ready;
}

// What a client holding the layout key sees, opened as AccountLayoutSeal.swift opens it.
// What a caller that signed in itself would hold.
async function signedIn(world, accountID) {
  const code = randomBytes(32).toString("base64url");
  const verifier = randomBytes(32).toString("base64url");
  const redirectUri = "http://127.0.0.1:1024/callback";
  world.codes.set(code, accountID);
  const answer = await new Promise((resolve, reject) => {
    const options = { method: "POST", headers: { "content-type": "application/json" } };
    const request = httpRequest(world.bridge + "/v1/passkeys/session", options, (response) => {
      const chunks = [];
      response.on("data", chunk => chunks.push(chunk));
      response.on("end", () => resolve({ status: response.statusCode, body: Buffer.concat(chunks).toString() }));
    });
    request.on("error", reject);
    request.end(JSON.stringify({ code, codeVerifier: verifier, redirectUri }));
  });
  assert.equal(answer.status, 200, answer.body);
  const { accountId, session } = JSON.parse(answer.body);
  return { accountId, session };
}

async function readLayout(world, folder) {
  const { anchor } = JSON.parse(await readFile(join(folder, "account.json"), "utf8"));
  const row = await (await database(world)).prepare("SELECT revision, ciphertext FROM opaque_account_state").first();
  const sealed = Buffer.from(row.ciphertext, "base64url");
  assert.equal(sealed[0], 1);
  assert.equal(Number(sealed.readBigUInt64BE(5)), row.revision, "the revision it sits at");
  const key = await layoutKey(folder);
  assert.equal(sealed.readUInt32BE(1), key.generation);
  const open = createDecipheriv("aes-256-gcm", Buffer.from(key.key, "base64url"), sealed.subarray(13, 25));
  open.setAAD(Buffer.concat([Buffer.from("myterm-layout-v1" + anchor), sealed.subarray(0, 13)]));
  open.setAuthTag(sealed.subarray(-16));
  const layout = JSON.parse(inflateSync(Buffer.concat([open.update(sealed.subarray(25, -16)), open.final()])));
  for (const server of layout.servers) {
    assert.equal(createHash("sha256").update(Buffer.from(server.signingKey, "base64url")).digest("hex"), server.id);
  }
  return layout;
}

test("servers put themselves in the layout, with no app writing anything", {
  skip: !binary, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const [first, second] = ["first", "second"].map(name => join(world.root, name));
  const creating = command(world, ["create-account", first, "--relay", origin, "--name", "First server"]);
  await signIn(world, creating);
  const holder = await creating.result();
  assert.deepEqual((await readLayout(world, first)).servers.map(server => server.id), [holder.serverEndpointID]);
  const joined = await joinAccount(world, first, second, "Second server");
  const layout = await readLayout(world, second);
  assert.deepEqual(layout.servers.map(server => [server.id, server.name]), [
    [holder.serverEndpointID, "First server"], [joined.serverEndpointID, "Second server"],
  ]);
  assert.equal(layout.version, 1);
  assert.match(layout.lineage, /^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$/);

  await run(world, ["remove-device", first, joined.serverEndpointID]);
  const after = await readLayout(world, first);
  assert.deepEqual(after.servers.map(server => server.id), [holder.serverEndpointID]);
  assert.deepEqual(after.removedServers, [{ id: joined.serverEndpointID, name: "Second server" }]);
  assert.equal(after.lineage, layout.lineage);
});

test("the layout a server writes opens in Swift, and what Swift writes survives a server", {
  skip: withoutSwift, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const [first, second, third] = ["first", "second", "third"].map(name => join(world.root, name));
  const creating = command(world, ["create-account", first, "--relay", origin, "--name", "First server"]);
  await signIn(world, creating);
  await creating.result();
  const joined = await joinAccount(world, first, second, "Second server");
  const { accountID } = JSON.parse(await readFile(join(first, "account.json"), "utf8"));
  const output = join(world.root, "client.json");
  let failed;
  const client = swift(world, "phoneApplicantForServerApproval", accountID, {
    MYTERM_APPLICANT_FIXTURE_OUTPUT: output,
    MYTERM_LAYOUT_FIXTURE_KEY: await readFile(join(first, "layout-key.json"), "utf8"),
    MYTERM_LAYOUT_FIXTURE_RENAME: joined.serverEndpointID,
  }).catch(cause => { failed = cause; });
  let request;
  while (!request) {
    assert.ifError(failed);
    request = await readFile(output, "utf8").then(JSON.parse, () => undefined);
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  await Promise.all([run(world, ["approve", first, request.requestID], request.code + "\n"), client]);
  assert.ifError(failed);

  // Another server joins, which makes the authority's and the newcomer's servers write.
  const last = await joinAccount(world, first, third, "Third server");
  const layout = await readLayout(world, third);
  assert.equal(layout.servers.find(server => server.id === joined.serverEndpointID).name, "Renamed in an app");
  assert.equal(layout.servers.find(server => server.id === joined.serverEndpointID).laterField, "kept");
  assert.deepEqual(layout.laterSection, { nested: [1, 1.5, null, true] });
  assert.ok(layout.servers.some(server => server.id === last.serverEndpointID));
});

const layoutKey = async (folder) => JSON.parse(await readFile(join(folder, "layout-key.json"), "utf8"));
const checkpoint = (world, folder) => JSON.parse(execFileSync(binary,
  ["enrollment", "relay-membership-checkpoint", join(folder, "server")], { env: world.env }).toString());

test("a second server joins, and catches up on changes made while it was away", {
  skip: !binary, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const [first, second, third] = ["first", "second", "third"].map(name => join(world.root, name));
  const creating = command(world, ["create-account", first, "--relay", origin, "--name", "First server"]);
  await signIn(world, creating);
  const holder = await creating.result();
  const joined = await joinAccount(world, first, second, "Second server");
  assert.equal((await run(world, ["status", second])).state, "ready");
  assert.equal((await run(world, ["enroll-self", second]).catch(() => null)), null, "no authority there");
  const original = await layoutKey(second);
  assert.deepEqual(original, await layoutKey(first));

  // The second server reads nothing while a third joins and is then removed.
  const leaving = await joinAccount(world, first, third, "Third server");
  const devices = (await run(world, ["devices", first])).devices;
  assert.deepEqual(devices.map(device => device.id).sort(),
    [holder.serverEndpointID, joined.serverEndpointID, leaving.serverEndpointID].sort()
      .concat(devices.filter(device => device.kind === "client").map(device => device.id)).sort());
  assert.match((await command(world, ["devices", second]).failure()), /does not hold the account authority/);
  const removed = await run(world, ["remove-device", first, leaving.serverEndpointID]);
  assert.equal(removed.layoutKeyGeneration, original.generation + 1);

  assert.deepEqual(await run(world, ["pull-inbox", second]), { changed: true });
  const rotated = await layoutKey(first);
  assert.equal((await layoutKey(second)).generation, rotated.generation);
  assert.equal((await layoutKey(second)).key, rotated.key);
  assert.deepEqual(checkpoint(world, second), checkpoint(world, first));
  assert.deepEqual(await run(world, ["pull-inbox", second]), { changed: false });

  // The removed server gets neither the news nor the key.
  await command(world, ["pull-inbox", third]).failure();
  assert.equal((await layoutKey(third)).generation, original.generation);
});

test("sign-in returns to this computer's loopback callback and to no other address", async () => {
  const world = await setUp();
  const challenge = createHash("sha256").update("v".repeat(43)).digest("base64url");
  const status = async (redirectUri) => {
    const query = new URLSearchParams({
      redirect_uri: redirectUri, state: Buffer.alloc(32, 8).toString("base64url"),
      code_challenge: challenge, code_challenge_method: "S256",
    });
    return (await world.relay.dispatchFetch(origin + "/auth/login?" + query)).status;
  };
  const post = async (path, body) => (await world.relay.dispatchFetch(origin + path, {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
  })).status;
  for (const allowed of ["http://127.0.0.1:1024/callback", "http://127.0.0.1:49152/callback",
    "http://127.0.0.1:65535/callback"]) {
    assert.equal(await status(allowed), 200, allowed);
  }
  for (const refused of [
    "http://127.0.0.1:80/callback", "http://127.0.0.1:1023/callback", "http://127.0.0.1:65536/callback",
    "http://127.0.0.1:05000/callback", "http://127.0.0.1/callback", "https://127.0.0.1:5000/callback",
    "http://localhost:5000/callback", "http://127.0.0.2:5000/callback", "http://[::1]:5000/callback",
    "http://2130706433:5000/callback", "http://127.0.0.1.example.com:5000/callback",
    "http://user@127.0.0.1:5000/callback", "http://127.0.0.1:5000/callback/", "http://127.0.0.1:5000/other",
    "http://127.0.0.1:5000/callback?next=1", "http://127.0.0.1:5000/callback#part",
    "http://127.0.0.1:5000/callback\n", "http://example.com:5000/callback",
  ]) {
    assert.equal(await status(refused), 400, refused);
    assert.equal(await post("/v1/passkeys/register/options", {
      authorization: { redirectUri: refused, codeChallenge: challenge },
    }), 400, refused);
    assert.equal(await post("/v1/passkeys/session", {
      code: Buffer.alloc(32, 3).toString("base64url"), codeVerifier: "v".repeat(43), redirectUri: refused,
    }), 400, refused);
  }
  // PKCE stays required for a loopback address.
  assert.equal(await post("/v1/passkeys/register/options", {
    authorization: { redirectUri: "http://127.0.0.1:5000/callback" },
  }), 400);
});

// A first server with a second one joined to it, everything delivered.
async function pair(world) {
  const first = join(world.root, "first");
  const second = join(world.root, "second");
  const creating = command(world, ["create-account", first, "--relay", origin, "--name", "First server"]);
  await signIn(world, creating);
  await creating.result();
  const joined = await joinAccount(world, first, second, "Second server");
  await run(world, ["pull-inbox", second]);
  // Reading the authority's inbox is what retries; the second call finds the message read.
  await run(world, ["pull-inbox", first]);
  return { first, second, joined };
}

const database = (world) => world.relay.getD1Database("ACCOUNT_DB");
const pending = async (world, target) => (await (await database(world))
  .prepare("SELECT COUNT(*) AS count FROM pending_operations WHERE target_id = ?").bind(target).first("count"));

test("a change made while the relay cannot be reached is delivered later", {
  skip: !binary, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const { first, second } = await pair(world);
  world.enqueue = (response) => { response.writeHead(503).end("{}"); return false; };
  await joinAccount(world, first, join(world.root, "third"), "Third server");
  assert.notDeepEqual(checkpoint(world, second), checkpoint(world, first));
  assert.deepEqual(await run(world, ["pull-inbox", second]), { changed: false });
  delete world.enqueue;
  await run(world, ["pull-inbox", first]);
  assert.deepEqual(await run(world, ["pull-inbox", second]), { changed: true });
  assert.deepEqual(checkpoint(world, second), checkpoint(world, first));
});

test("a full inbox holds a change until it is drained", { skip: !binary, timeout: 240_000 }, async () => {
  const world = await setUp();
  const { first, second, joined } = await pair(world);
  const { accountID } = JSON.parse(await readFile(join(first, "account.json"), "utf8"));
  const own = (await run(world, ["status", first])).serverEndpointID;
  const db = await database(world);
  const insert = db.prepare("INSERT INTO pending_operations" +
    "(account_id, issuer_id, operation_id, target_id, expires_at, ciphertext) VALUES (?, ?, ?, ?, ?, ?)");
  await db.batch(Array.from({ length: 64 }, () => insert.bind(accountID, own,
    randomBytes(16).toString("base64url"), joined.serverEndpointID, Date.now() + 600_000, "AAAA")));
  await joinAccount(world, first, join(world.root, "third"), "Third server");
  assert.ok(world.requests.some(request => request.status === 429), "the inbox was full");
  assert.equal(await pending(world, joined.serverEndpointID), 64);
  // The second server reads everything in its inbox, none of which is a real message.
  await run(world, ["pull-inbox", second]);
  assert.equal(await pending(world, joined.serverEndpointID), 0);
  await run(world, ["pull-inbox", first]);
  assert.deepEqual(await run(world, ["pull-inbox", second]), { changed: true });
  assert.deepEqual(checkpoint(world, second), checkpoint(world, first));
});

test("stopping between approving and sending still delivers, without adding copies", {
  skip: !binary, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const { first, second, joined } = await pair(world);
  const third = join(world.root, "third");
  const joining = command(world, ["join-account", third, "--relay", origin, "--name", "Third server"]);
  await signIn(world, joining);
  const request = await joining.line();
  let approving;
  world.enqueue = (response) => { approving.kill(); response.destroy(); return false; };
  approving = command(world, ["approve", first, request.requestID], request.code + "\n");
  await Promise.all([approving.exited, joining.result()]);
  delete world.enqueue;
  assert.equal(await pending(world, joined.serverEndpointID), 0);
  // Even the record of what was about to be sent is not needed.
  await rm(join(first, "outbox.json"));
  await run(world, ["pull-inbox", first]);
  const queued = await pending(world, joined.serverEndpointID);
  assert.ok(queued > 0);
  await run(world, ["pull-inbox", first]);
  assert.equal(await pending(world, joined.serverEndpointID), queued, "a retry repeats its messages");
  assert.deepEqual(await run(world, ["pull-inbox", second]), { changed: true });
  assert.deepEqual(checkpoint(world, second), checkpoint(world, first));
});

for (const [point, reached] of [
  ["before the authority admitted it", (folder) => existsSync(join(folder, "server/prepared-server.json"))],
  ["after the authority admitted it", (folder) => existsSync(join(folder, "server/relay-access.sqlite3"))],
]) {
  test("a join stopped " + point + " finishes when run again", { skip: !binary, timeout: 240_000 }, async () => {
    const world = await setUp();
    const { first, joined } = await pair(world);
    const third = join(world.root, "third");
    const args = ["join-account", third, "--relay", origin, "--name", "Third server"];
    const joining = command(world, args);
    await signIn(world, joining);
    const request = await joining.line();
    let approving;
    let stopped = false;
    world.intercept = (_, response) => {
      if (!stopped && !reached(third)) return;
      stopped = true;
      joining.kill();
      approving.kill();
      response.destroy();
      return false;
    };
    approving = command(world, ["approve", first, request.requestID], request.code + "\n");
    await Promise.all([approving.exited, joining.exited]);
    delete world.intercept;
    assert.ok(stopped, "the join was never interrupted");

    const ready = await joinAccount(world, first, third, "Third server");
    assert.equal((await run(world, ["status", third])).state, "ready");
    const servers = (await run(world, ["devices", first])).devices.filter(device => device.kind !== "client");
    assert.equal(servers.filter(device => device.id === ready.serverEndpointID).length, 1);
    assert.equal(servers.length, 3, "an interrupted attempt left a server behind");
    assert.deepEqual(await layoutKey(third), await layoutKey(first));
    await run(world, ["pull-inbox", third]);
    assert.deepEqual(checkpoint(world, third), checkpoint(world, first));
    assert.notEqual(ready.serverEndpointID, joined.serverEndpointID);
  });
}

test("a join that cannot save the layout key does not count as joined", {
  skip: !binary, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const { first } = await pair(world);
  const third = join(world.root, "third");
  // A folder where the key file goes, so that saving it fails after the authority admitted it.
  await mkdir(join(third, "layout-key.json"), { recursive: true, mode: 0o700 });
  const joining = command(world, ["join-account", third, "--relay", origin, "--name", "Third server"]);
  await signIn(world, joining);
  const request = await joining.line();
  const approving = command(world, ["approve", first, request.requestID], request.code + "\n");
  await joining.failure();
  approving.kill();
  await approving.exited;
  assert.notEqual((await run(world, ["status", third])).state, "ready");

  await rm(join(third, "layout-key.json"), { recursive: true });
  await joinAccount(world, first, third, "Third server");
  assert.deepEqual(await layoutKey(third), await layoutKey(first));
});

test("a server joins with a sign-in handed to it, without a browser", {
  skip: !binary, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const { first } = await pair(world);
  const third = join(world.root, "third");
  const args = ["join-account", third, "--relay", origin, "--name", "Third server", "--session-stdin"];
  const { accountID } = JSON.parse(await readFile(join(first, "account.json"), "utf8"));

  const refused = command(world, args, JSON.stringify({ accountId: accountID, session: "not-a-session" }) + "\n");
  const said = await refused.failure();
  assert.match(said, /sign-in was not accepted/);
  assert.doesNotMatch(said, /not-a-session/);

  const joining = command(world, args, JSON.stringify(await signedIn(world, accountID)) + "\n");
  const request = await joining.line();
  const [joined] = await Promise.all([
    joining.result(), run(world, ["approve", first, request.requestID], request.code + "\n"),
  ]);
  assert.equal(joined.state, "ready");
  // Already joined, it answers at once and needs no sign-in.
  assert.equal((await run(world, args, "nothing of use\n")).serverEndpointID, joined.serverEndpointID);
});

test("a change the Mac app makes reaches the other servers", {
  skip: withoutSwift, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const { first, second } = await pair(world);
  const record = JSON.parse(await readFile(join(first, "account.json"), "utf8"));
  // The Mac app writes to the authority folder and tells nobody's server.
  await swift(world, "macAppChangesAnAccountAServerHolds", record.accountID, {
    MYTERM_MAC_CHANGE_DIRECTORY: record.authorityDirectory, MYTERM_MAC_CHANGE_ANCHOR: record.anchor,
    MYTERM_MAC_CHANGE_SEED: (await readFile(join(first, "founder-signing.key"))).toString("base64url"),
  });
  assert.deepEqual(await run(world, ["pull-inbox", second]), { changed: false });
  await run(world, ["pull-inbox", first]);
  assert.deepEqual(await run(world, ["pull-inbox", second]), { changed: true });
  assert.deepEqual(checkpoint(world, second), checkpoint(world, first));
});

test("a removal stopped before the layout key was replaced finishes by itself", {
  skip: !binary, timeout: 240_000,
}, async () => {
  const world = await setUp();
  const { first, second } = await pair(world);
  const third = join(world.root, "third");
  const leaving = await joinAccount(world, first, third, "Third server");
  await run(world, ["pull-inbox", second]);
  await run(world, ["pull-inbox", first]);
  const original = await layoutKey(first);

  let removing;
  let stopped = false;
  // The authority has removed the device by the time this is sent; the key comes after.
  world.intercept = (request, response) => {
    if (!request.url.endsWith("/actions/canonical-route-removals")) return;
    stopped = true;
    removing.kill();
    response.destroy();
    return false;
  };
  removing = command(world, ["remove-device", first, leaving.serverEndpointID]);
  await removing.exited;
  delete world.intercept;
  assert.ok(stopped, "the removal was never interrupted");
  assert.deepEqual(await layoutKey(first), original);

  await run(world, ["pull-inbox", first]);
  const rotated = await layoutKey(first);
  assert.equal(rotated.generation, original.generation + 1);
  await run(world, ["pull-inbox", second]);
  assert.deepEqual(await layoutKey(second).then(key => key.key), rotated.key);
  assert.deepEqual(checkpoint(world, second), checkpoint(world, first));
  assert.ok((await run(world, ["devices", first])).devices.every(device => device.id !== leaving.serverEndpointID));
});

test("a message that expires unread is sent again", { skip: !binary, timeout: 240_000 }, async () => {
  const world = await setUp();
  const { first, second, joined } = await pair(world);
  await joinAccount(world, first, join(world.root, "third"), "Third server");
  const db = await database(world);
  const identifiers = async () => (await db.prepare(
    "SELECT operation_id FROM pending_operations WHERE target_id = ?").bind(joined.serverEndpointID).all())
    .results.map(row => row.operation_id);
  const sent = await identifiers();
  assert.ok(sent.length > 0);

  // Both ends of an expiry: the relay drops the message, and the sender's record of it is out of time.
  await db.prepare("DELETE FROM pending_operations WHERE target_id = ?").bind(joined.serverEndpointID).run();
  const outboxFile = join(first, "outbox.json");
  const outbox = JSON.parse(await readFile(outboxFile, "utf8"));
  for (const message of outbox.targets[joined.serverEndpointID].sent) message.expiresAt = Date.now();
  await writeFile(outboxFile, JSON.stringify(outbox));

  await run(world, ["pull-inbox", first]);
  const resent = await identifiers();
  assert.ok(resent.length > 0);
  assert.ok(resent.every(id => !sent.includes(id)), "the expired message was repeated");
  assert.deepEqual(await run(world, ["pull-inbox", second]), { changed: true });
  assert.deepEqual(checkpoint(world, second), checkpoint(world, first));
});
