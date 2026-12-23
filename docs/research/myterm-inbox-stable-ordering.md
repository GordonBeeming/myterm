# Stable ordering in the session inbox

Researched 2026-12-22. The question: rows in the session inbox jump when the user clicks one. Clicking reads the row, the sort puts it somewhere else, and the user loses their place. Rows should still move when an agent's status really changes. This note records how MyTerm behaves today, how other inboxes handle the same tension, and a recommendation.

Each claim cites a file and line or a URL. **UNVERIFIED** marks anything no first-party source confirms.

## 1. MyTerm today

### The sort key

The sidebar inbox (`showsInboxInSidebar`) and the inbox sheet both build their rows with `SessionNavigationItem.items(... prioritizeAttention: true ...)` (`Sources/MyTerm/Views/SidebarInboxView.swift:11-14`, `Sources/MyTerm/Views/SessionNavigationView.swift:14-17`). The sort has three keys (`Sources/MyTermCore/SessionNavigation.swift:58-74`):

1. **Attention first.** Rows whose `tab.agentActivity?.needsAttention == true` come before all others (lines 59-61). `needsAttention` is true for `.finished` and `.awaitingInput` only (`Sources/MyTermCore/AgentActivity.swift:294-301`).
2. **Newest inbox entry first.** The key is `tab.agentActivityDate` (lines 70-72). The projection sets it to the date of the tab's newest inbox entry, read or unread (`Sources/MyTerm/Companion/CompanionCommands.swift:72`).
3. **Title A–Z** breaks ties (line 73).

`recentTabIDs` is ignored when `prioritizeAttention` is true (lines 62-69), so the sidebar's order does not depend on navigation history.

The list is rebuilt from a new projection on every render (`SidebarInboxView.swift:24`). Nothing holds the old order, and moves are not animated.

`tab.agentActivity` is `agentAttention[tab.id]` (`CompanionCommands.swift:71`), which is the cook. **Reading changes the cook**, so the sort key mixes "what the agent is doing" with "whether the user has looked".

### What a click does

1. A row click calls `model.revealTab` (`SidebarInboxView.swift:46-47`). That calls `selectWorkspace` if needed, then `selectTab` (`Sources/MyTerm/Models/AppModel+AgentAttention.swift:155-164`).
2. `selectTab` calls `markAsRead(tabID:)` (`Sources/MyTerm/Models/AppModel.swift:1946-1959`).
3. `markAsRead` marks the inbox entry read and sets the cook to `activity?.afterReading` (`AppModel+AgentAttention.swift:122-129`).
4. `afterReading` keeps `.working` and `.awaitingInput`, and turns `.finished` into `nil` (`AgentActivity.swift:284-291`).

What happens to the row depends on its state:

| Row state before the click | Cook after | Moves? |
|---|---|---|
| Finished (unread) | `nil` | **Yes.** It leaves the attention group and drops below every remaining attention row. Its date does not change, so it lands among the other non-attention rows by date. |
| Awaiting input | `.awaitingInput` | No. A question outlives being read. |
| Working | `.working` | No. |
| Idle, no cook | `nil` | No. |

This is the bug the user describes. Clicking a finished row moves it down by the number of attention rows still above it.

The click can also move **other** rows. Switching workspace calls `markVisibleTabsAsRead`, which reads the selected tab of every pane on screen (`AppModel+AgentAttention.swift:101-108`). A finished tab in another pane of the target workspace drops out of the attention group in the same click.

### State changes that re-sort

These come from `recordAgentActivity` (`AppModel+AgentAttention.swift:27-97`) and `AgentNotificationInbox.record` (`Sources/MyTermCore/AgentNotificationInbox.swift:112-140`).

- **The agent finishes or asks a question while the user is away.** A new unread entry is filed with a new date (`AgentNotificationInbox.swift:123-137`), and the cook becomes `.finished` or `.awaitingInput`. The row jumps to the top of the attention group. This is a real status change.
- **The agent finishes while the tab is in front of the user.** The entry is filed read (`isTabVisible`, line 136), and the cook becomes `afterReading`, which is `nil` (`AppModel+AgentAttention.swift:69`). The entry's date is still the newest, so the row jumps to the top of the non-attention rows.
- **The agent starts working.** `.working` only marks entries read and files no new entry (`AgentNotificationInbox.swift:121-122`), so the date stays the same. The cook becomes `.working`. A row that was finished or awaiting input leaves the attention group.
- **The user reads the row.** This changes the cook, as described above. It is not a status change, but it moves the row.

