import { canonicalBase64 } from "./crypto";
import { error, json } from "./http";

export type ApprovalRole = "applicant" | "approver";
export type ApprovalParticipant = { role: "applicant"; id: string } |
  { role: "approver"; id: string; kind: "client" | "server" };

const requestLifetime = 5 * 60_000;
const maxActiveRequests = 8;
const maxAttempts = 5;
const maxFrames = 128;
const maxRetainedBytes = 2 * 1024 * 1024;
const maxFrameBytes = 69_632;
const maxHelloBytes = 1_024;
export const approvalRequestLimit = Math.ceil(maxFrameBytes * 4 / 3) + 1_024;

type RequestRow = {
  applicant: string;
  applicant_hello: string;
  expires_at: number;
  attempt: number;
  approver: string | null;
  approver_kind: "client" | "server" | null;
  approver_hello: string | null;
  closed: number;
  bytes_used: number;
  frames_used: number;
};

export function initializeApprovalRendezvous(sql: SqlStorage): void {
  sql.exec(`
    CREATE TABLE IF NOT EXISTS approval_rendezvous (
      id TEXT PRIMARY KEY,
      applicant TEXT NOT NULL,
      applicant_hello TEXT NOT NULL,
      expires_at INTEGER NOT NULL,
      attempt INTEGER NOT NULL DEFAULT 0,
      approver TEXT,
      approver_kind TEXT CHECK (approver_kind IN ('client', 'server')),
      approver_hello TEXT,
      closed INTEGER NOT NULL DEFAULT 0 CHECK (closed IN (0, 1)),
      bytes_used INTEGER NOT NULL DEFAULT 0,
      frames_used INTEGER NOT NULL DEFAULT 0
    ) STRICT;
    CREATE INDEX IF NOT EXISTS approval_rendezvous_expiry ON approval_rendezvous(expires_at);
    CREATE TABLE IF NOT EXISTS approval_rendezvous_frames (
      request_id TEXT NOT NULL,
      attempt INTEGER NOT NULL,
      role TEXT NOT NULL CHECK (role IN ('applicant', 'approver')),
      sequence INTEGER NOT NULL,
      frame TEXT NOT NULL,
      PRIMARY KEY (request_id, attempt, role, sequence)
    ) STRICT;
  `);
}

const commonKeys = ["endpointId", "rendezvousId", "operation"];
const operationKeys: Record<string, readonly string[]> = {
  open: ["hello"], inspect: [], join: ["hello"], send: ["attempt", "sequence", "frame"],
  receive: ["attempt", "sequence"], abandon: ["attempt"], finish: ["attempt"],
};

function validFields(body: Record<string, unknown>, actor: ApprovalParticipant, operation: string): boolean {
  if (!Object.hasOwn(operationKeys, operation)) return false;
  const fields = operationKeys[operation];
  if (!fields) return false;
  const allowed = [...commonKeys, ...fields, ...(actor.role === "applicant" ? ["signingKey"] : [])];
  const supplied = Object.keys(body);
  return supplied.length === allowed.length && supplied.every(key => allowed.includes(key));
}

// Check canonical trailing bits without decoding an opaque frame into a second buffer.
function opaqueSize(value: unknown, maximum: number): number | undefined {
  if (typeof value !== "string" || value.length < 2 || value.length > Math.ceil(maximum * 4 / 3) ||
      !/^[A-Za-z0-9_-]+$/.test(value)) return undefined;
  const remainder = value.length % 4;
  const last = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".indexOf(value.charAt(value.length - 1));
  if (remainder === 1 || (remainder === 2 && last % 16 !== 0) || (remainder === 3 && last % 4 !== 0)) return undefined;
  return Math.floor(value.length * 3 / 4);
}

function room(sql: SqlStorage, id: string): RequestRow | undefined {
  return sql.exec<RequestRow>(`SELECT applicant, applicant_hello, expires_at, attempt, approver,
    approver_kind, approver_hello, closed, bytes_used, frames_used FROM approval_rendezvous WHERE id = ?`, id).toArray()[0];
}

function describe(row: RequestRow, actor: ApprovalParticipant): Response {
  const isParticipant = actor.role === "applicant" || actor.id === row.approver;
  return json({ applicant: row.applicant, applicantHello: row.applicant_hello, expiresAt: row.expires_at,
    closed: !!row.closed, attempt: isParticipant ? row.attempt : null,
    approver: isParticipant ? row.approver : null, approverKind: isParticipant ? row.approver_kind : null,
    approverHello: isParticipant ? row.approver_hello : null });
}

