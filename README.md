# MyTerm

<p align="center">
  <img src="Resources/MyTermIcon.png" width="144" alt="MyTerm app icon">
</p>

MyTerm is an opinionated native macOS terminal for people who keep several projects open all day. It puts long-lived terminal sessions and WebKit browser tabs inside named workspaces, with fast pane splitting and very little surrounding UI.

It is not a terminal framework, an agent dashboard, a cross-platform Electron app, or a browser with a terminal bolted on. The first release deliberately focuses on the small part of cmux that its author uses every day.

## Requirements

- Apple silicon and macOS 26 or later for releases with the standalone MyTerm server
- macOS 14 or later for development builds
- Xcode's Swift toolchain when building from source

## Install

Homebrew is the primary installation path:

```bash
brew install --cask gordonbeeming/tap/myterm
open -a myterm
```

The cask installs the signed, notarized, and stapled Apple silicon release. MyTerm quits when its last window closes; launching it again restores the saved workspace layout.

The release DMG includes the same app and server payload. For a named server that runs independently of the app, see [Install a standalone MyTerm server on macOS](docs/MAC_SERVER.md).

When MyTerm upgrades legacy workspace state, it keeps the original file in an adjacent v1 backup before writing the migrated layout. If recovery has to discard a malformed element, it likewise preserves the original bytes in an adjacent recovery backup before committing the repaired state.

## The workflow

- **Workspaces** have a title, can be pinned and reordered, and live inside collapsible color-coded folders. Drag one onto a folder row to file it at the end of that folder, or between two workspace rows to drop it at that exact position. A drop between rows also refiles the workspace into the folder it lands in, and pins or unpins it to match the band it lands in. Drag a folder onto another folder to reorder the folders. While the drag is in flight the other rows slide apart to show where the item will land, and a highlighted folder row means the item will land inside that folder.
- **Pane groups** own their own terminal and browser tabs. Every group keeps an independent selected tab, and browser tabs keep their URL, cookies, and website data across app restarts.
- **Panes** split right with <kbd>⌘D</kbd> and down with <kbd>⇧⌘D</kbd>. Their dividers can be dragged, and the saved proportions restore on the next launch.
- **One app instance** handles launch requests. Opening a folder, script, SSH link, or web URL reuses the existing window instead of creating another app process.
- **Compact native UI** keeps workspace and tab chrome out of the way. There is no agent-status layer or ornamental terminal dashboard.

### Bringing workspaces in from elsewhere

**Workspace → Import Workspaces…** adds workspaces from a JSON document, so a set of projects can be
described in a file — or generated from another terminal's saved session — instead of being rebuilt
by hand. The import only ever appends, and folders are matched by title so a repeat import does not
duplicate them. See [docs/WORKSPACE_IMPORT.md](docs/WORKSPACE_IMPORT.md) for the format.
### Staying current

**myterm → Check for Updates…** compares this build against the newest published release, and the app
checks once a day on its own. A waiting update shows as a quiet badge at the bottom of the sidebar —
nothing appears while you are current, and nothing is ever downloaded or installed for you.

Updating is handled by whatever installed the app. A Homebrew copy runs
`brew upgrade --cask gordonbeeming/tap/myterm` in a new tab, so the upgrade happens in front of you
rather than behind a progress bar; quit and reopen myterm once it finishes. Any other copy is sent to
the release page. The automatic check can be turned off under **Updates** in Global Settings.

### Terminal links stay with the work

Command-click any valid HTTP or HTTPS link in a terminal and MyTerm opens it as a browser pane beside that exact terminal. This works for localhost and remote sites alike.

Tabs can be dragged to reorder within a pane group, dropped into another group, or dropped on a pane edge to make a new group. Moving the final tab out closes the now-empty pane.

Every terminal process also receives a `BROWSER` launcher and a narrow `open` shim inside the app bundle. Tools such as Codex, Claude, Plannotator, and `ide browse` send their HTTP and HTTPS links back beside the originating pane, even if another workspace has since become active. MyTerm does not become the macOS default browser.

The link arrives without pulling MyTerm to the front, so an agent working in a workspace you are not watching cannot interrupt you.

