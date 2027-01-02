# MyTerm

## Product design principle

Choose the safest default that keeps the user's workflow seamless and predictable. Preserve their work and keep routine maintenance automatic when MyTerm can verify that it will preserve their state. When safety is uncertain, keep the user's work running and ask for a decision only when it matters.

## When something unexpected happens

MyTerm is built inside MyTerm, so anything odd during a session is a bug report nobody else will file. Whenever something weird or unexpected happens, create an issue for it, every time, without waiting to be asked. That covers a crash, a hang, a prompt or popup nobody expected, a lost message or lost state, a wrong status, a test that fails at random, and a tool that behaves differently from its docs.

1. **Capture first.** Evidence disappears on a retry or restart. Before working around it, record the time with its zone, the app, server and tool versions, what was running, the exact message or a screenshot, the relevant log lines, and the process state.
2. **Look for an existing issue**, open or closed. Add the new evidence to an open one. Otherwise create one with the `bug` and `needs-triage` labels, following [docs/agents/issue-tracker.md](docs/agents/issue-tracker.md).
3. **Write down what is known.** Say what happened, what was expected, the evidence and how to reproduce it. Keep observations apart from guesses at the cause.
4. **File it even when the cause is outside MyTerm** or already worked around. Say what MyTerm could have shown, prevented or recovered from. When there's nothing MyTerm could do, say so in the session instead of filing it.
5. **Keep private data out.** This repository is public: no client names, personal paths, account details, secrets or conversation text, in the issue or its screenshots.
6. **Carry on with the task**, and give the issue's link in the next update. A bug the current change caused is fixed in that change and needs no issue.

## Test packs

CI runs only tests that don't wait. **A test that relies on any amount of waiting to verify something, even one second, belongs in an offline pack, never in CI.** That covers sleeping, polling until something is true, waiting with a time limit, a stand-in program that sleeps, checking how long something took, and calling a helper that does any of these. First try to write the test without the wait: await the result itself, or move a fake clock by hand.

`python3 script/check_ci_tests.py` fails when a waiting test is in a CI pack, and CI runs it. A line that only looks like a wait says so with `not-a-wait: <reason>`. A short wait is still a wait. The one time limit allowed in CI is the kind the test runner puts on a whole test so that a hang ends, such as `.timeLimit` or `--test-timeout`.

### When to run which pack

Before a pull request, run the offline pack of every category the change touches, and name the packs and their results in the pull request. `bash script/test_offline.sh <category>...` runs them, and `all` runs every one.

| Category | Run it when the change touches |
|---|---|
| `sessions` | Terminal sessions: starting, attaching, restarting, restoring, going idle, moving to another server, or the session host |
| `conversations` | Conversation hosts, Claude Code or Codex support, agent hooks, queueing, steering or background work |
| `relay` | Relay connections, accounts, pairing, or panes, files and images from another server |
| `app` | The Mac app's windows, views, browser tabs, command palette, focus or settings |
| `phone` | The iPhone and iPad app |
| `updates` | Update checks, installing the app or the server, or starting the server at login |
| `all` | A Stable release, a change to the test helpers, or a change that fits no single category |

### Adding a test that waits

Put it in one of the categories above. When none fits, add a row to the table that says when to run it, and add the name to `CATEGORIES` in `script/check_ci_tests.py`. No category without a row.

A test that can skip itself, because it needs a program or a setting, gets that from `script/test_offline.sh`. The pack fails when a test skips itself, apart from the few named in `may_skip` there.

- **Rust:** `#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: <category>")]`
- **Swift:** a type ending in `OfflineTests`, in a file of the same name under `Offline/<category>/` in its tests folder
- **Go:** a `*_offline_test.go` file with `//go:build offline` and an `// offline: <category>` comment
- **TypeScript and JavaScript:** a `*.offline.test.*` file with an `// offline: <category>` comment

### What a test leaves behind

**Nothing.** A test ends every program it starts and removes every file and folder it makes, including when it fails. Name what goes in the temporary folder `myterm-...`, or give it a UUID. When something stops on its own time, such as a terminal's host, wait until it has gone before the test ends.

`script/check_leftovers.sh` checks this. The offline packs fail when a program is left running, and CI also when a file or folder is.

## Companion testing

Put as much Companion behavior and regression coverage as possible in unit tests. Reserve UI tests for behavior that needs the rendered interface or real interactions. PR and Beta CI run Companion unit tests only. Run the full simulator suite locally when changing those flows or validating a Stable release. See [Companion testing](docs/COMPANION.md#local-dev-installs-and-testflight).

## Agent skills

### Issue tracker

Before creating, claiming or resolving work, read [docs/agents/issue-tracker.md](docs/agents/issue-tracker.md). Use GitHub Issues in `GordonBeeming/myterm`; the existing MyTerm next map and its canonical URL are recorded there.

### Triage labels

When triaging incoming issues, use the role mapping in [docs/agents/triage-labels.md](docs/agents/triage-labels.md). Wayfinder decisions use only their `wayfinder:` labels.

### Domain docs

Before exploring the codebase, read [docs/agents/domain.md](docs/agents/domain.md). This repo uses one root `GLOSSARY.md` and `docs/adr/` for architectural decisions.
