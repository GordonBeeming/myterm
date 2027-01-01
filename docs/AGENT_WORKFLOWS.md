# Session workflows

## Find a session or work through the inbox

On the Mac, **Workspace → Jump to…** (`⌘K`, or `⌘P`) searches folders, workspaces, terminal and
browser tab titles, and paths. An empty query lists recently visited tabs, then the rest in the order
the sidebar shows them, with pinned workspaces first. Selecting a result selects that folder,
workspace or tab. `$working`, `$reply`, `$finished` and `$idle` limit the results to terminals whose
agent last reported that state.

Start with `!` to search the text inside terminals and browser pages. Each terminal is searched
through its scrollback as it was when the search began, including a shell that has since exited.
Picking a terminal line jumps to that pane and selects the line's last match for the first word you
typed. If the line has scrolled out of the scrollback since, or an app that uses the alternate
screen, such as `vim` or `less`, is showing, the pane opens and nothing is selected. Picking a page
line opens that tab and its find bar on the first word, positioned at that line's first match; if
the line has changed or gone from the page, the find bar searches for the word without a position.
Terminals in a workspace that has not been opened since MyTerm launched, and pages that cannot be
read yet, are counted as not searched.

**Workspace → Session Inbox…** opens the optional desktop inbox. The companion starts
with the selected Mac's inbox and offers a workspace view alongside it. Terminal sessions
stay in the list after being read; sessions needing attention rise to the top. A question
stays marked until the agent continues. Browser tabs appear in search, but not the inbox.

The companion inbox covers its selected Mac. Switch hosts to see another Mac's sessions.
Disconnected hosts show cached state explicitly. Navigation history is local to each app
process and is not synchronized between devices.

### Claude Code activity observer

Every Claude Code session started in a MyTerm terminal loads the bundled activity mod,
whether you run `claude` or `myterm-claude`. MyTerm copies the mod to its runtime
directory and appends that path to `CLAUDE_CODE_PLUGIN_DIRS`, keeping any value you already
set. Your Claude settings don't change, so there's nothing to approve again. A pane opened
before an update doesn't have the variable yet; running `myterm-claude` there stages the mod
for that one session.

MyTerm also sets `CLAUDE_CODE_PLUGIN_DIR_WATCH=0`, unless you set it yourself. The staged mod
never changes in place, so Claude has no need to watch it for edits. While Claude watches a
plugin folder, it prints a line in the transcript for each hook that another plugin skipped. An
organization's security plugin skips the mod's permission and notification hooks this way, so
without this setting those lines appear in every session. The lines still go to Claude's debug
log. Set `CLAUDE_CODE_PLUGIN_DIR_WATCH=1` in your shell to keep live reloading of your own
plugin folders.

The mod keeps track of every dialog open in the current turn and, after each change, reports
the whole turn: waiting while any dialog is open, working once they are all answered, and
finished or interrupted at the end. Reports are numbered within the turn and sent one at a
time, so a slow report can't make the pane show an older state. If a report fails, MyTerm
sends the latest state again on the next event in the turn, or after a short backoff of up to
about thirty seconds.

A permission or question is matched to its tool call and closes when that call runs, or
when it finishes without running because it was denied. A dialog that can't be matched
closes when the next tool runs, oldest first, since Claude shows queued dialogs one at a
time. A tool that was already running when the dialog opened can't close it by finishing.

While the mod covers a turn, MyTerm ignores the standard hooks' notifications for it. A
standard `Stop` still shows the turn finished, and a stop hook that sends Claude back to work
shows working again. The mod is not pinned to a Claude Code version. When it can't observe a
turn, or a managed configuration restricts its events, MyTerm uses the standard hooks, which
decide on the notification type (`permission_prompt`, `elicitation_dialog`) and settle on
the next finished report or prompt. An older copy of the mod that doesn't number its reports
is ignored, and that pane runs on the standard hooks.

### Codex, Grok and Antigravity waits