The age a row shows comes from `agentLastChangeDate ?? agentActivityDate` (`SidebarInboxView.swift:62`), but the sort uses `agentActivityDate` alone. A row can therefore show "now" while sitting below a row that shows "2h".

### Settings that affect it

- `showsInboxInSidebar` (`SessionInboxSection.sidebarSettingKey`, `SessionNavigation.swift:86`) shows the inbox in the sidebar in place of the workspace list. Otherwise it opens as a sheet (`AppModel+AgentAttention.swift:143-152`). Both use the same sort.
- `groupsInboxByStatus` (`SessionInboxSection.settingKey`, `SessionNavigation.swift:84`) splits rows into Working and Done sections. The section is `.working` when the cook is `.working`, and Done otherwise (lines 97-99). The given order is kept inside each section (lines 112-117). With grouping on, a clicked finished row stays in Done but drops below the attention rows in Done.
- `readsProgramStatus` (`Sources/MyTermCore/ProgramStatus.swift:19`) lets Claude Code's OSC 7501 reports correct the activity (lines 109-121). That produces more, and more accurate, status changes, and so more legitimate moves.

### The Companion

The phone uses the same sort (`Companion/Views/SessionNavigationView.swift:14-19`). It also keeps local read and dismiss marks (`Companion/Models/AppModels.swift:387-437`). A dismiss hides the row until the tab reports something newer (`AppModels.swift:396-397`). This note is about the Mac sidebar, but a fix in `SessionNavigationItem.items` changes both.

## 2. Other apps

### Rex (Superlogical)

Rex's public docs say little about ordering, so most of this comes from Rex's own Mac settings and actions reference and from strings in the shipped app (`Rex-1.0.0-2275.dmg`, build 2275).

- **Status vocabulary.** `done` means "Finished a piece of work. The result is ready to look at and the user has not seen it yet." The terminal decides when to stop showing done and error records, "for example when the user returns to the terminal and presses a key." Source: [Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status.md).
  - Clearing on a key press, not on a view, means looking at a tab alone may not clear it. That is the documented example, not a stated rule.
