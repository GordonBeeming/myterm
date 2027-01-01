import assert from "node:assert/strict";
import { createHash, randomBytes, sign } from "node:crypto";
import { readFile } from "node:fs/promises";
import { nextWebSocketEvent } from "./endpoint-fixture.mjs";
import { VirtualAuthenticator } from "./virtual-authenticator.mjs";
import { after } from "node:test";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

export const origin = "https://myterm-relay-beta.gordonbeeming.dev";
export const bindings = {
  RELAY_CHANNEL: "beta",
  RELAY_ORIGIN: origin,
  RELAY_RP_ID: "myterm-relay-beta.gordonbeeming.dev",
  RELAY_REGISTRATION: "public",
  RELAY_REVISION: "0123456789012345678901234567890123456789",
  RELAY_OPERATOR_BOOTSTRAP: "fixture-only",
  RELAY_REGISTRATION_RATE_KEY: Buffer.alloc(32, 8).toString("base64url"),
};
export const localManifest = JSON.parse(await readFile(new URL("../wrangler.jsonc", import.meta.url), "utf8"));
export const passkeyRateLimits = Object.fromEntries(localManifest.ratelimits.map(({ name, ...binding }) => [name, binding]));
export const [cleanupCron] = localManifest.triggers.crons;
assert.ok(cleanupCron);
export const fixtures = [];
after(async () => Promise.all(fixtures.map((fixture) => fixture.dispose())));
export function fixture(overrides = {}, ratelimits = passkeyRateLimits, options = {}) {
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
export function inboxFixture(gate, overrides) {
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
export const post = (relay, route, body, extraHeaders = {}) => relay.dispatchFetch(origin + route, {
  method: "POST",
  headers: { "content-type": "application/json", ...extraHeaders },
  body: JSON.stringify(body),
});
export async function registerUser(relay, bootstrap) {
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
export function signedAccountStatement(signer, purpose, value) {
  const bytes = Buffer.from(typeof value === "string" ? value : JSON.stringify(value));
  const message = Buffer.concat([Buffer.from(`myterm-account-v1:${purpose}\0`), bytes]);
  return {
    receipt: { statement: bytes.toString("base64url"), signature: sign(null, message, signer.keys.privateKey).toString("base64url") },
    digest: createHash("sha256").update(message).digest("hex"),
  };
}
export const routingAuthorityBinary = process.env.MYTERM_RELAY_ROUTING_AUTHORITY_BINARY;
export async function exchangeEncrypted(source, recipient, sourceId, destinationId, key, alternateKey, message) {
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
export async function measuredFrame(source, recipient, frame, ciphertext) {
  const arriving = nextWebSocketEvent(recipient, "message");
  source.send(frame);
  const received = Buffer.from((await arriving).data);
  assert.deepEqual(received.subarray(48), ciphertext);
  recipient.send(JSON.stringify({ ack: received.subarray(32, 48).toString("base64url") }));
}
