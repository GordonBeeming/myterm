import { Aes256Gcm, CipherSuite, DhkemP256HkdfSha256, HkdfSha256 } from "@hpke/core";
import { canonicalBase64, fromBase64Url, sha256 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { maxMoveTransferBytes } from "./move-manifest";
import type { RecoverySectionArtifact } from "./move-recovery-manifest";
import { statementMessage } from "./move-reservation";

const suite = new CipherSuite({ aead: new Aes256Gcm(), kem: new DhkemP256HkdfSha256(), kdf: new HkdfSha256() });
const version = 1;
const encapsulationLength = 65;
const bodyOffset = 1 + encapsulationLength + 4;
const tagLength = 16;
const info = statementMessage("relay-move-section-hpke", "");
const recoveryInfo = statementMessage("relay-move-recovery-section-hpke", "");
export const recoveryFrameSize = (plaintextSize: number) => bodyOffset + plaintextSize + tagLength;

export type MoveSectionBinding = {
  account: string;
  authorizationDigest: string;
  destinationAccountId: string;
  destinationOrigin: string;
  fenceDigest: string;
  previous: string;
  requestId: string;
  sourceAccountId: string;
  sourceOrigin: string;
  ticketDigest: string;
};

function associatedData(binding: MoveSectionBinding, section: string): Uint8Array<ArrayBuffer> {
  const { account, authorizationDigest, destinationAccountId, destinationOrigin, fenceDigest, previous, requestId,
    sourceAccountId, sourceOrigin, ticketDigest } = binding;
  return statementMessage("relay-move-section-aad", JSON.stringify({ account, authorizationDigest, destinationAccountId,
    destinationOrigin, fenceDigest, previous, requestId, section, sourceAccountId, sourceOrigin, ticketDigest }));
}

export async function sealMoveSection(publicKey: string, binding: MoveSectionBinding, section: string,
                                      plaintext: Uint8Array<ArrayBuffer>): Promise<Uint8Array<ArrayBuffer>> {
  if (!canonicalBase64(publicKey, encapsulationLength)) throw new Error("invalid_move_transfer_key");
  const recipientPublicKey = await suite.kem.deserializePublicKey(fromBase64Url(publicKey));
  const sender = await suite.createSenderContext({ recipientPublicKey, info });
  const ciphertext = new Uint8Array(await sender.seal(plaintext, associatedData(binding, section)));
  const frame = new Uint8Array(bodyOffset + ciphertext.byteLength);
  frame[0] = version;
  frame.set(new Uint8Array(sender.enc), 1);
  new DataView(frame.buffer).setUint32(1 + encapsulationLength, ciphertext.byteLength);
  frame.set(ciphertext, bodyOffset);
  return frame;
}

export async function importMoveTransferKey(key: ArrayBuffer, publicBytes: string): Promise<CryptoKeyPair> {
  if (!canonicalBase64(publicBytes, encapsulationLength)) throw new Error("invalid_move_transfer_key");
  const privateKey = await crypto.subtle.importKey("pkcs8", key, { name: "ECDH", namedCurve: "P-256" }, false, ["deriveBits"]);
  const publicKey = await suite.kem.deserializePublicKey(fromBase64Url(publicBytes));
  return { privateKey, publicKey };
}

export async function openMoveSection(recipientKey: CryptoKeyPair, binding: MoveSectionBinding, section: string,
                                      frame: Uint8Array<ArrayBuffer>): Promise<Uint8Array<ArrayBuffer> | undefined> {
  return openFrame(recipientKey, frame, info, associatedData(binding, section));
}

export type RecoverySectionBinding = {
  consentDigest: string;
  fenceDigest: string;
  manifestDigest: string;
  ticketDigest: string;
};

export async function openRecoverySection(
  recipientKey: CryptoKeyPair, binding: RecoverySectionBinding,
  artifact: Omit<RecoverySectionArtifact, "provenanceDigest">, frame: Uint8Array<ArrayBuffer>,
): Promise<Uint8Array<ArrayBuffer> | undefined> {
  const { consentDigest, fenceDigest, manifestDigest, ticketDigest } = binding;
  const { byteCount, digest, formatVersion, kind: section } = artifact;
  if (!endpointId(consentDigest) || !endpointId(fenceDigest) || !endpointId(manifestDigest) || !endpointId(ticketDigest) ||
      !endpointId(digest) || formatVersion !== 1 || !Number.isSafeInteger(byteCount) ||
      byteCount < 1 || byteCount > maxMoveTransferBytes || frame.byteLength !== recoveryFrameSize(byteCount) ||
      !["currentState", "directory", "enrollmentAllocations", "membership", "relayConfiguration"].includes(section)) {
    return undefined;
  }
  const aad = statementMessage("relay-move-recovery-section-aad",
    JSON.stringify({ consentDigest, fenceDigest, manifestDigest, section, ticketDigest }));
  const plaintext = await openFrame(recipientKey, frame, recoveryInfo, aad);
  if (!plaintext || plaintext.byteLength !== byteCount || await sha256(plaintext) !== digest) return undefined;
  return plaintext;
}

async function openFrame(
  recipientKey: CryptoKeyPair, frame: Uint8Array<ArrayBuffer>, info: Uint8Array<ArrayBuffer>, aad: Uint8Array<ArrayBuffer>,
): Promise<Uint8Array<ArrayBuffer> | undefined> {
  if (frame[0] !== version || frame.byteLength < bodyOffset + tagLength || frame[1] !== 4 ||
      new DataView(frame.buffer, frame.byteOffset, frame.byteLength).getUint32(1 + encapsulationLength) !== frame.length - bodyOffset) {
    return undefined;
  }
  try {
    const recipient = await suite.createRecipientContext({ recipientKey, enc: frame.subarray(1, 1 + encapsulationLength), info });
    return new Uint8Array(await recipient.open(frame.subarray(bodyOffset), aad));
  } catch {
    return undefined;
  }
}