A permission or question shows the pane as waiting until the agent makes progress in the
same turn, and never shows working while a dialog may still be open. Declining a Codex
permission with "No, and tell Codex what to do differently" returns the pane to ready.

Grok clears a wait when a tool starts after it, or when the tools that were running at the
wait have all settled. Antigravity clears when its question tool completes, and also when the
next model invocation starts. A tool that was already running finishing never clears a wait.

Known limit: Codex sends MyTerm no tool starts, so a command finishing cannot be told apart
from one that was already running when the dialog opened. A Codex permission that another hook
denies therefore stays waiting until the turn ends.

## Compose a reply

The companion's **Compose** editor can hold text while a terminal is view-only.
**Insert into terminal** inserts the text; **Insert + Enter** also sends Return.
Both require terminal control. Multiline insertion requires bracketed paste, so a page
selection or saved prompt cannot accidentally become several shell commands.

Drafts are stored locally by server, workspace and terminal identity. A relaunch restores
the text and changes any interrupted send to **unconfirmed**. Transport success does not
prove that the terminal displayed the text or that an agent accepted it. Check the terminal
before retrying an uncertain insertion; MyTerm never replays it automatically.

Persistent draft storage is bounded to 128 entries and 64 KiB of text per entry. When a
new draft cannot be persisted, Compose reports that it is only in memory. An oversized
edit keeps the previous saved text and reports the limit. Signing out removes the
drafts. A fresh host snapshot prunes closed terminal drafts, while preserving in-flight
or unconfirmed insertions and drafts for other hosts.

## Reuse a prompt or command

On the Mac, open **Tabs → Saved Prompts and Commands…**. On the companion, use the saved
entries button in Compose. Prompts and commands have separate categories and can apply
to the whole Mac or one workspace.

The catalog is part of the account. Every signed-in device receives it with the workspaces
and can create, edit or delete entries. A saved entry has a stable identity, so
retrying a mutation after a lost acknowledgment updates that entry instead of creating a
duplicate. A confirmed creation rotates that identity before the next new entry.

Selecting an entry fills an editable draft. Review its text and destination before
inserting; desktop insertion does not add Return. The catalog is limited to 100 entries,
256 UTF-8 bytes per name, 64 KiB per text and 192 KiB of encoded catalog data. Older hosts
without catalog support and disconnected hosts show their status rather than accepting
unsynchronized edits.

## Bring browser context to a terminal

The Mac browser's **Capture browser context** action captures its URL, title, selected
text and visible screenshot. The review sheet lets you edit the instruction and select
an existing terminal in that workspace. The screenshot is saved as a private temporary
PNG, and an optional file reference is inserted with the text. The agent must read that
file; this is not an automatic image attachment. Capture files older than 24 hours are
removed on the next capture or app launch.

On the companion, the browser context action captures the current page and selected
text, then opens a review sheet. **Append context to Compose** appends text to
the chosen terminal's existing draft without sending it. Screenshot paste is a separate
action, requires an attached terminal with control, and uses the Mac clipboard and paste
shortcut. The agent must support pasted images.

Capture does not collect cookies or form values. Screenshots can still contain anything
visible on the page; inspect the preview before passing it to an agent.

## Quit without stopping terminal work

Each persistent terminal has a separate `MyTermSessionHost` process. It owns the PTY and
terminal checkpoint. MyTerm attaches through an authenticated, private local socket.
Quitting, closing the last app window or an app crash leaves that host running. Reopening
MyTerm reattaches to the existing shell, including output and agent activity produced
while the UI was closed. Startup and agent resume commands are not repeated on reattach.
A large scrollback restores a bounded tail into the reopened view, with a notice when older
lines were omitted; the helper retains its configured full history. Persistent viewports
are bounded to 1,024 columns/rows and 262,144 cells per buffer, with matching native/host
geometry and a notice if an unusually large viewport is limited.
Attachment runs off the UI thread; a connecting pane rejects input until ready.

