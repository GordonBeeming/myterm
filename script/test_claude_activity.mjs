import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import test from "node:test";

const source = await readFile(new URL("../Resources/myterm-claude-activity/hooks/register.js", import.meta.url));
const { register } = await import("data:text/javascript;base64," + source.toString("base64"));

// Reports are argv after `claude observer`: activity, session, cwd, turn, call, sequence.
function harness() {
  const hooks = new Map();
  const reports = [];
  const notices = [];
  let available = true;
  const holds = [];
  const takenAt = [];
  let clockFails = false;
  let sessionKnown = true;
  let now = 0;
  const timers = [];
  const api = {
    clock: {
      now: async () => {
        if (clockFails) throw new Error("clock unavailable");
        return 1_000_000 + now;
      },
      after: (ms, callback) => {
        assert.ok(Number.isFinite(ms) && ms >= 0);
        const timer = { at: now + ms, callback, cancelled: false };
        timers.push(timer);
        return { cancel: () => { timer.cancelled = true; } };
      },
    },
    env: { get: async key => ({ MYTERM_RESOURCE_DIR: "/MyTerm Resources", MYTERM_PANE_ID: "pane" })[key] },
    process: {
      run: async (argv, options) => {
        assert.equal(options.timeoutMs, 1000);
        assert.deepEqual(argv.slice(0, 4), ["/bin/sh", "/MyTerm Resources/myterm-agent-hook", "claude", "observer"]);
        const fields = argv.slice(4);
        const hold = holds.find(candidate => candidate.match(fields));
        if (hold) {
          holds.splice(holds.indexOf(hold), 1);
          hold.reached();
          if (await hold.release === "fail") throw new Error("held report failed");
        }
        if (!available) throw new Error("observer unavailable");
        takenAt.push(options.env?.MYTERM_OBSERVER_TAKEN_AT_MS);
        reports.push(fields);
        return { exitCode: 0 };
      },
    },
    session: {
      id: async () => {
        if (!sessionKnown) throw new Error("session unavailable");
        return "session";
      },
      cwd: async () => "/scratch",
    },
    ui: { log: notice => notices.push(notice) },
  };
  register((name, handler) => hooks.set(name, handler));
  function send(name, event, next = input => input) {
    return hooks.get(name)(api, event, next);
  }
  async function start(prompt = "prompt", turnId = "turn") {
    await send("classic.UserPromptSubmit", { session_id: "session", cwd: "/scratch", prompt_id: prompt });
    await send("turn.start", { turnId });
  }
  function requestPermission(tool, input, prompt = "prompt") {
    return send("classic.PermissionRequest", {
      session_id: "session", cwd: "/scratch", prompt_id: prompt, tool_name: tool, tool_input: input,
    });
  }
  function notify(type = "permission_prompt") {
    return send("classic.Notification", { session_id: "session", notification_type: type });
  }
  async function ask(tool, input) {
    await requestPermission(tool, input);
    await notify();
  }
  // A tool call whose body waits until the test settles it.
  // `entered` resolves once the mod has registered the call and handed it to Claude.
  function call(tool, id, input = {}, signal) {
    let settle;
    let enter;
    const entered = new Promise(resolve => { enter = resolve; });
    const next = () => new Promise(resolve => { settle = resolve; enter(); });
    if (signal) next.signal = signal;
    const done = send("tool.call", { tool, tool_use_id: id, ...input }, next);
    return { done, entered, finish: async value => { await entered; settle(value); return done; } };
  }
  function run(tool, id, input = {}) {
    return send("tool.run", { tool, tool_use_id: id, ...input });
  }
  // Holds the matching report inside its send until released; resolves once the send is reached.
  // Releasing with "fail" makes that one send fail.
  function holdReport(match) {
    let reached;
    let release;
    const arrived = new Promise(resolve => { reached = resolve; });
    holds.push({ match, reached, release: new Promise(resolve => { release = resolve; }) });
    return arrived.then(() => release);
  }
  // Moves the engine's clock forward, running each timer that falls due and what it starts.
  async function advance(ms) {
    const until = now + ms;
    for (;;) {
      const due = timers.filter(timer => !timer.cancelled && timer.at <= until).sort((a, b) => a.at - b.at)[0];
      if (!due) break;
      timers.splice(timers.indexOf(due), 1);
      now = due.at;
      await due.callback();
    }
    now = until;
  }
  const pendingTimers = () => timers.filter(timer => !timer.cancelled).length;
  const states = () => reports.map(fields => fields[0]);
  const latest = () => reports.at(-1)[0];
  return { send, start, ask, notify, requestPermission, call, run, reports, notices, states, latest, holdReport, advance, pendingTimers, takenAt,
    failClock: () => { clockFails = true; }, forgetSession: () => { sessionKnown = false; },
    failReporting: () => { available = false; }, restoreReporting: () => { available = true; } };
}

