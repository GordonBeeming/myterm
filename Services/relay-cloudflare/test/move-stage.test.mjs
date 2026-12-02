import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, createPrivateKey, randomBytes, sign, verify } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";
import { Aes256Gcm, CipherSuite, DhkemP256HkdfSha256, HkdfSha256 } from "@hpke/core";
import { action, connect, Endpoint, nextWebSocketEvent } from "./endpoint-fixture.mjs";
import { migrate } from "./migrations.mjs";
import { VirtualAuthenticator } from "./virtual-authenticator.mjs";

const sourceOrigin = "https://source.example";
const destinationOrigin = "https://destination.example";
const longDestinationOrigin = "https://" + ["a".repeat(63), "b".repeat(63), "c".repeat(63), "d".repeat(53), "example"].join(".");
const token = (bytes) => randomBytes(bytes).toString("base64url");
const hash = (bytes) => createHash("sha256").update(bytes).digest("hex");
const message = (purpose, bytes) => Buffer.concat([Buffer.from("myterm-account-v1:" + purpose + "\0"), bytes]);
const digest = (purpose, envelope) => hash(message(purpose, Buffer.from(envelope.statement, "base64url")));
const unpack = (envelope) => JSON.parse(Buffer.from(envelope.statement, "base64url"));
const moveSuite = new CipherSuite({ aead: new Aes256Gcm(), kem: new DhkemP256HkdfSha256(), kdf: new HkdfSha256() });

function signed(purpose, fields, signer) {
  const bytes = Buffer.from(JSON.stringify(fields));
  return { statement: bytes.toString("base64url"),
    signature: sign(null, message(purpose, bytes), signer.keys.privateKey).toString("base64url") };
}

async function start(t, origin, outboundService, bindings = {}) {
  const manifest = JSON.parse(await readFile("wrangler.jsonc", "utf8"));
  const relay = new Miniflare(convertV4MiniflareOptions({
    modules: [
      { type: "ESModule", path: "test/move-stage-worker.js", contents: `
        import worker, { AccountRouter as Router } from "../dist/index.js";
        export class AccountRouter extends Router {
          constructor(ctx, env) {
            super(ctx, env);
            this.fixtureStorage = ctx.storage;
          }
          forgetForwarding() {
            this.fixtureStorage.kv.delete("source-move-forwarding-v1");
            this.fixtureStorage.kv.delete("source-recovery-retirement-v1");
            for (const row of this.fixtureStorage.kv.get("fixture-connect-tickets") ?? []) {
              this.fixtureStorage.sql.exec("INSERT OR REPLACE INTO connect_tickets VALUES (?, ?, ?)",
                row.token_hash, row.endpoint_id, row.expires_at);
            }
          }
          snapshotConnectTickets() {
            this.fixtureStorage.kv.put("fixture-connect-tickets", this.fixtureStorage.sql.exec(
              "SELECT token_hash, endpoint_id, expires_at FROM connect_tickets").toArray());
          }
        }
        export default { async fetch(request, env, ctx) {
          const url = new URL(request.url);
          if (url.pathname === "/fixture/snapshot-connect-tickets") {
            await env.ACCOUNT_ROUTER.getByName(url.searchParams.get("account")).snapshotConnectTickets();
            return new Response(null, { status: 204 });
          }
          if (url.pathname === "/fixture/forget-forwarding") {
            await env.ACCOUNT_ROUTER.getByName(url.searchParams.get("account")).forgetForwarding();
            return new Response(null, { status: 204 });
          }
          return worker.fetch(request, env, ctx);
        } };` },
      { type: "ESModule", path: "dist/index.js" },
    ],
    compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
    d1Databases: { ACCOUNT_DB: "move-stage" }, r2Buckets: { SECURITY_CONTROL: "move-stage" },
    durableObjects: { ACCOUNT_ROUTER: { className: "AccountRouter", useSQLite: true } },
    ratelimits: Object.fromEntries(manifest.ratelimits.map(({ name, ...binding }) => [name, binding])),
    bindings: {
      RELAY_CHANNEL: "self-hosted", RELAY_ORIGIN: origin, RELAY_RP_ID: new URL(origin).hostname,
      RELAY_REGISTRATION: "public", RELAY_REVISION: "0".repeat(40), RELAY_REGISTRATION_RATE_KEY: token(32),
      ...bindings,
    },
    outboundService,
  }));
  t.after(() => relay.dispose());
  await migrate(relay);
  return relay;
}

function post(relay, path, body, session, origin = destinationOrigin) {
  return relay.dispatchFetch(origin + path, {
    method: "POST", headers: { "Content-Type": "application/json",
      ...(session ? { Authorization: "Bearer " + session } : {}) }, body: JSON.stringify(body),
  });
}

async function register(relay, origin = destinationOrigin) {
  const authenticator = new VirtualAuthenticator();
  const options = await post(relay, "/v1/passkeys/register/options", {}, undefined, origin);
  assert.equal(options.status, 200);
  const { publicKey } = await options.json();
  const result = await post(relay, "/v1/passkeys/register/finish", {
    challenge: publicKey.challenge, credential: authenticator.register(publicKey, origin),
  }, undefined, origin);
  assert.equal(result.status, 201);
  return { ...await result.json(), authenticator };
}

async function cryptoKitSender(t) {
  if (process.env.MYTERM_RELAY_MOVE_CRYPTOKIT !== "1") return undefined;
  const directory = await mkdtemp(join(tmpdir(), "myterm-move-hpke-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const executable = join(directory, "move-hpke-sender");
  execFileSync("swiftc", [fileURLToPath(new URL("./move-hpke-sender.swift", import.meta.url)), "-o", executable],
    { timeout: 75_000 });
  return executable;
}

async function sealSection(key, scope, section, contents, swift, purpose = "relay-move-section") {
  const context = Object.fromEntries(Object.entries({ ...scope, section }).sort(([a], [b]) => a < b ? -1 : 1));
  const aad = message(purpose + "-aad", Buffer.from(JSON.stringify(context)));
  const info = message(purpose + "-hpke", Buffer.alloc(0));
  const plaintext = Buffer.from(JSON.stringify(contents));
  const recipientKey = Buffer.from(key, "base64url");
  let encapsulation;
  let ciphertext;
  if (swift) {
    const encoded = Object.fromEntries(Object.entries({ recipientKey, info, associatedData: aad, plaintext })
      .map(([field, bytes]) => [field, bytes.toString("base64")]));
    const sealed = JSON.parse(execFileSync(swift, [], { input: JSON.stringify(encoded), timeout: 15_000 }));
    encapsulation = Buffer.from(sealed.encapsulation, "base64");
    ciphertext = Buffer.from(sealed.ciphertext, "base64");
  } else {
    const recipientPublicKey = await moveSuite.kem.deserializePublicKey(recipientKey);
    const sender = await moveSuite.createSenderContext({ recipientPublicKey, info });
    encapsulation = Buffer.from(sender.enc);
    ciphertext = Buffer.from(await sender.seal(plaintext, aad));
  }
  const length = Buffer.alloc(4);
  length.writeUInt32BE(ciphertext.length);
  return Buffer.concat([Buffer.from([1]), encapsulation, length, ciphertext]);
}

async function directoryPublication(account, founder, ordering, registrations, membershipHead, membershipSequence) {
  const epoch = 1;
  const header = { account, authorEndpointId: founder.id, epoch, membershipHead, membershipSequence };
  const key = randomBytes(32);
  const aes = await crypto.subtle.importKey("raw", key, "AES-GCM", false, ["encrypt"]);
  const nonce = randomBytes(12);
  const data = await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce,
    additionalData: message("directory-content", Buffer.from(JSON.stringify(header))) }, aes, Buffer.from("fixture directory"));
  const ciphertext = Buffer.concat([nonce, Buffer.from(data)]);
  const author = registrations.find(registration => registration.endpointId === founder.id);
  const envelopes = [];
  for (const { endpointId, pair } of registrations) {
    const context = message("directory-envelope", Buffer.from(JSON.stringify({ ciphertextDigest: hash(ciphertext), endpointId, header })));
    const sender = await moveSuite.createSenderContext({ recipientPublicKey: pair.publicKey, senderKey: author.pair, info: context });
    envelopes.push({ ciphertext: Buffer.from(await sender.seal(key, context)).toString("base64"),
      encapsulatedKey: Buffer.from(sender.enc).toString("base64"), endpointId });
  }
  const snapshot = Buffer.from(JSON.stringify({ ciphertext: ciphertext.toString("base64"), envelopes, header }));
  const recipients = registrations.map(({ agreementKey, endpointId }) => ({ agreementKey, endpointId }));
  const recipientsDigest = hash(message("directory-recipients", Buffer.from(JSON.stringify(recipients))));
  const proposal = { account, actor: founder.publicKey, expectedEpoch: 0, membershipHead, membershipSequence,
    recipientsDigest, snapshotDigest: hash(snapshot) };
  const receipt = signed("directory-epoch-receipt", { epoch, proposal }, ordering);
  const published = Buffer.from(JSON.stringify({ receipt: { signature: receipt.signature, statement: receipt.statement },
    snapshot: snapshot.toString("base64") })).toString("base64url");
  return { record: { ciphertext: published, epoch }, digest: digest("directory-epoch-receipt", receipt) };
}