Restoring agent activity reconstructs the session and outstanding questions without creating
another completion notification or marking already-read work as new. Retained inline images
and text after them restore using the native view's measured image geometry. Image sizes and
retained raster memory are bounded; older image stripes can be evicted to preserve a usable
checkpoint. A helper with an incompatible checkpoint protocol must be closed explicitly.

The app and helper verify each other's code-signing identities before exchanging terminal
state or input. Production uses matching Developer ID signatures and hardened runtime.
Stable development signing supports reconnecting after a rebuild; explicit ad-hoc dev builds
pin the exact matching executable and should close disposable panes before replacing it.

Closing a terminal tab or workspace explicitly stops its host while the app is running. That also applies when its
view has not been attached or a connection attempt fails. If the app crashes during an explicit close before the stop completes, a helper can remain
running without a listed pane. Startup does not automatically stop unlisted helpers.
The app bundles and signs the helper alongside its own executable. Keep the complete app bundle when moving or updating it.

New terminals run the helper from a private copy of its exact signed build under
`session-hosts/` in the app's support directory, not from inside the app bundle. macOS checks
a running helper against the file at its launch path, so a helper started from the bundle would
fail authentication once an update replaced that bundle, leaving its live terminal unattachable.
An updated app keeps attaching to terminals started by the previous build. Each launch removes
copies that no running process uses. Explicit ad-hoc development builds still run the helper in
place, because without a team identity it finds its controller through the surrounding app.

Quitting during a new terminal's first attachment can leave its shell running before the
initial command is sent. Check that command's terminal after reopening before retrying it.

A host reboot or an exited helper ends the original process. Saved output and supported
agent conversation recovery remain separate fallbacks; they cannot recover an in-flight
shell command. When saved output exists and a replacement host starts, MyTerm reports the
restart. Development and production use separate host namespaces.

The terminal helper does not host the companion relay connection or push notifications.
The Mac must remain awake and the MyTerm UI app must remain running for companion access
and event notifications, even though terminal processes can outlive that UI.

### Restore an Antigravity conversation

When you start `agy` through the MyTerm terminal’s `PATH`, MyTerm records whether the
conversation uses the local route or the default Remote Agents project. Recovery uses the
saved conversation ID in its original working directory. Older saves and launches that
bypass the shim use the legacy local resume command. Calling the CLI by absolute path or
reordering `PATH` in a shell startup file can bypass the shim.

Remote sessions started with `--project` or `--new-project` require manual recovery from the
shell. MyTerm keeps the conversation ID. Resume in the existing project with
`agy --remote-agent --project <name-or-id> --conversation <id>`. Reapply other launch options
such as `--settings` or `--model` when you need them.
MyTerm keeps project names, launch arguments and sign-in details out of the recovery record.

## Talk to an agent in a conversation (beta)

A conversation pane shows Claude Code or Codex as messages, work and prompts rather than a terminal screen. The MyTerm server runs it, so quitting the app does not end it.

Turn on **Use conversations (beta)** in Settings, under Conversations. MyTerm starts the server's conversation host and keeps the setting on only if the host answers. Then use **New Conversation** in a pane's add menu, the Tabs menu or **Jump to…**. A new conversation lists the ones the server already has for the folder under **Project:**, so pick another folder there to reach its conversations. Turning the setting off hides the commands that start a new one. Conversations already open keep working.

MyTerm on the Mac remembers the agent, profile, model, reasoning, permissions and worktree choice you last started a conversation with in each project. Opening a new conversation there, or switching **Project:** to it, brings them back. Anything you change in the new conversation first stays as you set it when you switch project, except **auto** and **full access**, which only hold for the project you picked them in. Permissions you never picked keep following Settings and the setup script.

With **full access** on, MyTerm accepts what Claude Code asks to do. It still shows you a plan to approve, a question the agent asks, and anything your own hooks or `ask` rules say to check with you, with the reason they gave. To have those accepted too, turn on **Approve everything in full access** in Settings, under Conversations. It counts straight away for conversations already open.

