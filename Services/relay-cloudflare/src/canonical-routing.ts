import { canonicalBase64, fromBase64Url, sha256, utf8, verifyEd25519 } from "./crypto";
import { endpointId } from "./endpoint-proof";

type Purpose = "genesis" | "relay-location" | "relay-routing-authorization" | "relay-routing-removal-page";

type Scope = {
  anchor: string;
  founderKey: string;
  origin: string;
  accountId: string;
  location?: { digest: string; sequence: number };
};

type GrantScope = Scope & {
  actor: string;
  routeKey: string;
  nonce: string;
};

export type RoutingCheckpoint = { digest: string; sequence: number };
export type VerifiedRoutingAuthorization = {
  endpointId: string;
  membershipSequence: number;
  membershipHead: string;
  locationSequence: number;
  locationDigest: string;
  role: "client" | "server";
};
type RoutingRemoval = { endpointId: string; sequence: number };
export type RoutingRemovalPage = {
  account: string;
  after: RoutingCheckpoint;
  locationDigest: string;
  locationSequence: number;
  removals: RoutingRemoval[];
  through: RoutingCheckpoint;
};
export const maxRoutingRemovalRequestBytes = 16 * 1024;

function record(value: unknown): Record<string, unknown> | undefined {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return undefined;
  return value as Record<string, unknown>;
}

function unpack(value: unknown, purpose: Purpose, maxEncodedLength = 2048) {
  const envelope = record(value);
  if (!envelope || Object.keys(envelope).length !== 2 || !canonicalBase64(envelope.signature, 64)) return undefined;
  const encoded = envelope.statement;
  if (typeof encoded !== "string" || encoded.length > maxEncodedLength || !/^[A-Za-z0-9_-]+$/.test(encoded)) return undefined;
  try {
    const raw = fromBase64Url(encoded);
    if (!canonicalBase64(encoded, raw.length)) return undefined;
    const text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(raw);
    const fields = record(JSON.parse(text));
    if (fields) return { fields, text, message: utf8(`myterm-account-v1:${purpose}\0${text}`), signature: envelope.signature };
  } catch {
    // Signed statements are untrusted until their exact encoding and signature both match.
    return undefined;
  }
}

export async function verifyRoutingScope(body: Record<string, unknown>, scope: Scope) {
  const genesis = unpack(body.genesis, "genesis");
  if (!genesis) return undefined;
  const { authority, firstClient, nonce: genesisNonce } = genesis.fields;
  if (!canonicalBase64(authority, 32) || firstClient !== scope.founderKey || authority === firstClient ||
      !canonicalBase64(genesisNonce, 32) ||
      genesis.text !== JSON.stringify({ authority, firstClient, nonce: genesisNonce }) ||
      await sha256(genesis.message) !== scope.anchor ||
      !await verifyEd25519(scope.founderKey, genesis.signature, genesis.message)) return undefined;

  const location = unpack(body.location, "relay-location");
  if (!location) return undefined;
  const { account, relayAccountId, relayOrigin, previous } = location.fields;
  const locationSequence = scope.location?.sequence ?? 0;
  if (account !== scope.anchor || relayAccountId !== scope.accountId || relayOrigin !== scope.origin ||
      !endpointId(previous) || (locationSequence === 0) !== (previous === account) ||
      location.text !== JSON.stringify({ account, previous, relayAccountId, relayOrigin, sequence: locationSequence }) ||
      !await verifyEd25519(authority, location.signature, location.message)) return undefined;
  const locationDigest = await sha256(location.message);
  if (scope.location && scope.location.digest !== locationDigest) return undefined;
  return { authority, firstClient, account, relayAccountId, relayOrigin, locationSequence, locationDigest };
}

export async function verifyCanonicalRoute(
  body: Record<string, unknown>, scope: GrantScope,
): Promise<VerifiedRoutingAuthorization | undefined> {
  if (Object.keys(body).length !== 5) return undefined;
  const verified = await verifyRoutingScope(body, scope);
  if (!verified) return undefined;
  const { authority, firstClient, account, relayAccountId, relayOrigin, locationSequence } = verified;

  const authorization = unpack(body.authorization, "relay-routing-authorization");
  if (!authorization) return undefined;
  const { request: requestValue, locationDigest, membershipHead, membershipSequence, role } = authorization.fields;
  const request = record(requestValue);
  const key = request?.endpoint;
  if (key !== scope.routeKey || (key === firstClient && (locationSequence === 0 || role !== "client")) || key === authority ||
      !endpointId(locationDigest) || !endpointId(membershipHead) ||
      typeof membershipSequence !== "number" || !Number.isSafeInteger(membershipSequence) || membershipSequence <= 0 ||
      locationDigest !== verified.locationDigest || (role !== "client" && role !== "server")) return undefined;

  const canonical = {
    locationDigest, locationSequence, membershipHead, membershipSequence,
    request: { account, challenge: scope.nonce, endpoint: key, relayAccountId, relayOrigin },
    role,
  };
  if (authorization.text !== JSON.stringify(canonical) ||
      !await verifyEd25519(authority, authorization.signature, authorization.message)) return undefined;

  return { endpointId: scope.actor, membershipSequence, membershipHead, locationSequence, locationDigest, role };
}

function sequence(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

function checkpoint(value: unknown): RoutingCheckpoint | undefined {
  const fields = record(value);
  if (!fields || !endpointId(fields.digest) || !sequence(fields.sequence)) return undefined;
  return { digest: fields.digest, sequence: fields.sequence };
}

export async function verifyRoutingRemovalPage(body: Record<string, unknown>, scope: Scope) {
  if (Object.keys(body).length !== (body.page === undefined ? 2 : 3)) return undefined;
  const verified = await verifyRoutingScope(body, scope);
  if (!verified) return undefined;
  const { account, authority, locationDigest, locationSequence } = verified;
  if (body.page === undefined) return { locationDigest, locationSequence, page: undefined };

  const envelope = unpack(body.page, "relay-routing-removal-page", 12 * 1024);
  if (!envelope) return undefined;
  const after = checkpoint(envelope.fields.after);
  const through = checkpoint(envelope.fields.through);
  const candidates = envelope.fields.removals;
  if (!after || !through || through.sequence < after.sequence || through.sequence - after.sequence > 64 ||
      (through.sequence === after.sequence) !== (through.digest === after.digest) ||
      !Array.isArray(candidates) || candidates.length > through.sequence - after.sequence) return undefined;

  const removals: RoutingRemoval[] = [];
  let previous = after.sequence;
  for (const candidate of candidates) {
    const fields = record(candidate);
    if (!fields || !endpointId(fields.endpointId) || !sequence(fields.sequence) ||
        fields.sequence <= previous || fields.sequence > through.sequence) return undefined;
    removals.push({ endpointId: fields.endpointId, sequence: fields.sequence });
    previous = fields.sequence;
  }
  const page: RoutingRemovalPage = { account, after, locationDigest, locationSequence, removals, through };
  if (envelope.text !== JSON.stringify(page) ||
      !await verifyEd25519(authority, envelope.signature, envelope.message)) return undefined;

  return { locationDigest, locationSequence, page };
}