function assertIncreasingSequences(reports) {
  const sequences = reports.map(fields => Number(fields[5]));
  for (const sequence of sequences) assert.ok(Number.isSafeInteger(sequence) && sequence > 0, `sequence ${sequence}`);
  for (let index = 1; index < sequences.length; index++) {
    assert.ok(sequences[index] > sequences[index - 1], `sequences ${sequences.join(",")} must increase`);
  }
}

test("a turn reports snapshots: start, waiting while a dialog is open, working once it is answered, finished", async () => {
  const { send, start, ask, call, run, reports, states } = harness();
  await start();
  const bash = call("Bash", "first", { command: "echo alpha" });
  await ask("Bash", { command: "echo alpha" });
  await run("Bash", "first", { command: "echo alpha" });
  await bash.finish({ result: "alpha" });
  await send("turn.complete", { turnId: "turn", isAborted: false });
  assert.deepEqual(states(), ["start", "waiting", "working", "finished"]);
  assert.deepEqual(reports.map(fields => fields.slice(1, 5)), Array(4).fill(["session", "/scratch", "turn", ""]));
  assertIncreasingSequences(reports);
});

test("the pane stays waiting while any dialog is open and a denied call closes only its own", async () => {
  const { send, start, ask, call, run, states } = harness();
  await start();
  const first = call("Bash", "first", { command: "echo alpha" });
  const second = call("Bash", "second", { command: "echo beta" });
  await ask("Bash", { command: "echo alpha" });
  await ask("Bash", { command: "echo beta" });
  assert.deepEqual(states(), ["start", "waiting"]);
  await run("Bash", "first", { command: "echo alpha" });
  assert.deepEqual(states(), ["start", "waiting"], "the second dialog is still open");
  await second.finish({ deny: "no" });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
  await first.finish({ result: "alpha" });
  await send("turn.complete", { turnId: "turn", isAborted: false });
  assert.deepEqual(states(), ["start", "waiting", "working", "finished"]);
});

test("an interrupted turn cannot be overwritten by its late completion or by child events", async () => {
  const { send, start, reports } = harness();
  await start();
  await send("turn.complete", { turnId: "turn", agentId: "child", isAborted: false });
  await send("turn.complete", { turnId: "turn", isAborted: true });
  await start("next-prompt", "next-turn");
  await send("turn.complete", { turnId: "turn", isAborted: false });
  assert.deepEqual(reports.map(fields => [fields[0], fields[3]]), [
    ["start", "turn"], ["interrupted", "turn"], ["start", "next-turn"],
  ]);
});

test("observer failures preserve original Claude tool errors and call the tool once", async () => {
  const { send, start, ask, failReporting, notices } = harness();
  await start();
  failReporting();
  const original = new Error("original tool error");
  let calls = 0;
  const tool = send("tool.call", { tool: "AskUserQuestion", tool_use_id: "question", questions: [] }, async () => {
    calls++;
    await ask("AskUserQuestion", { questions: [] });
    throw original;
  });
  await assert.rejects(tool, error => error === original);
  assert.equal(calls, 1);
});

test("a report that fails and then gets through shows no warning", async () => {
  const { start, ask, call, failReporting, restoreReporting, advance, notices, states } = harness();
  await start();
  const x = call("Bash", "x", { command: "echo x" });
  await x.entered;
  failReporting();
  await ask("Bash", { command: "echo x" });
  assert.deepEqual(notices, [], "a busy Mac can fail one report, and a retry usually delivers it");
  restoreReporting();
  await advance(500);
  assert.deepEqual(states(), ["start", "waiting"]);
  assert.deepEqual(notices, []);
  await x.finish({ deny: "no" });
});

