import { execFileSync } from "node:child_process";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createServer as createPlainServer } from "node:http";
import { createServer } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createHash } from "node:crypto";
import { migrate } from "./migrations.mjs";
import { VirtualAuthenticator } from "./virtual-authenticator.mjs";
import { after } from "node:test";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

export const host = "myterm-relay-beta.gordonbeeming.dev";
export const origin = "https://" + host;
export const manifest = JSON.parse(await readFile(new URL("../wrangler.jsonc", import.meta.url), "utf8"));
export const cleanups = [];
after(async () => { for (const cleanup of cleanups.reverse()) await cleanup(); });
export async function setUp() {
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
// A relay account with nothing in it yet, as registering in the app leaves one.
export async function register(world) {
  const post = async (path, body) => (await world.relay.dispatchFetch(origin + "/v1/passkeys/register" + path, {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
  })).json();
  const { publicKey } = await post("/options", {});
  return post("/finish", {
    challenge: publicKey.challenge, credential: world.authenticator.register(publicKey, origin),
  });
}
