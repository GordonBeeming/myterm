import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

const source = await readFile(new URL("../Resources/myterm-claude-activity/hooks/register.js", import.meta.url));
const { register } = await import("data:text/javascript;base64," + source.toString("base64"));

function harness() {
  const hooks = new Map();
  const reports = [];
  const notices = [];
  let available = true;
  const api = {
    env: { get: key => ({ MYTERM_RESOURCE_DIR: "/MyTerm Resources", MYTERM_PANE_ID: "pane" })[key] },
    process: {
      run: async (argv, options) => {
        if (!available) throw new Error("observer unavailable");
        assert.equal(options.timeoutMs, 1000);
        reports.push(argv.slice(4));
        return { exitCode: 0 };
      },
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
  async function ask(tool, input) {
    await requestPermission(tool, input);
    await send("classic.Notification", { session_id: "session", notification_type: "permission_prompt" });
  }
  return { send, start, ask, requestPermission, reports, notices, failReporting: () => { available = false; } };
}

test("permission results settle only their call and native completion settles cancellation", async () => {
  const { send, start, ask, reports } = harness();
  await start();
  let answerFirst;
  let cancelSecond;
  const first = send("tool.call", { tool: "Bash", tool_use_id: "first", command: "echo alpha" },
    () => new Promise(resolve => { answerFirst = resolve; }));
  const abandoned = new AbortController();
  const nextSecond = () => new Promise(resolve => { cancelSecond = resolve; });
  nextSecond.signal = abandoned.signal;
  const second = send("tool.call", { tool: "Bash", tool_use_id: "second", command: "echo beta" }, nextSecond);
  await ask("Bash", { command: "echo alpha" });
  await ask("Bash", { command: "echo beta" });
  const toolResult = { result: "alpha" };
  answerFirst(toolResult);
  assert.equal(await first, toolResult);
  abandoned.abort();
  const denial = { deny: "cancelled" };
  cancelSecond(denial);
  assert.equal(await second, denial);
  await send("turn.complete", { turnId: "turn", reason: "answer", isAborted: false });
  assert.deepEqual(reports.map(fields => [fields[0], fields[4]]), [
    ["start", ""], ["waiting", "first"], ["waiting", "second"],
    ["resolved", "first"], ["finished", ""],
  ]);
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
  assert.equal(notices.length, 2);
});

test("permission hooks can approve a tool without making it wait for the user", async () => {
  const { send, start, requestPermission, reports } = harness();
  await start();
  await send("tool.call", { tool: "Bash", tool_use_id: "first", command: "echo alpha" }, async () => {
    await requestPermission("Bash", { command: "echo alpha" });
    return { result: "alpha" };
  });
  await send("classic.Notification", { session_id: "session", notification_type: "idle_prompt" });
  assert.deepEqual(reports.map(fields => fields[0]), ["start"]);
});

test("an earlier automatic approval cannot clear a different unanswered dialog", async () => {
  const { send, start, requestPermission, ask, reports } = harness();
  await start();
  const finishes = {};
  const run = (id) => send("tool.call", { tool: "Bash", tool_use_id: id, command: "echo " + id },
    () => new Promise(resolve => { finishes[id] = resolve; }));
  const first = run("first");
  const second = run("second");
  await requestPermission("Bash", { command: "echo first" });
  await ask("Bash", { command: "echo second" });
  finishes.first({ result: "one" });
  await first;
  assert.deepEqual(reports.map(fields => fields[0]), ["start", "waiting"]);
  finishes.second({ result: "two" });
  await second;
  assert.deepEqual(reports.map(fields => [fields[0], fields[4]]), [
    ["start", ""], ["waiting", "permission-group:1"], ["resolved", "permission-group:1"],
  ]);
});