Reaching the shim takes more than `PATH`. Your own shell startup files run after MyTerm sets `PATH` and normally push the bundle behind `/usr/bin`, which would send every `open` to your default browser instead. So the app also loads a startup file of its own: `BASH_ENV` for bash, and a `ZDOTDIR` chain for zsh. Each one defines an `open` function, and a function is found before anything on `PATH`. The zsh chain runs your `.zshenv`, `.zprofile`, `.zshrc`, and `.zlogin` in their usual order and leaves `MYTERM_ORIGINAL_ZDOTDIR` holding your real `ZDOTDIR` when you have one. Panes that are already open keep the environment they started with, so restart a pane after updating the app.

A tool that explicitly invokes `/usr/bin/open` bypasses MyTerm and can still open externally. Non-web `open` requests retain their normal system handling. Terminal links to configured text files use the scoped **Open text files with** command in Browser Settings, which defaults to `ide browse {file}`. Use suffix patterns such as `*.json` for Markdown, JSON, source, and config files; literal names such as `README`, `Dockerfile`, and `.gitignore` match exactly. Unsupported files and failed or empty text-file commands open in their macOS application instead of MyTerm's browser.

### Know when an agent needs you

A tab whose agent is running shows a cook where its icon usually goes. He tells you what the agent
is doing without you having to read the terminal:

| The cook | What it means |
| --- | --- |
| Stirring | The agent is working. |
| Blue | The agent finished its turn, and you have not seen it yet. |
| Purple | The agent asked a question, and it is still unanswered. |
| Gone | Nothing is happening. The tab goes back to its own icon. |

The workspace row in the sidebar carries the same cook, showing whichever of its tabs is most
urgent: a question, then a finish, then work in progress.

Reading a tab is what quietens it. Reaching the tab, switching to its workspace, or coming back to
MyTerm from another app all count. A question is the exception, because reading a question does not
answer it: the cook stays purple until you reply and the agent goes back to work.

A prompt you have not typed into for a while is not a question. Claude Code reports both under the
same event, so MyTerm reads the report's own payload and passes on only the one that asks for
something. Without that, every finished turn would turn purple a minute later and stay there.

Choose **Set Up Hooks** beside an agent in Settings to enable its indicator. Each agent has its
own configuration, and **Remove** removes MyTerm's integration:

| Agent | File | Ready | Working | Finished | Question | Stopped |
| --- | --- | --- | --- | --- | --- | --- |
| Claude Code | `~/.claude/settings.json` | `SessionStart` | `UserPromptSubmit` | `Stop` | `Notification` | `SessionEnd` |
| Codex | `~/.codex/hooks.json` | `SessionStart` | `UserPromptSubmit` | `Stop` | `PermissionRequest` | `SessionEnd` |
| Antigravity | `~/.gemini/config/hooks.json` | `SessionStart` | `PreInvocation` and status callback | `Stop` | `ask_question` hooks and status callback | Foreground process exits |
| Grok | `~/.grok/hooks/myterm.json` | `SessionStart` | `UserPromptSubmit`, tool start/completion | `Stop`, `StopFailure`, `StopCancelled`, idle fallback | Actionable `Notification` | `SessionEnd` |

Antigravity also uses a status callback in `~/.gemini/antigravity-cli/settings.json` for permission
dialogs and conversation titles. MyTerm preserves the existing status command and feeds it the
same input. Removing the integration restores the previous status configuration. Its native
hooks live in a named group, alongside other tools' groups.
Restart Antigravity after an update refreshes its managed callback; a running CLI keeps the
command it loaded at startup.

Grok reads Claude settings as well as its own hook files. MyTerm suppresses its inherited Claude
reporters inside Grok so sessions report under the correct identity. Delayed Grok turn-end events
that carry a prompt identifier are matched before changing the indicator.

After updating, use a new terminal tab for the new agents' detached activity restoration.
Existing tabs keep their running processes and the terminal host they started with.

Ready and Stopped put no cook on the tab. They are what tell MyTerm which conversation a pane is
in, for the section below.

These files are shared with other tools. MyTerm marks its own commands with a trailing
`# myterm-managed-hook` comment and removes only what carries that mark.

