import { maxOperationBytes, opaqueCiphertext } from "./account-storage";
import { base64Url, canonicalBase64, fromBase64Url, sha256, verifyEd25519 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { statementMessage } from "./move-reservation";

export async function verifyRecoveryInboxFrame(
  body: Record<string, unknown>, account: string, generation: string, issuerEndpointId: string, signingKey: string,
): Promise<boolean> {
  const { ciphertext, expiresAt, operationId, targetEndpointId } = body;
  if (!opaqueCiphertext(ciphertext, maxOperationBytes) || !canonicalBase64(operationId, 16) || !endpointId(targetEndpointId) ||
      !endpointId(account) || !endpointId(generation) || !endpointId(issuerEndpointId) ||
      typeof expiresAt !== "number" || !Number.isSafeInteger(expiresAt) || expiresAt < 1) return false;
  const frame = fromBase64Url(ciphertext);
  if (frame[0] !== 1 || frame.length <= 65) return false;
  const payloadDigest = await sha256(frame.subarray(65));
  const message = statementMessage("relay-recovery-inbox-entry", JSON.stringify({ account, expiresAt, generation,
    issuerEndpointId, operationId, payloadDigest, targetEndpointId }));
  return verifyEd25519(signingKey, base64Url(frame.subarray(1, 65)), message);
}