While the agent is working, <kbd>Return</kbd> queues your message until it finishes. <kbd>⌘↩</kbd>, or **Steer**, sends it into the work under way instead. Claude Code reads it when its current tool finishes, and Codex takes it straight away. To steer messages you have already queued, use the button on the last one. The whole queue goes together, in the order you wrote it, and steering a new message takes anything queued ahead of it too. A message the agent can't take stays queued.

Messages still waiting are listed just above the message box. Each one moves into the conversation when the agent takes it, so it sits next to the work it affected.

Replies show Markdown as formatted text: headings, lists, task lists, tables, quotes, links and code. A Mermaid diagram appears as its source in a code block.

When an agent finishes its reply but still has commands or subagents running in the background, the conversation keeps showing as working, in its tab and lists too. Click **1 in background** beside the state to see what is running and for how long. You can send a message meanwhile. The server keeps that agent running until the work ends, however long that takes, so a dev server the agent leaves running keeps its conversation showing as working. **Stop background work** ends all of it; <kbd>Esc</kbd> only stops a reply.

Closing a conversation's tab ends its agent, along with anything queued and anything it runs in the background, just as closing a terminal ends its shell. MyTerm asks first when something is still going. The conversation itself is kept: reopen it from **New conversation** on the Mac or **Open a conversation** on an iPhone or iPad, and your next message starts the agent where it left off. Quitting MyTerm closes nothing, so agents carry on working.

On the Mac, paste an image or an image file with <kbd>⌘V</kbd>. It shows as a preview at the top of the message box, and the text gets a placeholder such as `[Image 1]` at the cursor. Delete the placeholder, or press the preview's close button, to leave the image out. A message can have up to ten images. MyTerm keeps its own copy of each for 30 days, so a screenshot straight from the clipboard works too, and shrinks anything over 2,000 pixels.

Under **Conversations** you can also choose the agent for new conversations and each agent's model, reasoning and permissions, for everything, a folder or one workspace. A session setup script, if set there, runs on the server before a conversation's first message. Whether a new workspace or a new pane starts as a terminal, a browser or a conversation is under **General**, in the Workspaces card.

An iPhone or iPad signed in to your account shows the same conversation tabs beside its terminals and browsers, whichever server each one runs on. Start one from **New conversation** in a workspace or its tab overview, choosing the server when you have more than one, or use **Open a conversation** in the tab overview to return to one whose tab was closed. **Use conversations (beta)** in the Companion's settings is on unless you turn it off, and turning it off only hides **New conversation**.

### Commands and skills

On the Mac, press <kbd>Return</kbd> to send, <kbd>Shift</kbd>+<kbd>Return</kbd> for a new line, or <kbd>⌘</kbd>+<kbd>Return</kbd> to steer a running turn.

Type `/` in a Claude Code conversation, or `$` in a Codex one, to see what the agent has loaded for that folder. Keep typing to filter. <kbd>↑</kbd> and <kbd>↓</kbd> move, <kbd>Return</kbd> or <kbd>Tab</kbd> inserts the name, and <kbd>Esc</kbd> closes the list and leaves your text alone. The selected entry shows its full description, its arguments and where it comes from. Anything you type is still sent as written, whether or not it matches.

**Browse** in the composer, or <kbd>⌘/</kbd> on the Mac, opens the whole list with a search field and filters by kind and source. On iPhone, the info button on a row opens its detail.

Codex keeps its own `/` commands to its terminal interface, so a Codex conversation lists skills only.

### Questions from the agent

When an agent asks several questions at once, they arrive as one card with a step for each. Picking a single choice advances automatically. When you choose several options or pick one with a preview, continue when you're ready. Use the note button beside an option to select it and write a note, then choose **Answer**.

Type in **Something else…** to replace any selected options with your own answer. Long answers wrap in the field.

After the last question, you can edit any answer in the review. Choose **Submit answers** to send them. The card appears on every device attached to the conversation, and the first submission wins.
