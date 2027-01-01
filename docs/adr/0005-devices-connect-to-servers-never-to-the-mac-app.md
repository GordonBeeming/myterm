# Devices connect to servers, never to the Mac app

## Status

Accepted.

## Context

The phone used to pair with the Mac app, which passed everything on to the server beside it. Quitting the app cut the phone off while the server and its work kept running. The phone also made people choose a computer first, although their workspaces are one set that can hold tabs from several servers. A server without the app, such as one on Linux, could not be used from a phone at all.

## Decision

- Every server connects to the relay itself. Phones, tablets and Mac apps are clients of servers, and nothing connects to the Mac app.
- People sign in to an account, not to a computer. The account holds one set of folders, workspaces and snippets, the same on every device. Every tab names the server it runs on, and a workspace can mix servers.
- The Mac app reaches its own Mac's server through a local socket and every other server through the relay.
- Every server offers the same things: terminals, conversations, browser tabs and files. A feature that works only on the Mac app's own server is unfinished.
- A server creates or joins an account, and approves devices, without the Mac app.

The relay stores the workspaces sealed with a key that only the account's servers and devices have. Changes are merged item by item against the last copy both sides knew, and a deletion wins only when the other side didn't change that item. A device that gets an old or missing copy starts from an empty base, so an old copy can't delete anything.

Only the server that created the account can approve or remove devices and add servers.

## Alternatives considered

- **Keep the Mac app as a relay client for the phone, and start it at login.** The phone would still depend on a window app, and a server without one would need a second design.
- **Let each server keep its own workspaces.** A workspace with tabs from two servers would belong to neither.

## Consequences

- The phone keeps working when the Mac app is closed, and after a restart once the person has logged in to the Mac.
- While a server is off or asleep, only its own tabs are paused.
- While the server that created the account is off, no device can be approved or removed.
- A phone app from before this change can't connect to an updated Mac.
- Nothing sends push notifications to phones until servers can send them.