test("a turn warns once, when every retry has failed", async () => {
  const { send, start, notify, failReporting, advance, notices } = harness();
  await start();
  failReporting();
  await notify("elicitation_dialog");
  await advance(10000);
  assert.deepEqual(notices, []);
  await advance(60000);
  assert.equal(notices.length, 1);
  await send("turn.complete", { turnId: "turn", isAborted: false });
  await advance(60000);
  assert.equal(notices.length, 1, "the same turn does not warn again");
});

test("a turn the user did not type is reported under the session's own identity", async () => {
  const { send, call, run, ask, reports, notices, states } = harness();
  // A background task's notification or a continuation starts a turn with no prompt hook.
  await send("turn.start", { turnId: "woken", text: "" });
  const bash = call("Bash", "first", { command: "echo alpha" });
  await bash.entered;
  await send("classic.PermissionRequest", {
    session_id: "session", cwd: "/scratch", prompt_id: "earlier-prompt", tool_name: "Bash", tool_input: { command: "echo alpha" },
  });
  await send("classic.Notification", { session_id: "session", prompt_id: "earlier-prompt", notification_type: "permission_prompt" });
  await run("Bash", "first", { command: "echo alpha" });
  await bash.finish({ result: "alpha" });
  await send("turn.complete", { turnId: "woken", isAborted: false });
  assert.deepEqual(states(), ["start", "waiting", "working", "finished"]);
  assert.deepEqual(reports.map(fields => fields.slice(1, 4)), Array(4).fill(["session", "/scratch", "woken"]));
  assert.deepEqual(notices, []);
});

test("a turn with no prompt and no session identity warns once", async () => {
  const { send, forgetSession, reports, notices } = harness();
  forgetSession();
  await send("turn.start", { turnId: "first", text: "" });
  await send("turn.start", { turnId: "second", text: "" });
  assert.deepEqual(reports, []);
  assert.equal(notices.length, 1);
});

test("a permission hook that approves a tool by itself never shows a wait", async () => {
  const { send, start, requestPermission, notify, states } = harness();
  await start();
  await send("tool.call", { tool: "Bash", tool_use_id: "first", command: "echo alpha" }, async () => {
    await requestPermission("Bash", { command: "echo alpha" });
    await send("tool.run", { tool: "Bash", tool_use_id: "first", command: "echo alpha" });
    return { result: "alpha" };
  });
  await notify("idle_prompt");
  assert.deepEqual(states(), ["start"]);
});

test("a call that already ran is not a candidate for a later permission dialog", async () => {
  // An automatically approved call keeps its permission flag no longer than it takes to run.
  const { start, requestPermission, ask, call, run, states } = harness();
  await start();
  const first = call("Bash", "first", { command: "echo first" });
  const second = call("Bash", "second", { command: "echo second" });
  await requestPermission("Bash", { command: "echo first" });
  await run("Bash", "first", { command: "echo first" });
  await ask("Bash", { command: "echo second" });
  assert.deepEqual(states(), ["start", "waiting"]);
  await run("Bash", "second", { command: "echo second" });
  assert.deepEqual(states(), ["start", "waiting", "working"], "answering the only dialog ends the wait");
  await first.finish({ result: "one" });
  await second.finish({ result: "two" });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
});

test("a running tool with the same name cannot be grouped with a reshaped permission", async () => {
  const { start, requestPermission, notify, call, run, states } = harness();
  await start();
  const running = call("Bash", "a", { command: "sleep 3" });
  await run("Bash", "a", { command: "sleep 3" });
  const queued = call("Bash", "b", { command: "echo b" });
  await requestPermission("Bash", { command: "echo reshaped", description: "d" });
  await notify();
  assert.deepEqual(states(), ["start", "waiting"]);
  await run("Bash", "b", { command: "echo b" });
  assert.deepEqual(states(), ["start", "waiting", "working"], "A was already running, so it is not part of B's dialog");
  await queued.finish({ result: "b" });
  await running.finish({ result: "a" });
});

