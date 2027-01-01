import { test } from "node:test";
import {
  longDestinationOrigin, preparedDestination,
} from "./move-stage-fixture.mjs";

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
