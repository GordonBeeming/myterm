import { maxInboxRequestBytes, maxStateRequestBytes } from "./account-storage";
import { accountDeletion } from "./account-suppression";
import { loginSession } from "./accounts";
import { approvalRequestLimit } from "./approval-rendezvous";
import { maxRoutingRemovalRequestBytes } from "./canonical-routing";
import type { Configuration } from "./config";
import { canonicalBase64 } from "./crypto";
import { endpointId } from "./endpoint-proof";
import { bearer, error, parseObject, readBody, readJson, readJsonBody } from "./http";
import { maxForwardingWriteBytes } from "./move-forwarding";
import { destinationMoveRequest } from "./move-reservation";
import { sourceMoveBinding } from "./move-source";
import { maxSourceManifestRequestBytes } from "./move-source-manifest";
import { moveChunkRequestLimit } from "./move-manifest";
import type { StagePurpose } from "./move-stage";
import { purposes, type EndpointPurpose } from "./router";

function purpose(value: unknown): value is EndpointPurpose {
  return typeof value === "string" && [...purposes].some((entry) => entry === value);
}

export async function accountRoute(
  request: Request, env: Env, config: Configuration, accountId: string, route: string, restoreGeneration: string | null,
): Promise<Response> {
  if (route === "/socket") {
    if (request.method !== "GET" || request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return error(426, "websocket_required");
    }
    if (!canonicalBase64(bearer(request), 32)) return error(401, "connect_ticket_invalid");
    if (!await personalAccountExists(env, accountId)) return error(401, "connect_ticket_invalid");
    return env.ACCOUNT_ROUTER.getByName(accountId).fetch(request);
  }
  if (request.method !== "POST") return error(405, "method_not_allowed");

  if (route === "/deletion/options" || route === "/deletion/finish") {
    if (!await ownsAccount(env, request, accountId)) return error(403, "account_session_required");
    const router = env.ACCOUNT_ROUTER.getByName(accountId);
    if (route === "/deletion/options") return router.accountDeletionOptions(accountId);
    return router.deleteWithPasskey(accountId, await readJsonBody(request));
  }

  if (route === "/move-stage/routing") {
    if (!await ownsAccount(env, request, accountId)) return error(403, "account_session_required");
    const payload = await readJsonBody(request, maxRoutingRemovalRequestBytes);
    return env.ACCOUNT_ROUTER.getByName(accountId).projectMovedRouting(accountId, payload);
  }

  if (route === "/move-stage/recovery-continuation") {
    if (!await ownsAccount(env, request, accountId)) return error(403, "account_session_required");
    const payload = await readJsonBody(request, 2048);
    return env.ACCOUNT_ROUTER.getByName(accountId).recoveryContinuation(accountId, payload);
  }

  const stage = route.startsWith("/move-stage/") && route.slice("/move-stage/".length);
  if (stage === "manifest" || stage === "recovery-manifest" || stage === "chunk" || stage === "prepare" || stage === "commit" ||
      stage === "install-options" || stage === "install" || stage === "activate-options" || stage === "activate" || stage === "abort") {
    if (!await ownsAccount(env, request, accountId)) return error(403, "account_session_required");
    const payload = await readJsonBody(request, stage === "chunk" ? moveChunkRequestLimit : undefined);
    return env.ACCOUNT_ROUTER.getByName(accountId).stageDestinationMove(accountId, stage satisfies StagePurpose, payload);
  }

  if (route === "/move-source/options" || route === "/move-source/finish" || route === "/move-source/abort") {
    if (!await ownsAccount(env, request, accountId)) return error(403, "account_session_required");
    if (route === "/move-source/options") {
      const binding = sourceMoveBinding(await readJson(request));
      if (!binding) return error(400, "invalid_move_authorization");
      return env.ACCOUNT_ROUTER.getByName(accountId).moveSourceOptions(accountId, binding);
    }
    const payload = await readJsonBody(request);
    if (route === "/move-source/finish") return env.ACCOUNT_ROUTER.getByName(accountId).moveSourceFinish(accountId, payload);
    return env.ACCOUNT_ROUTER.getByName(accountId).moveSourceAbort(accountId, payload);
  }

  if (route === "/move-reservation") {
    if (!await ownsAccount(env, request, accountId)) return error(403, "account_session_required");
    const reservation = await destinationMoveRequest(await readJson(request), config.origin, accountId);
    if (!reservation) return error(400, "invalid_move_reservation");
    return env.ACCOUNT_ROUTER.getByName(accountId).reserveMove(reservation);
  }

  if (route === "/suspension") {
    if ((await loginSession(env, request))?.role !== "operator") return error(403, "operator_required");
    if (!await personalAccountExists(env, accountId)) return error(404, "account_not_found");
    const { suspended } = await readJson(request);
    if (typeof suspended !== "boolean") return error(400, "invalid_suspension");
    if (await accountDeletion(env.SECURITY_CONTROL, accountId)) return error(401, "account_deleted");
    return env.ACCOUNT_ROUTER.getByName(accountId).suspend(suspended);
  }

  if (route === "/endpoint-challenge") {
    const body = await readJson(request);
    if (!endpointId(body.endpointId) || !purpose(body.purpose)) return error(400, "invalid_endpoint_challenge");
    const ownerRequired = body.purpose === "genesis" || body.purpose === "approval-applicant";
    if (ownerRequired && !await ownsAccount(env, request, accountId)) {
      return error(403, "account_session_required");
    }
    if (!ownerRequired && !await personalAccountExists(env, accountId)) {
      return error(401, "endpoint_unauthorized");
    }
    return env.ACCOUNT_ROUTER.getByName(accountId).challenge(body.endpointId, body.purpose, ownerRequired, restoreGeneration);
  }

  const action = route.startsWith("/actions/") && route.slice("/actions/".length);
  if (!purpose(action)) return error(404, "route_not_found");
  const nonce = request.headers.get("MyTerm-Nonce");
  const signature = request.headers.get("MyTerm-Signature");
  if (!canonicalBase64(nonce, 32) || !canonicalBase64(signature, 64)) return error(401, "endpoint_proof_invalid");
  if (request.headers.get("Content-Type")?.split(";", 1)[0]?.trim().toLowerCase() !== "application/json") {
    return error(415, "unsupported_media_type");
  }
  const ownerRequired = action === "genesis" || action === "approval-applicant";
  if (ownerRequired && !await ownsAccount(env, request, accountId)) {
    return error(403, "account_session_required");
  }
  const bodyLimit = action === "state-write" ? maxStateRequestBytes
    : action === "inbox-enqueue" ? maxInboxRequestBytes
    : action === "canonical-route-removals" ? maxRoutingRemovalRequestBytes
    : action === "move-source-manifest" ? maxSourceManifestRequestBytes
    : action === "move-forwarding-write" ? maxForwardingWriteBytes
    : action === "approval-applicant" || action === "approval-approver" ? approvalRequestLimit : 8 * 1024;
  const payload = await readBody(request, bodyLimit);
  if (!endpointId(parseObject(payload).endpointId)) return error(400, "invalid_endpoint_id");
  if (!ownerRequired && !await personalAccountExists(env, accountId)) return error(401, "endpoint_unauthorized");
  return env.ACCOUNT_ROUTER.getByName(accountId).act(config.origin, accountId, action, nonce, signature, payload, ownerRequired,
    restoreGeneration);
}

async function ownsAccount(env: Env, request: Request, accountId: string): Promise<boolean> {
  const identity = await loginSession(env, request);
  return identity?.id === accountId && identity.role === "personal";
}

async function personalAccountExists(env: Env, accountId: string): Promise<boolean> {
  return !!await env.ACCOUNT_DB.prepare("SELECT id FROM accounts WHERE id = ? AND role = 'personal'")
    .bind(accountId).first();
}