test("a question whose input Claude reshapes still closes when its call runs", async () => {
  const { start, ask, call, run, states } = harness();
  await start();
  const questions = [{ question: "Pick", options: [] }];
  const question = call("AskUserQuestion", "question", { questions });
  await ask("AskUserQuestion", { questions: [{ question: "Pick", header: "h" }], answers: {} });
  assert.deepEqual(states(), ["start", "waiting"]);
  await run("AskUserQuestion", "question", { questions });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
  await question.finish({ answers: {} });
});

test("a dialog no call explains is closed by the next tool that runs", async () => {
  const { start, ask, notify, call, run, states } = harness();
  await start();
  await ask("Mystery", { x: 1 });
  assert.deepEqual(states(), ["start", "waiting"]);
  await run("Bash", "later", { command: "echo" });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
  await notify("elicitation_dialog");
  const after = call("Bash", "after", { command: "echo" });
  await after.finish({ result: "ok" });
  assert.deepEqual(states(), ["start", "waiting", "working", "waiting", "working"]);
});

test("a permission prompt with no matching request still shows a wait", async () => {
  const { start, notify, run, states } = harness();
  await start();
  await notify();
  assert.deepEqual(states(), ["start", "waiting"]);
  await run("Bash", "later");
  assert.deepEqual(states(), ["start", "waiting", "working"]);
});

test("several calls that could have asked open one dialog the next run closes", async () => {
  const { start, requestPermission, notify, call, run, states } = harness();
  await start();
  const first = call("Bash", "first", { command: "echo one" });
  const second = call("Bash", "second", { command: "echo two" });
  await requestPermission("Bash", { command: "echo reshaped" });
  await notify();
  assert.deepEqual(states(), ["start", "waiting"]);
  await run("Bash", "second", { command: "echo two" });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
  await first.finish({ result: "one" });
  await second.finish({ result: "two" });
});

test("a tool already running when an unkeyed dialog opens cannot close it by finishing", async () => {
  const { start, ask, call, run, states } = harness();
  await start();
  const a = call("Bash", "a", { command: "sleep 3" });
  await run("Bash", "a", { command: "sleep 3" });
  await ask("Mystery", { x: 1 });
  await a.finish({ result: "a" });
  assert.deepEqual(states(), ["start", "waiting"]);
  const b = call("Bash", "b", { command: "echo b" });
  await b.finish({ deny: "no" });
  assert.deepEqual(states(), ["start", "waiting", "working"], "a call registered after the dialog opened proves progress");
});

test("queued unkeyed dialogs close one at a time, oldest first", async () => {
  const { start, notify, run, states } = harness();
  await start();
  await notify("elicitation_dialog");
  await notify("elicitation_dialog");
  assert.deepEqual(states(), ["start", "waiting"]);
  await run("Bash", "one");
  assert.deepEqual(states(), ["start", "waiting"], "the second dialog is shown next");
  await run("Bash", "two");
  assert.deepEqual(states(), ["start", "waiting", "working"]);
});

test("a dialog that opens while an earlier answer is being reported keeps the pane waiting", async () => {
  // Every report is a separate process, so a slow one must not let an older state land last.
  const { start, ask, notify, call, run, holdReport, reports, latest } = harness();
  await start();
  const x = call("Bash", "x", { command: "echo x" });
  await ask("Bash", { command: "echo x" });
  const releaseWorking = holdReport(fields => fields[0] === "working");
  const answered = run("Bash", "x", { command: "echo x" });
  const release = await releaseWorking;
  const second = notify("elicitation_dialog");
  release();
  await answered;
  await second;
  assert.equal(latest(), "waiting");
  assertIncreasingSequences(reports);
  await x.finish({ result: "x" });
  assert.equal(latest(), "waiting", "x was already running when the second dialog opened");
});

test("a grouped permission that opens while the first is being resolved keeps the pane waiting", async () => {
  const { start, requestPermission, notify, call, run, holdReport, reports, latest } = harness();
  await start();
  const a = call("Bash", "a", { command: "echo a" });
  const b = call("Bash", "b", { command: "echo b" });
  await requestPermission("Bash", { command: "echo reshaped" });
  await notify();
  const releaseWorking = holdReport(fields => fields[0] === "working");
  const answered = run("Bash", "a", { command: "echo a" });
  const release = await releaseWorking;
  // Claude does not wait for the slow report before the next dialog opens.
  const c = call("Bash", "c", { command: "echo c" });
  const requested = requestPermission("Bash", { command: "echo c" });
  const asked = notify();
  release();
  await Promise.all([answered, c.entered, requested, asked]);
  assert.equal(latest(), "waiting");
  assertIncreasingSequences(reports);
  await run("Bash", "c", { command: "echo c" });
  assert.equal(latest(), "working");
  await Promise.all([a.finish({}), b.finish({}), c.finish({})]);
});

