import { sha256 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { statementMessage } from "./move-reservation";

export const maximumChunkBytes = 48 * 1024;
const maximumChunks = 128;
export const maxMoveTransferBytes = maximumChunkBytes * maximumChunks;
export const moveChunkRequestLimit = Math.ceil(maximumChunkBytes * 4 / 3) + 1024;
export const maxMoveManifestEncodedBytes = 20_000;
const fieldNames = ["currentState", "directory", "enrollmentAllocations", "inboxAcknowledgements",
  "membership", "pendingOperations", "relayConfiguration", "routingProjection"];

export type Chunk = { digest: string; size: number };
export type Section = { checkpoint: string; digest: string; firstChunk: number; kind: string; lastChunk: number; records: number };
function record(value: unknown): Record<string, unknown> | undefined {
  if (value !== null && typeof value === "object" && !Array.isArray(value)) return value as Record<string, unknown>;
}

export function integer(value: unknown, minimum = 0): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= minimum;
}

export async function manifestSections(value: unknown, chunks: Chunk[], checkpoint: string): Promise<Section[] | undefined> {
  if (!Array.isArray(value) || value.length !== fieldNames.length) return undefined;
  const sections: Section[] = [];
  let next = 0;
  for (const [index, expected] of fieldNames.entries()) {
    const section = record(value[index]);
    if (!section || Object.keys(section).length !== 6) return undefined;
    const { digest, firstChunk, kind, lastChunk, records } = section;
    if (kind !== expected || section.checkpoint !== checkpoint || firstChunk !== next ||
        !integer(lastChunk, next) || lastChunk >= chunks.length || !integer(records) || !endpointId(digest)) return undefined;
    const sectionManifest = statementMessage("relay-move-source-section", JSON.stringify(chunks.slice(next, lastChunk + 1)));
    if (digest !== await sha256(sectionManifest)) return undefined;
    sections.push({ checkpoint, digest, firstChunk, kind, lastChunk, records });
    next = lastChunk + 1;
  }
  return next === chunks.length ? sections : undefined;
}

export function manifestChunks(value: unknown, minimum = fieldNames.length): Chunk[] | undefined {
  if (!Array.isArray(value) || value.length < minimum || value.length > maximumChunks) return undefined;
  const chunks: Chunk[] = [];
  for (const input of value) {
    const chunk = record(input);
    if (!chunk || Object.keys(chunk).length !== 2) return undefined;
    const { digest, size } = chunk;
    if (!endpointId(digest) || !integer(size, 1) || size > maximumChunkBytes) return undefined;
    chunks.push({ digest, size });
  }
  return chunks;
}
