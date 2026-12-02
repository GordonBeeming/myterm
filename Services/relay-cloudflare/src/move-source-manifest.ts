import { sha256, utf8 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { error, json } from "./http";
import { manifestChunks, manifestSections, maxMoveManifestEncodedBytes } from "./move-manifest";
import { signSourceMove, statementMessage } from "./move-reservation";
import { sourceFence, sourceFenceStatement, type SourceFence } from "./move-source";
import { sourceRelayStorageDigests } from "./move-source-storage";

export const maxSourceManifestRequestBytes = 24 * 1024;

type Scope = { account: string; accountId: string; actor: string; origin: string };

export async function sourceMoveManifest(
  db: D1Database, control: R2Bucket, scope: Scope, body: Record<string, unknown>,
  routingRecords: (fence: SourceFence) => number | undefined, current: () => boolean,
): Promise<Response> {
  const { account, accountId, actor, origin } = scope;
  const { requestId, ticketDigest } = body;
  if (Object.keys(body).length !== 5 || !endpointId(requestId) || !endpointId(ticketDigest)) {
    return error(400, "invalid_source_move_manifest");
  }
  const fence = await sourceFence(db, accountId);
  if (!fence || fence.account_anchor !== account || fence.source_origin !== origin || fence.issuer_endpoint_id !== actor ||
      fence.request_id !== requestId || fence.ticket_digest !== ticketDigest || fence.ticket_expiry <= Date.now()) {
    return error(409, "source_move_manifest_unavailable");
  }

  const chunks = manifestChunks(body.chunks);
  const sections = chunks && await manifestSections(body.sections, chunks, fence.membership_head);
  if (!sections || !chunks) return error(400, "invalid_source_move_manifest");
  const counts = new Map(sections.map(section => [section.kind, section.records]));
  const acknowledged = counts.get("inboxAcknowledgements");
  const routing = routingRecords(fence);
  if (routing === undefined || counts.get("routingProjection") !== routing ||
      counts.get("currentState") !== (fence.state_revision ? 1 : 0) ||
      counts.get("pendingOperations") !== fence.pending_operations ||
      counts.get("membership") !== fence.membership_sequence + 1 || counts.get("directory") !== 1 ||
      counts.get("relayConfiguration") !== 1 || acknowledged === undefined) {
    return error(409, "source_move_manifest_checkpoint_mismatch");
  }

  const frozen = await db.prepare(`SELECT COALESCE((SELECT revision FROM opaque_account_state WHERE account_id = ?), 0) AS revision,
    (SELECT COUNT(*) FROM pending_operations WHERE account_id = ?) AS pending`)
    .bind(accountId, accountId).first<{ revision: number; pending: number }>();
  if (frozen?.revision !== fence.state_revision || frozen.pending !== fence.pending_operations) {
    return error(409, "source_move_manifest_checkpoint_mismatch");
  }
  const relayStorageDigests = await sourceRelayStorageDigests(db, control, accountId, fence, acknowledged);
  if (!relayStorageDigests) return error(409, "source_move_manifest_checkpoint_mismatch");

  const fenceDigest = await sha256(statementMessage("relay-move-source-fence", sourceFenceStatement(accountId, fence)));
  const text = JSON.stringify({ account, authorizationDigest: fence.authorization_digest, chunks, fenceDigest,
    membershipHead: fence.membership_head, membershipSequence: fence.membership_sequence, previous: fence.location_digest,
    relayStorageDigests, requestId, sections, sourceAccountId: accountId, sourceOrigin: origin, ticketDigest });
  if (Math.ceil(utf8(text).byteLength * 4 / 3) > maxMoveManifestEncodedBytes) return error(400, "invalid_source_move_manifest");

  // Only the frozen relay-owned records are opened here. Private sections still remain opaque to the source.
  const manifest = await signSourceMove(control, origin, fence.source_signing_key, "relay-move-source-manifest", text);
  const latest = await sourceFence(db, accountId);
  if (!current() || latest?.finish_digest !== fence.finish_digest || fence.ticket_expiry <= Date.now() ||
      routingRecords(fence) !== routing) return error(409, "source_move_manifest_unavailable");
  return json(manifest);
}