test("an earlier answer cannot clear a dialog that opened while its report was in flight", async () => {
  const { start, ask, requestPermission, notify, call, run, holdReport, latest } = harness();
  await start();
  const x = call("Bash", "x", { command: "echo x" });
  await ask("Bash", { command: "echo x" });
  const releaseWorking = holdReport(fields => fields[0] === "working");
  const answered = run("Bash", "x", { command: "echo x" });
  const release = await releaseWorking;
  const requested = requestPermission("Mystery", { x: 1 });
  const asked = notify();
  release();
  await Promise.all([answered, requested, asked]);
  assert.equal(latest(), "waiting");
  await x.finish({});
});

test("a snapshot that fails to send is sent again by the next hook event", async () => {
  const { start, ask, call, run, failReporting, restoreReporting, states } = harness();
  await start();
  const y = call("Bash", "y", { command: "echo y" });
  await ask("Bash", { command: "echo y" });
  failReporting();
  await run("Bash", "y", { command: "echo y" });
  restoreReporting();
  const z = call("Read", "z", { file_path: "/a" });
  await z.entered;
  assert.deepEqual(states(), ["start", "waiting", "working"]);
  await z.finish({});
  await y.finish({});
});

test("a denial whose report fails is retried even though its call is gone", async () => {
  const { start, ask, call, failReporting, restoreReporting, requestPermission, states } = harness();
  await start();
  const denied = call("Bash", "denied", { command: "rm -rf /" });
  await ask("Bash", { command: "rm -rf /" });
  failReporting();
  await denied.finish({ deny: "no" });
  restoreReporting();
  await requestPermission("Read", { file_path: "/a" });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
});

test("a start that fails is sent as a start once reporting recovers", async () => {
  const { send, failReporting, restoreReporting, call, states } = harness();
  failReporting();
  await send("classic.UserPromptSubmit", { session_id: "session", cwd: "/scratch", prompt_id: "prompt" });
  await send("turn.start", { turnId: "turn" });
  restoreReporting();
  const a = call("Bash", "a");
  await a.entered;
  assert.deepEqual(states(), ["start"]);
  await a.finish({});
});

test("a cancelled callback updates the turn without starting a report", async () => {
  const { send, start, ask, call, states } = harness();
  await start();
  const abandoned = new AbortController();
  const x = call("Bash", "x", { command: "echo x" }, abandoned.signal);
  await ask("Bash", { command: "echo x" });
  abandoned.abort();
  await x.finish({ deny: "cancelled" });
  assert.deepEqual(states(), ["start", "waiting"]);
  await send("turn.complete", { turnId: "turn", isAborted: true });
  assert.deepEqual(states(), ["start", "waiting", "interrupted"]);
});

test("approving a keyed call does not also close an unmatched dialog", async () => {
  const { start, ask, notify, call, run, states } = harness();
  await start();
  const a = call("Bash", "a", { command: "echo a" });
  await a.entered;
  await ask("Bash", { command: "echo a" });
  await notify("elicitation_dialog");
  assert.deepEqual(states(), ["start", "waiting"]);
  await run("Bash", "a", { command: "echo a" });
  assert.deepEqual(states(), ["start", "waiting"], "the question is still open");
  await run("Bash", "later");
  assert.deepEqual(states(), ["start", "waiting", "working"]);
  await a.finish({});
});

test("one call closes at most one unmatched dialog, at run or at completion", async () => {
  const { start, notify, call, run, states } = harness();
  await start();
  await notify("elicitation_dialog");
  await notify("elicitation_dialog");
  const x = call("Bash", "x", { command: "echo x" });
  await run("Bash", "x", { command: "echo x" });
  await x.finish({});
  assert.deepEqual(states(), ["start", "waiting"], "the second dialog is still open");
  const y = call("Bash", "y", { command: "echo y" });
  await y.finish({ deny: "no" });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
});

