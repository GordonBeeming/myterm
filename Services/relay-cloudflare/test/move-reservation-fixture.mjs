import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, randomBytes, randomUUID, sign } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";
import { Endpoint } from "./endpoint-fixture.mjs";
import { migrate } from "./migrations.mjs";
import { VirtualAuthenticator } from "./virtual-authenticator.mjs";

export const origin = "https://relay.example";
export const sourceOrigin = "https://source.example";
export const requiredFeatures = ["opaque-account-state-v1", "pending-operation-inbox-v1"];
export const hash = (bytes) => createHash("sha256").update(bytes).digest("hex");
export const transcript = (purpose, bytes) => Buffer.concat([Buffer.from("myterm-account-v1:" + purpose + "\0"), bytes]);
export function signed(purpose, body, issuer) {
  const bytes = Buffer.from(JSON.stringify(body));
  return {
    statement: bytes.toString("base64url"),
    signature: sign(null, transcript(purpose, bytes), issuer.keys.privateKey).toString("base64url"),
  };
}
export async function fixture(t) {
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
export function request(relay, path, body, session) {
  return relay.dispatchFetch(origin + path, body === undefined ? {} : {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(session ? { Authorization: "Bearer " + session } : {}) },
    body: JSON.stringify(body),
  });
}
export async function register(relay) {
  const response = await request(relay, "/v1/passkeys/register/options", {});
  assert.equal(response.status, 200);
  const { publicKey } = await response.json();
  const result = await request(relay, "/v1/passkeys/register/finish", {
    challenge: publicKey.challenge, credential: new VirtualAuthenticator().register(publicKey, origin),
  });
  assert.equal(result.status, 201);
  return result.json();
}
export async function input(t) {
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