What a hook reports can change between MyTerm versions. At startup, MyTerm refreshes hooks an older
version wrote. It rewrites MyTerm's own commands to the current ones and leaves the rest of the file alone.

Each hook writes an escape sequence to its own terminal, `ESC ]7337;agent=claude;event=finished;session=<id> ESC \`,
and does nothing unless `MYTERM_PANE_ID` is set. Only MyTerm's terminals set it, so the hooks stay
silent in every other terminal, and terminals that do not know the code ignore it. Every hook reads
the payload the agent pipes to it for the session identifier. Most hooks have a five-second timeout;
Codex `SessionEnd` uses three seconds. Restart the agent session after installing the hooks. In
Codex, use `/hooks` to review and trust the updated hooks before they can run.

Any agent can drive the cook by writing that sequence itself, with its own name in `agent=`. The
name is what the notification says, so a Codex report reads "Codex finished its turn."

Live activity survives a MyTerm relaunch through the running terminal host. A tab that reattaches
can show the cook its agent last reported. After a machine reboot, the next agent report establishes
the pane's live activity again.

### Come back to a live agent

Terminal processes live in a separate local host and continue across an app quit, update or
crash. Reopening MyTerm reattaches to the same process. Closing a terminal tab or workspace
explicitly stops it. A machine reboot still ends the process.

If the host is gone, Claude Code, Codex, Antigravity and Grok conversations can be recovered from
the saved working directory, output and conversation identifier. Recovery uses `claude --resume <id>`,
`codex resume <id>`, `agy --conversation <id>` or `grok --resume <id>`. This fallback does not recover
a running shell command.

The conversation identifier comes from the hooks above, so agent recovery needs them installed.
MyTerm keeps the identifier, conversation directory, and Codex launcher reported by the hooks.
The identifier must be short and free of shell characters.

MyTerm launches interactive `codex` and `codex-statusline` commands in Codex's supported
`--no-daemon` mode. Each pane then owns its runtime and hooks can report through its terminal.
The shared background server otherwise has no controlling terminal and can retain another pane's
environment. Recovery keeps the client you used and the conversation's working directory, including
worktrees launched from a shell in another folder. Other Codex subcommands and explicit remote
connections keep their original arguments. If you launch Codex using an absolute executable path,
include `--no-daemon` yourself.

A pane left at its shell prompt when you quit comes back to a shell prompt. Leaving the agent is how
you tell MyTerm the work is finished. An agent killed without the chance to say so counts as left
too: the shell coming back in front of the pane retires the conversation the way its own hook would.

Turn conversation recovery off with **Restore agent sessions** in General Settings. This does
not disable process continuity across an app quit. Like the other
terminal settings, it can be overridden for one folder or one workspace.

### Notifications when you are somewhere else

**Notify when an agent needs you**, in General Settings, posts a banner when an agent finishes or
asks a question. It only fires while MyTerm is not the app in front, because the cook has already
said it when the window is on screen.

The banner is named after the workspace, the tab, or both, whichever you pick, and it carries a
swatch of the workspace's folder colour, so a glance is enough to tell which project wants you.
A workspace outside a folder uses its own colour. Clicking the banner opens that tab.

### Work through a backlog of waiting agents

The same events fill a notifications backlog. A bell in the toolbar carries the number of agents
waiting for you, and opening it lists them newest first, with the workspace and tab each one is in.
Press **Show Notifications** (<kbd>⇧⌘I</kbd>) to open the list from the keyboard.

Click a row to go to that tab. Reaching a tab is what reads its notification, so the row disappears
whether you clicked it, clicked the tab, switched to its workspace, or landed on it by closing the
tab beside it. A pane hidden behind a full-screen pane counts as out of sight until the layout comes
back. **Clear All** reads every tab in the list at once, so the cooks go quiet with the bell.

One tab keeps one row, so a pane that finishes several turns does not fill the list. The row says
what the agent reported last: a question replaces a finished turn, and a finished turn replaces a
question you answered somewhere MyTerm did not see. An agent that starts working again takes its
own row back, and a row follows its tab into another pane.

What the bell has listed is kept as history in `agent-notifications.json`, beside the workspace
state. After a relaunch the list is empty, because an entry that survived a restart would point at
work you have moved on from, but the history is still there to read.

**Show the agent bell in the toolbar**, in General Settings, takes the bell out of the toolbar; the
list is kept either way, so turning it back on shows what was missed.

### Send web links to Safari instead

MyTerm's own browser is the default destination for web links. To use a real browser, set **Open web links in** in Browser Settings to **Default browser** or to a specific application, such as Safari or Google Chrome. The picker lists the browsers installed on this Mac.

The setting follows the same three scopes as the other preferences, so one workspace can send its links to Safari while the rest keep using MyTerm.

It applies to command-clicked terminal links, to links from tools that use the `BROWSER` launcher or the `open` shim, and to web addresses handed to MyTerm. **New Browser Tab** always opens MyTerm's own browser, and links clicked inside an existing browser pane stay in MyTerm.

The browser you choose comes forward only for a link from the workspace you are looking at, while MyTerm is the active app. So a link you command-click in the pane in front of you still jumps straight to it, while one an agent opened somewhere else loads in the background and waits for you.

MyTerm never sends a link to itself. If the chosen browser is missing, or if MyTerm is the default browser, the link opens in MyTerm and the app reports why.

### Name a tab after the conversation in it

A tab takes the conversation title reported by its agent. Claude Code writes this to the terminal
title; Antigravity also supplies it through the structured status callback. Renaming a conversation
updates the tab when the agent reports its new title.

The name comes from the terminal title, which is where Claude Code already writes it. MyTerm takes a
title only while an agent has reported itself in that pane, so a shell's own title never becomes a
tab name, and only the name is kept: the status glyph in front of it, and anything that is not plain
short text, is dropped.

A tab you renamed yourself keeps your name. That name is also carried back into the conversation
when the pane rejoins it, as `claude --resume <id> --name <your name>`, so the tab and the
conversation agree from the first line.

Leaving the agent puts the tab back to **Terminal**.

Turn it off with **Name tabs after agent sessions** in General Settings. Turning it off puts the
tabs that already carry a conversation name back to their plain labels. Like the other terminal
settings, it can be overridden for one folder or one workspace.

## Browser sessions and passkeys

New browser tabs can remember cookies and website data at one of four scopes, selected in Settings:

- **Across all workspaces** uses one profile for the active app channel.
- **Per MyTerm folder** shares a profile between every workspace in the same sidebar folder. Workspaces that aren't in a folder share one profile of their own.
- **Per workspace** isolates each workspace and is the default.
- **Per project directory** shares a profile for terminals rooted in the same Git repository or directory.

Existing tabs keep their assigned profile when this setting changes. MyTerm stores browser profile identifiers and WebKit stores the website data; MyTerm never stores passkeys.

WebAuthn requests are passed to macOS and the user's chosen credential provider, such as Apple Passwords or 1Password. Apple's managed browser passkey entitlement is intentionally absent until Apple approves it for the signing team, so local and current distribution builds report that capability as unavailable.

## iPhone and iPad companion

MyTerm Companion is coming to the App Store. Interested in trying it before the public release? Email [appstore@gordonbeeming.com](mailto:appstore@gordonbeeming.com) and I can look at adding you as a TestFlight tester.

For hosted relay enrollment and upgrades, follow the [companion setup guide](docs/COMPANION.md#pair-after-a-hosted-relay-upgrade). Operators can deploy the [Cloudflare relay](Services/relay-cloudflare/README.md) or continue using the [self-hosted Go relay](docs/PROXY_SETUP.md).

The native companion connects to your running Macs through a hosted or self-hosted HTTPS relay. Save multiple Macs and relays, check which hosts are reachable, and open their workspaces and terminals from your phone or iPad. Each Mac remains responsible for its processes. A sleeping or closed host is unavailable.

Pairing combines relay passkey sign-in with a one-use QR code and approval on the Mac. Terminal traffic is encrypted between the devices. Wider screens mirror the Mac pane layout; narrow screens use a terminal picker. A per-device setting restores the terminal list. One connection controls input and terminal size at a time.

The companion supports iOS and iPadOS 26 or later. Companion browser tabs use Native proxy. Web pages need a public hostname that resolves to public addresses, or a tab whose Mac pane is on localhost or an IP address, which can reach the local host in that pane's URL. That host can be another device on your network. See [the browser prototype notes](docs/REMOTE_BROWSER_PROTOTYPE.md) for setup, security boundaries, and limitations, [the companion setup guide](docs/COMPANION.md) for pairing and layouts, and [the TestFlight deployment guide](docs/TESTFLIGHT.md) for building and uploading through GitHub Actions.

## Session workflows

MyTerm includes a jump palette (`⌘K`) that finds workspaces, tabs and text inside terminals and browser pages, an optional desktop session inbox, shared saved
prompts and commands, durable companion drafts, and browser context handoff. The companion
inbox keeps sessions visible and moves those needing attention to the top. See
[the session workflow guide](docs/AGENT_WORKFLOWS.md) for controls, limits and terminal-host
lifecycle details.

## Everyday shortcuts

| Action | Shortcut |
| --- | --- |
| New workspace | <kbd>⌘N</kbd> |
| New folder | <kbd>⇧⌘N</kbd> |
| Rename workspace | <kbd>⇧⌘R</kbd> |
| Zoom out browser / decrease terminal font size | <kbd>⌘-</kbd> |
| Zoom in browser / increase terminal font size | <kbd>⌘=</kbd> |
| Reset browser zoom | <kbd>⌘0</kbd> |
| Reload selected browser tab | <kbd>⌘R</kbd> |
| Focus selected browser tab's address | <kbd>⌘L</kbd> |
| Browser back / forward | <kbd>⌘[</kbd> / <kbd>⌘]</kbd> |
| Find in selected browser tab | <kbd>⌘F</kbd> |
| New terminal tab | <kbd>⌘T</kbd> |
| New browser tab | <kbd>⇧⌘L</kbd> |
| Previous / next tab in focused pane | <kbd>⌃⇧Tab</kbd> / <kbd>⌃Tab</kbd> |
| Move selected tab to previous / next pane | <kbd>⇧⌥⌘←</kbd> / <kbd>⇧⌥⌘→</kbd> |
| Split focused pane right | <kbd>⌘D</kbd> |
| Split focused pane down | <kbd>⇧⌘D</kbd> |
| Close focused pane or tab | <kbd>⌘W</kbd> |
| Toggle workspace sidebar | <kbd>⌘B</kbd> |
| Show notifications | <kbd>⇧⌘I</kbd> |

[docs/SHORTCUTS.md](docs/SHORTCUTS.md) lists every supported shortcut and its native menu path.

## Default terminal integration

In Settings, choose **Make MyTerm the Default** to register MyTerm for `.command` and `.tool` scripts, UNIX executables, and `ssh://` links. It does not register MyTerm as the default HTTP or HTTPS browser.