test("a wait that fails to send is retried on the engine's clock while Claude sits on the dialog", async () => {
  const { start, ask, call, failReporting, restoreReporting, advance, pendingTimers, states } = harness();
  await start();
  const x = call("Bash", "x", { command: "echo x" });
  await x.entered;
  failReporting();
  await ask("Bash", { command: "echo x" });
  assert.deepEqual(states(), ["start"]);
  await advance(500);
  assert.deepEqual(states(), ["start"], "still failing, so it backs off");
  restoreReporting();
  await advance(1000);
  assert.deepEqual(states(), ["start", "waiting"]);
  assert.equal(pendingTimers(), 0, "a delivered snapshot needs no more retries");
  await x.finish({ deny: "no" });
});

test("retries stop after about thirty seconds", async () => {
  const { start, notify, failReporting, advance, pendingTimers, states } = harness();
  await start();
  failReporting();
  await notify("elicitation_dialog");
  await advance(60000);
  assert.equal(pendingTimers(), 0);
  assert.deepEqual(states(), ["start"]);
});

test("a newer snapshot takes over from a pending retry", async () => {
  const { start, notify, run, failReporting, restoreReporting, advance, pendingTimers, states } = harness();
  await start();
  failReporting();
  await notify("elicitation_dialog");
  assert.equal(pendingTimers(), 1);
  restoreReporting();
  await run("Bash", "a");
  assert.equal(pendingTimers(), 0);
  await advance(60000);
  assert.deepEqual(states(), ["start", "working"], "the stale wait is never resent");
});

test("a callback that sees its state already being sent still sends it if that send fails", async () => {
  const { start, ask, call, run, holdReport, latest, reports } = harness();
  await start();
  const a = call("Bash", "a", { command: "echo a" });
  const b = call("Read", "b", { file_path: "/b" });
  await Promise.all([a.entered, b.entered]);
  await ask("Bash", { command: "echo a" });
  const releaseWorking = holdReport(fields => fields[0] === "working");
  const approved = run("Bash", "a", { command: "echo a" });
  const release = await releaseWorking;
  const finished = b.finish({});
  release("fail");
  await Promise.all([approved, finished]);
  assert.equal(latest(), "working", "B's callback resent the state the failed send carried");
  assert.equal(reports.filter(fields => fields[0] === "working").length, 1);
  await a.finish({});
});

test("once a turn has ended, a callback that joined an earlier send cannot report it running again", async () => {
  const { send, start, ask, requestPermission, call, holdReport, advance, states, pendingTimers } = harness();
  await start();
  const x = call("Bash", "x", { command: "echo x" });
  await x.entered;
  const releaseWaiting = holdReport(fields => fields[0] === "waiting");
  const asked = ask("Bash", { command: "echo x" });
  const releaseFirst = await releaseWaiting;
  const joined = requestPermission("Read", { file_path: "/joined" });
  const releaseInterrupted = holdReport(fields => fields[0] === "interrupted");
  const interrupted = send("turn.complete", { turnId: "turn", isAborted: true });
  releaseFirst();
  const releaseFinal = await releaseInterrupted;
  releaseFinal("fail");
  await Promise.all([asked, joined, interrupted]);
  assert.deepEqual(states(), ["start", "waiting"], "the joining callback sent nothing for the ended turn");
  await advance(500);
  assert.deepEqual(states(), ["start", "waiting", "interrupted"], "only the final snapshot is retried");
  assert.equal(pendingTimers(), 0);
  x.done.catch(() => {});
});

test("a newer turn, even one the mod cannot observe, cancels an older turn's retry", async () => {
  const { send, start, failReporting, restoreReporting, forgetSession, advance, pendingTimers, states } = harness();
  await start();
  failReporting();
  await send("turn.complete", { turnId: "turn", isAborted: true });
  assert.equal(pendingTimers(), 1);
  restoreReporting();
  forgetSession();
  await send("turn.start", { turnId: "unobserved" });
  assert.equal(pendingTimers(), 0);
  await advance(60000);
  assert.deepEqual(states(), ["start"], "the old interruption is never sent over the new turn");
});

