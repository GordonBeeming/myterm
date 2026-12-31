# The server resumes an agent that was cut off

## Status

Accepted.

## Context

A conversation's agent can die in the middle of a turn: the program crashes, the thread looking after the conversation fails, or the server stops while the turn is open. MyTerm closed the turn off and waited. The agent's session was still resumable, but nothing resumed it, so work stayed stopped until a person noticed.

## Decision

The server resumes an agent that died with work in progress: a turn, a message on its way, or work in the background. It starts the same session again with the same folder, model and permissions, and sends a message authored by "MyTerm" saying that it was cut off, what background work was lost, and to check what is already done before carrying on. Messages a person had queued go after it.

It does this only where all of these hold:

- the conversation isn't archived
- the agent's session id is saved
- the person didn't ask that turn to stop
- the agent didn't end the turn as failed itself, as it does for a usage limit or an API error

The limits:

- Three tries, after 5 seconds, 30 seconds and 2 minutes, without a turn completing. A completed turn or a message from a person starts the count again.
- With less than 500 MB free, the try waits and isn't used up.
- When the tries run out, or full access has been turned off since, the conversation says so with an error whose code is `resumeFailed`, and what was queued is marked undelivered.
- Stopping while a resume is waiting cancels it.

After giving up, the conversation's saved state says "The agent could not be resumed", so lists show it and a restart keeps it. A person's message or archiving clears it. A person's stop doesn't set it.

What is owed is kept in its own table, `resumes`, one row for each affected conversation. It holds the number of tries, when the next is due, the lost background work, whether a person's stop is under way and whether the agent ended its last turn as failed. The row is removed when a turn completes or the conversation is archived. Taking the due time off the row and queueing MyTerm's message happen in one transaction, so a crash on either side leaves one message.

This covers agents that died. An agent that is alive but has gone silent is not covered yet.

## Alternatives considered

- **Keep waiting for a person.** Work that could have finished overnight sits stopped.
- **Send the last message again.** The agent may have done part of it, so repeating it can do the same thing twice.
- **Retry without a limit.** A session that fails on start would loop for good and use up the account's usage.

## Consequences

- After an update or a restart, conversations that had a turn open carry on by themselves.
- A resumed agent can repeat a step it finished but hadn't recorded. It is told to check first.
- An older server ignores the new table. An older app shows MyTerm's message as coming from "MyTerm".
