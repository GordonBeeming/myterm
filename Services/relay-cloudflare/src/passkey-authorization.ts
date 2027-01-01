import { base64Url, canonicalBase64, randomToken, sha256, utf8 } from "./crypto";
import { accountDeletion } from "./account-suppression";
import { error, json, RelayRequestError } from "./http";

const redirectUris = new Set([
  "myterm-companion://auth/callback",
  "myterm-companion-dev://auth/callback",
  "myterm://companion-auth/callback",
  "myterm-dev://companion-auth/callback",
]);

// A command-line sign-in listens on this computer only, on a port picked for that one attempt. The
// address is matched exactly, so no other spelling of this host, path or port gets through.
const loopbackRedirect = /^http:\/\/127\.0\.0\.1:([1-9][0-9]{3,4})\/callback$/;

function allowedRedirect(redirectUri: string): boolean {
  if (redirectUris.has(redirectUri)) return true;
  const port = Number(loopbackRedirect.exec(redirectUri)?.[1]);
  return port >= 1024 && port <= 65535;
}

export type NativeAuthorization = { codeChallenge: string; redirectUri: string };

export function nativeAuthorization(value: unknown): NativeAuthorization | null {
  if (value === undefined) return null;
  if (!value || typeof value !== "object" ||
      !("codeChallenge" in value) || !canonicalBase64(value.codeChallenge, 32) ||
      !("redirectUri" in value) || typeof value.redirectUri !== "string" || !allowedRedirect(value.redirectUri)) {
    throw new RelayRequestError(400, "invalid_authorization_request");
  }
  return { codeChallenge: value.codeChallenge, redirectUri: value.redirectUri };
}

export function validateBrowserRequest(query: URLSearchParams): void {
  for (const key of ["state", "code_challenge", "code_challenge_method", "redirect_uri"]) {
    if (query.getAll(key).length !== 1) throw new RelayRequestError(400, "invalid_authorization_request");
  }
  if (!canonicalBase64(query.get("state"), 32) || query.get("code_challenge_method") !== "S256") {
    throw new RelayRequestError(400, "invalid_authorization_request");
  }
  nativeAuthorization({ codeChallenge: query.get("code_challenge"), redirectUri: query.get("redirect_uri") });
}

export async function exchangePasskeyCode(
  env: Env, body: Record<string, unknown>, sessionLifetime: number,
): Promise<Response> {
  const { code, codeVerifier, redirectUri } = body;
  if (!canonicalBase64(code, 32) || typeof codeVerifier !== "string" ||
      !/^[A-Za-z0-9._~-]{43,128}$/.test(codeVerifier) ||
      typeof redirectUri !== "string" || !allowedRedirect(redirectUri)) {
    return error(400, "invalid_authorization_exchange");
  }
  const session = randomToken();
  const [codeHash, verifierHash, sessionHash] = await Promise.all([
    sha256(utf8(code)),
    crypto.subtle.digest("SHA-256", utf8(codeVerifier)),
    sha256(utf8(session)),
  ]);
  const codeChallenge = base64Url(new Uint8Array(verifierHash));
  const usableCode = "code_hash = ? AND code_challenge = ? AND redirect_uri = ? AND expires_at > unixepoch('subsec') * 1000";
  const candidate = await env.ACCOUNT_DB.prepare(
    `SELECT account_id FROM passkey_authorization_codes WHERE ${usableCode}`,
  ).bind(codeHash, codeChallenge, redirectUri).first<{ account_id: string }>();
  if (!candidate || await accountDeletion(env.SECURITY_CONTROL, candidate.account_id)) {
    return error(401, "invalid_authorization_code");
  }

  const expiresAt = Date.now() + sessionLifetime;
  const records = await env.ACCOUNT_DB.batch<{ account_id: string }>([
    env.ACCOUNT_DB.prepare(
      "INSERT INTO login_sessions(token_hash, account_id, expires_at) " +
      "SELECT ?, account_id, ? FROM passkey_authorization_codes " +
      `WHERE ${usableCode} AND account_id = ?`,
    ).bind(sessionHash, expiresAt, codeHash, codeChallenge, redirectUri, candidate.account_id),
    env.ACCOUNT_DB.prepare(
      "DELETE FROM passkey_authorization_codes " +
      "WHERE code_hash = ? AND EXISTS (SELECT 1 FROM login_sessions WHERE token_hash = ?) RETURNING account_id",
    ).bind(codeHash, sessionHash),
  ]);
  const accountId = records[1]?.results[0]?.account_id;
  return accountId && !await accountDeletion(env.SECURITY_CONTROL, accountId)
    ? json({ accountId, session, expiresAt }) : error(401, "invalid_authorization_code");
}
