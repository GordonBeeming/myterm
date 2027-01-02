# Sessions move to the updated server by themselves

## Status

Accepted.

## Context

An update replaced only the frontend. The session owner, and with it every shell and agent, stayed on the release that started it until a person chose "Restart Server", which ends everything at once. With many agents open there was rarely a good time for that, so fixes in the owner and in the conversation host reached people late.

A process can't hand a running terminal to another process, so a session moves by being stopped in one owner and started again in another under the same id. That loses nothing only when the session is idle, and it is safe only when exactly one owner can start it at any moment.

## Decision

After an update, a new session owner starts beside the earlier one and takes every new session once the updater has accepted the release. Idle terminals and conversations move to the new release one at a time, with no app open. A session that can't be moved with certainty stays where it is and keeps working.

### Terminals

- There are up to nine owners, each in a numbered slot with its own socket, lock and saved sessions. The frontend holds a lease on each and sends every request to the owner that has the session.
- `owners.json` in the restore folder is the ledger of moves in flight. Each entry has the step, the whole restore record, and the id and start time of every process in the pane. A session in the ledger belongs to nobody else, whatever an owner's own file says.
- A move goes through these steps. The ledger is written before the stop, and again once everything in the pane has gone:
  1. Fetch the screen and scrollback, and look again at whether the session is idle.
  2. Save the screen and write the move to the ledger.
  3. Ask the earlier owner to stop the session.
  4. Wait until its shell and agents are gone. What ignores the hangup gets a termination signal after 3 seconds and is killed after 8.
  5. Ask the current owner to take over the record. It saves the record, shows the screen again, starts the shell and runs the agent's saved resume command.
  6. Remove the move from the ledger and end the clients' connections without a reason, so that they attach again.
- After a crash, the next frontend continues from the step in the ledger. If the earlier owner still has the session, the move is dropped.
- Any output, key or resize after the screen was fetched calls the move off. A client that asks for control before the stop gets it, and the session stays.
- An earlier owner with no sessions leaves. One that a frontend started does so when its lease ends. One with a service manager of its own gets a termination signal once it has said twice that it has no sessions. An owner is never killed. If it doesn't leave within 30 seconds, the restart status says so.

A terminal is idle when nothing was printed or typed for 30 seconds, its line is known to be empty, and one of these is in front:

- A shell at its prompt with nothing else running in the pane. A shell that runs a loop or a `read` in its own process is told from one at a prompt by the terminal's mode.
- An agent that isn't working or waiting for a person, and that has a saved resume command. The servers it started for its tools count as part of it when they started within two minutes of it, share its Unix session and listen on no port.

The options an agent was started with are read from the running process just before the move and added to its resume command, in the record that the ledger keeps. An agent that skips approvals or has a wider sandbox comes back the same way, because the person chose that for it. An agent with an option the server doesn't know stays, and "Move now" doesn't change that. Antigravity and Grok stay too, because their reports don't reliably show that background work has ended.

Whether a line is empty comes from what was typed and from the marks that MyTerm's zsh integration and the agents' hooks print. An owner of this release keeps track of that from a session's start. For an earlier owner the frontend has to see the mark itself, and a release that doesn't say which agents are working is believed only when the frontend saw the turn begin and end.

### Conversations

A new conversation host starts beside the older one and answers every client. The supervisor renames the older host's socket, then its lock, so the older host keeps running. Requests about a conversation the older host still has are passed on to it. Each conversation moves by itself once nothing of it is running; anything that can't be checked counts as running. Before the older host is asked to stop, the new log records where the conversation was, so a crash at any step can be picked up at the next start. Releases before the second log can only archive, so their rows are copied into conversations-2.sqlite. Later releases share that log, and a move only changes which host holds the conversation. After a rollback to a release before the second log, moved conversations show there as archived.

### Updates that are undone, and earlier releases

Releases up to 1.9.38 know one owner, in the first slot. They start one there when its lock is free, and a session that owner doesn't list is started again under a new id, with its agent. A second owner would then run the same agents.

