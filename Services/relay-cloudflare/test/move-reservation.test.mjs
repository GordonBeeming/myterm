import assert from "node:assert/strict";
import { test } from "node:test";
import { action } from "./endpoint-fixture.mjs";
import {
  origin, hash, fixture, request, register, input,
} from "./move-reservation-fixture.mjs";

test("retained acknowledgement history keeps a restored destination occupied", async t => {
  const relay = await fixture(t);
  const owner = await register(relay);
  const { founder, account, body } = await input(t);
  const db = await relay.getD1Database("ACCOUNT_DB");
  const expiry = Date.now() + 60_000;
  // Preserve the D1 journal while the destination router still looks newly initialized.
  await db.batch([
    db.prepare(`INSERT INTO account_write_leases (account_id, anchor, authority_key, relay_origin, location_digest,
      location_sequence, adoption_challenge, adopted_at, expires_at) VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?)`)
      .bind(owner.accountId, account, founder.publicKey, origin, hash("fixture location"), "fixture", Date.now(), expiry),
    db.prepare("INSERT INTO pending_operations VALUES (?, 'issuer', 'operation', 'target', ?, 'fixture')").bind(owner.accountId, expiry),
    db.prepare("INSERT INTO inbox_acknowledgements VALUES (?, 'issuer', 'operation', 'target', ?)").bind(owner.accountId, expiry),
  ]);
  assert.equal(await db.prepare("SELECT 1 FROM pending_operations WHERE account_id = ?").bind(owner.accountId).first(), null);
  const response = await request(relay, "/v1/accounts/" + owner.accountId + "/move-reservation", body, owner.session);
  assert.equal(response.status, 409);
  assert.equal((await response.json()).error, "move_destination_unavailable");
  const genesis = await action(relay, origin, owner.accountId, account, founder, "genesis", {
    anchor: account, signingKey: founder.publicKey,
  }, owner.session);
  assert.equal(genesis.status, 409);
  assert.equal((await genesis.json()).error, "move_destination_unavailable");
});
