// Claude Code only lets `$` reach functions declared at the top of this file, so every
// function that reports takes it as its first argument and the module's own state is
// passed alongside it.

// Waits between attempts to resend a snapshot that did not reach the pane, about 30s in all.
const RETRY_DELAYS_MS = [500, 1000, 2000, 4000, 8000, 16000];

function reportUnavailable($) {
  try { $.ui.log("MyTerm could not observe Claude activity for this turn. Standard hooks are still available."); }
  catch { /* Claude may be closing. */ }
}

// A busy Mac can make single reports fail, and a retry usually delivers them. So a turn warns
// once, and only when MyTerm has given up on it.
function warnOnce($, context) {
  if (context.warned) return;
  context.warned = true;
  reportUnavailable($);
}

// Resolves true when the pane took the report, or there is no pane to tell.
async function send($, context, activity, snapshot) {
  try {
    const [resources, pane] = await Promise.all([$.env.get("MYTERM_RESOURCE_DIR"), $.env.get("MYTERM_PANE_ID")]);
    if (!resources || !pane) return true;
    // The hook dates the report from when the snapshot was taken, so a resend still counts as
    // old news to a pane that has heard something newer since.
    const result = await $.process.run([
      "/bin/sh", resources + "/myterm-agent-hook", "claude", "observer", activity,
      context.session, context.cwd, context.id, "", String(snapshot.sequence),
    ], { timeoutMs: 1000, env: { MYTERM_OBSERVER_TAKEN_AT_MS: String(snapshot.takenAt) } });
    if (result.exitCode === 0) return true;
  } catch {
    // The mod observes the CLI. A reporting error must never change its result.
  }
  return false;
}

// What the pane should show for a turn that is still running.
function turnState(context) {
  return context.keyed.size > 0 || context.unkeyed.length > 0 ? "waiting" : "working";
}

// Claude can ask in a dialog the mod cannot tie to one call. Claude shows queued dialogs one
// at a time, so the oldest is the one on screen and the next call allowed to run answered it.
// When several calls could have asked, the dialog also closes once every one of them has
// finished without running, since a denied call never runs.
function openUnkeyed(context, candidates) {
  context.unkeyed.push({ openedAt: context.callCount, candidates: new Set(candidates ?? []) });
}

// A call answers at most one dialog in its whole life: its own, or else the oldest unmatched one.
function closeAtRun(context, call) {
  if (!call) {
    context.unkeyed.shift();
    return;
  }
  if (call.ran) return;
  call.ran = true;
  // Once a call runs it has been allowed, so its permission cannot be what a later dialog asks.
  call.permissionRequested = false;
  if (call.closedDialog) return;
  if (context.keyed.delete(call)) {
    call.closedDialog = true;
  } else if (context.unkeyed.length > 0) {
    context.unkeyed.shift();
    call.closedDialog = true;
  }
}

function closeAtCompletion(context, call) {
  // Leaves every dialog it could have opened, whether or not it answered one.
  let emptied = -1;
  context.unkeyed.forEach((dialog, index) => {
    if (dialog.candidates.delete(call) && dialog.candidates.size === 0 && emptied < 0) emptied = index;
  });
  if (call.closedDialog) return;
  if (emptied >= 0 && !context.keyed.has(call)) {
    context.unkeyed.splice(emptied, 1);
    call.closedDialog = true;
    return;
  }
  if (context.keyed.delete(call)) {
    call.closedDialog = true;
  } else if (context.unkeyed.length > 0 && call.order > context.unkeyed[0].openedAt) {
    // A call that was already registered when the dialog opened may simply have been running
    // alongside it. Only one registered afterwards proves Claude moved past the dialog.
    context.unkeyed.shift();
    call.closedDialog = true;
  }
}

// Sends every turn's newest snapshot, oldest turn first, one process at a time. A snapshot
// that was superseded before its turn came up is never sent.
async function drain($, state) {
  // Let the caller record this drain as running before it can finish.
  await null;
  while (state.outbox.length > 0) {
    const context = state.outbox[0];
    const snapshot = context.latest;
    const { sequence, status } = snapshot;
    if (context.delivered < sequence) {
      const activity = status === "working" && !context.started ? "start" : status;
      const delivered = await send($, context, activity, snapshot);
      if (delivered) {
        if (activity === "start") context.started = true;
        context.delivered = Math.max(context.delivered, sequence);
        context.deliveredStatus = status;
        context.failed = false;
        cancelRetry(context);
      } else if (context.latest.sequence === sequence) {
        // Recorded before the next queued send, so a callback that saw this snapshot queued
        // knows to send it again rather than trusting a send that failed.
        context.failed = true;
        scheduleRetry($, state, context);
      }
    }
    if (context.latest.sequence === sequence) state.outbox.shift();
  }
  state.draining = null;
}