Folders open a terminal tab in that folder. Scripts and executables run from their containing folder. SSH URLs are parsed into a normal `ssh` command with user and port support.

### Open a tab from a script

A script can open a terminal tab in a given workspace and run a command in it:

```sh
open "myterm://new-tab?workspace=API&cwd=~/src/api&command=make%20test"
```

Every parameter is optional. `workspace` takes a workspace's name or ID and defaults to the selected workspace. `cwd` takes an absolute path or one that starts with `~`. `command` must be URL-encoded and on one line. A development build uses the `myterm-dev://` scheme.

These links are off until you turn on **Allow new-tab links** in Settings › General. Any app or web page can open a link, so MyTerm then shows the workspace, folder and command and asks before it acts. To skip the question from your own scripts, add the token from the file that Settings names:

```sh
token=$(cat ~/Library/Application\ Support/myterm/new-tab-link-token)
open "myterm://new-tab?workspace=API&command=make%20test&token=$token"
```

Only your user can read the token file, and a web page cannot read it. A link with a wrong token still asks.

## Development channels

Run the development channel from the repository:

```bash
./run.sh
```

This builds and launches `myterm-dev`. It has its own bundle identifier, browser settings, website-data profiles, and workspace state, so it can live beside production `myterm`.

Signed development builds run new workspace terminals in one session owner per development
profile. MyTerm reattaches to live terminals from older development builds and keeps their
existing shells running. Building the shared owner requires Python 3.12 or later and the
pinned Rust 1.99.1 toolchain.

