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
        turn = { ...prompt, id: event.turnId, calls: new Map(), unknownPermission: false, group: null, groups: 0 };
        prompt = undefined;
        await report($, turn, "start");
      } else {
        turn = undefined;
        if (!warned) {
          warned = true;
          reportUnavailable($);
        }
      }
    }
    return next(event);
  });

  on("classic.PermissionRequest", ($, event, next) => {
    const context = turn;
    if (context && event.session_id === context.session &&
        (event.agent_id || event.prompt_id === undefined || event.prompt_id === context.promptID)) {
      const matches = !event.agent_id && event.tool_input && typeof event.tool_input === "object"
        ? [...context.calls.values()].filter(call =>
          call.event.tool === event.tool_name &&
          Object.entries(event.tool_input).every(([key, value]) =>
            JSON.stringify(call.event[key]) === JSON.stringify(value)))
        : [];
      if (matches.length === 0) context.unknownPermission = true;
      for (const call of matches) call.permissionRequested = true;
    }
    return next(event);
  });

  on("classic.Notification", async ($, event, next) => {
    const context = turn;
    if (context && !event.agent_id && event.session_id === context.session &&
        (event.prompt_id === undefined || event.prompt_id === context.promptID)) {
      if (event.notification_type === "permission_prompt") {
        const candidates = [...context.calls.values()].filter(call => call.permissionRequested && !call.waiting);
        if (context.unknownPermission) {
          context.unknownPermission = false;
          await report($, context, "waiting");
        } else if (candidates.length === 1 && !context.group) {
          candidates[0].waiting = true;
          await report($, context, "waiting", candidates[0].event.tool_use_id);
        } else if (candidates.length > 0) {
          // The notification has no call ID. An automatically approved tool may
          // still be running alongside the one that opened the dialog.
          const previouslyReported = context.group !== null;
          const group = context.group ?? { id: "permission-group:" + (++context.groups), calls: new Set() };
          context.group = group;
          for (const call of candidates) {
            call.waiting = true;
            group.calls.add(call);
          }
          if (!previouslyReported) await report($, context, "waiting", group.id);
        }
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
      // Claude may abandon tool callbacks on cancellation, including their
      // ability to start reporting processes. The native turn owns settlement.
      if (call.waiting && context === turn && !next.signal?.aborted) {
        if (context.group?.calls.delete(call)) {
          if (context.group.calls.size === 0) {
            const group = context.group;
            context.group = null;
            await report($, context, "resolved", group.id);
          }
        } else {
          await report($, context, "resolved", id);
        }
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