- Nothing moves, terminal or conversation, until `activation.json` says that the updater accepted the release. An update that was interrupted stops counting once the owner it began with has gone, because the updater only goes back while that owner runs. A record that can't be read holds everything, and the restart status says `updateUnfinished`.
- Until then a new terminal starts with the owner in the first place, because the release before looks nowhere else if the updater goes back. When an update is pending and no such owner answers, the request waits up to 15 seconds and then fails with a message to try again. If the record can't be read, the terminal then starts with the new owner, since an updater that can't read it can't go back either. Lists, attaches and the updater's own checks never wait.
- An owner that dies can leave an agent running that ignored the hangup. Each owner writes down the shell of every session beside its saved sessions, and when that shell was last seen running, in a file of its own that 1.9.38 doesn't look at. A frontend does the same for the sessions of an owner that doesn't. The process number of a shell isn't used again while anything is left in its Unix session, so the next owner can find what stayed behind. Before it types a resume command, it asks the agent to leave, and kills it after 8 seconds. Other programs that were started to outlive their terminal are left alone.
- Once that Unix session is empty, another shell can get the same number. So an agent is only signalled when it was already there while the shell was known to run, when the shell itself is still there, or when it has the terminal's id in its environment.
- The command isn't run when the agent is still there after 12 seconds, when it may be another terminal's, when the old shell still has an owner, or when a list of earlier shells can't be read. The terminal says why, and the restart status says `stillRunning`. An unreadable list counts until the Mac restarts, because no process outlives that.
- macOS sometimes keeps a process for hours after it has ended. Signal 0 still reaches it, but the system says it can't be found when asked about it. It can't run anything, so everything that waits for a process to end counts it as gone. A process that can't be looked at counts as running.
- A move waits only for the owners it's about. An owner that doesn't answer is left alone for 15 seconds at a time, and a move that hasn't finished after 20 seconds no longer holds up the others. Before a stopped session is started, every earlier owner is asked whether it has it. For one that doesn't answer, its saved file decides.
- Until the update is accepted, a conversation that is created goes to the earlier release's host, and nothing moves, so it is still there after going back. If that host has gone, requests wait up to 15 s and are then refused with "The server update is not finished yet. Try again in a moment."
- After going back, the newer conversation host leaves once it has no work of its own, and puts the earlier host's socket and lock back.
- An owner in another slot tries for the first slot's lock every 50 ms. When it is free and no saved sessions are left there, the owner takes the lock, answers by the first slot's names as well as its own, and then renames its saved sessions to the name that earlier releases read. It keeps its own number. A crash between those steps leaves the sessions saved under one of the two names.
- While only some sessions have moved, no arrangement of names helps, because one earlier release can't reach two owners. The app and the server manager refuse the switch instead.

### What a person can ask for

- "Move now" (request `60`) skips the 30 seconds of quiet, the check for unsent text and the check that the whole screen can be kept. The app warns first that unsent text will be lost. Work in progress is still refused.
- "Restart Server" goes to every owner. With "when idle", the current owner waits for the agents of the earlier ones as well.
- The restart status lists what is still with an earlier release in `held`, with its version and the reason it stays. `heldTotal` is the full count.

## Alternatives considered

- **Keep waiting for a person to restart.** It ends programs that aren't agents, and most people put it off.
- **Pass the terminals' file descriptors to the new owner.** Releases already installed can't send them, and the shells would still be children of a process that has to leave.
- **Move a session after a long quiet, whatever its line holds.** A draft that someone typed and didn't send would be lost without a word.
- **Keep the first slot's lock with the frontend.** It ends with each update and each crash, which is when an earlier release would look.

## Consequences

- A shell that moved is a new shell in the same folder. Exported variables, an activated virtual environment, functions and background settings are gone, as after a restart. The screen and scrollback come back.
- On the first update from a release before this one, a terminal that nobody touches stays until it is used, because that release can't say whether its line is empty.
- bash and fish don't print the prompt mark. Once something has been typed at such a prompt, the terminal stays until "Move now" or a restart.
- "Move now" can end a shell loop that reads keys the way a prompt does: any loop with fish's own `read`, and in zsh a loop with `read -s -k` that began before the update under a release that doesn't report its lines. The server doesn't move these by itself, because what was typed to start the loop is the last thing it knows of the line.
- Which shells a session had is written down without waiting for the disk. That's enough when a process dies, and after the Mac itself stops there's nothing left to look for.
- A frontend writes down the shells of a 1.9.38 owner only once it watches them. If the frontend and that owner die within moments of the update, an agent that survives can be missed. A 1.9.38 owner that its service manager restarts also brings its sessions back without looking.
- Owners from before the restart request (1.8) keep their sessions through "Restart Server".
- For up to about 100 ms after the earlier owner has left, its place is free, and an earlier release that started in that moment could take it. The same is true while sessions of an earlier owner that died are still being brought back.
- A terminal opened before the updater accepts a release starts in the earlier release, and moves later like any other.
- Waiting for busy sessions costs little. With 30 of them, on a Mac with about 2,200 processes, the new frontend of a release build used about 0.7% of a core, whether they were quiet or two of them printed without pause.