function startDrain($, state) {
  if (!state.draining) state.draining = drain($, state);
  return state.draining;
}

// Makes sure the pane will hear the turn's current state: sends it when it differs from what
// the pane last took, then checks again once any send already under way has finished.
async function publish($, state, context, final) {
  if (final) context.final = final;
  let takenAt;
  try {
    takenAt = await $.clock.now();
  } catch {
    // Without a time the report cannot be dated, so it is skipped rather than let the failure
    // reach the tool call or turn this hook runs in. The next callback or a retry tries again.
    warnOnce($, context);
    return;
  }
  // Each round either sends or waits out a send already under way; a few rounds always settle.
  for (let round = 0; round < 8; round++) {
    // A turn's end is final. A callback still settling after it neither reopens the turn nor
    // takes over the end's own retry.
    if (context.final && !final) return;
    const status = final ?? turnState(context);
    if (!final && context.deliveredStatus === status && context.delivered === context.latest.sequence) return;
    if (final || context.failed || context.latest.status !== status) {
      if (context.latest.status !== status) cancelRetry(context);
      context.latest = { sequence: context.latest.sequence + 1, status, takenAt };
      context.failed = false;
      if (!state.outbox.includes(context)) state.outbox.push(context);
      // If this send fails, the retry timer takes over.
      await startDrain($, state);
      return;
    }
    // A send already under way carries this state. Wait for it, and send again if it failed.
    await startDrain($, state);
  }
}

function cancelRetry(context) {
  const retry = context.retry;
  context.retry = null;
  try { retry?.handle?.cancel?.(); }
  catch { /* A timer that already fired has nothing to cancel. */ }
}

// Claude may be blocked on the very dialog a failed snapshot describes, so no callback may come
// to resend it. The engine's clock does. A newer snapshot, sent or failed, takes over.
function scheduleRetry($, state, context) {
  const attempt = context.retry ? context.retry.attempt + 1 : 0;
  cancelRetry(context);
  if (attempt >= RETRY_DELAYS_MS.length) {
    warnOnce($, context);
    return;
  }
  const retry = { attempt, sequence: context.latest.sequence, handle: null };
  context.retry = retry;
  retry.handle = $.clock.after(RETRY_DELAYS_MS[attempt], () => resend($, state, context, retry));
}

async function resend($, state, context, retry) {
  if (context.retry !== retry || context.latest.sequence !== retry.sequence) return;
  // A later turn's reports describe the pane now; this one's would be dropped as stale.
  if (state.newest !== context) return;
  context.latest = { ...context.latest, sequence: context.latest.sequence + 1 };
  if (!state.outbox.includes(context)) state.outbox.push(context);
  await startDrain($, state);
}

async function sync($, state, context, signal) {
  // A hook callback that Claude abandoned may no longer start processes. The turn is still
  // brought up to date, and the next live callback or retry sends it.
  if (context !== state.turn || signal?.aborted) return;
  await publish($, state, context);
}

async function sessionIdentity($) {
  try {
    const [session, cwd] = await Promise.all([$.session.id(), $.session.cwd()]);
    if (typeof session === "string" && session && typeof cwd === "string" && cwd) {
      return { session, cwd, promptID: undefined };
    }
  } catch {
    // An engine without these calls leaves the turn unobserved, as before.
  }
  return undefined;
}