async function moveRecoveredAccount({ source, destination, owner, account, founder, ordering, genesis, location,
  inboxGeneration, membershipHead, membershipSequence, contents, directoryDigest, advertiseGeneration }) {
  // These relays reverse roles. Reserve a distinct empty account on the earlier origin.
  const newOwner = await register(destination, sourceOrigin);
  const newAccountId = newOwner.accountId;
  const target = (path, body) => post(destination, "/v1/accounts/" + newAccountId + "/" + path, body, newOwner.session, sourceOrigin);
  const reservation = await target("move-reservation", { expiresAt: Date.now() + 120_000, genesis,
    requestNonce: token(32), sourceLocation: location, requiredFeatures: ["opaque-account-state-v1", "pending-operation-inbox-v1"] });
  assert.equal(reservation.status, 201);
  const ticket = await reservation.json();
  const { destinationAccountId, destinationOrigin: targetOrigin, previous, requestId, transferKey } = unpack(ticket);
  const ticketDigest = digest("relay-move-ticket", ticket);
  assert.equal(targetOrigin, sourceOrigin);
  const moving = (purpose, body) => post(source, "/v1/accounts/" + owner.accountId + "/move-source/" + purpose, body, owner.session);
  const reply = await moving("options", { previous, requestId, ticketDigest });
  assert.equal(reply.status, 200, await reply.clone().text());
  const { expiresAt, publicKey } = await reply.json();
  const { challenge } = publicKey;
  const sourceAccountId = owner.accountId;
  const grant = signed("relay-move-export", { account, challenge, expiresAt, issuerEndpointId: founder.id,
    previous, requestId, sourceAccountId, sourceOrigin: destinationOrigin, ticketDigest }, founder);
  const auth = { account, challenge, expiresAt, grantDigest: digest("relay-move-export", grant),
    inboxGeneration, issuerEndpointId: founder.id, issuerKey: founder.publicKey, membershipHead, membershipSequence,
    previous, requestId, sourceAccountId, sourceOrigin: destinationOrigin, ticketDigest };
  const { inboxGeneration: _, ...missingGeneration } = auth;
  const submission = { credential: {}, genesis, grant, location, ticket };
  assert.equal((await moving("finish", { ...submission,
    authorization: signed("relay-move-source-authorization", missingGeneration, ordering) })).status, 401);
  const authorization = signed("relay-move-source-authorization", auth, ordering);
  advertiseGeneration(false);
  const incompatible = await moving("finish", { ...submission, authorization,
    credential: owner.authenticator.authenticate(publicKey, destinationOrigin) });
  assert.equal(incompatible.status, 401);
  const sourceDb = await source.getD1Database("ACCOUNT_DB");
  assert.equal(await sourceDb.prepare("SELECT account_id FROM source_move_fences WHERE account_id = ?")
    .bind(sourceAccountId).first(), null);
  advertiseGeneration(true);
  const finished = await moving("finish", { ...submission, authorization,
    credential: owner.authenticator.authenticate(publicKey, destinationOrigin) });
  assert.equal(finished.status, 201, await finished.clone().text());
  const { receipt: fence } = await finished.json();
  const fenceDigest = digest("relay-move-source-fence", fence);
  const authorizationDigest = digest("relay-move-source-authorization", authorization);
  const binding = { account, authorizationDigest, destinationAccountId, destinationOrigin: targetOrigin, fenceDigest,
    previous, requestId, sourceAccountId, sourceOrigin: destinationOrigin, ticketDigest };
  const sections = [];
  const chunks = [];
  const encrypted = [];
  const plaintext = [];
  for (const kind of Object.keys(contents).sort()) {
    const record = contents[kind];
    const frame = await sealSection(transferKey, binding, kind, record);
    const firstChunk = chunks.length;
    for (let offset = 0; offset < frame.length; offset += 48 * 1024) {
      const bytes = frame.subarray(offset, offset + 48 * 1024);
      encrypted.push(bytes);
      chunks.push({ digest: hash(bytes), size: bytes.length });
    }
    sections.push({ checkpoint: membershipHead,
      digest: hash(message("relay-move-source-section", Buffer.from(JSON.stringify(chunks.slice(firstChunk))))),
      firstChunk, kind, lastChunk: chunks.length - 1, records: kind === "currentState" ? 1 : record.records.length });
    plaintext.push({ kind, plaintextDigest: hash(JSON.stringify(record)) });
  }
  const sourceAction = (purpose, input) => action(source, destinationOrigin, sourceAccountId, account, founder, purpose, input);
  const signedManifest = await sourceAction("move-source-manifest", { requestId, ticketDigest, chunks, sections });
  assert.equal(signedManifest.status, 200, await signedManifest.clone().text());
  const manifest = await signedManifest.json();
  const stage = (purpose, body) => target("move-stage/" + purpose, body);
  const started = await stage("manifest", { authorization, fence, genesis, location, manifest });
  assert.equal(started.status, 201, await started.clone().text());
  for (const [index, bytes] of encrypted.entries()) {
    assert.equal((await stage("chunk", { index, ticketDigest, bytes: bytes.toString("base64url") })).status, 201);
  }
  const ready = await stage("prepare", { ticketDigest });
  assert.equal(ready.status, 201, await ready.clone().text());
  const prepared = await ready.json();
  const snapshotDigest = hash(message("relay-move-installation-sections", Buffer.from(JSON.stringify(plaintext))));
  const newLocation = signed("relay-location", { account, previous, relayAccountId: newAccountId, relayOrigin: sourceOrigin, sequence: 2 }, ordering);
  const commitBody = { account, directoryReceiptDigest: directoryDigest, fenceDigest, inboxGeneration,
    location: { signature: newLocation.signature, statement: newLocation.statement }, manifestDigest: digest("relay-move-source-manifest", manifest),
    membershipHead, membershipSequence, preparedDigest: digest("relay-move-prepared", prepared), previous, requestId, snapshotDigest, ticketDigest };
  const { inboxGeneration: _removed, ...badCommit } = commitBody;
  assert.equal((await stage("commit", { commit: signed("relay-move-commit", badCommit, ordering), sourceLocation: location })).status, 401);
  const commit = signed("relay-move-commit", commitBody, ordering);
  assert.equal((await stage("commit", { commit, sourceLocation: location })).status, 201);
  const commitDigest = digest("relay-move-commit", commit);
  const installation = await (await stage("install-options", { commitDigest })).json();
  const proof = signed("relay-move-installation", { account, challenge: installation.challenge, commitDigest, destinationAccountId,
    destinationOrigin: targetOrigin, expiresAt: installation.expiresAt, membershipHead, membershipSequence, sections: plaintext }, ordering);
  assert.equal((await stage("install", { proof })).status, 201);
  const options = await (await stage("activate-options", { commitDigest })).json();
  assert.equal(options.inboxGeneration, inboxGeneration);
  const activation = signed("relay-move-activation", { account, challenge: options.challenge, commitDigest, destinationAccountId,
    destinationOrigin: targetOrigin, directoryReceiptDigest: directoryDigest, expiresAt: options.expiresAt,
    inboxGeneration, locationDigest: options.locationDigest, membershipHead, membershipSequence, snapshotDigest }, ordering);
  const mounted = await stage("activate", { proof: activation });
  assert.equal(mounted.status, 200, await mounted.clone().text());
  const { activationReceipt } = await mounted.json();
  assert.equal(unpack(activationReceipt).inboxGeneration, inboxGeneration);
  const forwarded = await sourceAction("move-forwarding-write", { ticket, sourceLocation: location, prepared, commit, activation, activationReceipt });
  assert.equal(forwarded.status, 201, await forwarded.clone().text());
}