Development bundles prefer an Apple Development signing identity, then Developer ID Application.
With `CODESIGN_IDENTITY=-`, the ad-hoc build uses per-terminal helpers. Use a signed build to
reopen a profile with saved shared-owner terminals. Repeated ad-hoc builds change the app's
designated requirement and can leave existing Keychain items inaccessible to the next build.

The development Companion host uses noninteractive Keychain operations: denied access becomes
“saved relay sign-in is unavailable” in Companion settings rather than a password dialog.
Production and iOS retain their existing interactive defaults. This does not change item ACLs or
migrate credentials. An item created by an older ad-hoc build may still need manual authorization
in Keychain Access under a stable signing identity. Signing in again cannot repair an item that
denies the app access; a fresh sign-in works once access is authorized, or when credentials are
missing or expired. Unattended builds cannot grant themselves access to an existing item.
Test policy behavior without touching the Keychain
with `bash script/test_signing_identity.sh` and the remote package's `KeychainInteractionPolicyTests`.

Development and test builds register only `myterm-dev:`. They do not claim production's
`myterm:`, HTTP, HTTPS, or SSH handlers. Use the development channel for interactive testing;
production bundles assembled for release verification should stay in `dist`, outside `/Applications`.

On launch, MyTerm checks which app will receive its callback. Before Companion sign-in, it
pins its callback scheme to the running app's exact path and verifies the route before opening
the browser. `make install` sets and checks the route after copying the app.
If macOS still selects an identical competing copy, MyTerm removes that copy's
Launch Services registration and verifies the route again. Its files are preserved.
After installing a release manually or through Homebrew, verify its callback route with:

