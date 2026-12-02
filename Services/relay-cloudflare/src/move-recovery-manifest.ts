import { sha256 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { integer, maxMoveTransferBytes } from "./move-manifest";
import { statementMessage } from "./move-reservation";

const requiredSections = ["directory", "enrollmentAllocations", "membership", "relayConfiguration"];
const requiredOmissions = ["inboxAcknowledgements", "pendingOperations", "routingProjection"];

export type RecoverySectionArtifact = {
  byteCount: number;
  digest: string;
  formatVersion: number;
  kind: string;
  provenanceDigest: string;
};

function record(value: unknown): Record<string, unknown> | undefined {
  if (value !== null && typeof value === "object" && !Array.isArray(value)) return value as Record<string, unknown>;
}

export async function verifyRecoveryManifest(value: unknown, scope: { account: string; ticketDigest: string }) {
  const input = record(value);
  if (!input || Object.keys(input).length !== 5) return undefined;
  const { account, artifacts, omittedSections, ticketDigest } = input;
  const checkpoint = record(input.membershipCheckpoint);
  if (!endpointId(account) || account !== scope.account || !endpointId(ticketDigest) || ticketDigest !== scope.ticketDigest ||
      !checkpoint || Object.keys(checkpoint).length !== 2 || !endpointId(checkpoint.digest) ||
      !integer(checkpoint.sequence) || checkpoint.sequence >= Number.MAX_SAFE_INTEGER ||
      ((checkpoint.sequence === 0) !== (checkpoint.digest === account)) ||
      !Array.isArray(artifacts) || !Array.isArray(omittedSections)) return undefined;

  const hasCurrentState = record(artifacts[0])?.kind === "currentState";
  const expectedSections = hasCurrentState ? ["currentState", ...requiredSections] : requiredSections;
  const expectedOmissions = hasCurrentState ? requiredOmissions : ["currentState", ...requiredOmissions];
  if (artifacts.length !== expectedSections.length || omittedSections.length !== expectedOmissions.length ||
      expectedOmissions.some((kind, index) => omittedSections[index] !== kind)) return undefined;

  const verifiedArtifacts: RecoverySectionArtifact[] = [];
  for (const [index, kind] of expectedSections.entries()) {
    const artifact = record(artifacts[index]);
    if (!artifact || Object.keys(artifact).length !== 5 || artifact.kind !== kind) return undefined;
    const { byteCount, digest, formatVersion, provenanceDigest } = artifact;
    if (!integer(byteCount, 1) || byteCount > maxMoveTransferBytes || formatVersion !== 1 ||
        !endpointId(digest) || !endpointId(provenanceDigest)) return undefined;
    verifiedArtifacts.push({ byteCount, digest, formatVersion, kind, provenanceDigest });
  }

  const membershipCheckpoint = { digest: checkpoint.digest, sequence: checkpoint.sequence };
  const manifest = { account, artifacts: verifiedArtifacts, membershipCheckpoint, omittedSections: expectedOmissions, ticketDigest };
  const digest = await sha256(statementMessage("relay-move-recovery-manifest", JSON.stringify(manifest)));
  return { manifest, digest };
}