async function preparedDestination(t, invalidDirectory = false, sourceBindings = {}, substitutedRelaySection, recoveryActor,
  configuredDestinationOrigin = destinationOrigin) {
  const swift = await cryptoKitSender(t);
  const destinationOrigin = configuredDestinationOrigin;
  let destination;
  const source = await start(t, sourceOrigin, request => {
    assert.equal(request.url, destinationOrigin + "/v1/move-identity");
    return destination.dispatchFetch(request.url);
  }, sourceBindings);
  const sourceSigner = new Endpoint();
  const sourceControl = await source.getR2Bucket("SECURITY_CONTROL");
  await sourceControl.put("relay-move/deployment-signing/v1/" + hash(sourceOrigin),
    sourceSigner.keys.privateKey.export({ type: "pkcs8", format: "der" }), {
      customMetadata: { publicKey: sourceSigner.publicKey },
    });
  let redirect = false;
  let advertisesInboxGeneration = true;
  destination = await start(t, destinationOrigin, request => {
    assert.ok(!recoveryActor || !redirect, "recovery must proceed without contacting the source");
    assert.ok([sourceOrigin + "/v1/move-identity", sourceOrigin + "/v1/capabilities"].includes(request.url));
    assert.equal(request.headers.get("authorization"), null);
    if (!advertisesInboxGeneration && request.url === sourceOrigin + "/v1/capabilities") {
      return Response.json({ protocol: 1, features: [] });
    }
    return redirect ? Response.redirect("https://untrusted.example/v1/move-identity") : source.dispatchFetch(request.url);
  }, recoveryActor ? { RELAY_WRITE_LEASES_READY: "1" } : {});
  const owner = await register(destination, destinationOrigin);
  const outsider = await register(destination, destinationOrigin);
  const sourceOwner = await register(source, sourceOrigin);
  const founder = new Endpoint();
  const ordering = new Endpoint();
  const genesis = signed("genesis", { authority: ordering.publicKey, firstClient: founder.publicKey, nonce: token(32) }, founder);
  const account = digest("genesis", genesis);
  const sourceAccountId = sourceOwner.accountId;
  const location = signed("relay-location", {
    account, previous: account, relayAccountId: sourceAccountId, relayOrigin: sourceOrigin, sequence: 0,
  }, ordering);
  const fromSource = (endpoint, purpose, fields = {}, session) =>
    action(source, sourceOrigin, sourceAccountId, account, endpoint, purpose, fields, session);
  assert.equal((await fromSource(founder, "genesis", { anchor: account, signingKey: founder.publicKey }, sourceOwner.session)).status, 201);
  const server = new Endpoint();
  assert.equal((await fromSource(founder, "admit", {
    targetEndpointId: server.id, signingKey: server.publicKey, kind: "server", relayEnabled: true,
  })).status, 201);
  const revokedClient = new Endpoint();
  assert.equal((await fromSource(founder, "admit", {
    targetEndpointId: revokedClient.id, signingKey: revokedClient.publicKey, kind: "client", relayEnabled: true,
  })).status, 201);
  assert.equal((await fromSource(founder, "revoke", { targetEndpointId: revokedClient.id })).status, 200);
  const stateCiphertext = token(37 * 1024);
  assert.equal((await fromSource(founder, "state-write", { expectedRevision: 0, ciphertext: stateCiphertext })).status, 200);
  const pendingRecords = [];
  for (let index = 0; index < 2; index++) {
    const record = { ciphertext: token(32), expiresAt: Date.now() + 180_000, issuerEndpointId: founder.id,
      operationId: token(16), targetEndpointId: server.id };
    const { issuerEndpointId: _, ...enqueue } = record;
    assert.equal((await fromSource(founder, "inbox-enqueue", enqueue)).status, 201);
    pendingRecords.push(record);
  }
  pendingRecords.sort((a, b) => a.operationId < b.operationId ? -1 : 1);
  const { ciphertext: _, ...committedAcknowledgement } = pendingRecords[0];
  await sourceControl.put(`pending-operations/acknowledged/v1/${sourceAccountId}/${founder.id}/${committedAcknowledgement.operationId}`, "", {
    customMetadata: { expiresAt: String(committedAcknowledgement.expiresAt),
      targetEndpointId: committedAcknowledgement.targetEndpointId },
  });
  if (sourceBindings.RELAY_WRITE_LEASES_READY === "1") {
    const locationDigest = digest("relay-location", location);
    const adoption = signed("relay-write-lease-adoption-request", {
      account, challenge: token(32), expiresAt: Date.now() + 45_000, leaseProtocol: 1,
      locationDigest, locationSequence: 0, relayAccountId: sourceAccountId, relayOrigin: sourceOrigin,
    }, ordering);
    assert.equal((await fromSource(founder, "write-lease-adopt", { genesis, location, proof: adoption })).status, 200);
  }
  const destinationAccountId = owner.accountId;
  const base = "/v1/accounts/" + destinationAccountId;
  const staged = (purpose, body, session = owner.session) =>
    post(destination, base + "/move-stage/" + purpose, body, session, destinationOrigin);
  const expiresAt = Date.now() + (recoveryActor ? 120_000 : 45_000);
  const reservationBody = {
    expiresAt, genesis, requestNonce: token(32), sourceLocation: location,
    requiredFeatures: ["opaque-account-state-v1", "pending-operation-inbox-v1"],
  };
  const reserve = (body = reservationBody) => post(destination, base + "/move-reservation", body, owner.session, destinationOrigin);
  const reservation = await reserve();
  assert.equal(reservation.status, 201);
  const ticket = await reservation.json();
  if (!recoveryActor) {
    const disabled = await staged("recovery-manifest", {});
    assert.equal(disabled.status, 409);
    assert.equal((await disabled.json()).error, "move_recovery_unavailable");
  }
  const { previous, requestId, requiredFeatures, transferKey } = unpack(ticket);
  const ticketDigest = digest("relay-move-ticket", ticket);
  const membership = [genesis];
  let membershipHead = account;
  function appendMembership(change) {
    const event = signed("membership-event", { account, change, previous: membershipHead, sequence: membership.length }, ordering);
    membership.push(event);
    membershipHead = digest("membership-event", event);
  }
  const credentialId = hash("fixture enrollment");
  const issuedAt = Math.floor(Date.now() / 1000);
  appendMembership({ kind: "issue", value: { account, creator: founder.publicKey, expiresAt: issuedAt + 300,
    holder: outsider.authenticator.keys.publicKey.export({ format: "jwk" }).x, id: credentialId, issuedAt, mode: "reusable" } });
  appendMembership({ kind: "admit", value: { enrollmentDigest: hash("fixture admitted server"),
    request: { account, credential: credentialId, name: "Fixture server", relayAccess: true, server: server.publicKey } } });
  const registrations = [];
  for (const endpoint of [founder, server].sort((a, b) => a.id < b.id ? -1 : 1)) {
    const pair = await moveSuite.kem.generateKeyPair();
    const agreementKey = Buffer.from(await moveSuite.kem.serializePublicKey(pair.publicKey)).toString("base64url");
    registrations.push({ agreementKey, endpointId: endpoint.id, pair });
    appendMembership({ kind: "register-directory-key", value: { agreementKey, endpoint: endpoint.publicKey } });
  }
  const membershipSequence = membership.length - 1;
  const checkpointPage = signed("relay-routing-removal-page", {
    account, after: { digest: account, sequence: 0 }, locationDigest: previous, locationSequence: 0,
    removals: [], through: { digest: membershipHead, sequence: membershipSequence },
  }, ordering);
  assert.equal((await fromSource(founder, "canonical-route-removals", { genesis, location, page: checkpointPage })).status, 200);
  const fields = ["currentState", "directory", "enrollmentAllocations", "inboxAcknowledgements", "membership",
    "pendingOperations", "relayConfiguration", "routingProjection"];
  const directory = await directoryPublication(account, founder, ordering, registrations, membershipHead, membershipSequence);
  const contents = {
    currentState: { record: { ciphertext: stateCiphertext, revision: 1 }, version: 1 },
    directory: { records: [invalidDirectory ? { ...directory.record, ciphertext: token(40) } : directory.record], version: 1 },
    enrollmentAllocations: { records: [{ allocatedTo: null, credentialId, issueSequence: 1, revoked: false }], version: 1 },
    inboxAcknowledgements: { records: [committedAcknowledgement], version: 1 },
    membership: { records: membership.map(({ signature, statement }) => ({ signature, statement })), version: 1 },
    pendingOperations: { records: pendingRecords, version: 1 },
    relayConfiguration: { records: [{ requiredFeatures }], version: 1 },
    routingProjection: { checkpoint: { locationDigest: previous, locationSequence: 0, membershipDigest: membershipHead,
      membershipSequence }, records: [[founder, "client", true], [server, "server", true], [revokedClient, "client", false]]
      .sort(([a], [b]) => a.id < b.id ? -1 : 1)
      .map(([endpoint, kind, relayEnabled]) => ({ endpointId: endpoint.id, kind, relayEnabled, revision: 0, signingKey: endpoint.publicKey })),
    tombstones: [], version: 1 },
  };
  if (recoveryActor) {
    redirect = true;
    const member = recoveryActor !== "outsider";
    const hasCurrentState = recoveryActor === "member" || recoveryActor === "member-forwarded" || recoveryActor === "outsider";
    const actor = member ? founder : new Endpoint();
    const recoveryFields = ["directory", "enrollmentAllocations", "membership", "relayConfiguration"];
    const omittedSections = ["inboxAcknowledgements", "pendingOperations", "routingProjection"];
    if (hasCurrentState) recoveryFields.unshift("currentState");
    else omittedSections.unshift("currentState");
    const artifacts = recoveryFields.map(kind => {
      const bytes = Buffer.from(JSON.stringify(contents[kind]));
      return { byteCount: bytes.length, digest: hash(bytes), formatVersion: 1, kind,
        provenanceDigest: kind === "directory" ? directory.digest : membershipHead };
    });
    const manifest = { account, artifacts, membershipCheckpoint: { digest: membershipHead, sequence: membershipSequence },
      omittedSections, ticketDigest };
    const manifestDigest = hash(message("relay-move-recovery-manifest", Buffer.from(JSON.stringify(manifest))));
    const now = Date.now();
    const deadline = now - 66_000;
    const sourceScope = { locationDigest: previous, locationSequence: 0, relayAccountId: sourceAccountId,
      relayOrigin: sourceOrigin, requestId: hash("earlier recovery intent") };
    const stop = signed("relay-write-lease-stop", { account, deadline, ...sourceScope, stoppedAt: now - 600_000,
      ticketDigest: hash("earlier reservation") }, ordering);
    const fence = signed("relay-write-fence", { account, deadline, fencedAt: now - 5_000, ...sourceScope,
      stopDigest: digest("relay-write-lease-stop", stop), ticketDigest }, ordering);
    const fenceDigest = digest("relay-write-fence", fence);
    const consent = signed("relay-move-recovery-consent", { acceptsPossibleLossOfNewerUpdates: true, account,
      actor: actor.publicKey, fenceDigest, manifestDigest, membershipHead, membershipSequence, ticketDigest }, actor);
    const binding = { consentDigest: digest("relay-move-recovery-consent", consent), fenceDigest, manifestDigest, ticketDigest };
    const ciphertexts = [];
    for (const kind of recoveryFields) {
      const frame = await sealSection(transferKey, binding, kind, contents[kind], swift, "relay-move-recovery-section");
      for (let start = 0; start < frame.length; start += 48 * 1024) ciphertexts.push(frame.subarray(start, start + 48 * 1024));
    }
    const chunks = ciphertexts.map(bytes => ({ digest: hash(bytes), size: bytes.length }));
    const body = { chunks, consent, fence, genesis, location, manifest, stop };
    assert.equal((await staged("recovery-manifest", body, outsider.session)).status, 403);
    const badPlan = chunks.map((chunk, index) => index === 0 ? { ...chunk, size: chunk.size - 1 } : chunk);
    assert.equal((await staged("recovery-manifest", { ...body, chunks: badPlan })).status, 400);
    const accepted = await staged("recovery-manifest", body);
    assert.equal(accepted.status, 201, await accepted.clone().text());
    assert.deepEqual(await accepted.json(), { manifestDigest });
    assert.equal((await staged("recovery-manifest", body)).status, 200);
    assert.equal((await staged("manifest", {})).status, 409);
    assert.equal((await staged("prepare", { ticketDigest })).status, 409);
    for (const [index, bytes] of ciphertexts.entries()) {
      const response = await staged("chunk", { index, bytes: bytes.toString("base64url"), ticketDigest });
      const expected = member || index !== ciphertexts.length - 1 ? 201 : 409;
      assert.equal(response.status, expected, await response.clone().text());
    }
    const prepared = await staged("prepare", { ticketDigest });
    assert.equal(prepared.status, member ? 201 : 409, await prepared.clone().text());
    const resumedFields = { account, locationDigest: previous, operationId: "9".repeat(32),
      resumedAt: Date.now(), stopDigest: digest("relay-write-lease-stop", stop) };
    const resume = signed("relay-write-lease-resume", resumedFields, ordering);
    const cancellation = { fence, resume, ticketDigest };
    if (recoveryActor === "member-cancelled") {
      const liveAbort = signed("relay-move-source-abort", { account, previous, requestId, sourceAccountId, sourceOrigin, ticketDigest }, ordering);
      assert.equal((await staged("abort", { abort: liveAbort })).status, 401);
      const otherStop = signed("relay-write-lease-resume", { ...resumedFields, stopDigest: hash("different stop") }, ordering);
      assert.equal((await staged("abort", { ...cancellation, resume: otherStop })).status, 401);
      assert.equal((await staged("abort", { ...cancellation, resume: signed("relay-write-lease-resume", resumedFields, founder) })).status, 401);
      assert.equal((await staged("abort", { ...cancellation, ticketDigest: hash("other ticket") })).status, 401);
      assert.equal((await staged("abort", cancellation, outsider.session)).status, 403);
      assert.equal((await staged("prepare", { ticketDigest })).status, 200);
      const cancelled = await staged("abort", cancellation);
      assert.equal(cancelled.status, 200, await cancelled.clone().text());
      assert.deepEqual(await cancelled.json(), { requestId, aborted: true });
      assert.equal((await staged("abort", cancellation)).status, 200);
      assert.equal((await staged("prepare", { ticketDigest })).status, 409);
      assert.equal((await staged("recovery-manifest", body)).status, 401);
      const oldReservation = await reserve();
      assert.equal(oldReservation.status, 409);
      assert.equal((await oldReservation.json()).error, "move_reservation_cancelled");
      const replacement = { ...reservationBody, requestNonce: token(32) };
      const reserved = await reserve(replacement);
      assert.equal(reserved.status, 201);
      const replacementTicket = await reserved.json();
      assert.equal((await staged("abort", cancellation)).status, 200);
      assert.deepEqual(await (await reserve(replacement)).json(), replacementTicket);
      return;
    }
    if (member) {
      const receipt = await prepared.json();
      const preparedFields = unpack(receipt);
      const signingKey = unpack(ticket).signingKey;
      const key = await crypto.subtle.importKey("raw", Buffer.from(signingKey, "base64url"), "Ed25519", false, ["verify"]);
      const signature = Buffer.from(receipt.signature, "base64url");
      const statement = Buffer.from(receipt.statement, "base64url");
      assert.ok(await crypto.subtle.verify("Ed25519", key, signature, message("relay-move-recovery-prepared", statement)));
      assert.ok(!await crypto.subtle.verify("Ed25519", key, signature, message("relay-move-prepared", statement)));
      const sections = artifacts.map(({ kind, digest }) => ({ kind, plaintextDigest: digest }));
      const emptyInbox = hash('{"records":[],"version":1}');
      sections.push({ kind: "inboxAcknowledgements", plaintextDigest: emptyInbox },
        { kind: "pendingOperations", plaintextDigest: emptyInbox });
      if (!hasCurrentState) sections.push({ kind: "currentState", plaintextDigest: hash('{"record":null,"version":1}') });
      sections.sort((a, b) => a.kind < b.kind ? -1 : 1);
      const snapshotDigest = hash(message("relay-move-installation-sections", Buffer.from(JSON.stringify(sections))));
      const inboxGeneration = hash(message("relay-move-recovery-inbox-generation", Buffer.from(ticketDigest)));
      assert.deepEqual(preparedFields, { account, consentDigest: binding.consentDigest, destinationAccountId, destinationOrigin,
        directoryReceiptDigest: directory.digest, expiresAt, fenceDigest, inboxGeneration, manifestDigest, membershipHead,
        membershipSequence, previous, requestId, snapshotDigest, ticketDigest });
      assert.deepEqual(await (await staged("prepare", { ticketDigest })).json(), receipt);
      assert.equal((await staged("commit", {})).status, 401);
      assert.equal((await staged("install-options", { commitDigest: hash("unfinished commit") })).status, 409);
      const successor = signed("relay-location", { account, previous, relayAccountId: destinationAccountId,
        relayOrigin: destinationOrigin, sequence: 1 }, ordering);
      const commitFields = { account, consentDigest: binding.consentDigest, directoryReceiptDigest: directory.digest,
        fenceDigest, inboxGeneration, location: { signature: successor.signature, statement: successor.statement }, manifestDigest,
        membershipHead, membershipSequence, preparedDigest: digest("relay-move-recovery-prepared", receipt), previous,
        requestId, snapshotDigest, ticketDigest };
      const forged = signed("relay-move-recovery-commit", { ...commitFields, inboxGeneration: hash("other generation") }, ordering);
      assert.equal((await staged("commit", { commit: forged, sourceLocation: location })).status, 401);
      const liveCommit = signed("relay-move-commit", commitFields, ordering);
      assert.equal((await staged("commit", { commit: liveCommit, sourceLocation: location })).status, 401);
      const commit = signed("relay-move-recovery-commit", commitFields, ordering);
      if (destinationOrigin === longDestinationOrigin) assert.ok(commit.statement.length > 2048);
      const commitDigest = digest("relay-move-recovery-commit", commit);
      const recorded = await staged("commit", { commit, sourceLocation: location });
      assert.equal(recorded.status, 201, await recorded.clone().text());
      assert.deepEqual(await recorded.json(), { commitDigest });
      assert.equal((await staged("commit", { commit, sourceLocation: location })).status, 200);
      const db = await destination.getD1Database("ACCOUNT_DB");
      const installed = await db.prepare("SELECT account_id FROM destination_move_installations WHERE account_id = ?")
        .bind(destinationAccountId).first();
      assert.equal(installed, null);
      const options = await staged("install-options", { commitDigest });
      assert.equal(options.status, 200);
      const challenge = await options.json();
      const installFields = { account, challenge: challenge.challenge, commitDigest, destinationAccountId, destinationOrigin,
        expiresAt: challenge.expiresAt, membershipHead, membershipSequence, sections };
      const wrongSections = sections.map(section => section.kind === "pendingOperations"
        ? { ...section, plaintextDigest: hash(JSON.stringify(contents.pendingOperations)) } : section);
      const wrongProof = signed("relay-move-installation", { ...installFields, sections: wrongSections }, ordering);
      assert.equal((await staged("install", { proof: wrongProof })).status, 401);
      assert.equal((await db.prepare("SELECT account_id FROM destination_move_installations WHERE account_id = ?")
        .bind(destinationAccountId).first()), null);
      const proof = signed("relay-move-installation", installFields, ordering);
      const installedResponse = await staged("install", { proof });
      assert.equal(installedResponse.status, 201, await installedResponse.clone().text());
      assert.deepEqual(await installedResponse.json(), { commitDigest, snapshotDigest,
        stateRevision: hasCurrentState ? 1 : 0, pendingOperations: 0 });
      assert.equal((await staged("install", { proof })).status, 200);
      const state = await db.prepare("SELECT ciphertext, revision FROM opaque_account_state WHERE account_id = ?")
        .bind(destinationAccountId).first();
      assert.deepEqual(state, hasCurrentState ? { ciphertext: stateCiphertext, revision: 1 } : null);
      for (const table of ["pending_operations", "inbox_acknowledgements"]) {
        const row = await db.prepare(`SELECT 1 FROM ${table} WHERE account_id = ?`).bind(destinationAccountId).first();
        assert.equal(row, null);
      }
      if (hasCurrentState) {
        // Simulate a partial restore that preserved the marker but lost the installed state.
        await db.batch([
          db.prepare("UPDATE destination_move_installations SET sealed = 0 WHERE account_id = ?").bind(destinationAccountId),
          db.prepare("DELETE FROM opaque_account_state WHERE account_id = ?").bind(destinationAccountId),
          db.prepare("UPDATE destination_move_installations SET sealed = 1 WHERE account_id = ?").bind(destinationAccountId),
        ]);
        const invalidReplay = await staged("install", { proof });
        assert.equal(invalidReplay.status, 409);
        assert.equal((await invalidReplay.json()).error, "move_installation_conflict");
        assert.equal((await staged("activate-options", { commitDigest })).status, 409);
        await db.batch([
          db.prepare("UPDATE destination_move_installations SET sealed = 0 WHERE account_id = ?").bind(destinationAccountId),
          db.prepare("INSERT INTO opaque_account_state(account_id, revision, ciphertext) VALUES (?, 1, ?)")
            .bind(destinationAccountId, stateCiphertext),
          db.prepare("UPDATE destination_move_installations SET sealed = 1 WHERE account_id = ?").bind(destinationAccountId),
        ]);
      }
      const activationResponse = await staged("activate-options", { commitDigest });
      assert.equal(activationResponse.status, 200, await activationResponse.clone().text());
      const challengeForActivation = await activationResponse.json();
      assert.equal(challengeForActivation.inboxGeneration, inboxGeneration);
      const locationDigest = digest("relay-location", successor);
      const activation = { account, challenge: challengeForActivation.challenge, commitDigest, destinationAccountId, destinationOrigin,
        directoryReceiptDigest: directory.digest, expiresAt: challengeForActivation.expiresAt, locationDigest, membershipHead,
        membershipSequence, snapshotDigest };
      const wrongActivation = signed("relay-move-recovery-activation", { activation, inboxGeneration: hash("wrong inbox") }, ordering);
      assert.equal((await staged("activate", { proof: wrongActivation })).status, 401);
      const liveActivation = signed("relay-move-activation", activation, ordering);
      assert.equal((await staged("activate", { proof: liveActivation })).status, 401);
      const sealedBeforeActivation = await db.prepare("SELECT sealed FROM destination_move_installations WHERE account_id = ?")
        .bind(destinationAccountId).first();
      assert.equal(sealedBeforeActivation.sealed, 1);
      const activationProof = signed("relay-move-recovery-activation", { activation, inboxGeneration }, ordering);
      assert.equal((await staged("recovery-continuation", { previous })).status, 409);
      const activated = await staged("activate", { proof: activationProof });
      assert.equal(activated.status, 200, await activated.clone().text());
      const status = await activated.json();
      assert.equal(status.inboxGeneration, inboxGeneration);
      assert.equal(status.locationDigest, locationDigest);
      assert.equal(status.locationSequence, 1);
      assert.equal(unpack(status.activationReceipt).inboxGeneration, inboxGeneration);
      assert.ok(await crypto.subtle.verify("Ed25519", key, Buffer.from(status.activationReceipt.signature, "base64url"),
        message("relay-move-recovery-activated", Buffer.from(status.activationReceipt.statement, "base64url"))));
      assert.deepEqual(await (await staged("activate", { proof: activationProof })).json(), status);
      assert.equal((await staged("recovery-continuation", { previous }, outsider.session)).status, 403);
      assert.equal((await staged("recovery-continuation", { previous: hash("different predecessor") })).status, 409);
      const discovery = await staged("recovery-continuation", { previous });
      assert.equal(discovery.status, 200, await discovery.clone().text());
      assert.deepEqual(await discovery.json(), { commit, activation: activationProof, activationReceipt: status.activationReceipt });
      if (recoveryActor === "member-source-returned") {
        const evidence = { ticket, sourceLocation: location, stop, fence, commit,
          activation: activationProof, activationReceipt: status.activationReceipt };
        const fromOldRelay = (endpoint, purpose, input) => fromSource(endpoint, purpose, input);
        const savedTicket = await fromOldRelay(founder, "connect");
        assert.equal(savedTicket.status, 200);
        const { ticket: connectTicket } = await savedTicket.json();
        const socket = await connect(source, sourceOrigin, sourceAccountId, account, founder);
        const forged = signed("relay-move-recovery-activated", unpack(status.activationReceipt), founder);
        assert.equal((await fromOldRelay(founder, "move-forwarding-write", { ...evidence, activationReceipt: forged })).status, 401);
        assert.equal((await fromOldRelay(server, "move-forwarding-read")).status, 404);
        // Simulate a process interruption after persisting retirement and before publishing forwarding.
        const markerKey = "relay-write-leases/source-fence/v1/" + sourceAccountId;
        const forwardingExpiresAt = Date.now() + 60_000;
        const marker = { account, previous, requestId, ticketDigest, finishDigest: commitDigest,
          state: "retired", revision: 1, forwardingExpiresAt };
        const closed = nextWebSocketEvent(socket, "close", 15_000);
        await sourceControl.put(markerKey, JSON.stringify({ ...marker, finishDigest: hash("conflicting retirement") }));
        const interrupted = await fromOldRelay(founder, "move-forwarding-write", evidence);
        assert.equal(interrupted.status, 409);
        await closed;
        await sourceControl.delete(markerKey);
        assert.equal((await fromOldRelay(founder, "connect")).status, 401);
        assert.equal((await fromOldRelay(server, "move-forwarding-read")).status, 404);
        await sourceControl.put(markerKey, JSON.stringify(marker));
        const upgrade = await source.dispatchFetch(sourceOrigin + "/v1/accounts/" + sourceAccountId + "/socket", {
          headers: { Upgrade: "websocket", Authorization: "Bearer " + connectTicket },
        });
        assert.equal(upgrade.status, 401);
        const published = await fromOldRelay(founder, "move-forwarding-write", evidence);
        assert.equal(published.status, 201, await published.clone().text());
        const response = await published.json();
        assert.deepEqual(response, { expiresAt: forwardingExpiresAt, ...evidence });
        const retirement = await sourceControl.get(markerKey);
        assert.deepEqual(await retirement.json(), marker);
        const replay = await fromOldRelay(founder, "move-forwarding-write", evidence);
        assert.equal(replay.status, 200);
        assert.deepEqual(await replay.json(), response);
        assert.deepEqual(await (await fromOldRelay(server, "move-forwarding-read")).json(), response);
        assert.equal((await fromOldRelay(revokedClient, "move-forwarding-read")).status, 401);
        assert.equal((await fromOldRelay(founder, "connect")).status, 401);
      }
      assert.equal((await db.prepare("SELECT sealed FROM destination_move_installations WHERE account_id = ?")
        .bind(destinationAccountId).first()).sealed, 0);
      if (hasCurrentState) {
        const fromDestination = (purpose, input) =>
          action(destination, destinationOrigin, destinationAccountId, account, founder, purpose, input);
        const binding = { locationDigest, locationSequence: 1, relayAccountId: destinationAccountId, relayOrigin: destinationOrigin };
        const adoption = signed("relay-write-lease-adoption-request", {
          account, challenge: token(32), expiresAt: Date.now() + 45_000, leaseProtocol: 1, ...binding,
        }, ordering);
        assert.equal((await fromDestination("write-lease-adopt", { genesis, location: successor, proof: adoption })).status, 200);
        const offered = await fromDestination("write-lease-offer");
        assert.equal(offered.status, 200);
        const { offer } = await offered.json();
        const lease = signed("relay-write-lease", { account, expiresAt: unpack(offer).leaseExpiresAt, locationDigest,
          locationSequence: 1, offerDigest: digest("relay-write-lease-offer", offer), relayAccountId: destinationAccountId,
          relayOrigin: destinationOrigin, renewal: 1 }, ordering);
        assert.equal((await fromDestination("write-lease-install", { proof: lease })).status, 200);
        const purpose = "canonical-route-admit";
        const challenged = await post(destination, base + "/endpoint-challenge", { endpointId: founder.id, purpose }, undefined,
          destinationOrigin);
        assert.equal(challenged.status, 200);
        const { nonce } = await challenged.json();
        const grant = signed("relay-routing-authorization", { locationDigest, locationSequence: 1, membershipHead, membershipSequence,
          request: { account, challenge: nonce, endpoint: founder.publicKey, relayAccountId: destinationAccountId,
            relayOrigin: destinationOrigin }, role: "client" }, ordering);
        const body = JSON.stringify({ endpointId: founder.id, signingKey: founder.publicKey, authorization: grant, genesis, location: successor });
        const admitted = await destination.dispatchFetch(destinationOrigin + base + "/actions/" + purpose, { method: "POST",
          headers: { "Content-Type": "application/json", "MyTerm-Nonce": nonce,
            "MyTerm-Signature": founder.signature(destinationOrigin, account, purpose, nonce, body) }, body });
        assert.equal(admitted.status, 200, await admitted.clone().text());
        assert.equal((await fromDestination("state-read")).status, 200);
        assert.equal((await fromDestination("connect")).status, 401);
        const legacyInbox = await fromDestination("inbox-enqueue", {});
        assert.equal(legacyInbox.status, 409);
        assert.equal((await legacyInbox.json()).error, "inbox_generation_mismatch");
        if (recoveryActor === "member-forwarded") {
          redirect = false;
          const carried = { ...contents, inboxAcknowledgements: { records: [], version: 1 },
            pendingOperations: { records: [], version: 1 },
            routingProjection: { checkpoint: { locationDigest, locationSequence: 1, membershipDigest: membershipHead, membershipSequence },
              records: [{ endpointId: founder.id, kind: "client", relayEnabled: true, revision: 0, signingKey: founder.publicKey }],
              tombstones: [], version: 1 } };
          await moveRecoveredAccount({ source: destination, destination: source, owner, account, founder, ordering, genesis,
            location: successor, inboxGeneration, membershipHead, membershipSequence, contents: carried, directoryDigest: directory.digest,
            advertiseGeneration: enabled => { advertisesInboxGeneration = enabled; } });
        }
      }
    }
    assert.equal((await staged("abort", cancellation)).status, member ? 409 : 200);
    return;
  }
  const sourceMove = (purpose, input) => post(source, "/v1/accounts/" + sourceAccountId + "/move-source/" + purpose,
    input, sourceOwner.session, sourceOrigin);
  const options = await sourceMove("options", { previous, requestId, ticketDigest });
  assert.equal(options.status, 200);
  const { publicKey, expiresAt: challengeExpiry } = await options.json();
  const { challenge } = publicKey;
  const sourceAuthorizationExpiry = Math.min(expiresAt, challengeExpiry);
  const grant = signed("relay-move-export", { account, challenge, expiresAt: sourceAuthorizationExpiry, issuerEndpointId: founder.id,
    previous, requestId, sourceAccountId, sourceOrigin, ticketDigest }, founder);
  const authorization = signed("relay-move-source-authorization", {
    account, challenge, expiresAt: sourceAuthorizationExpiry, grantDigest: digest("relay-move-export", grant),
    issuerEndpointId: founder.id, issuerKey: founder.publicKey, membershipHead, membershipSequence,
    previous, requestId, sourceAccountId, sourceOrigin, ticketDigest,
  }, ordering);
  const authorizationDigest = digest("relay-move-source-authorization", authorization);
  const substitutedGeneration = Object.fromEntries(Object.entries({
    ...unpack(authorization), inboxGeneration: hash("not the source's active generation"),
  }).sort(([left], [right]) => left < right ? -1 : 1));
  const wrongGeneration = signed("relay-move-source-authorization", substitutedGeneration, ordering);
  assert.equal((await sourceMove("finish", { authorization: wrongGeneration, credential: {},
    genesis, grant, location, ticket })).status, 401);
  const fenced = await sourceMove("finish", { authorization,
    credential: sourceOwner.authenticator.authenticate(publicKey, sourceOrigin), genesis, grant, location, ticket });
  assert.equal(fenced.status, 201, await fenced.clone().text());
  const { receipt: fence } = await fenced.json();
  assert.deepEqual(unpack(fence), {
    account, authorizationDigest, pendingOperations: 2, previous, requestId, sourceAccountId, sourceOrigin,
    stateRevision: 1, ticketDigest,
  });
  const fenceDigest = digest("relay-move-source-fence", fence);
  const relayStorageDigests = {
    currentState: hash(Buffer.from(JSON.stringify(contents.currentState))),
    inboxAcknowledgements: hash(Buffer.from(JSON.stringify(contents.inboxAcknowledgements))),
    pendingOperations: hash(Buffer.from(JSON.stringify(contents.pendingOperations))),
  };
  if (substitutedRelaySection === "currentState") {
    contents.currentState.record = { ciphertext: token(40), revision: 1 };
  } else if (substitutedRelaySection === "pendingOperations") {
    contents.pendingOperations.records = pendingRecords.map((record, index) => index === 0 ? { ...record, ciphertext: token(40) } : record);
  } else if (substitutedRelaySection === "inboxAcknowledgements") {
    contents.inboxAcknowledgements.records = [{ ...committedAcknowledgement, operationId: token(16) }];
  }
  const scope = { account, authorizationDigest, destinationAccountId, destinationOrigin, fenceDigest, previous, requestId,
    sourceAccountId, sourceOrigin, ticketDigest };
  const chunks = [];
  const opaque = [];
  const sections = [];
  const plaintextDigests = [];
  for (const kind of fields) {
    plaintextDigests.push({ kind, plaintextDigest: hash(Buffer.from(JSON.stringify(contents[kind]))) });
    const frame = await sealSection(transferKey, scope, kind, contents[kind], kind === "currentState" ? swift : undefined);
    const firstChunk = chunks.length;
    for (let offset = 0; offset < frame.length; offset += 48 * 1024) {
      const bytes = frame.subarray(offset, offset + 48 * 1024);
      opaque.push(bytes);
      chunks.push({ digest: hash(bytes), size: bytes.length });
    }
    sections.push({ checkpoint: membershipHead,
      digest: hash(message("relay-move-source-section", Buffer.from(JSON.stringify(chunks.slice(firstChunk))))),
      firstChunk, kind, lastChunk: chunks.length - 1, records: kind === "currentState" ? 1 : contents[kind].records.length });
  }
  const manifestBody = { account, authorizationDigest, chunks, fenceDigest, membershipHead, membershipSequence,
    previous, relayStorageDigests, requestId, sections, sourceAccountId, sourceOrigin, ticketDigest };
  const manifestRequest = { requestId, ticketDigest, chunks, sections };
  const signedManifest = await fromSource(founder, "move-source-manifest", manifestRequest);
  assert.equal(signedManifest.status, 200, await signedManifest.clone().text());
  const manifest = await signedManifest.json();
  assert.deepEqual(manifest, signed("relay-move-source-manifest", manifestBody, sourceSigner));
  assert.deepEqual(await (await fromSource(founder, "move-source-manifest", manifestRequest)).json(), manifest);
  assert.equal((await fromSource(server, "move-source-manifest", manifestRequest)).status, 409);
  assert.equal((await fromSource(founder, "move-source-manifest", { ...manifestRequest, ticketDigest: hash("other ticket") })).status, 409);
  assert.equal((await fromSource(founder, "move-source-manifest", { ...manifestRequest, sections: sections.slice(1) })).status, 400);
  assert.equal((await fromSource(founder, "move-source-manifest", { ...manifestRequest,
    sections: sections.map(section => section.kind === "inboxAcknowledgements" ? { ...section, records: 0 } : section) })).status, 409);
  const begin = { authorization, fence, genesis, location, manifest };
  assert.equal((await staged("manifest", begin, outsider.session)).status, 403);
  const router = (await destination.getDurableObjectNamespace("ACCOUNT_ROUTER")).getByName(destinationAccountId);
  assert.equal((await router.suspend(true)).status, 200);
  assert.equal((await staged("manifest", begin)).status, 409);
  assert.equal((await router.suspend(false)).status, 200);
  assert.equal((await staged("manifest", { ...begin, manifest: signed("relay-move-source-manifest",
    { ...manifestBody, sections: sections.filter(section => section.kind !== "enrollmentAllocations") }, sourceSigner) })).status, 401);
  assert.equal((await staged("manifest", { ...begin, fence: signed("relay-move-source-fence", unpack(fence), founder) })).status, 401);
  redirect = true;
  assert.equal((await staged("manifest", begin)).status, 401);
  redirect = false;
  assert.equal((await staged("manifest", begin)).status, 201);
  assert.equal((await staged("manifest", begin)).status, 200);
  assert.equal((await staged("prepare", { ticketDigest })).status, 409);
  assert.equal((await staged("chunk", { index: 0, ticketDigest, bytes: token(48 * 1024) })).status, 400);
  const replies = await Promise.all(opaque.map((bytes, index) =>
    staged("chunk", { index, ticketDigest, bytes: bytes.toString("base64url") })));
  for (const [index, response] of replies.entries()) {
    assert.equal(response.status, 201, `Chunk ${index} failed: ${await response.clone().text()}`);
  }
  assert.equal((await staged("chunk", { index: 0, ticketDigest, bytes: opaque[0].toString("base64url") })).status, 200);
  const prepared = await staged("prepare", { ticketDigest });
  if (invalidDirectory || substitutedRelaySection) {
    assert.equal(prepared.status, 409);
    assert.deepEqual(await prepared.json(), { error: "move_stage_incomplete_or_invalid" });
    return;
  }
  assert.equal(prepared.status, 201, await prepared.clone().text());
  const receipt = await prepared.json();
  const identity = await (await destination.dispatchFetch(destinationOrigin + "/v1/move-identity")).json();
  assert.ok(verify(null, message("relay-move-prepared", Buffer.from(receipt.statement, "base64url")),
    { key: { kty: "OKP", crv: "Ed25519", x: identity.signingKey }, format: "jwk" }, Buffer.from(receipt.signature, "base64url")));
  const snapshotDigest = hash(message("relay-move-installation-sections", Buffer.from(JSON.stringify(plaintextDigests))));
  assert.deepEqual(unpack(receipt), { account, authorizationDigest, destinationAccountId, destinationOrigin,
    directoryReceiptDigest: directory.digest, expiresAt, fenceDigest, manifestDigest: digest("relay-move-source-manifest", manifest),
    membershipHead, membershipSequence, previous, requestId, snapshotDigest, ticketDigest });
  assert.equal((await action(destination, destinationOrigin, destinationAccountId, account, founder, "state-read")).status, 401);
  await delay(Math.max(0, expiresAt - Date.now()) + 10);
  const replacement = await post(destination, base + "/move-reservation", {
    expiresAt: Date.now() + 60_000, genesis, requestNonce: token(32), sourceLocation: location, requiredFeatures,
  }, owner.session);
  assert.equal(replacement.status, 409);
  assert.deepEqual(await (await staged("prepare", { ticketDigest })).json(), receipt);
  const genesisRoute = () => action(destination, destinationOrigin, destinationAccountId, account, founder, "genesis", {
    anchor: account, signingKey: founder.publicKey,
  }, owner.session);
  assert.equal((await genesisRoute()).status, 409);
  const abortBody = { account, previous, requestId, sourceAccountId, sourceOrigin, ticketDigest };
  return { account, abortBody, committedAcknowledgement, destination, destinationAccountId, directory, fenceDigest, founder, genesis,
    genesisRoute,
    location, manifest, membershipHead, membershipSequence, ordering, outsider, pendingRecords, plaintextDigests, snapshotDigest,
    previous, receipt, requestId, revokedClient, router, server, source, sourceAccountId, sourceOwner, sourceSigner, staged,
    stateCiphertext, ticket, ticketDigest };
}

