import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, createPrivateKey, createPublicKey } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { Aes256Gcm, CipherSuite, DhkemP256HkdfSha256, HkdfSha256 } from "@hpke/core";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const hash = bytes => createHash("sha256").update(bytes).digest("hex");
const swiftFrames = process.env.MYTERM_RELAY_MOVE_CRYPTOKIT === "1";

test("destination Workerd opens recovery frames only for the exact evidence and artifact", async t => {
  const suite = new CipherSuite({ aead: new Aes256Gcm(), kem: new DhkemP256HkdfSha256(), kdf: new HkdfSha256() });
  const key = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
  const recipientKey = Buffer.from(await crypto.subtle.exportKey("raw", key.publicKey));
  const privateKey = Buffer.from(await crypto.subtle.exportKey("pkcs8", key.privateKey));
  const binding = {
    consentDigest: hash("consent"), fenceDigest: hash("fence"), manifestDigest: hash("manifest"), ticketDigest: hash("ticket"),
  };
  const plaintext = Buffer.from([0, 42, 255]);
  const artifact = { byteCount: plaintext.length, digest: hash(plaintext), formatVersion: 1, kind: "directory" };
  const context = { consentDigest: binding.consentDigest, fenceDigest: binding.fenceDigest,
    manifestDigest: binding.manifestDigest, section: artifact.kind, ticketDigest: binding.ticketDigest };
  const associatedData = Buffer.from("myterm-account-v1:relay-move-recovery-section-aad\0" + JSON.stringify(context));
  const info = Buffer.from("myterm-account-v1:relay-move-recovery-section-hpke\0");

  let encapsulation;
  let ciphertext;
  if (swiftFrames) {
    const directory = await mkdtemp(join(tmpdir(), "myterm-recovery-hpke-"));
    t.after(() => rm(directory, { recursive: true, force: true }));
    const executable = join(directory, "sender");
    execFileSync("swiftc", [fileURLToPath(new URL("./move-hpke-sender.swift", import.meta.url)), "-o", executable], { timeout: 75_000 });
    const request = Object.fromEntries(Object.entries({ recipientKey, info, associatedData, plaintext })
      .map(([field, bytes]) => [field, bytes.toString("base64")]));
    const result = JSON.parse(execFileSync(executable, [], { input: JSON.stringify(request), timeout: 15_000 }));
    encapsulation = Buffer.from(result.encapsulation, "base64");
    ciphertext = Buffer.from(result.ciphertext, "base64");
  } else {
    const sender = await suite.createSenderContext({ recipientPublicKey: key.publicKey, info });
    encapsulation = Buffer.from(sender.enc);
    ciphertext = Buffer.from(await sender.seal(plaintext, associatedData));
  }
  const length = Buffer.alloc(4);
  length.writeUInt32BE(ciphertext.length);
  const frame = Buffer.concat([Buffer.from([1]), encapsulation, length, ciphertext]);

  const { outputFiles } = await build({
    stdin: { resolveDir: process.cwd(), contents: `
      import { importMoveTransferKey, openRecoverySection, openMoveSection } from "./src/move-hpke";
      import { verifyRecoveryEvidence } from "./src/move-recovery-evidence";
      import { verifyRecoveryManifest } from "./src/move-recovery-manifest";
      import { verifyRecoveryInboxFrame } from "./src/recovery-inbox";
      import { fromBase64Url, base64Url } from "./src/crypto";
      export default { async fetch(request) {
        const { artifact, binding, frame, privateKey, publicKey, live, manifest, scope, evidence, now, inbox } = await request.json();
        if (inbox) {
          return Response.json(await verifyRecoveryInboxFrame(inbox.body, inbox.account, inbox.generation,
            inbox.issuer, inbox.signingKey));
        }
        if (evidence) return Response.json(await verifyRecoveryEvidence(evidence, scope, now) ?? null);
        if (scope) return Response.json(await verifyRecoveryManifest(manifest, scope) ?? null);
        const key = await importMoveTransferKey(fromBase64Url(privateKey).buffer, publicKey);
        const plaintext = live
          ? await openMoveSection(key, binding, artifact.kind, fromBase64Url(frame))
          : await openRecoverySection(key, binding, artifact, fromBase64Url(frame));
        return Response.json(plaintext ? base64Url(plaintext) : null);
      } };
    ` },
    bundle: true, platform: "node", format: "esm", write: false,
  });
  const worker = new Miniflare(convertV4MiniflareOptions({
    modules: true, script: outputFiles[0].text, compatibilityDate: "2026-11-27", compatibilityFlags: ["nodejs_compat"],
  }));
  t.after(() => worker.dispose());
  async function open(overrides = {}) {
    const response = await worker.dispatchFetch("http://localhost/", {
      method: "POST",
      body: JSON.stringify({ artifact, binding, frame: frame.toString("base64url"), privateKey: privateKey.toString("base64url"),
        publicKey: recipientKey.toString("base64url"), ...overrides }),
    });
    assert.equal(response.status, 200, await response.clone().text());
    return response.json();
  }
  assert.equal(await open(), plaintext.toString("base64url"));
  for (const field of Object.keys(binding)) {
    assert.equal(await open({ binding: { ...binding, [field]: hash("different " + field) } }), null);
  }
  assert.equal(await open({ artifact: { ...artifact, kind: "membership" } }), null);
  assert.equal(await open({ artifact: { ...artifact, digest: hash("different bytes") } }), null);
  assert.equal(await open({ artifact: { ...artifact, byteCount: artifact.byteCount + 1 } }), null);
  assert.equal(await open({ artifact: { ...artifact, kind: "pendingOperations" } }), null);
  const tampered = Buffer.from(frame);
  tampered[tampered.length - 1] ^= 1;
  assert.equal(await open({ frame: tampered.toString("base64url") }), null);
  assert.equal(await open({ live: true }), null);

  await t.test("recovery inbox accepts the native signature only for the exact context", async () => {
    const privateKey = createPrivateKey({ key: Buffer.concat([
      Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.alloc(32, 0x11),
    ]), type: "pkcs8", format: "der" });
    const signingKey = createPublicKey(privateKey).export({ format: "jwk" }).x;
    const signature = Buffer.from(
      "a23f4aa9e2c47d4e6ba3a01efb3bf2b41496866988f18856bd32ea655857770e6" +
      "0e0828d14a0ab88dfbe58fcb1c78d1364d3e15c2162cad39782abccc2bda309", "hex");
    const frame = Buffer.concat([Buffer.from([1]), signature, Buffer.from([0, 42, 255])]);
    const body = { ciphertext: frame.toString("base64url"), expiresAt: 2_000_000_000_000,
      operationId: Buffer.alloc(16, 0x33).toString("base64url"),
      targetEndpointId: "1325b850c2871916eae203f0efc3c8987f64e5e3cdb27679e6d1fa97808357e6" };
    const inbox = { body, account: "a".repeat(64), generation: "b".repeat(64),
      issuer: hash(Buffer.from(signingKey, "base64url")), signingKey };
    async function verified(overrides = {}) {
      const response = await worker.dispatchFetch("http://localhost/", {
        method: "POST", body: JSON.stringify({ inbox: { ...inbox, ...overrides } }),
      });
      assert.equal(response.status, 200, await response.clone().text());
      return response.json();
    }
    assert.equal(await verified(), true);
    assert.equal(await verified({ generation: "c".repeat(64) }), false);
    assert.equal(await verified({ account: "d".repeat(64) }), false);
    assert.equal(await verified({ body: { ...body, targetEndpointId: inbox.issuer } }), false);
    assert.equal(await verified({ body: { ...body, ciphertext: plaintext.toString("base64url") } }), false);
  });

  await t.test("recovery manifest matches the Swift and Rust digest and excludes the source inbox", async () => {
    const scope = { account: "a".repeat(64), ticketDigest: "b".repeat(64) };
    const provenanceDigest = "d".repeat(64);
    const artifacts = [
      ["directory", "directory bytes"],
      ["enrollmentAllocations", "allocations"],
      ["membership", "membership"],
      ["relayConfiguration", "configuration"],
    ].map(([kind, bytes]) => ({ kind, provenanceDigest, byteCount: bytes.length, digest: hash(bytes), formatVersion: 1 }));
    const manifest = {
      ...scope, artifacts, membershipCheckpoint: { sequence: 1, digest: provenanceDigest },
      omittedSections: ["currentState", "inboxAcknowledgements", "pendingOperations", "routingProjection"],
    };
    async function verify(overrides = {}, expected = scope) {
      const response = await worker.dispatchFetch("http://localhost/", {
        method: "POST", body: JSON.stringify({ manifest: { ...manifest, ...overrides }, scope: expected }),
      });
      assert.equal(response.status, 200, await response.clone().text());
      return response.json();
    }
    const verified = await verify();
    assert.equal(verified.digest, "b5c7ce3746d1c15a5faeb9fc05db14d29487fb998b5f77d9c217d530919315a1");
    assert.deepEqual(verified.manifest, manifest);
    assert.equal(await verify({ artifacts: [{ ...artifacts[0], kind: "pendingOperations" }, ...artifacts.slice(1)] }), null);
    assert.equal(await verify({ omittedSections: manifest.omittedSections.slice(1) }), null);
    assert.equal(await verify({ membershipCheckpoint: { sequence: 0, digest: provenanceDigest } }), null);
    assert.equal(await verify({}, { ...scope, ticketDigest: hash("other ticket") }), null);
    const currentState = { ...artifacts[0], kind: "currentState" };
    const withState = await verify({
      artifacts: [currentState, ...artifacts], omittedSections: manifest.omittedSections.slice(1),
    });
    assert.equal(withState.manifest.artifacts[0].kind, "currentState");
    assert.notEqual(withState.digest, verified.digest);

    const authority = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
    const endpoint = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
    const publicKey = async key => Buffer.from(await crypto.subtle.exportKey("raw", key.publicKey)).toString("base64url");
    async function sign(purpose, fields, signer) {
      const statement = Buffer.from(JSON.stringify(fields));
      const message = Buffer.concat([Buffer.from("myterm-account-v1:" + purpose + "\0"), statement]);
      const signature = Buffer.from(await crypto.subtle.sign("Ed25519", signer.privateKey, message));
      return { envelope: { statement: statement.toString("base64url"), signature: signature.toString("base64url") },
        digest: hash(message) };
    }
    const evidenceScope = { ...scope, authorityKey: await publicKey(authority), previous: hash("source location"),
      sourceAccountId: "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49", sourceOrigin: "https://source.example", sourceSequence: 5 };
    const location = { locationDigest: evidenceScope.previous, locationSequence: evidenceScope.sourceSequence,
      relayAccountId: evidenceScope.sourceAccountId, relayOrigin: evidenceScope.sourceOrigin, requestId: hash("original request") };
    const deadline = 700_000;
    const now = 761_000;
    const stop = await sign("relay-write-lease-stop", { account: scope.account, deadline, ...location, stoppedAt: 100_000,
      ticketDigest: hash("expired original ticket") }, authority);
    const fenceFields = { account: scope.account, deadline, fencedAt: 760_001, ...location,
      stopDigest: stop.digest, ticketDigest: scope.ticketDigest };
    const fence = await sign("relay-write-fence", fenceFields, authority);
    const actor = await publicKey(endpoint);
    const consentFields = { acceptsPossibleLossOfNewerUpdates: true, account: scope.account, actor,
      fenceDigest: fence.digest, manifestDigest: verified.digest, membershipHead: provenanceDigest,
      membershipSequence: 1, ticketDigest: scope.ticketDigest };
    const consent = await sign("relay-move-recovery-consent", consentFields, endpoint);
    async function verifyEvidence(overrides = {}, expected = evidenceScope, clock = now) {
      const evidence = { manifest, stop: stop.envelope, fence: fence.envelope, consent: consent.envelope, ...overrides };
      const response = await worker.dispatchFetch("http://localhost/", {
        method: "POST", body: JSON.stringify({ evidence, scope: expected, now: clock }),
      });
      assert.equal(response.status, 200, await response.clone().text());
      return response.json();
    }
    const accepted = await verifyEvidence();
    assert.equal(accepted.actor, actor);
    assert.deepEqual(accepted.binding, { consentDigest: consent.digest, fenceDigest: fence.digest,
      manifestDigest: verified.digest, ticketDigest: scope.ticketDigest });
    assert.equal(await verifyEvidence({}, evidenceScope, fenceFields.fencedAt - 1), null);
    assert.equal(await verifyEvidence({}, { ...evidenceScope, sourceSequence: 6 }), null);
    const changedStop = await sign("relay-write-lease-stop", { account: scope.account, deadline, ...location, stoppedAt: 100_001,
      ticketDigest: hash("expired original ticket") }, authority);
    assert.equal(await verifyEvidence({ stop: changedStop.envelope }), null);
    const premature = await sign("relay-write-fence", { ...fenceFields, fencedAt: 760_000 }, authority);
    const prematureConsent = await sign("relay-move-recovery-consent", { ...consentFields, fenceDigest: premature.digest }, endpoint);
    assert.equal(await verifyEvidence({ fence: premature.envelope, consent: prematureConsent.envelope }), null);
    const unapprovedFence = await sign("relay-write-fence", fenceFields, endpoint);
    assert.equal(await verifyEvidence({ fence: unapprovedFence.envelope }), null);
    const declined = await sign("relay-move-recovery-consent", { ...consentFields, acceptsPossibleLossOfNewerUpdates: false }, endpoint);
    assert.equal(await verifyEvidence({ consent: declined.envelope }), null);
    const invalidSigner = await sign("relay-move-recovery-consent", consentFields, authority);
    assert.equal(await verifyEvidence({ consent: invalidSigner.envelope }), null);
    const changedManifest = { ...manifest, artifacts: [{ ...artifacts[0], digest: hash("changed bytes") }, ...artifacts.slice(1)] };
    assert.equal(await verifyEvidence({ manifest: changedManifest }), null);
  });
});
