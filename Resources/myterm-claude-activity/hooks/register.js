function reportUnavailable($) {
  try { $.ui.log("MyTerm could not observe Claude activity for this turn. Standard hooks are still available."); }
  catch { /* Claude may be closing. */ }
}

async function report($, context, activity, call) {
  try {
    const resources = $.env.get("MYTERM_RESOURCE_DIR");
    if (!resources || !$.env.get("MYTERM_PANE_ID")) return;
    const result = await $.process.run([
      "/bin/sh", resources + "/myterm-agent-hook", "claude", "observer", activity,
      context.session, context.cwd, context.id, call || "",
    ], { timeoutMs: 1000 });
    if (result.exitCode === 0) return;
  } catch {
    // The mod observes the CLI. A reporting error must never change its result.
  }
  reportUnavailable($);
}

// Classic hooks provide the conversation identity. Native turn events tell us
// when Claude has returned to its composer even after an abandoned tool call.
export function register(on) {
  let prompt;
  let turn;
  let warned = false;
  on("classic.UserPromptSubmit", async ($, event, next) => {
    if (!event.agent_id && typeof event.session_id === "string" && typeof event.cwd === "string") {
      prompt = { session: event.session_id, cwd: event.cwd, promptID: event.prompt_id };
    }
    return next(event);
  });

  on("turn.start", async ($, event, next) => {
    if (!event.agentId) {
      if (prompt && typeof event.turnId === "string") {
        turn = { ...prompt, id: event.turnId, calls: new Map(), permissions: [] };
        prompt = undefined;
        await report($, turn, "start");
      } else if (!warned) {
        warned = true;
        reportUnavailable($);
      }
    }
    return next(event);
  });

  on("classic.PermissionRequest", ($, event, next) => {
    const context = turn;
    if (context && !event.agent_id && event.session_id === context.session &&
        event.prompt_id === context.promptID && event.tool_input && typeof event.tool_input === "object" &&
        context.permissions.length < 4096) {
      const matches = [...context.calls.values()].filter(call =>
        !call.permissionRequested && call.event.tool === event.tool_name &&
        Object.entries(event.tool_input).every(([key, value]) =>
          JSON.stringify(call.event[key]) === JSON.stringify(value)));
      const call = matches.length === 1 ? matches[0] : null;
      if (call) call.permissionRequested = true;
      context.permissions.push(call);
    }
    return next(event);
  });

  on("classic.Notification", async ($, event, next) => {
    const context = turn;
    if (context && !event.agent_id && event.session_id === context.session &&
        (event.prompt_id === undefined || event.prompt_id === context.promptID)) {
      if (event.notification_type === "permission_prompt" && context.permissions.length > 0) {
        const call = context.permissions.shift();
        if (call) call.waiting = true;
        await report($, context, "waiting", call?.event.tool_use_id);
      } else if (event.notification_type === "elicitation_dialog") {
        await report($, context, "waiting");
      }
    }
    return next(event);
  });

  on("tool.call", async ($, event, next) => {
    const context = turn;
    const id = event.tool_use_id;
    if (!context || event.agentId || typeof id !== "string" || !id || context.calls.size >= 4096) {
      return next(event);
    }
    const call = { event, permissionRequested: false, waiting: false };
    context.calls.set(id, call);
    try {
      return await next(event);
    } finally {
      context.calls.delete(id);
      const queued = context.permissions.indexOf(call);
      if (queued >= 0) context.permissions.splice(queued, 1);
      // Claude may abandon tool callbacks on cancellation, including their
      // ability to start reporting processes. The native turn owns settlement.
      if (call.waiting && context === turn && !next.signal?.aborted) {
        await report($, context, "resolved", id);
      }
    }
  });

  on("turn.complete", async ($, event, next) => {
    if (!event.agentId && turn && event.turnId === turn.id) {
      const context = turn;
      turn = undefined;
      await report($, context, event.isAborted ? "interrupted" : "finished");
    }
    return next(event);
  });

  on("session.end", ($, event, next) => {
    prompt = undefined;
    turn = undefined;
    return next(event);
  });
}
