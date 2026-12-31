# Restart replaces the session owner, and the server runs it

## Status

Accepted.

## Context

A MyTerm server on macOS runs as two processes. The frontend accepts client connections. The session owner holds every PTY, and each shell is its child. Updates and "Restart Server" replaced only the frontend, so panes survived. The owner itself only changed after a reboot, a logout or a crash.

That design meant a fix to how the owner starts never reached anyone who already had one running. The case that exposed it was launchd's `ProcessType`. A job with no type is treated as a background daemon and capped at Utility priority, and every process it starts inherits that cap. A running process can't lift its own cap. Release 1.9.3 set `ProcessType=Interactive`. Owners that were already running stayed at priority 20 instead of 31, and so did every shell and agent under them, which made new tabs and busy agents slow whenever the Mac was loaded.

Restart also has to work for clients that aren't on the same Mac. A phone reaches the server through the relay, and a future server may run on Linux. Neither can call `launchctl` or know how the server is supervised.

## Decision

"Restart Server" restarts the whole server, owner included. A client sends one request, and the server does the rest.

- The request is kind `23`, which takes a 16-byte client id and a JSON action: `whenIdle`, `now`, `cancel` or `status`. The server answers every action with `0x8d` and the restart status described below. A relay client may send it only with its own non-zero client id. A server that predates the request ends the connection. The Mac app then retires the old owner itself (see Consequences), and restarts just the frontend only when it can find no owner.
- The status is a JSON object with `state` (`none`, `waiting` or `restarting`), `busy`, `ownerPid`, an `error` sentence when there is one, and two lists. Readers treat each key added after `state` and `busy` as optional, so an older owner's reply still decodes.
  - `agents` has one entry for each session counted in `busy`: `session`, `activity` (`working` or `awaitingInput`), `forSeconds` in that activity, `quietSeconds` since the pane last printed, and `resumable`, which says a resume command is saved. MyTerm's own notices don't count as printing.
  - `resumes` has one entry for each session this owner tried to resume: `session` and `state` (`waiting`, `resuming`, `waitingForNetwork`, `back` or `failed`). A failed entry has a `reason`: `noPrompt`, `noShellIntegration`, `paneBusy`, `folderMissing`, `wrongFolder`, `networkTimeout`, `launchFailed`, `agentFailed`, `cancelled` or `ended`.
  - `agentsTotal` and `resumesTotal` are the full counts. Each list holds at most 200 entries, which keeps the reply within one 64 KB frame. A cut list keeps the longest-running agents and puts failed resumes first.
  - The reply carries session ids and codes, never commands, folders or titles.
- A resume is `back` once the agent's own hook has reported since the command was typed, or once the launcher has stayed alive past the 30-second early-failure window. Typing the command isn't enough. A clean exit before either is `failed` with `ended`, and an early failure that is about to be retried is still `resuming`. A hook report in a pane whose resume failed, such as after a person resumes by hand, turns it into `back`. The outcome stays listed after the run finishes and after the shell ends. A restore request with `retry` set runs a finished resume again, once per request. The app sends the field only when a person asks, because an older owner refuses a request with a field it doesn't know.
- To wait for idle, the owner reads the agent activity markers (OSC 7337) that hooks write into a pane, which it already forwards. An agent that last reported working or waiting for input holds a `whenIdle` restart back while a program is still in front of its shell, so an agent killed before it could report its exit doesn't block the restart forever. The pane has to stay idle for a second before the restart commits. `now` skips the wait. An idle agent resumes more cleanly, but the person decides whether that's worth waiting for.
- To stop, the owner saves restore state while keeping the specs of the shells it is about to stop. It sends SIGHUP to each shell's process group, waits up to 10 seconds, kills whatever is left, and exits with status 75 (`EX_TEMPFAIL`).
- To come back, the job that launchd supervises reloads itself from its own plist, so the new owner gets the job's current definition, including its priority. Launchd starts a job from the definition it has loaded, so a plain restart would keep the old one. The restarting process starts a detached helper that boots the job out and bootstraps it again from the path launchd reports. An owner the frontend started leaves a short-lived marker beside its socket, named for its instance. The frontend sees the lease drop with the marker present and reloads its own job the same way. The new frontend may start an owner even when it normally requires an external one, but only while the marker is fresh and names the owner that just stopped. A job outside the user's launchd domain, or a server with no service manager, exits 75 for its supervisor instead.
- The new owner restores each pane under its original id, and saved agent conversations resume at the first prompt, as after any other restart.

The Mac app also reloads a frontend whose plist changed, or whose loaded definition doesn't run it as interactive, instead of only kickstarting it. A frontend can be replaced at any time without ending the shells, so this is safe.

## Alternatives considered

- **Restart only when the person reboots.** The cap stays until then, and nothing tells the person why their terminal is slow.
- **Have the app stop the owner over launchd.** That works only on the same Mac, and it would duplicate supervision logic that each platform's service manager already has.
- **Re-exec the owner in place.** The new image keeps the old process's launchd role, so the cap stays.
- **Restart automatically when every agent is idle.** Restarting still ends running programs that aren't agents, such as a dev server or an editor. The product principle is to keep work running and ask when it matters, so a person starts the restart.

## Consequences

- Updating the owner's start-up behaviour now reaches existing installs at the next restart instead of the next reboot.
- A restart ends programs that aren't agents. Their panes come back as fresh shells in the same folder.
- The relay can now request a restart. A Companion button for it is still to come.
- A frontend left behind by a failed restart without a marker behaves as before, so a crash loop can't start a second owner.
- An owner older than this decision can't take the request. The Mac app waits on its own view of the agents, then has the current release retire that owner with `retire-owner`, which checks the process's start time, arguments and lock before it signals anything. It applies whenever the running owner is that old, which in practice is the first restart after upgrading.