- **Activity mode.** The sidebar has an activity mode that "filters tabs by program status", toggled with Cmd+. ([Mac Actions](https://www.superlogical.com/rex/docs/reference/mac-actions.md), via the docs search index). It has two layouts, "Show Activity by Priority" and "Show Activity by Session" (`client.sidebar.activity.by_priority` and `by_session`, same page). Rex also has a "View Activity…" pane (`pane.view_activity`, same page).
- **Priority order.** The app's search keywords for the priority layout list "blocked failed done working idle" in that order (string in the Rex binary). Brady's own Rex has `Workspace.activityGrouping = priority` (`defaults read com.superlogical.rex`). The exact order within a group is **UNVERIFIED**.
- **Seen tabs leave the filter.** The setting "Include idle processes in activity" reads "Keep tabs whose programs report that they're idle in the Activity filter and popup, even after you've seen them." Source: [Mac Settings, Program Activity](https://www.superlogical.com/rex/docs/reference/mac-settings.md). So by default a seen idle tab drops out of Activity. When it drops (at once, or later) is **UNVERIFIED**.
- **Seen is separate from status.** The Dock badge counts tabs that are "blocked, failed, or finished that you haven't seen" (same page). There is a manual "Mark as Unread" action (`client.tab.unread`, Alt+Cmd+U) ([Mac Actions](https://www.superlogical.com/rex/docs/reference/mac-actions.md)).
  - Rex stores seen state in a ledger keyed by block and date (`Workspace.programActivitySeen` with `alerted` entries in Brady's Rex preferences; `ProgramActivity+SeenLedger.swift` in the binary).
  - This is the same idea as MyTerm's inbox entry ID, a tab and a moment (`AgentNotificationInbox.swift:5-16`).
- **Animated moves.** The binary contains `PriorityMotionOrigin`, `isDrawingPriorityTransition` and `BlockGroupReorderAnimationConfiguration`. The names suggest that Rex animates rows between priority groups. **UNVERIFIED**: these are symbol names, not documented behavior.
- **Not found.** Whether Rex holds order under the pointer is not documented, and there are no binary strings for it. **UNVERIFIED.** Superlogical names "a unified priority inbox view" as future work ([Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status.md)).

### Email

- **Gmail.**
  - Order: "Unread first" splits the inbox into Unread and Everything else. Priority Inbox and Multiple Inboxes add sections ([Gmail help 18522](https://support.google.com/mail/answer/18522?hl=en)).
  - Click: opening a message marks it read.
  - Move timing: whether an opened message leaves the Unread section at once or on refresh is **UNVERIFIED**. It is commonly observed to stay until refresh.
  - Deferral: auto-advance picks which screen shows "after you delete or archive" ([Gmail help 6562](https://support.google.com/mail/answer/6562?hl=en&co=GENIE.Platform%3DAndroid)). It applies to explicit triage, not to reading ([Labs post](https://gmail.googleblog.com/2010/10/new-in-labs-auto-advance-to-next.html)).
- **Apple Mail.**
  - Order: by an attribute the user picks ([Sort emails](https://support.apple.com/guide/mail/sort-emails-mlhl48afceb8/mac)).
  - Click: "When you select a message to read it, the dot or star disappears" ([Mail help](https://support.apple.com/guide/mail/mlhlp1010/mac)). "Mark as Read Behaviour" offers default (on entering a conversation), All Messages or Never ([Viewing settings](https://support.apple.com/en-au/guide/mail/cpmlprefview/16.0/mac/27)).
  - Move timing: whether a read message stays in the Unread filter until you leave is **UNVERIFIED**. It is widely reported that it stays.
- **Superhuman.** The help pages returned 403, so these claims rest on search snippets of the official pages and are **UNVERIFIED in full**.
  - Done is separate from read. Splits show mail "that [hasn't] been marked Done" ([Split Inbox Basics](https://help.superhuman.com/hc/en-us/articles/38449611367187-Split-Inbox-Basics)).
  - After you act, "you'll immediately move to the next conversation." A reply brings a Done thread back ([Achieve Inbox Zero](https://help.superhuman.com/hc/en-us/articles/45295217605523-Achieve-Inbox-Zero)).
  - Remind Me returns a thread to the top at a set time ([Remind Me](https://help.superhuman.com/hc/en-us/articles/43822934607251-Remind-Me)).
- **HEY.**
  - Order: "New messages are always grouped together at the top, and previously seen emails are always at the bottom" ([Different states](https://www.hey.com/features/different-states/)).
  - Click: "Look at it, and it'll slide back down into Previously Seen." A new email makes the thread jump "back up into New For You" (same page).
  - Move timing: the exact moment of the slide is **UNVERIFIED**.
  - Deferral: Reply Later and Set Aside are explicit piles that the user works through on purpose ([How it works](https://www.hey.com/how-it-works/), [Focus & Reply](https://help.hey.com/article/764-focus-and-reply)).

### Issue and notification inboxes

- **GitHub notifications.**
  - Order: grouped by repository or by date ([Configuring notifications](https://docs.github.com/en/subscriptions-and-notifications/get-started/configuring-notifications)).
  - Read vs done: "By default, your inbox will show read and unread notifications." Done "marks a notification as completed and removes the notification from your inbox" ([Managing notifications from your inbox](https://docs.github.com/en/subscriptions-and-notifications/how-tos/viewing-and-triaging-notifications/managing-notifications-from-your-inbox)).
  - Move timing: reading changes only the styling. Only Done removes the row. Shortcuts are E for done and Shift+I / Shift+U for read and unread ([Keyboard shortcuts](https://docs.github.com/en/get-started/accessibility/keyboard-shortcuts)).
- **Linear.**
  - Order: "Show unread first" is a display option. U toggles read. H snoozes "until the selected time". Backspace deletes ([Inbox docs](https://linear.app/docs/inbox)).
  - A Priority tab separates what "needs your attention" ([Changelog 2026-09-03](https://linear.app/changelog/2026-09-03-priority-inbox)).
  - Move timing: whether an unread-first list re-sorts on open is **UNVERIFIED**.

### Chat

- **Slack.**
  - Unreads view: it does not mark messages read just because you see them. You press Mark as Read or Esc, and you get Undo. New messages show a sync icon in the header, and they load only when you click it ([Unreads](https://slack.com/help/articles/226410907-View-all-your-unread-messages)).
  - Mark-as-read preference: it can "leave the unseen messages unread" ([Mark as read preference](https://slack.com/help/articles/360043037853-Manage-your-Mark-as-read-preference)).
  - Sidebar: sections sort A–Z, by recency or by priority ([Sidebar preferences](https://slack.com/help/articles/212596808-Adjust-your-sidebar-preferences); confirmed through a search summary only). When the sidebar re-sorts is **UNVERIFIED**.
- **Discord.**
  - The Unreads tab clears only by explicit marking. Ctrl/Cmd+Shift+E marks the top item read ([Inbox FAQ](https://support.discord.com/hc/en-us/articles/360045027712-Inbox-FAQ)).
  - The "NEW MESSAGES" bar is **UNVERIFIED** (community sources only).

### Tasks and notifications

- **Things 3.**
  - Completed to-dos stay in their list until they are logged. There is a "Move completed to Logbook" command, Shift+Cmd+Y ([Keyboard shortcuts](https://support.culturedcode.com/customer/en/portal/articles/2785159-keyboard-shortcuts)).
  - "If Things' is set to log Manually, use the `log completed now` command" ([AppleScript guide](https://culturedcode.com/things/support/articles/4562654/)).
  - The exact options of the logging setting are **UNVERIFIED**.
- **Todoist.** Completing a task shows an Undo pop-up for a few seconds ([Introduction to tasks](https://www.todoist.com/help/todoist/features/introduction-to-tasks-080OAXric)). That the row disappears at once is implied but **UNVERIFIED**.
- **macOS Notification Center.** Grouping is Automatic, By Application or Off. With By Application, "the one with the most recent notification is listed first" ([Notifications settings](https://support.apple.com/guide/mac-help/notifications-settings-mh40583/mac)).

### Design guidance

- **Apple HIG.**
  - Lists: "Provide appropriate feedback when people select a list item," and a navigation table "persistently highlights the selected row". Sorting is something people start by clicking a column heading ([Lists and tables](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables)).
  - Sidebars: a sidebar works when "people can decide which areas are most important and in what order they appear" ([Sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars)).
  - The HIG has no explicit rule about holding order stable.
- **web.dev, Cumulative Layout Shift.**
  - "Unexpected layout shifts can disrupt the user experience," up to "making them click the wrong link or button."
  - Shifts "within 500 milliseconds of user input" are flagged `hadRecentInput` and excluded ([CLS](https://web.dev/articles/cls)).
  - In other words, movement the user caused is expected. Movement under them that they did not cause is the harm.
- **NN/g** (third-party, but the leading usability research firm). "Moving UI elements usually reduce accessibility, particularly for users with motor skill issues who have difficulty clicking something before it's taken away" ([Auto-forwarding](https://www.nngroup.com/articles/auto-forwarding/)).
- **Material 3 Lists.** The page renders client-side and could not be read. **UNVERIFIED.**
- **X/Twitter and Facebook "N new posts" pills.** No first-party write-up was found. **UNVERIFIED** as documented guidance. The closest documented case is Slack's header sync icon, above.

## 3. Patterns

| Pattern | What it does | Seen in | Fit for MyTerm |
|---|---|---|---|
| **Read changes styling, not position** | Opening a row clears its dot or bold text, and the row stays put. | GitHub (read stays in the inbox), Apple Mail (the dot disappears), Rex (seen tracked separately from status) | **Strong.** Fixes the reported bug at its root. |
| **Move only on a real status change** | Rows move when the agent reports something new (finished, asked, started working), never because the user looked. | HEY (a new email jumps up), Superhuman (a reply returns the thread), Rex (status records) | **Strong.** MyTerm already keeps `agentLastReportedActivity` per tab (`AppModel.swift:110`). |
| **Separate "seen" from "done"** | Seen is passive. Done or dismiss is a deliberate act that removes or demotes a row. | GitHub (Done), Superhuman (Done), Linear (delete or snooze), Things (log completed) | Medium. The Companion already has dismiss (`AppModels.swift:415`). The Mac could add it later. |
| **Hold order while the pointer or focus is in the list** | Real changes are queued while the user is pointing at or using the list. They apply when the pointer leaves or focus moves. | CLS's rule that only movement right after user input counts as expected (web.dev); NN/g on moving targets | **Strong** for live agents, which change status on their own while the user hovers. |
| **"N updated" pill** | Queued changes are announced and applied on click. | Slack Unreads sync icon | Optional. It is heavier UI, and a hover hold already covers most of it. |
| **Animate the moves that do happen** | Rows slide to their new place instead of teleporting, so the eye can follow. | Rex (`PriorityMotionOrigin` and reorder-animation symbols, **UNVERIFIED**) | Cheap, and helps. |
| **Sticky sections with in-place badges** | Sections such as Working and Done change only on status. Within a section, rows keep their order. | Rex (by priority or session), HEY (New and Previously Seen), Gmail (Unread first) | Already present as `groupsInboxByStatus`. It needs the read fix to be stable. |
| **Keep selection anchored and auto-advance** | After an action, focus goes to the next item, so the user never hunts. | Gmail and Superhuman auto-advance | Later. It helps keyboard flow, not this bug. |

## 4. Recommendation

MyTerm's principle is "the safest default that keeps the user's workflow seamless and predictable" (`AGENTS.md`). Two changes together meet it.

1. **Reading never moves a row.**
   - Sort and section by the agent's last reported status, for example `agentLastReportedActivity`, not by the cook.
   - Show read and unread only through the dot and the bold title, as now.
   - A finished row that the user opens stays where it was, with its dot gone. It moves again only when the agent reports something new.
   - This is the GitHub, Apple Mail and Rex model. It also removes the side effect where one click reads, and moves, other rows in visible panes.
2. **Hold the order while the pointer is over the inbox.**
   - Real status changes that arrive while the pointer is inside the list are queued.
   - When the pointer leaves, or after a short quiet period, the rows slide to their new places with animation.
   - New rows are the exception. Something that newly needs attention may appear at the top, because inserting above is less harmful than moving the row under the cursor. That trade-off is a decision for Brady (see Q3).

Change 1 is arguably a bug fix rather than a feature. Under the repo's rule, new behavior goes behind a setting that is off by default (memory: "Gate new features on settings").
- Change 1 could ship as the default, because it removes surprise and adds none.
- Change 2 is new behavior. It fits a setting such as "Keep inbox order steady while pointing at it", off by default, until it has been felt in use.

Change 1 alone fixes the reported bug. Change 2 handles the remaining case: agents finishing on their own while the user is mid-click.

### Why not the others first

- **Unread first, re-sorting on read** (Gmail's model) is what MyTerm does now, and it is the complaint.
- **Done or dismiss as the only way to demote a row** (GitHub, Superhuman) adds a chore for every finished agent. Agents finish often. A seen-and-left-alone row should not need an action.
- **An "N updated" pill** is more UI than the problem needs once change 2 exists. It is worth revisiting if hover-hold feels too invisible.

## 5. Open questions for Brady

1. **What should a read finished row look like?** Should it stay in the attention tier, without its dot, until the agent starts work again? Or should it drop at once into the general rows, at the same date position? Change 1 assumes the first.
2. **When should held changes apply?** When the pointer leaves the sidebar, after N seconds of no pointer movement, or on both?
3. **Should a new attention row be inserted at the top while the pointer is in the list?** It pushes the other rows down by one row height, which is a small shift. Holding it back risks Brady missing it.
4. **Should change 1 be a default fix or a setting?** It changes the sheet and the Companion too, because they share `SessionNavigationItem.items`.
5. **Rex parity.** Is it worth recording Rex in use to confirm whether it holds order under the pointer? The docs and binary do not say.
6. **Should the sort use `agentLastChangeDate`?** Rows show that date as their age but sort by inbox-entry date (`SidebarInboxView.swift:62` against `SessionNavigation.swift:70-72`). Should they match?
