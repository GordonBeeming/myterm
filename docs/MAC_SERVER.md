# Install a standalone MyTerm server on macOS

The standalone server targets Apple silicon Macs running macOS 26 or later. The manager copies the signed server and its own executable to the selected instance’s installation directory. You can remove the app or unmount the DMG after installation. A separate name gives each instance its own local socket, state directory, and enrollment identity.

## Get the installer

Homebrew verifies the release DMG against the SHA-256 in the MyTerm cask. If you already installed MyTerm this way, the manager is at `/Applications/myterm.app/Contents/MacOS/MyTermServerManager`.

For a Mac without the app, download its Apple silicon DMG from [MyTerm releases](https://github.com/GordonBeeming/myterm/releases). Verify its signature against the pinned MyTerm publisher and check Gatekeeper’s verdict before mounting it. Gatekeeper should report `source=Notarized Developer ID`.

```bash
dmg="$PWD/myterm-VERSION-aarch64.dmg"
publisher='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "89DBN36T4T"'

/usr/bin/codesign --verify --strict -R "=$publisher and identifier \"com.gordonbeeming.myterm.dmg\"" "$dmg" &&
  /usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg" &&
  /usr/bin/hdiutil attach -readonly -nobrowse -noautoopen "$dmg"
```

Use the mount path printed by `hdiutil` when setting `app`. Verify the app’s signing identity and notarization before running its manager.

```bash
app="/Volumes/MyTerm/myterm.app"
/usr/bin/codesign --verify --deep --strict -R "=$publisher and identifier \"com.gordonbeeming.myterm\"" "$app" &&
  /usr/sbin/spctl --assess --type execute --verbose=2 "$app"
```

The app’s signed manifest records the release version, build, channel, and SHA-256 of the server and manager. The installer checks both copied executables against those hashes and their Developer ID signatures.

## Personal setup

This sets up a server on a Mac that has no MyTerm app, then pairs a phone with it. Run the commands as the account that will own the server, with `app` set as above.

### 1. Install the server

```bash
installer="$app/Contents/MacOS/MyTermServerManager"
"$installer" install --instance personal --startup login
url="$("$installer" status --instance personal | /usr/bin/plutil -extract manager raw -o - -)"
url="${url#file://}"
manager="$(printf '%b' "${url//\%/\\x}")"
printf '%s\n' "$manager"
```

`--startup login` starts the server now and again each time this account logs in. It needs a logged-in desktop, so install it at the Mac or over Screen Sharing. `manager` is the installed copy of the installer, which stays after you unmount the DMG. In a new terminal, set it to the path printed above.

For a server you start yourself, including over SSH, install with `--startup manual` and leave `"$manager" run --instance personal` running in its own terminal. It does not come back after a restart.

### 2. Create your account

```bash
"$manager" account create --instance personal
```

A browser opens at the relay that matches the release (Beta or Production). Make or use your passkey there. The terminal prints the same address if no browser can open, and ends by saying what to do on the phone. Use `--name` to change what this computer is called, and `--relay` for a relay you host yourself. The command is safe to run again if it is interrupted.

Over SSH no browser is opened, because the sign-in has to come back to the server itself. The terminal prints the address and an `ssh -N -L PORT:127.0.0.1:PORT you@server` command. Run that on the computer with your browser, leave it running, then open the address there.

If you already have an account, because of another server or the Mac app, use `account join` instead, described under [Add another server](#add-another-server).

### 3. Add the phone

1. In MyTerm on the phone, choose the relay the last command named and tap **Sign in with a passkey**. Use the same passkey.
2. The phone shows a request ID and an 8-digit code. Send the request ID to the Mac (**Share device request** does that).
3. On the server, run this and type the code when asked:

```bash
"$manager" account approve REQUEST-ID --instance personal
```

The phone then lists your workspaces. Open a terminal tab from it to check.

### 4. Let agents report what they are doing

```bash
"$manager" agent-hooks install all --instance personal
```

This adds MyTerm's hooks to the settings of Claude, Codex, Antigravity and Grok, so the phone can show whether an agent is working or waiting. Name one agent instead of `all` to limit it. Conversations are on once the account exists. The agent programs themselves must be installed and signed in on this Mac.

After a restart, log in. The server starts by itself and the phone reconnects on its own.

### Add another server

Install it as in step 1, then run this on the new server:

```bash
"$manager" account join --instance personal
```

Sign in with the same passkey. It prints a request ID and a code. Within 10 minutes, on the server that created the account, run `account approve REQUEST-ID --instance personal` and type the code. If the Mac app created the account, approve it in the app's Settings, Companion instead. The new server then appears on the phone by itself.

### Manage the account

Each command takes `--instance`, runs the server installed in that instance on that instance's own account folder, and prints JSON.

| Action | Command |
| --- | --- |
| Check the account | `account status --instance personal` |
| List devices and servers | `account devices --instance personal` |
| Remove one | `account remove DEVICE-ID --instance personal` |
| Turn conversations off or on | `account conversations off --instance personal` |
| Check or remove the agent hooks | `agent-hooks status all --instance personal` (or `remove`) |

Only the server that created the account can approve and remove devices, so it has to be on for that.

`status --instance personal` shows whether the server is running. The `enrollment key-access` operation of the installed server checks existing local credentials without revealing them.

### Agent hooks and conversations

**Agent hooks** are how Claude, Codex, Antigravity and Grok tell MyTerm whether they are working, waiting for you or finished. They are off until you install them, and installing them is your consent to the server editing those agents' settings files in your home folder (`~/.claude/settings.json`, `~/.codex/hooks.json`, `~/.gemini/config/hooks.json` and Grok's equivalent). The rules are the ones the Mac app's **Set Up Hooks** follows, so either can read and remove what the other added. After an update the server rewords the hooks it installed and leaves other agents alone. Turn them off with `agent-hooks remove all --instance personal`, or name one agent.

**Conversations** show an agent's chat on your other devices and let you answer from them. They are on once the server has an account, so a server with no Mac app beside it still has them. Turn them off with `account conversations off --instance personal`. The server remembers that through restarts, updates and joining again, until you run `account conversations on`.

Neither setting gives an agent full access or approves anything for you. Both of those stay off.

## The app's own server

The app's server starts at login and launchd brings it back if it fails, so the phone can reach the Mac without MyTerm open. Its definition is in `~/Library/LaunchAgents`, and macOS lists it under Login Items as a background item. Turn **Start the MyTerm server at login** off in Settings, General, to start it only when the app opens. Development builds keep their own job and profile.

A Mac updating from a release without the login start moves to it by replacing only the frontend, after checking that the session owner answers. Terminals and their shells keep running. When the owner can't be checked, the move waits for the next restart and MyTerm says so.

Once the Mac is linked in Settings, Companion, the server joins the account by itself, and phones are approved there with their request ID and code. Only the server that created the account (or, for an account made in the Mac app, that Mac's server) can approve or remove devices and add servers, so it has to be on for that. Everything else keeps working while it is off. The workspaces and snippets are then shared with the account's other devices. Before the first upload MyTerm copies `workspace-state.json` to `workspace-state.json.account-backup-…` beside it, one copy for each account, and doesn't sync if it can't.

## Update a running instance

Use the manager from the verified destination release. It stages the sealed payload, checks readiness against the running session owner, and replaces the frontend. The retiring frontend stops accepting connections and gets a bounded window to forward pending input before releasing its lease. Terminals reconnect automatically and keep running on the earlier version until they are idle, as described in [How sessions move after an update](#how-sessions-move-after-an-update). Review the selected version and activation message with the new installed manager’s `status` command.

```bash
new_app="/Volumes/MyTerm/myterm.app"
"$new_app/Contents/MacOS/MyTermServerManager" update --instance personal --source-app "$new_app"
```

Use `--channel beta` or `--channel stable` to switch channels. An older release needs an explicit channel switch and compatibility with the live owner. While a personal instance with automatic updates enabled is running, launchd checks its selected channel hourly. An update activates while its terminal sessions are busy. Pinned, managed, and `--no-auto-update` instances use the explicit update command. Legacy sessions stay on their existing server until they finish. A repair status means the manager could not safely restore the previous frontend. Keep the session owner running and retry `update` with a compatible verified release.

Homebrew activates Stable server releases against a recorded bundled-server baseline. If it encounters an older live server with no recorded channel, use the desktop updater from that installed release or select a verified release explicitly. The existing server continues serving while its release is unknown.

For a bundled workspace profile in a signed rehearsal, use the destination manager with `update-bundled --namespace "$workspace_profile" --current-app "$old_app" --source-app "$new_app"`. The workspace profile is the directory ending in `myterm/rust-terminal/workspaces`. Both apps must pass the production signature and notarization checks.

## How sessions move after an update

New terminals and conversations start on the new version as soon as the updater has accepted it, which takes a few seconds. The ones that were open move to it one at a time, each when it is idle, with the MyTerm app open or closed. Nothing that is running is interrupted. When the earlier version has nothing left, it stops.

A terminal moves after 30 seconds without output or typing, when it is at an empty prompt or has an agent that finished its turn. It comes back in the same folder with its screen and scrollback, and an agent resumes its conversation. The shell is a new one, so exported variables, an activated virtual environment and functions are gone.

These stay on the earlier version and keep working:

- an agent that is working or waiting for you
- a program, a background job or a shell loop
- a line you typed and didn't send
- an agent without a saved resume command
- an agent started with an option that MyTerm doesn't know how to repeat, or with a plugin folder that has gone
- an agent that skips approvals or has a wider sandbox than usual, because it would come back in its normal mode
- Antigravity and Grok, which don't reliably say whether they still have work in the background
- a folder that no longer exists

MyTerm shows what is still on an earlier version and why. **Move Now** moves a terminal without the 30 seconds of quiet, and loses text you haven't sent. It doesn't end work in progress, except for a shell loop that reads keys the way a prompt does: one with fish's own `read`, or a zsh loop with `read -s -k` that began before the update. The server doesn't move those by itself.

Some terminals need a push:

- After the first update from a version without this, a terminal you don't touch stays, because the earlier version can't say whether its line is empty. Run a command in it or send the agent a message, and it moves once it is idle.
- bash and fish don't tell MyTerm when their prompt is empty. A terminal you typed in stays until **Move Now** or a restart.

Nothing moves until the updater has accepted the new version. Up to then it can go back by itself, and the earlier version still has everything, including terminals you open in the meantime.

If a server process is killed and an agent in one of its terminals keeps running, the server ends that agent before it resumes the conversation, so there are never two. When it can't, the terminal shows the command to run yourself.

### Going back to an earlier version

Versions up to 1.9.38 know of one session owner only. Once every terminal has moved and the earlier owner has left, the owner of the newer version answers in its place. An earlier version you go back to then finds all your terminals, with the same shells and agents, and starts nothing beside them.

While some terminals have moved and others haven't, an earlier version would find only the ones that stayed. It takes the rest for lost, opens new shells for them and resumes their agents, so the same agent would run twice. MyTerm and the server manager therefore refuse to switch to such a version until every terminal has moved. Finish or move what is left, or use "Restart Server", and try again.

Replacing the app by hand with an earlier one on the same channel doesn't change the server: it keeps using the newer one that is already selected. The refusal is missing in two cases, because there the earlier version's own code runs:

- you put an earlier app in place by hand and use it, or its server manager, to choose a release on another channel
- you delete the `server-activation` folder by hand, and the Mac then restarts

Don't do either while MyTerm still shows terminals on an earlier version.

Conversations that had moved don't show as open in a version from before this. The switch waits while one of them is working, then tells you how many you won't see and asks first. They stay on the Mac and come back with the next update.

[ADR 0004](adr/0004-sessions-move-to-the-updated-server-by-themselves.md) has the steps of a move and what a crash leaves behind.

To rehearse an update from a real earlier release, run `script/test_server_upgrade.sh v1.9.38-beta` on a Mac with a signing identity. It uses launchd with a label and folder of its own, opens 24 terminals, updates the server and checks each one. Set `UPGRADE_KILLS=10` to also kill the new frontend ten times while terminals move, and `UPGRADE_BACK=1` to go back to the earlier release afterwards and forward again. `UPGRADE_COST=1` measures the processor time a server uses while 30 busy terminals stay on the earlier version.

## Restart the server

"Restart Server" in MyTerm restarts the whole server, the session owner included, so a new owner picks up the current launch settings such as its priority. An update doesn't restart anything: it replaces the frontend and lets idle sessions move by themselves. Shells inherit from the owner, so a fix to what they inherit, such as being able to open files a cloud drive has moved off the Mac, reaches a terminal tab once it has moved or the server has restarted. New tabs start on the new version.

By default the server waits until no agent is working or waiting for input. While it waits, MyTerm shows how many agents it is waiting for, and you can choose Restart Now or Cancel. When the restart starts, the owner saves every pane, sends each shell a hangup, gives them 10 seconds to exit, and stops whatever is still running. The server then comes back through its service manager, and the panes and agent conversations return as described below. Other programs a pane was running, such as a dev server or an editor, aren't restarted. Their panes come back as fresh shells in the same folder.

The server reports what a restart is waiting for and what came back. While it waits, it lists each busy session with its activity, how long it has been in it, how long the pane has been quiet, and whether a resume command is saved. After the restart, the new owner lists each session it tried to resume as waiting, resuming, waiting for the network, back or failed, with a reason code for a failure. An agent counts as back when its hook reports, or when its resume command is still running after 30 seconds, so an agent without hooks that sits on an error screen also counts. The server logs each failed resume once with its session id and reason code. The reply never includes commands, folders or titles. [ADR 0002](adr/0002-restart-replaces-the-session-owner.md) lists the fields. An owner from an older release sends no lists, only the count of busy agents.

The server runs the restart itself, so a client on another device can request it. See [ADR 0002](adr/0002-restart-replaces-the-session-owner.md). If the session owner was started by an older release that can't restart itself, the Mac app restarts it instead. It waits until none of its own panes shows a working or waiting agent and every pane has finished reconnecting. Then the selected server release's `myterm-server retire-owner` checks the process is this server's owner and stops it, and the frontend brings up a new owner from the current release. The selected release must support this. If MyTerm says the installed server release can't restart this older server, check for a server update as described in [Update a running instance](#update-a-running-instance), then restart again. An owner that old saves no panes, so the app reopens each pane in its folder and resumes its agent itself. If no owner can be found, only the frontend restarts.

## After a restart

A restart ends every shell, and the session owner with them. The owner keeps each pane's launch settings in a private file in the instance's own state directory (`MYTERM_RESTORE_DIRECTORY`), so the next owner starts those shells again in their folders before any client connects. The file holds only harmless environment variables, never credentials, and is written with a fresh private temporary file and an atomic rename. A desktop install starts its server at login, or when MyTerm opens if that is turned off. Closing a pane while the server is down leaves a marker in the restore directory that the next owner reads before restoring anything, and a recorded stop that the app sends on its next connection. Specs an earlier build saved beside the socket are moved to the durable directory the first time the owner starts with it.

When MyTerm has recorded an agent conversation for a pane, the owner runs its resume command once, and only when all of these hold: the shell's startup integration has announced its first prompt, the shell is in the pane's folder, and the Mac has a usable network. A person can ask for a failed one again with **Try Again** in the restart window, which runs it once more for each ask under the same conditions. It never types into a shell that gave no prompt signal. It prints a notice in the pane instead. Any typing in the pane, taking control, or clearing the saved command cancels a command that is still waiting, and a command is never typed while a program other than the shell is in front. A shell known to lack the startup integration, such as fish started without it or bash without its profile hook, gets a notice at once instead of a wait. A command that finished cleanly is remembered with the agent run it belonged to, so an app that did not hear the agent exit cannot put it back, while the person starting that conversation again is a new run. If the restored panes cannot be saved, the owner retries a few times, then tells clients the panes are unavailable (not missing) and keeps trying, so the app never starts a replacement for a conversation that is coming back. After two minutes offline the owner prints a notice and keeps waiting, and it gives up after 24 hours.

The command runs through a small launcher script, read by /bin/sh, in the owner's own private directory under `/private/tmp`, whose name never needs quoting. The launcher moves into the saved folder, the command refuses to run if the shell's startup files moved it, and the launcher reports its exit status in a file, so no shell-specific syntax is typed. A launcher that dies or never starts counts as a failed attempt. A resume that exits non-zero within 30 seconds is retried after 5, 15 and 45 seconds, then left at a prompt with a notice. One that ran longer, or exited cleanly, is never retried, and a clean exit clears the saved command. A pane whose folder no longer exists is left to the app. Panes closed on purpose are forgotten, and saved panes unused for 30 days are dropped.

An older server does not save panes. The app notices that the shell is gone and starts the replacement itself, running only the agent's resume command.

## Managed unattended setup

Choose an existing non-root account that can access the workspace files. Verify and mount the DMG read-only as above. For administrator setup, run the manager from that verified mount. Keep the DMG mounted until setup completes.

```bash
installer="$app/Contents/MacOS/MyTermServerManager"
manifest="$app/Contents/Resources/MyTermServerManifest.json"
manager_sha="$(/usr/bin/shasum -a 256 "$installer")"
test "${manager_sha%% *}" = "$(/usr/bin/plutil -extract managerSHA256 raw "$manifest")" &&
  /usr/bin/codesign --verify --strict -R "=$publisher and identifier \"com.gordonbeeming.myterm.server-manager\"" "$installer" &&
  sudo -n "$installer" install --owner serveruser --instance build --startup unattended
```

Use `--owner serveruser` on subsequent administrator commands for that instance. An unattended server starts from system launchd under the selected account. The Mac must be awake and the required storage unlocked. Managed automatic activation is disabled. To pin the instance, add `--pin VERSION` and use the version of the verified release being installed.

Managed unattended startup currently supports local operation. The `account` and `agent-hooks` commands refuse a managed instance. Use of enrolled credentials in this mode requires a supported noninteractive Keychain backend. Startup fails with a credential repair message when file-backed enrollment keys are present.

## Stop, repair, or remove an instance

| Action | Command |
| --- | --- |
| Stop until the next start or scheduled startup | `stop --instance personal` |
| Turn off automatic startup | `disable --instance personal` |
| Restore a missing or damaged payload from the same verified release | `repair --instance personal --action payload --source-app "$app"` |
| Restore private permissions on the instance’s state and socket directories | `repair --instance personal --action permissions` |
| Enable and retry a startup registration | `repair --instance personal --action startup` |
| Recheck access after restoring the original credentials | `repair --instance personal --action credentials` |
| Remove the server and keep its state and keys | `uninstall --instance personal` |
| Remove the server and erase its state and keys | `uninstall --instance personal --erase` |

Use the installed manager while its payload is available. Stop the instance before repairing an existing damaged executable. A running server can have live terminals, so stop, disable, and uninstall require `--confirm-stop` before ending them.

To retry an interrupted uninstall or erase state after uninstall removed the payload, use the manager from a verified release outside the instance directory. Use the original instance name. Reinstalling with retained keys requires the same channel and a release at least as recent as the one removed. Finish any interrupted erase before reinstalling.

Reinstalling with retained state also preserves the prior update policy unless you pass a policy option. Use `install --reset-update-policy` to clear the previous pin and restore the default. Automatic activation is enabled for personal instances and disabled for managed instances. Pass the reset flag on its own, without `--pin` or `--no-auto-update`.

## Verification

Run `swift test --filter MacServerManagerTests` from the repository for isolated installation, state retention, and repair checks. With a signed, notarized release DMG, run `bash script/test_macos_server_install.sh /absolute/path/to/release.dmg`. The script installs two disposable instances, unmounts the DMG before startup, and checks the process identities, update pin, and state retention. For managed startup, also verify the selected non-root execution UID, logout, and reboot on the target macOS version.

### Signed headless upgrade rehearsal

Use a non-root test account on an Apple silicon Mac and two independently signed, notarized releases that support terminal handoff. Set `old_app` and `new_app` to the verified app paths. The first command installs two disposable manual instances and compiles a test client with the primary instance’s socket path built in.

```bash
trial="$(mktemp -d)/upgrade"
python3 script/test_macos_headless_upgrade.py prepare "$trial" "$old_app"
```

Have the release signer inspect the generated `main.swift` and sign its `probe` executable for the printed disposable socket. Set `signing_identity` to MyTerm’s Developer ID Application identity. Keep the signed probe in the private trial directory.

```bash
/usr/bin/codesign --force --sign "$signing_identity" --identifier com.gordonbeeming.myterm \
  --options runtime "$trial/probe"
python3 script/test_macos_headless_upgrade.py run "$trial" "$old_app" "$new_app"
```

The test launches a foreground counter in a real PTY. To test rollback, it briefly pauses the original frontend while the updater reaches the switching phase, denies execute permission to the staged candidate manager, then resumes the frontend. The session owner and its PTY continue running. The test clears the startup fault before retrying the upgrade. On exit it removes the signed probe and uninstalls both test instances. If the rehearsal stops before cleanup finishes, run `python3 script/test_macos_headless_upgrade.py cleanup "$trial" "$old_app"`. The private trial record identifies the frontend and ACL so cleanup can resume.

`evidence.json` records process identities, ordered replay, a native scrollback checkpoint, input acknowledgment and the neighboring instance’s pin. Enrollment evidence covers locally generated authority keys and key access. The rehearsal uses the signed native socket, manual startup, and same-user policy settings. Administrator-owned unattended startup and live account enrollment require separate checks.

### Signed Homebrew upgrade rehearsal

On an Apple silicon Mac with Homebrew, Xcode command-line tools, and a logged-in user, use two independently signed and notarized Stable releases that support bundled server activation. This runs the production cask’s postflight in a disposable Homebrew prefix and workspace profile. The postflight reads the account’s real MyTerm update preferences. Use a test account with automatic checks enabled and no server pin. The rehearsal checks that policy without changing it.

```bash
bash script/test_homebrew_upgrade.sh --live-server \
  "$previous_version" "$previous_dmg" "$candidate_version" "$candidate_dmg"
```

The test alters a copy of the candidate’s sealed manifest and checks that the signed updater rejects it. It then verifies that Homebrew starts the new frontend and keeps the original session owner running. This test runs the server without desktop clients or terminal sessions. Open `signed-live.log` in the printed temporary directory for the versions and PIDs. The Homebrew logs and any failure details are in the same directory. Omit `--live-server` to verify package replacement and state retention from the published legacy DMG.

## Privacy permissions

The server runs from `MyTerm Server.app`, so macOS attributes Accessibility, Screen Recording and Automation requests from its shells to the stable bundle identifier `com.gordonbeeming.myterm.local-terminal`. A grant made once survives server updates. Settings → Permissions asks the running server for these three, and shows "Unknown — restart required" while an older server is still running. See [the decision record](adr/0001-server-runs-from-a-signed-app-bundle.md).