// Classic hooks provide the conversation identity. Native turn events tell us
// when Claude has returned to its composer even after an abandoned tool call.
//
// The mod reports the whole turn's state after every change, never single events: each report
// is a separate process, so events could reach the pane out of order, but a snapshot with a
// higher sequence number always describes the turn as it is now.
export function register(on) {
  const state = { prompt: undefined, turn: undefined, newest: undefined, warned: false, outbox: [], draining: null };

  on("classic.UserPromptSubmit", async ($, event, next) => {
    if (!event.agent_id && typeof event.session_id === "string" && typeof event.cwd === "string") {
      state.prompt = { session: event.session_id, cwd: event.cwd, promptID: event.prompt_id };
    }
    return next(event);
  });

  on("turn.start", async ($, event, next) => {
    if (!event.agentId) {
      // Whatever starts now, observed or not, is newer than any earlier turn still retrying.
      if (state.newest) cancelRetry(state.newest);
      state.newest = undefined;
      // A turn the user did not type (a background task's notification, a continuation after
      // the context was summarized, a scheduled wakeup) has no prompt hook, so the session
      // names it instead.
      const identity = state.prompt ?? await sessionIdentity($);
      if (identity && typeof event.turnId === "string") {
        const context = {
          ...identity, id: event.turnId, warned: false, calls: new Map(), callCount: 0, keyed: new Set(), unkeyed: [],
          unknownRequests: [], latest: { sequence: 0, status: undefined, takenAt: 0 }, delivered: 0,
          deliveredStatus: undefined, failed: false, started: false, retry: null, final: undefined,
        };
        state.prompt = undefined;
        state.turn = context;
        state.newest = context;
        await publish($, state, context);
      } else {
        state.turn = undefined;
        if (!state.warned) {
          state.warned = true;
          reportUnavailable($);
        }
      }
    }
    return next(event);
  });

  on("classic.PermissionRequest", async ($, event, next) => {
    const context = state.turn;
    // A subagent's request is shown, if at all, by its own dialog the parent's calls cannot answer.
    if (context && !event.agent_id && event.session_id === context.session &&
        (context.promptID === undefined || event.prompt_id === undefined || event.prompt_id === context.promptID)) {
      // A call that has started running was already allowed, so it cannot be the one asking.
      const sameTool = [...context.calls.values()].filter(call => !call.ran && call.event.tool === event.tool_name);
      const byInput = event.tool_input && typeof event.tool_input === "object"
        ? sameTool.filter(call => Object.entries(event.tool_input).every(([key, value]) =>
          JSON.stringify(call.event[key]) === JSON.stringify(value)))
        : [];
      // Claude may reshape a tool's input before asking (a question picker adds
      // fields), so a tool name is the next best evidence of which call asked.
      const matches = byInput.length > 0 ? byInput : sameTool;
      // A request no call explains is remembered until a dialog shows it or its tool runs,
      // which means it was approved without one.
      if (matches.length === 0 && context.unknownRequests.length < 64) context.unknownRequests.push(event.tool_name);
      for (const call of matches) call.permissionRequested = true;
      await sync($, state, context);
    }
    return next(event);
  });

  on("classic.Notification", async ($, event, next) => {
    const context = state.turn;
    if (context && !event.agent_id && event.session_id === context.session &&
        (context.promptID === undefined || event.prompt_id === undefined || event.prompt_id === context.promptID)) {
      if (event.notification_type === "permission_prompt") {
        const candidates = [...context.calls.values()]
          .filter(call => call.permissionRequested && !call.ran && !context.keyed.has(call));
        if (context.unknownRequests.length === 0 && candidates.length === 1) {
          context.keyed.add(candidates[0]);
        } else {
          // No call, or more than one, could be the one asking. The dialog is open all the same.
          // Only when no unmatched request is waiting is it certain one of the candidates asked.
          const explained = context.unknownRequests.length === 0;
          context.unknownRequests.shift();
          openUnkeyed(context, explained ? candidates : []);
        }
      } else if (event.notification_type === "elicitation_dialog") {
        openUnkeyed(context);
      }
      await sync($, state, context);
    }
    return next(event);
  });

  on("tool.run", async ($, event, next) => {
    const context = state.turn;
    if (context && !event.agentId) {
      const call = context.calls.get(event.tool_use_id);
      if (!call) {
        const unknown = context.unknownRequests.indexOf(event.tool);
        if (unknown >= 0) context.unknownRequests.splice(unknown, 1);
      }
      closeAtRun(context, call);
      await sync($, state, context, next.signal);
    }
    return next(event);
  });

  on("tool.call", async ($, event, next) => {
    const context = state.turn;
    const id = event.tool_use_id;
    if (!context || event.agentId || typeof id !== "string" || !id || context.calls.size >= 4096) {
      return next(event);
    }
    const call = { event, permissionRequested: false, ran: false, closedDialog: false, order: ++context.callCount };
    context.calls.set(id, call);
    await sync($, state, context, next.signal);
    try {
      return await next(event);
    } finally {
      context.calls.delete(id);
      // An allowed call closed its dialog when it ran; this closes a denied or abandoned one.
      closeAtCompletion(context, call);
      await sync($, state, context, next.signal);
    }
  });

  on("turn.complete", async ($, event, next) => {
    if (!event.agentId && state.turn && event.turnId === state.turn.id) {
      const context = state.turn;
      state.turn = undefined;
      await publish($, state, context, event.isAborted ? "interrupted" : "finished");
    }
    return next(event);
  });

  on("session.end", ($, event, next) => {
    state.prompt = undefined;
    state.turn = undefined;
    return next(event);
  });
}
