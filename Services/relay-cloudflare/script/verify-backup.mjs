import { build } from "esbuild";
import { parseArgs } from "node:util";
import { fileURLToPath } from "node:url";

const maxR2Object = 2 * 1024 * 1024 + 28;
const r2ListPageSize = 128;
const maxR2ListPages = 128;

function reject() {
  throw new Error("relay_backup_verification_failed");
}

async function boundedBody(response, size) {
  if (!Number.isSafeInteger(size) || size < 0 || size > maxR2Object || !response.body) reject();
  const result = new Uint8Array(size);
  const reader = response.body.getReader();
  let offset = 0;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      if (offset + value.byteLength > size) reject();
      result.set(value, offset);
      offset += value.byteLength;
    }
    if (offset !== size) reject();
    return result.buffer;
  } finally {
    await reader.cancel();
  }
}

export function readOnlyBucket(accountId, bucket, token, fetchObject = fetch) {
  const base = "https://api.cloudflare.com/client/v4/accounts/" + accountId + "/r2/buckets/" + bucket + "/objects";
  const request = (url) => fetchObject(url, {
    headers: { Authorization: "Bearer " + token, "Accept-Encoding": "gzip" },
    redirect: "error",
    signal: AbortSignal.timeout(15_000),
  });
  return {
    async head(key) {
      const url = new URL(base);
      url.searchParams.set("prefix", key);
      url.searchParams.set("per_page", String(r2ListPageSize));
      const seenCursors = new Set();
      // A chunk number can share its prefix with other keys, and R2 can return those first.
      for (let page = 0; page < maxR2ListPages; page++) {
        const response = await request(url);
        if (!response.ok) reject();
        const result = await response.json();
        const entries = result?.result;
        if (result?.success !== true || !Array.isArray(entries) || entries.length > r2ListPageSize ||
            entries.some(entry => typeof entry?.key !== "string" || !entry.key.startsWith(key))) reject();
        const exact = entries.filter(entry => entry.key === key);
        if (exact.length > 1) reject();
        const entry = exact[0];
        if (entry) {
          if (!Number.isSafeInteger(entry.size) || entry.size < 0 || typeof entry.etag !== "string") reject();
          return { size: entry.size, etag: entry.etag, customMetadata: entry.custom_metadata };
        }
        const pageInfo = result.result_info;
        if (pageInfo !== undefined && (!pageInfo || typeof pageInfo !== "object" || Array.isArray(pageInfo))) reject();
        const truncated = pageInfo?.is_truncated;
        const cursor = pageInfo?.cursor;
        // R2 can omit pagination metadata on a short terminal page.
        if (truncated === false || (truncated === undefined && entries.length < r2ListPageSize &&
            (cursor === undefined || cursor === ""))) return null;
        if (truncated !== true || typeof cursor !== "string" ||
            !/^[!-~]{1,2048}$/.test(cursor) || seenCursors.has(cursor)) reject();
        seenCursors.add(cursor);
        url.searchParams.set("cursor", cursor);
      }
      reject();
    },
    async get(key) {
      const metadata = await this.head(key);
      if (!metadata) return null;
      const response = await request(base + "/" + key.split("/").map(encodeURIComponent).join("/"));
      const etag = response.headers.get("ETag");
      // Cloudflare's REST edge appends a suffix for gzip. Fetch decodes the body before the size check.
      const gzip = response.headers.get("Content-Encoding") === "gzip" && etag === `"${metadata.etag}-gzip"`;
      if (!response.ok || (etag !== `"${metadata.etag}"` && !gzip)) reject();
      const body = await boundedBody(response, metadata.size);
      const text = () => new TextDecoder().decode(body);
      return { ...metadata, arrayBuffer: () => body, text, json: () => JSON.parse(text()) };
    },
  };
}

async function main() {
  const { values } = parseArgs({
    options: {
      "account-id": { type: "string" },
      "control-bucket": { type: "string" },
      "export-bucket": { type: "string" },
      "key-bucket": { type: "string" },
      "origin": { type: "string" },
      "hour": { type: "string" },
      "schema": { type: "string" },
      "protocol": { type: "string" },
    },
  });
  const { "account-id": accountId, "control-bucket": control, "export-bucket": exports, "key-bucket": keys,
    "origin": origin } = values;
  const schema = Number(values.schema);
  const protocol = Number(values.protocol);
  const hour = Date.parse(values.hour);
  const buckets = [control, exports, keys];
  if (!/^[a-f0-9]{32}$/.test(accountId ?? "") || !buckets.every(bucket => /^[a-z0-9][a-z0-9-]{1,62}[a-z0-9]$/.test(bucket ?? "")) ||
      new Set(buckets).size !== buckets.length || !/^\d{4}-\d{2}-\d{2}T\d{2}:00:00Z$/.test(values.hour ?? "") ||
      !Number.isSafeInteger(hour) || !URL.canParse(origin) || new URL(origin).origin !== origin ||
      !Number.isSafeInteger(schema) || schema < 1 || !Number.isSafeInteger(protocol) || protocol < 1) reject();
  const token = process.env.CLOUDFLARE_API_TOKEN;
  const wrappingKey = process.env.RELAY_BACKUP_WRAPPING_KEY;
  if (!token || !wrappingKey) reject();
  const { outputFiles } = await build({
    entryPoints: [fileURLToPath(new URL("../src/backup-verification.ts", import.meta.url))],
    bundle: true, format: "esm", platform: "node", write: false,
  });
  const { verifyRestoreArchive } = await import("data:text/javascript;base64," + Buffer.from(outputFiles[0].text).toString("base64"));
  const result = await verifyRestoreArchive({
    control: readOnlyBucket(accountId, control, token),
    exports: readOnlyBucket(accountId, exports, token),
    keys: readOnlyBucket(accountId, keys, token),
    wrappingKey, previousWrappingKey: process.env.RELAY_BACKUP_PREVIOUS_WRAPPING_KEY,
  }, hour, { deployment: origin, schema, protocol }, Date.now, () => {});
  console.log(JSON.stringify({ result: "verified", ...result }));
}

if (import.meta.main ?? (process.argv[1] === fileURLToPath(import.meta.url))) {
  try {
    await main();
  } catch (cause) {
    // Provider failures and parser errors can include sensitive record names or addresses.
    const supportedCodes = new Set(["relay_restore_newer_state_missing", "relay_restore_state_evidence_unavailable",
      "relay_restore_newer_inbox_missing", "relay_restore_newer_lease_missing", "relay_restore_acknowledgement_evidence_missing"]);
    console.error(JSON.stringify({ result: "failed", error: supportedCodes.has(cause?.code)
      ? cause.code : "relay_backup_verification_failed" }));
    process.exitCode = 1;
  }
}