function open(sql: SqlStorage, id: string, actor: ApprovalParticipant, hello: unknown, now: number): Response {
  const size = opaqueSize(hello, maxHelloBytes);
  if (actor.role !== "applicant" || typeof hello !== "string" || size === undefined) return error(400, "invalid_approval_request");
  const prior = room(sql, id);
  if (prior) {
    if (prior.applicant !== actor.id || prior.expires_at <= now) return error(404, "approval_request_unavailable");
    if (prior.applicant_hello !== hello) return error(409, "approval_frame_conflict");
    return describe(prior, actor);
  }
  sql.exec("DELETE FROM approval_rendezvous_frames WHERE request_id IN (SELECT id FROM approval_rendezvous WHERE expires_at <= ?)", now);
  sql.exec("DELETE FROM approval_rendezvous WHERE expires_at <= ?", now);
  if (sql.exec<{ count: number }>("SELECT count(*) AS count FROM approval_rendezvous").one().count >= maxActiveRequests) {
    return error(429, "approval_request_limit");
  }
  sql.exec("INSERT INTO approval_rendezvous(id, applicant, applicant_hello, expires_at, bytes_used) VALUES (?, ?, ?, ?, ?)",
    id, actor.id, hello, now + requestLifetime, size);
  return describe(sql.exec<RequestRow>("SELECT * FROM approval_rendezvous WHERE id = ?", id).one(), actor);
}

function join(sql: SqlStorage, id: string, row: RequestRow, actor: ApprovalParticipant, hello: unknown): Response {
  const size = opaqueSize(hello, maxHelloBytes);
  if (actor.role !== "approver" || actor.id === row.applicant || typeof hello !== "string" || size === undefined) {
    return error(400, "invalid_approval_request");
  }
  if (row.closed) return error(404, "approval_request_unavailable");
  if (row.approver) {
    return row.approver === actor.id && row.approver_hello === hello
      ? describe(row, actor) : error(409, "approval_attempt_conflict");
  }
  if (row.attempt >= maxAttempts || row.bytes_used + size > maxRetainedBytes) return error(429, "approval_attempt_limit");
  sql.exec(`UPDATE approval_rendezvous SET attempt = attempt + 1, approver = ?, approver_kind = ?,
    approver_hello = ?, bytes_used = bytes_used + ? WHERE id = ?`, actor.id, actor.kind, hello, size, id);
  return describe(sql.exec<RequestRow>("SELECT * FROM approval_rendezvous WHERE id = ?", id).one(), actor);
}

function frameAction(sql: SqlStorage, id: string, row: RequestRow, actor: ApprovalParticipant,
  operation: "send" | "receive", sequence: unknown, frame: unknown): Response {
  if (typeof sequence !== "number" || !Number.isSafeInteger(sequence) || sequence < 1 || sequence > maxFrames) {
    return error(400, "invalid_approval_frame");
  }
  const role = operation === "send" ? actor.role : actor.role === "applicant" ? "approver" : "applicant";
  const previous = sql.exec<{ frame: string }>(`SELECT frame FROM approval_rendezvous_frames
    WHERE request_id = ? AND attempt = ? AND role = ? AND sequence = ?`, id, row.attempt, role, sequence).toArray()[0];
  if (operation === "receive") return json({ sequence, frame: previous?.frame ?? null });
  const size = opaqueSize(frame, maxFrameBytes);
  if (typeof frame !== "string" || size === undefined) return error(400, "invalid_approval_frame");
  if (previous) return previous.frame === frame ? json({ sequence }) : error(409, "approval_frame_conflict");
  if (row.frames_used >= maxFrames || row.bytes_used + size > maxRetainedBytes) return error(429, "approval_frame_limit");
  const last = sql.exec<{ last: number }>(`SELECT coalesce(max(sequence), 0) AS last FROM approval_rendezvous_frames
    WHERE request_id = ? AND attempt = ? AND role = ?`, id, row.attempt, role).one().last;
  if (sequence !== last + 1) return error(409, "approval_frame_order");
  sql.exec("INSERT INTO approval_rendezvous_frames VALUES (?, ?, ?, ?, ?)", id, row.attempt, role, sequence, frame);
  sql.exec("UPDATE approval_rendezvous SET bytes_used = bytes_used + ?, frames_used = frames_used + 1 WHERE id = ?", size, id);
  return json({ sequence });
}

export function approvalRendezvous(sql: SqlStorage, actor: ApprovalParticipant, body: Record<string, unknown>, now: number): Response {
  const { rendezvousId: id, operation, attempt, hello, sequence, frame } = body;
  if (!canonicalBase64(id, 32) || typeof operation !== "string" || !validFields(body, actor, operation)) {
    return error(400, "invalid_approval_request");
  }
  if (operation === "open") return open(sql, id, actor, hello, now);
  const row = room(sql, id);
  if (!row || row.expires_at <= now || (actor.role === "applicant" && row.applicant !== actor.id)) {
    return error(404, "approval_request_unavailable");
  }
  if (operation === "inspect") return describe(row, actor);
  if (operation === "join") return join(sql, id, row, actor, hello);
  if (operation === "finish" && actor.role === "applicant" && row.approver && attempt === row.attempt) {
    if (!row.closed) sql.exec("UPDATE approval_rendezvous SET closed = 1 WHERE id = ?", id);
    return json({ attempt: row.attempt });
  }
  if (row.closed || !row.approver || attempt !== row.attempt || (actor.role === "approver" && row.approver !== actor.id)) {
    return error(404, "approval_attempt_unavailable");
  }
  if (operation === "send" || operation === "receive") return frameAction(sql, id, row, actor, operation, sequence, frame);
  if (operation === "finish") return error(403, "approval_applicant_required");
  sql.exec("UPDATE approval_rendezvous SET approver = NULL, approver_kind = NULL, approver_hello = NULL WHERE id = ?", id);
  return json({ attempt: row.attempt });
}