test("a retry carries the time its snapshot was taken, not the time it is resent", async () => {
  const { start, notify, failReporting, restoreReporting, advance, takenAt, states } = harness();
  await start();
  await advance(100);
  failReporting();
  await notify("elicitation_dialog");
  restoreReporting();
  await advance(500);
  assert.deepEqual(states(), ["start", "waiting"]);
  assert.deepEqual(takenAt, ["1000000", "1000100"]);
});

test("a clock that fails skips the report and never touches the tool call", async () => {
  const { send, start, failClock, notices } = harness();
  await start();
  failClock();
  let calls = 0;
  const result = await send("tool.call", { tool: "Bash", tool_use_id: "x", command: "echo x" }, async () => {
    calls++;
    return { result: "x" };
  });
  assert.deepEqual(result, { result: "x" });
  assert.equal(calls, 1);
  const original = new Error("tool failed");
  await assert.rejects(send("tool.call", { tool: "Bash", tool_use_id: "y", command: "echo y" }, async () => { throw original; }),
    error => error === original);
  await assert.doesNotReject(send("turn.complete", { turnId: "turn", isAborted: false }));
  assert.equal(notices.length, 1);
});

test("a subagent's permission request does not make the next parent dialog unmatched", async () => {
  const { send, start, ask, call, run, states } = harness();
  await start();
  await send("classic.PermissionRequest", {
    session_id: "session", prompt_id: "prompt", agent_id: "child", tool_name: "Bash", tool_input: { command: "child" },
  });
  const a = call("Bash", "a", { command: "echo a" });
  const b = call("Read", "b", { file_path: "/b" });
  await Promise.all([a.entered, b.entered]);
  await ask("Bash", { command: "echo a" });
  await run("Read", "b", { file_path: "/b" });
  assert.deepEqual(states(), ["start", "waiting"], "B running does not answer A's dialog");
  await run("Bash", "a", { command: "echo a" });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
  await Promise.all([a.finish({}), b.finish({})]);
});

test("an unmatched permission that was approved without a dialog is retired when its tool runs", async () => {
  const { start, requestPermission, ask, call, run, send, states } = harness();
  await start();
  await requestPermission("Mystery", { x: 1 });
  await send("tool.run", { tool: "Mystery", tool_use_id: "unregistered", x: 1 });
  const a = call("Bash", "a", { command: "echo a" });
  const b = call("Read", "b", { file_path: "/b" });
  await Promise.all([a.entered, b.entered]);
  await ask("Bash", { command: "echo a" });
  await run("Read", "b", { file_path: "/b" });
  assert.deepEqual(states(), ["start", "waiting"], "A's dialog is matched to A, so B running does not close it");
  await run("Bash", "a", { command: "echo a" });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
  await Promise.all([a.finish({}), b.finish({})]);
});

test("a dialog several calls could have opened closes once all of them are denied", async () => {
  const { start, requestPermission, notify, call, run, states } = harness();
  await start();
  const running = call("Read", "running", { file_path: "/r" });
  await running.entered;
  await run("Read", "running", { file_path: "/r" });
  const first = call("Bash", "first", { command: "echo one" });
  const second = call("Bash", "second", { command: "echo two" });
  await Promise.all([first.entered, second.entered]);
  await requestPermission("Bash", { command: "reshaped one" });
  await requestPermission("Bash", { command: "reshaped two" });
  await notify();
  assert.deepEqual(states(), ["start", "waiting"]);
  await running.finish({});
  assert.deepEqual(states(), ["start", "waiting"], "a tool already running says nothing about the dialog");
  await first.finish({ deny: "no" });
  assert.deepEqual(states(), ["start", "waiting"], "the other call may still be the one asking");
  await second.finish({ deny: "no" });
  assert.deepEqual(states(), ["start", "waiting", "working"]);
});

test("Claude Code accepts the mod", { skip: spawnSync("claude", ["--version"]).error ? "claude is not on PATH" : false }, () => {
  const mod = fileURLToPath(new URL("../Resources/myterm-claude-activity", import.meta.url));
  const result = spawnSync("claude", ["plugin", "validate", mod], { encoding: "utf8", timeout: 60000 });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.doesNotMatch(result.stdout + result.stderr, /✘/);
});
