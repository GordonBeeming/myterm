import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import { origin, setUp } from "./account-fixture.mjs";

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
