import { otlpEnvironment, otlpLogsEndpoint, type Configuration } from "./config";
import { parseObject, readBody } from "./http";

export type TelemetryBindings = {
  RELAY_OTLP_LOGS_ENDPOINT?: string;
  RELAY_OTLP_AUTHORIZATION?: string;
  RELAY_OTLP_ENVIRONMENT?: string;
  RELAY_CAPABILITIES_TELEMETRY_RATE?: RateLimit;
};

type Destination = { endpoint: string; authorization: string; environment: string; revision: string };
type CleanupOutcome = "success" | "failure" | "skipped";
const exportTimeoutMs = 2_000;
const maxPayloadBytes = 2_048;
const serviceName = "myterm-relay";

function validBasicAuthorization(value: unknown): value is string {
  if (typeof value !== "string" || !/^Basic [A-Za-z0-9+/]{8,2048}={0,2}$/.test(value)) return false;
  const encoded = value.slice(6);
  try {
    const decoded = atob(encoded);
    return btoa(decoded) === encoded && /^[0-9]{1,20}:[!-~]{1,1024}$/.test(decoded);
  } catch {
    return false;
  }
}

export function destination(env: Env & TelemetryBindings, config: Configuration | null): Destination | null {
  if (!config) return null;
  const endpoint = otlpLogsEndpoint(env.RELAY_OTLP_LOGS_ENDPOINT, config.channel, config.rpId);
  const environment = otlpEnvironment(config.channel, env.RELAY_OTLP_ENVIRONMENT);
  const authorization = env.RELAY_OTLP_AUTHORIZATION;
  return endpoint && environment && validBasicAuthorization(authorization)
    ? { endpoint, authorization, environment, revision: config.revision } : null;
}

export const text = (key: string, stringValue: string) => ({ key, value: { stringValue } });
const integer = (key: string, value: number) => ({ key, value: { intValue: String(value) } });
type Attribute = ReturnType<typeof text> | ReturnType<typeof integer>;

async function collectorAccepted(response: Response): Promise<boolean> {
  if (!response.ok) {
    await response.body?.cancel();
    return false;
  }
  const body = await readBody(response, maxPayloadBytes);
  if (body.length === 0) return true;
  const { partialSuccess } = parseObject(body);
  if (!partialSuccess || typeof partialSuccess !== "object" || !("rejectedLogRecords" in partialSuccess)) return true;
  const { rejectedLogRecords } = partialSuccess;
  const rejected = typeof rejectedLogRecords === "number" ? rejectedLogRecords > 0 :
    typeof rejectedLogRecords === "string" && /^\d+$/.test(rejectedLogRecords) && /[1-9]/.test(rejectedLogRecords);
  return !rejected;
}

export async function sendLog(
  { endpoint, authorization, environment, revision }: Destination,
  name: "relay.cleanup" | "relay.capabilities" | "relay.backup" | "relay.security" | "relay.operation", severityNumber: 9 | 13 | 17,
  startedAt: number, observedAt: number, attributes: Attribute[],
) {
  const body = JSON.stringify({
    resourceLogs: [{
      resource: { attributes: [text("service.name", serviceName), text("deployment.environment.name", environment)] },
      scopeLogs: [{
        scope: { name: serviceName },
        logRecords: [{
          timeUnixNano: String(BigInt(observedAt) * 1_000_000n),
          severityNumber,
          body: { stringValue: name },
          attributes: [text("relay.revision", revision),
            integer("duration_ms", Math.min(3_600_000, Math.max(0, observedAt - startedAt))),
            ...attributes],
        }],
      }],
    }],
  });
  if (new TextEncoder().encode(body).byteLength > maxPayloadBytes) {
    console.error(JSON.stringify({ event: "relay_telemetry_payload_too_large" }));
    return;
  }
  try {
    const response = await fetch(endpoint, {
      method: "POST",
      // Build an independent cross-zone request with only the ingestion headers.
      headers: { "Content-Type": "application/json", Authorization: authorization },
      redirect: "manual",
      signal: AbortSignal.timeout(exportTimeoutMs),
      body,
    });
    if (await collectorAccepted(response)) return;
  } catch {
    // Log only the outcome. Transport and collector errors can contain credentials or URLs.
  }
  console.error(JSON.stringify({ event: "relay_telemetry_export_failed" }));
}

export async function reportCleanup(
  env: Env & TelemetryBindings, config: Configuration | null, startedAt: number, outcome: CleanupOutcome,
): Promise<void> {
  const target = destination(env, config);
  if (!target) return;
  const attributes = [text("event.outcome", outcome)];
  if (outcome === "failure") attributes.push(text("error.type", "relay_cleanup_failed"));
  if (outcome === "skipped") attributes.push(text("error.type", "relay_restore_unavailable"));
  await sendLog(target, "relay.cleanup", outcome === "failure" ? 17 : outcome === "skipped" ? 13 : 9, startedAt,
    Date.now(), attributes);
}

export async function reportCapabilities(
  env: Env & TelemetryBindings, config: Configuration, startedAt: number, status: 200 | 503,
): Promise<void> {
  const observedAt = Date.now();
  const target = destination(env, config);
  if (!target || !env.RELAY_CAPABILITIES_TELEMETRY_RATE) return;
  try {
    const allowance = await env.RELAY_CAPABILITIES_TELEMETRY_RATE.limit({ key: "capabilities" });
    if (!allowance.success) return;
  } catch {
    console.error(JSON.stringify({ event: "relay_telemetry_budget_unavailable" }));
    return;
  }
  const healthy = status === 200;
  await sendLog(target, "relay.capabilities", healthy ? 9 : 17, startedAt, observedAt,
    [text("event.outcome", healthy ? "success" : "failure"), integer("http.response.status_code", status)]);
}

export async function reportBackup(
  env: Env & TelemetryBindings, config: Configuration | null, hour: number, outcome: "success" | "failure",
): Promise<void> {
  const target = destination(env, config);
  const attributes = [text("event.outcome", outcome), integer("backup.hour_start_unix_ms", hour)];
  if (outcome === "failure") attributes.push(text("error.type", "relay_backup_failed"));
  if (target) await sendLog(target, "relay.backup", outcome === "failure" ? 17 : 9, hour, Date.now(), attributes);
}
