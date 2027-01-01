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

## Slow server tests

Server tests that mostly wait, such as proving a busy session is never moved, are left out of CI by the `slow-tests` feature. Run `bash script/test_server_slow.sh` before a pull request that changes how sessions or conversations move, restart, resume or are handed over, and say so in the pull request. Add a name to run only the matching tests.

Write a new test without long pauses when you can: wait for the thing itself instead of sleeping. When it has to wait for more than about five seconds in total, mark it:

```rust
#[cfg_attr(not(feature = "slow-tests"), ignore = "slow: run script/test_server_slow.sh")]
```

## Companion testing

Put as much Companion behavior and regression coverage as possible in unit tests. Reserve UI tests for behavior that needs the rendered interface or real interactions. PR and Beta CI run Companion unit tests only. Run the full simulator suite locally when changing those flows or validating a Stable release. See [Companion testing](docs/COMPANION.md#local-dev-installs-and-testflight).

## Agent skills

### Issue tracker

Before creating, claiming or resolving work, read [docs/agents/issue-tracker.md](docs/agents/issue-tracker.md). Use GitHub Issues in `GordonBeeming/myterm`; the existing MyTerm next map and its canonical URL are recorded there.

### Triage labels

When triaging incoming issues, use the role mapping in [docs/agents/triage-labels.md](docs/agents/triage-labels.md). Wayfinder decisions use only their `wayfinder:` labels.

### Domain docs

Before exploring the codebase, read [docs/agents/domain.md](docs/agents/domain.md). This repo uses one root `GLOSSARY.md` and `docs/adr/` for architectural decisions.
