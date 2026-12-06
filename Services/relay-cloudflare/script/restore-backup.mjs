import { parseArgs } from "node:util";
import { setTimeout as delay } from "node:timers/promises";

const terminal = { initialize: "initialized", stage: "staged", apply: "done", reconcile: "verified", accept: "accepted" };

class StepError extends Error {}
function fail() { throw new StepError("relay_restore_driver_unavailable"); }

async function main() {
  const { values: { origin, generation, hour: hourInput, phase, steps } } = parseArgs({
    options: {
      origin: { type: "string" }, generation: { type: "string" }, hour: { type: "string" },
      phase: { type: "string" }, steps: { type: "string", default: "1" },
    },
  });
  const url = URL.parse(origin);
  const hour = Date.parse(hourInput);
  const limit = Number(steps);
  if (!url || url.protocol !== "https:" || url.origin !== origin || !Object.hasOwn(terminal, phase) ||
      !Number.isSafeInteger(limit) || limit < 1 || limit > 50_001) fail();
  if (phase !== "initialize" && (!/^[a-f0-9]{64}$/.test(generation ?? "") || !Number.isSafeInteger(hour) ||
      !/^\d{4}-\d{2}-\d{2}T\d{2}:00:00Z$/.test(hourInput ?? "") ||
      new Date(hour).toISOString() !== hourInput?.replace(/Z$/, ".000Z"))) fail();
  const token = process.env.RELAY_RESTORE_DRIVER_TOKEN;
  const accessId = process.env.CF_ACCESS_CLIENT_ID;
  const accessSecret = process.env.CF_ACCESS_CLIENT_SECRET;
  if (!token || !accessId || !accessSecret) fail();

  for (let step = 1; step <= limit; step++) {
    const result = await fetch(url.origin + "/recovery", {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: "Bearer " + token,
        "CF-Access-Client-Id": accessId, "CF-Access-Client-Secret": accessSecret },
      redirect: "error", signal: AbortSignal.timeout(30_000),
      body: JSON.stringify({ action: phase, generation, hour }),
    });
    if (!result.headers.get("Content-Type")?.startsWith("application/json")) fail();
    const body = await result.json();
    if (!result.ok) {
      if (!/^relay_[a-z_]{1,64}$/.test(body.error ?? "")) fail();
      throw new StepError(body.error);
    }
    if (body.result === terminal[phase]) {
      console.log(JSON.stringify({ phase, result: body.result, steps: step }));
      return;
    }
    if (body.result === "draining") await delay(1_000);
    else if (body.result !== "checked" && body.result !== "applied") fail();
  }
  console.log(JSON.stringify({ phase, result: "continuation_required", steps: limit }));
}

try {
  await main();
} catch (cause) {
  console.error(JSON.stringify({ result: "failed", error: cause instanceof StepError ? cause.message : "relay_restore_driver_unavailable" }));
  process.exitCode = 1;
}
