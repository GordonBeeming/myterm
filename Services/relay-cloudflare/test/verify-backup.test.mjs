import assert from "node:assert/strict";
import { createServer } from "node:http";
import { once } from "node:events";
import { test } from "node:test";
import { gzipSync } from "node:zlib";
import { readOnlyBucket } from "../script/verify-backup.mjs";

test("R2 verification fetches only an exact listed key and validates raw and gzip responses", async t => {
  const key = "fixtures/opaque-data";
  const missingKey = key + ".part";
  const fixture = { witness: "synthetic archive bytes".repeat(20) };
  const data = Buffer.from(JSON.stringify(fixture));
  const etag = "a".repeat(32);
  const listed = { key, etag, size: data.length };
  const entries = [{ ...listed, key: missingKey + ".metadata" }, listed];
  const raw = { body: data, headers: { ETag: `"${etag}"` } };
  const gzip = { body: gzipSync(data), headers: { ETag: `"${etag}-gzip"`, "Content-Encoding": "gzip" } };
  let object = raw;
  let ignorePageSize = false;
  const listRequests = [];
  const objectRequests = [];
  const server = createServer((request, response) => {
    const localURL = new URL(request.url, "http://localhost");
    const prefix = localURL.searchParams.get("prefix");
    if (prefix !== null) {
      const pageSize = localURL.searchParams.get("per_page");
      listRequests.push({ pageSize, limit: localURL.searchParams.get("limit") });
      const matches = entries.filter(entry => entry.key.startsWith(prefix));
      const result = ignorePageSize ? Array(129).fill(matches[0]) : matches;
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify({ success: true, result }));
      return;
    }
    objectRequests.push(request.headers["accept-encoding"]);
    response.writeHead(200, object.headers);
    response.end(object.body);
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => new Promise(resolve => server.close(resolve)));
  const localOrigin = `http://127.0.0.1:${server.address().port}`;
  const bucket = readOnlyBucket("0".repeat(32), "fixture-bucket", "fixture-token", (url, options) => {
    const remote = new URL(url);
    return fetch(localOrigin + remote.pathname + remote.search, options);
  });
  for (const representation of [raw, gzip]) {
    object = representation;
    const result = await bucket.get(key);
    assert.equal(result.etag, etag);
    assert.deepEqual(Buffer.from(result.arrayBuffer()), data);
    assert.equal(await result.text(), data.toString());
    assert.deepEqual(await result.json(), fixture);
  }

  const differentTag = { ...gzip, headers: { ...gzip.headers, ETag: `"${"b".repeat(32)}-gzip"` } };
  const falselySuffixed = { ...raw, headers: { ETag: `"${etag}-gzip"` } };
  const wrongLength = { ...gzip, body: gzipSync(data.subarray(1)) };
  for (const representation of [differentTag, falselySuffixed, wrongLength]) {
    object = representation;
    await assert.rejects(bucket.get(key), /relay_backup_verification_failed/);
  }
  assert.equal(await bucket.get(missingKey), null);
  ignorePageSize = true;
  await assert.rejects(bucket.get(key), /relay_backup_verification_failed/);
  assert.deepEqual(listRequests, Array(7).fill({ pageSize: "128", limit: null }));
  assert.deepEqual(objectRequests, Array(5).fill("gzip"));
});

const archiveKey = "fixtures/parts/1";
const sibling = { key: archiveKey + "0", etag: "a".repeat(32), size: 32 };

function listing(page) {
  return readOnlyBucket("0".repeat(32), "fixture-bucket", "fixture-token", async url => {
    const parameters = new URL(url).searchParams;
    assert.equal(parameters.get("prefix"), archiveKey);
    assert.equal(parameters.get("per_page"), "128");
    return Response.json({ success: true, ...page(parameters.get("cursor")) });
  });
}

test("R2 verification follows unordered cursor pages to find the exact archive object", async () => {
  const cursor = "next+/=";
  const cursors = [];
  const exact = { ...sibling, key: archiveKey, custom_metadata: { fixture: "exact" } };
  const relay = listing(current => {
    cursors.push(current);
    if (current === null) return { result: [sibling], result_info: { is_truncated: true, cursor } };
    return { result: [{ ...sibling, key: archiveKey + "2" }, exact], result_info: { is_truncated: false } };
  });
  assert.deepEqual(await relay.head(archiveKey), { size: exact.size, etag: exact.etag, customMetadata: { fixture: "exact" } });
  assert.deepEqual(cursors, [null, cursor]);
});

test("R2 verification accepts short terminal listings without pagination metadata", async () => {
  for (const envelope of [
    { result: [] },
    { result: [sibling] },
    { result: [sibling], result_info: { cursor: "" } },
  ]) assert.equal(await listing(() => envelope).head(archiveKey), null);

  const full = listing(() => ({ result: Array.from({ length: 128 }, (_, index) =>
    ({ ...sibling, key: archiveKey + "/" + index })) }));
  await assert.rejects(full.head(archiveKey), /relay_backup_verification_failed/);
});

test("R2 verification fails closed on incomplete, invalid, repeated, or excessive cursor pages", async () => {
  for (const result_info of [
    null, { cursor: "unconfirmed" }, { is_truncated: true }, { is_truncated: true, cursor: " " },
    { is_truncated: true, cursor: "x".repeat(2049) },
  ]) {
    const relay = listing(() => ({ result: [sibling], result_info }));
    await assert.rejects(relay.head(archiveKey), /relay_backup_verification_failed/);
  }

  let repeated = 0;
  const loop = listing(() => {
    repeated++;
    return { result: [sibling], result_info: { is_truncated: true, cursor: "same" } };
  });
  await assert.rejects(loop.head(archiveKey), /relay_backup_verification_failed/);
  assert.equal(repeated, 2);

  let pages = 0;
  const tooFar = listing(() => {
    pages++;
    const hasExact = pages === 129;
    return { result: hasExact ? [{ ...sibling, key: archiveKey }] : [sibling],
      result_info: { is_truncated: !hasExact, cursor: String(pages) } };
  });
  await assert.rejects(tooFar.head(archiveKey), /relay_backup_verification_failed/);
  assert.equal(pages, 128);
});