for (const actor of ["member", "member-without-state", "outsider"]) {
  test("destination validates recovery activation with consent from " + actor, { timeout: 120_000 }, async t => {
    await preparedDestination(t, false, {}, undefined, actor);
  });
}

test("ordered cancellation releases a prepared recovery and preserves a newer reservation on retry", { timeout: 120_000 }, async t => {
  await preparedDestination(t, false, {}, undefined, "member-cancelled");
});

test("a live-source move from a recovered account preserves the inbox generation", { timeout: 240_000 }, async t => {
  await preparedDestination(t, false, { RELAY_WRITE_LEASES_READY: "1" }, undefined, "member-forwarded");
});

test("a returned source forwards recovery to a long self-hosted origin only after witnessed lease exhaustion", { timeout: 240_000 }, async t => {
  await preparedDestination(t, false, { RELAY_WRITE_LEASES_READY: "1" }, undefined, "member-source-returned", longDestinationOrigin);
});

for (const section of ["currentState", "pendingOperations", "inboxAcknowledgements"]) {
  test(`destination rejects substituted same-count relay-owned ${section}`, async (t) => {
    await preparedDestination(t, false, {}, section);
  });
}

test("destination refuses to prepare an encrypted transfer with a malformed directory publication", { timeout: 120_000 }, async t => {
  await preparedDestination(t, true);
});