```sh
bash script/check_callback_routing.sh /Applications/myterm.app myterm
```

Add `--repair` to set the handler to that installed copy. Keep named retired production
test copies out of `/Applications`: quit the copy, then preserve it with
`bash script/archive_test_app.sh /path/to/myterm-old-test.app`. This moves it to
`~/Library/Application Support/myterm/AppArchives` with a `.disabled` suffix and removes
its old Launch Services registration. It refuses to move the standard installed app,
a running copy, or the current callback handler. `make install` updates the existing
`/Applications/myterm.app` when present instead of creating another copy under `~/Applications`.

```bash
./run.sh --prod
./run.sh --verify
swift test --parallel
```

`./run.sh` also supports `--bundle`, `--debug`, `--logs`, and `--telemetry`. The app uses SwiftTerm for native terminal rendering and WebKit for the built-in browser. Chromium is intentionally not bundled; [docs/BROWSER_ENGINES.md](docs/BROWSER_ENGINES.md) describes the boundary for a separately downloaded engine later.

## Release trust chain

The source commits for the release are SSH-signed. The GitHub release workflow then:

1. builds the arm64 application;
2. signs `myterm.app` with a Developer ID Application certificate, hardened runtime, and secure timestamp;
3. notarizes and staples the app;
4. creates the DMG, then signs, notarizes, staples, and validates the DMG separately; and
5. updates the Homebrew cask with an SSH-signed `myterm-release[bot]` commit.

The app and its disk image therefore each have their own validated distribution signature and notarization ticket. [docs/RELEASING.md](docs/RELEASING.md) documents the checks and required GitHub environment secrets.

## Current boundaries

- The desktop app runs on macOS; downloadable desktop builds are Apple silicon only.
- The companion requires iOS or iPadOS 26 or later and a running Mac host.
- One main window and one built-in WebKit engine.
- Terminal and browser panes share the same persistent split layout.
- Chromium remains an optional future download so the main app stays small.
- Passkey pass-through requires Apple's managed entitlement before it can be enabled in distribution.

## Support development

Support MyTerm through [GitHub Sponsors](https://github.com/sponsors/GordonBeeming), [Patreon](https://www.patreon.com/GordonBeeming), or [Buy Me a Coffee](https://buymeacoffee.com/gordonbeeming).
