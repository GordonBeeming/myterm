# Verify clients separately for browser sign-ins

## Status

Accepted.

## Context

The original Companion exchanged cookies directly with the Mac app. Devices now connect to the server that owns each tab. That connection ends at the server, and all account servers have the workspace key. Either mechanism alone would let a server read shared website sessions.

## Decision

A person enters a code displayed by one approved client on another. The clients authenticate fresh keys using the existing password-authenticated key exchange. Only after confirming the exchange can a client receive the browser group secret. Verified clients keep it in their own Keychains. Any verified client can verify another device.

The server stores a versioned encrypted snapshot per profile under an opaque identifier. Clients derive encryption keys from the independent group secret with the current workspace key as a rotation input. They authenticate the account, server, profile, generation and revision. A conditional write protects against concurrent updates. After a rotation, a remaining client reads the previous snapshot with the matching historical key and seals it again before merging any changes.

## Consequences

The relay and server lack the group secret. A server can delay or discard changes. A device that has seen a newer revision can reject an older one. A newly verified device has no such history.

Device removal still relies on the account authority distributing the next workspace key only to remaining members. A removed device keeps data it already received. A server colluding with a removed client could give it a new workspace key. Forgetting verification locally does not revoke other clients or invalidate existing website sessions.

The Mac app can quit between updates. The server can carry changes only after a verified client has published them. A profile whose historical key is unavailable stays local until the client can recover its state.