test("destination prepares exact opaque chunks without granting access and retains recovery across expiry", { timeout: 120_000 }, async t => {
  const { router, staged, abortBody, sourceSigner, ordering, ticketDigest, genesisRoute } = await preparedDestination(t);
  assert.equal((await router.suspend(true)).status, 200);
  assert.equal((await staged("abort", { abort: signed("relay-move-source-abort", abortBody, sourceSigner) })).status, 401);
  assert.equal((await staged("abort", { abort: signed("relay-move-source-abort", abortBody, ordering) })).status, 200);
  assert.equal((await router.suspend(false)).status, 200);
  assert.equal((await staged("prepare", { ticketDigest })).status, 409);
  assert.equal((await genesisRoute()).status, 201);
});

test("destination seals the exact move and requires the next epoch before any returning endpoint can rejoin", { timeout: 180_000 }, async t => {
  const { account, abortBody, committedAcknowledgement, destination, destinationAccountId, directory, fenceDigest, founder, genesis, genesisRoute,
    location, manifest, membershipHead, membershipSequence, ordering, outsider, pendingRecords, plaintextDigests, snapshotDigest,
    previous, receipt, requestId, revokedClient, server, source, sourceAccountId, sourceOwner, staged, stateCiphertext, ticket,
    ticketDigest } = await preparedDestination(t, false, { RELAY_MOVE_FORWARDING_SECONDS: "8", RELAY_WRITE_LEASES_READY: "1" });
  const successor = signed("relay-location", { account, previous, relayAccountId: destinationAccountId,
    relayOrigin: destinationOrigin, sequence: 1 }, ordering);
  const commitFields = { account, directoryReceiptDigest: directory.digest, fenceDigest,
    location: { signature: successor.signature, statement: successor.statement },
    manifestDigest: digest("relay-move-source-manifest", manifest), membershipHead, membershipSequence,
    preparedDigest: digest("relay-move-prepared", receipt), previous, requestId, snapshotDigest, ticketDigest };
  const commit = signed("relay-move-commit", commitFields, ordering);
  const commitRequest = { commit, sourceLocation: location };
  const commitDigest = digest("relay-move-commit", commit);
  assert.equal((await staged("install-options", { commitDigest })).status, 409);
  assert.equal((await staged("commit", commitRequest, outsider.session)).status, 403);
  assert.equal((await staged("commit", { ...commitRequest, commit: signed("relay-move-commit", commitFields, founder) })).status, 401);
  assert.equal((await staged("commit", { ...commitRequest, commit: signed("relay-move-commit",
    { ...commitFields, membershipHead: hash("wrong security checkpoint") }, ordering) })).status, 401);
  for (const field of ["directoryReceiptDigest", "snapshotDigest"]) {
    const stale = signed("relay-move-commit", { ...commitFields, [field]: hash("stale " + field) }, ordering);
    assert.equal((await staged("commit", { ...commitRequest, commit: stale })).status, 401);
  }
  const falseSuccessor = signed("relay-location", { account, previous, relayAccountId: destinationAccountId,
    relayOrigin: destinationOrigin, sequence: 2 }, ordering);
  assert.equal((await staged("commit", { ...commitRequest, commit: signed("relay-move-commit",
    { ...commitFields, location: { signature: falseSuccessor.signature, statement: falseSuccessor.statement } }, ordering) })).status, 401);
  const expected = { commitDigest };
  const committed = await staged("commit", commitRequest);
  assert.equal(committed.status, 201, await committed.clone().text());
  assert.deepEqual(await committed.json(), expected);
  const retry = await staged("commit", commitRequest);
  assert.equal(retry.status, 200);
  assert.deepEqual(await retry.json(), expected);
  assert.equal((await staged("abort", { abort: signed("relay-move-source-abort", abortBody, ordering) })).status, 409);
  assert.equal((await action(destination, destinationOrigin, destinationAccountId, account, founder, "state-read")).status, 401);
  assert.equal((await genesisRoute()).status, 409);

  const installOptions = await staged("install-options", { commitDigest });
  assert.equal(installOptions.status, 200);
  const { challenge, expiresAt } = await installOptions.json();
  const installFields = { account, challenge, commitDigest, destinationAccountId, destinationOrigin, expiresAt,
    membershipHead, membershipSequence, sections: plaintextDigests };
  const proof = signed("relay-move-installation", installFields, ordering);
  const before = await destination.getD1Database("ACCOUNT_DB");
  const control = await destination.getR2Bucket("SECURITY_CONTROL");
  const marker = `pending-operations/acknowledged/v1/${destinationAccountId}/${committedAcknowledgement.issuerEndpointId}/${committedAcknowledgement.operationId}`;
  assert.equal((await staged("install", { proof: signed("relay-move-installation",
    { ...installFields, sections: plaintextDigests.slice(1) }, ordering) })).status, 401);
  assert.equal((await staged("install", { proof: signed("relay-move-installation",
    { ...installFields, expiresAt: Date.now() - 1 }, ordering) })).status, 401);
  assert.equal((await staged("install", { proof: signed("relay-move-installation", installFields, founder) })).status, 401);
  assert.equal(await control.head(marker), null);
  await control.put(marker, "", { customMetadata: { expiresAt: "1", targetEndpointId: founder.id } });
  const conflict = await staged("install", { proof });
  assert.equal(conflict.status, 409, await conflict.clone().text());
  assert.deepEqual(await conflict.json(), { error: "move_acknowledgement_conflict" });
  assert.equal(await before.prepare("SELECT count(*) FROM opaque_account_state").first("count(*)"), 0);
  assert.equal(await before.prepare("SELECT count(*) FROM destination_move_installations").first("count(*)"), 0);
  await control.delete(marker);
  const installed = await staged("install", { proof });
  assert.equal(installed.status, 201, await installed.clone().text());
  assert.deepEqual(await installed.json(), { commitDigest, snapshotDigest, stateRevision: 1, pendingOperations: 1 });
  assert.equal((await staged("install", { proof })).status, 200);
  assert.deepEqual(await before.prepare("SELECT revision, ciphertext FROM opaque_account_state WHERE account_id = ?")
    .bind(destinationAccountId).first(), { revision: 1, ciphertext: stateCiphertext });
  assert.deepEqual((await before.prepare("SELECT operation_id FROM pending_operations WHERE account_id = ?")
    .bind(destinationAccountId).all()).results, [{ operation_id: pendingRecords[1].operationId }]);
  assert.deepEqual((await control.head(marker)).customMetadata, { expiresAt: String(committedAcknowledgement.expiresAt),
    targetEndpointId: committedAcknowledgement.targetEndpointId });
  await assert.rejects(before.prepare("DELETE FROM pending_operations WHERE account_id = ?").bind(destinationAccountId).run(), /move sealed/);
  assert.equal((await action(destination, destinationOrigin, destinationAccountId, account, founder, "state-read")).status, 401);

  const locationDigest = digest("relay-location", successor);
  const activationOptions = await staged("activate-options", { commitDigest });
  assert.equal(activationOptions.status, 200, await activationOptions.clone().text());
  const response = await activationOptions.json();
  assert.equal(response.locationDigest, locationDigest);
  assert.equal(response.snapshotDigest, snapshotDigest);
  assert.equal(response.directoryReceiptDigest, directory.digest);
  const activation = { account, challenge: response.challenge, commitDigest, destinationAccountId, destinationOrigin,
    directoryReceiptDigest: directory.digest, expiresAt: response.expiresAt, locationDigest, membershipHead, membershipSequence, snapshotDigest };
  assert.equal((await staged("activate", { proof: signed("relay-move-activation",
    { ...activation, directoryReceiptDigest: hash("unknown directory") }, ordering) })).status, 401);
  assert.equal((await staged("activate", { proof: signed("relay-move-activation", activation, founder) })).status, 401);
  assert.equal(await before.prepare("SELECT sealed FROM destination_move_installations WHERE account_id = ?")
    .bind(destinationAccountId).first("sealed"), 1);
  const accepted = { proof: signed("relay-move-activation", activation, ordering) };
  const active = await staged("activate", accepted);
  assert.equal(active.status, 200, await active.clone().text());
  const activationResponse = await active.json();
  const { activation: authorityActivation, activationReceipt, ...activeScope } = activationResponse;
  assert.deepEqual(activeScope, { account, commitDigest, locationDigest, locationSequence: 1 });
  assert.deepEqual(authorityActivation, accepted.proof);
  const { activatedAt } = unpack(activationReceipt);
  assert.ok(activatedAt < response.expiresAt);
  assert.deepEqual(unpack(activationReceipt), {
    account, activatedAt, activationDigest: digest("relay-move-activation", accepted.proof), commitDigest,
    destinationAccountId, destinationOrigin, directoryReceiptDigest: directory.digest,
    locationDigest, locationSequence: 1, membershipHead, membershipSequence, snapshotDigest,
  });
  assert.ok(verify(null, message("relay-move-activated", Buffer.from(activationReceipt.statement, "base64url")),
    { key: { kty: "OKP", crv: "Ed25519", x: unpack(ticket).signingKey }, format: "jwk" },
    Buffer.from(activationReceipt.signature, "base64url")));
  const activationRetry = await staged("activate", accepted);
  assert.equal(activationRetry.status, 200);
  assert.deepEqual(await activationRetry.json(), activationResponse);
  assert.equal(await before.prepare("SELECT sealed FROM destination_move_installations WHERE account_id = ?")
    .bind(destinationAccountId).first("sealed"), 0);
  assert.equal((await action(destination, destinationOrigin, destinationAccountId, account, founder, "state-read")).status, 401);
  const nextMembershipHead = hash("membership advanced after the ordered move");
  const nextCheckpoint = { digest: nextMembershipHead, sequence: membershipSequence + 1 };
  const routedCheckpoint = { digest: membershipHead, sequence: membershipSequence };
  const catchUp = await action(destination, destinationOrigin, destinationAccountId, account, founder, "canonical-route-removals",
    { genesis, location: successor, page: signed("relay-routing-removal-page", { account, after: routedCheckpoint,
      locationDigest, locationSequence: 1, removals: [], through: nextCheckpoint }, ordering) });
  assert.equal(catchUp.status, 200, await catchUp.clone().text());
  assert.deepEqual(await catchUp.json(), { checkpoint: nextCheckpoint });

  const fromFrozenSource = (actor, purpose, body = {}, credential) =>
    action(source, sourceOrigin, sourceAccountId, account, actor, purpose, body, credential);
  const bundle = { ticket, sourceLocation: location, prepared: receipt, commit,
    activation: authorityActivation, activationReceipt };
  assert.equal((await fromFrozenSource(founder, "move-forwarding-read")).status, 404);
  const lateClient = new Endpoint();
  assert.equal((await fromFrozenSource(founder, "admit", {
    targetEndpointId: lateClient.id, signingKey: lateClient.publicKey, kind: "client", relayEnabled: true,
  })).status, 409);
  assert.equal((await fromFrozenSource(founder, "move-forwarding-write", {
    ...bundle, activationReceipt: signed("relay-move-activated", unpack(activationReceipt), new Endpoint()),
  })).status, 401);
  const substitutedLocation = signed("relay-location", { account, previous, relayAccountId: outsider.accountId,
    relayOrigin: destinationOrigin, sequence: 1 }, ordering);
  assert.equal((await fromFrozenSource(founder, "move-forwarding-write", {
    ...bundle, commit: signed("relay-move-commit", {
      ...commitFields, location: { signature: substitutedLocation.signature, statement: substitutedLocation.statement },
    }, ordering),
  })).status, 401);
  const destinationSigningObject = await control.get("relay-move/deployment-signing/v1/" + hash(destinationOrigin));
  const destinationSigner = { keys: { privateKey: createPrivateKey({
    key: Buffer.from(await destinationSigningObject.arrayBuffer()), type: "pkcs8", format: "der",
  }) } };
  for (const field of ["directoryReceiptDigest", "snapshotDigest"]) {
    const changed = hash("different transferred " + field);
    const alteredActivation = signed("relay-move-activation", { ...activation, [field]: changed }, ordering);
    const alteredReceipt = signed("relay-move-activated", { ...unpack(activationReceipt),
      activationDigest: digest("relay-move-activation", alteredActivation), [field]: changed,
    }, destinationSigner);
    assert.equal((await fromFrozenSource(founder, "move-forwarding-write", {
      ...bundle, activation: alteredActivation, activationReceipt: alteredReceipt,
    })).status, 401);
  }
  const beforeForwarding = Date.now();
  const sourceControl = await source.getR2Bucket("SECURITY_CONTROL");
  const controlFenceKey = "relay-write-leases/source-fence/v1/" + sourceAccountId;
  assert.equal((await (await sourceControl.get(controlFenceKey)).json()).state, "fenced");
  const connectReply = await fromFrozenSource(founder, "connect");
  assert.equal(connectReply.status, 200);
  const { ticket: oldConnectTicket } = await connectReply.json();
  assert.equal((await source.dispatchFetch(sourceOrigin + "/fixture/snapshot-connect-tickets?account=" + sourceAccountId)).status, 204);
  const published = await fromFrozenSource(founder, "move-forwarding-write", bundle);
  assert.equal((await (await sourceControl.get(controlFenceKey)).json()).state, "retired");
  assert.equal(published.status, 201, await published.clone().text());
  assert.equal(published.headers.get("Location"), null);
  assert.equal(published.headers.get("Cache-Control"), "no-store");
  const forwarding = await published.json();
  const forwardingExpiresAt = forwarding.expiresAt;
  assert.ok(forwardingExpiresAt >= beforeForwarding + 8_000 && forwardingExpiresAt <= Date.now() + 8_000);
  assert.deepEqual(forwarding, { expiresAt: forwardingExpiresAt, ...bundle });
  const retryForwarding = await fromFrozenSource(founder, "move-forwarding-write", bundle);
  assert.equal(retryForwarding.status, 200);
  assert.deepEqual(await retryForwarding.json(), forwarding);

  const forgetForwarding = () => source.dispatchFetch(sourceOrigin + "/fixture/forget-forwarding?account=" + sourceAccountId);
  assert.equal((await forgetForwarding()).status, 204);
  assert.equal((await fromFrozenSource(founder, "connect")).status, 401);
  const oldUpgrade = await source.dispatchFetch(sourceOrigin + "/v1/accounts/" + sourceAccountId + "/socket", {
    headers: { Upgrade: "websocket", Authorization: "Bearer " + oldConnectTicket },
  });
  assert.deepEqual({ status: oldUpgrade.status, body: await oldUpgrade.json() },
    { status: 401, body: { error: "endpoint_unauthorized" } });
  const retiredOptions = await post(source, "/v1/accounts/" + sourceAccountId + "/move-source/options",
    { previous, requestId, ticketDigest }, sourceOwner.session, sourceOrigin);
  assert.deepEqual({ status: retiredOptions.status, body: await retiredOptions.json() },
    { status: 409, body: { error: "move_source_committed" } });
  const restoredForwarding = await fromFrozenSource(founder, "move-forwarding-write", bundle);
  assert.equal(restoredForwarding.status, 201, await restoredForwarding.clone().text());
  assert.deepEqual(await restoredForwarding.json(), forwarding);

  // The approved server has never connected a socket during the move.
  const offline = await fromFrozenSource(server, "move-forwarding-read");
  assert.equal(offline.status, 200);
  assert.deepEqual(await offline.json(), forwarding);
  assert.equal((await fromFrozenSource(new Endpoint(), "move-forwarding-read", {}, sourceOwner.session)).status, 401);
  assert.equal((await fromFrozenSource(revokedClient, "move-forwarding-read")).status, 401);
  assert.equal((await action(source, sourceOrigin, destinationAccountId, account, founder, "move-forwarding-read")).status, 401);
  assert.equal((await fromFrozenSource(founder, "connect")).status, 401);
  assert.equal((await post(source, "/v1/accounts/" + sourceAccountId + "/move-source/abort", {
    abort: signed("relay-move-source-abort", abortBody, ordering), genesis,
  }, sourceOwner.session, sourceOrigin)).status, 409);

  await delay(Math.max(0, forwardingExpiresAt - Date.now()) + 10);
  assert.equal((await fromFrozenSource(server, "move-forwarding-read")).status, 410);
  assert.equal((await forgetForwarding()).status, 204);
  assert.equal((await fromFrozenSource(founder, "move-forwarding-write", bundle)).status, 410);
  assert.equal((await fromFrozenSource(founder, "connect")).status, 401);

  const path = "/v1/accounts/" + destinationAccountId;
  const purpose = "canonical-route-admit";
  const challengeResponse = await post(destination, path + "/endpoint-challenge", { endpointId: founder.id, purpose });
  assert.equal(challengeResponse.status, 200);
  const { nonce } = await challengeResponse.json();
  const currentGrant = { locationDigest, locationSequence: 1, membershipHead: nextMembershipHead, membershipSequence: nextCheckpoint.sequence,
    request: { account, challenge: nonce, endpoint: founder.publicKey, relayAccountId: destinationAccountId, relayOrigin: destinationOrigin },
    role: "client" };
  const route = (grant, locationReceipt) => {
    const body = JSON.stringify({ endpointId: founder.id, signingKey: founder.publicKey,
      authorization: signed("relay-routing-authorization", grant, ordering), genesis, location: locationReceipt });
    return destination.dispatchFetch(destinationOrigin + path + "/actions/" + purpose, { method: "POST",
      headers: { "Content-Type": "application/json", "MyTerm-Nonce": nonce,
        "MyTerm-Signature": founder.signature(destinationOrigin, account, purpose, nonce, body) }, body });
  };
  assert.equal((await route({ ...currentGrant, locationDigest: previous, locationSequence: 0 }, location)).status, 401);
  assert.equal((await route({ ...currentGrant, membershipHead, membershipSequence }, successor)).status, 409);
  assert.equal((await route(currentGrant, successor)).status, 200);
  const state = await action(destination, destinationOrigin, destinationAccountId, account, founder, "state-read");
  assert.equal(state.status, 200);
  assert.deepEqual(await state.json(), { revision: 1, ciphertext: stateCiphertext });
  assert.equal((await action(destination, destinationOrigin, destinationAccountId, account, founder, "admit", {})).status, 401);
  const serverChallenge = await post(destination, path + "/endpoint-challenge", { endpointId: server.id, purpose });
  assert.equal(serverChallenge.status, 200);
  const serverNonce = (await serverChallenge.json()).nonce;
  const serverGrant = { ...currentGrant, request: { account, challenge: serverNonce, endpoint: server.publicKey,
    relayAccountId: destinationAccountId, relayOrigin: destinationOrigin }, role: "server" };
  const serverBody = JSON.stringify({ endpointId: server.id, signingKey: server.publicKey,
    authorization: signed("relay-routing-authorization", serverGrant, ordering), genesis, location: successor });
  assert.equal((await destination.dispatchFetch(destinationOrigin + path + "/actions/" + purpose, { method: "POST",
    headers: { "Content-Type": "application/json", "MyTerm-Nonce": serverNonce,
      "MyTerm-Signature": server.signature(destinationOrigin, account, purpose, serverNonce, serverBody) }, body: serverBody })).status, 201);
  assert.equal((await action(destination, destinationOrigin, destinationAccountId, account, server, "inbox-list")).status, 401);
  assert.equal((await action(destination, destinationOrigin, destinationAccountId, account, server, "relay-setting",
    { enabled: true, revision: 1 })).status, 200);
  const inbox = await action(destination, destinationOrigin, destinationAccountId, account, server, "inbox-list");
  assert.equal(inbox.status, 200);
  assert.deepEqual((await inbox.json()).operations.map(operation => operation.operationId), [pendingRecords[1].operationId]);
});
