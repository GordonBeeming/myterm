// offline: relay
import assert from "node:assert/strict";
import { createPrivateKey, verify } from "node:crypto";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { action, Endpoint } from "./endpoint-fixture.mjs";
import {
  sourceOrigin, destinationOrigin, hash, message, digest, unpack, signed, post, preparedDestination,
} from "./move-stage-fixture.mjs";

const outlive = (expiresAt) => delay(Math.max(0, expiresAt - Date.now()) + 10);

test("destination prepares exact opaque chunks without granting access and retains recovery across expiry", { timeout: 120_000 }, async t => {
  const { router, staged, abortBody, sourceSigner, ordering, ticketDigest, genesisRoute } = await preparedDestination(t, false, {}, undefined, undefined, undefined, outlive);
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
    ticketDigest } = await preparedDestination(t, false, { RELAY_MOVE_FORWARDING_SECONDS: "8", RELAY_WRITE_LEASES_READY: "1" },
      undefined, undefined, undefined, outlive);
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
