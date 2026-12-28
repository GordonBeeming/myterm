# The MyTerm server runs from a signed app bundle

## Status

Accepted. Replaces the permission identity approach from the `AssociatedBundleIdentifiers` launchd key.

## Context

Programs started in a terminal pane ask macOS for Accessibility, Screen Recording and Automation. macOS attributes those requests to the code that launched the pane's shell, which is the MyTerm server and its session owner, not the MyTerm app.

Until now the server was a bare executable at `payloads/<sha>/myterm-server`. macOS keys a grant for a bare executable on its path. Two things followed:

- The prompt read `"myterm-server" would like to record this computer's screen`, and granting "MyTerm" in System Settings did nothing for it.
- Every server update changes the hash in the path, so a grant was lost on each update.

Settings → Permissions made it worse. It read the app's own grants, so it showed "Allowed" while `screencapture` and `osascript` in a shell failed.

The earlier fix installed a stub `MyTerm.app` and set `AssociatedBundleIdentifiers` in the launchd plist. That key tells Login Items and Background Task Management which app owns a job. It has no effect on privacy attribution, so the stub never received the shell's requests.

## Decision

The server executable lives inside an app bundle, `MyTerm Server.app`, whose `CFBundleExecutable` is the server itself. The bundle is signed at build time with the identifier `<app id>.local-terminal` and the MyTerm team (89DBN36T4T), with the hardened runtime and the app's entitlements. Its `Info.plist` is bound by the signature and carries the usage descriptions macOS needs before it will prompt.

- The release ships the bundle in `Contents/Helpers/`. The sealed manifest gains `serverBundleSHA256`, the digest of the executable inside the bundle.
- The updater stages the whole bundle into each payload directory as `payloads/<generation>/MyTerm Server.app` and launchd runs `.../Contents/MacOS/myterm-server`. The session owner re-executes `current_exe()`, so it and every shell it forks stay inside the same bundle.
- The bundle identifier and signing team do not change between releases, so a grant made once applies to every later server.
- The standalone `Contents/MacOS/myterm-server` and its manifest digest stay in the release. An already installed updater verifies that file and nothing else, so a release without it could not be installed by an older MyTerm.
- A payload is bundle layout when its manifest has `serverBundleSHA256`, and the standalone layout otherwise. A running standalone server keeps working until a new frontend replaces it. The session owner is not restarted.

The Permissions panel asks the server. The `permission status` request (`22`, reply `0x90`) on the existing local socket makes the session owner call `AXIsProcessTrusted`, `CGPreflightScreenCaptureAccess` and `AEDeterminePermissionToAutomateTarget` and reply with the result. The owner submits an asynchronous Accessibility request on a separate worker before the app opens System Settings. A status refresh cannot occupy that worker. Screen Recording and Automation prompts run in a child process so waiting for an answer never blocks terminals. A server that predates the request ends the connection, and the panel shows "Unknown — restart required". It never falls back to the app's grants.

## Alternatives considered

- **A launcher bundle that execs the bare server.** macOS attributes the process that is running, so the server would still be a bare path after the `exec`.
- **Keep the stub identity and `AssociatedBundleIdentifiers`.** Rejected for the reason above. The stub stays only so older releases that read it continue to work.
- **Ask the user to add the hashed binary by hand.** The path changes with every update.

## Consequences

- Grants made for the bundle survive server updates. Users with grants for the old bare path need to grant once more.
- Payload verification covers the bundle. The executable's digest is checked against the manifest, `codesign --verify --strict` seals the `Info.plist` and resources with it, and each directory above the executable must be owned by the payload owner and not writable by anyone else.
- Release and local builds that do not ship the manifest keep the standalone executable and the old attribution.
- Only a signed, notarized build can show that macOS now attributes requests to `MyTerm Server.app` and keeps the grant across an update. Unit tests cover the layout, the launch definition, the verification and the panel mapping.
