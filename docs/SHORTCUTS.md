# Keyboard shortcuts

MyTerm exposes its shortcuts through native macOS menus. Pane and navigation keys follow cmux where that makes sense. The selected content decides how zoom behaves: a browser tab changes its own page zoom, while a terminal tab changes the active workspace's persisted font-size override.

## Application

| Action | Shortcut |
| --- | --- |
| Global settings | <kbd>⌘,</kbd> |
| Show notifications | <kbd>⇧⌘I</kbd> |

**Check for Updates…** and **Import Workspaces…** live in the application and Workspace menus without a shortcut.

## Workspaces

| Action | Shortcut |
| --- | --- |
| Jump to a folder, workspace or tab | <kbd>⌘K</kbd> |
| Jump to a folder, workspace or tab (same palette) | <kbd>⌘P</kbd> |
| Session inbox | <kbd>⌥⌘I</kbd> |
| New workspace | <kbd>⌘N</kbd> |
| New folder | <kbd>⇧⌘N</kbd> |
| Rename workspace | <kbd>⇧⌘R</kbd> |
| Zoom out browser / decrease terminal font size | <kbd>⌘-</kbd> |
| Zoom in browser / increase terminal font size | <kbd>⌘=</kbd> |
| Close workspace | <kbd>⇧⌘W</kbd> |
| Previous / next workspace | <kbd>⌃⌘[</kbd> / <kbd>⌃⌘]</kbd> |
| Select workspace 1–9, counted from the top of the sidebar | <kbd>⌘1</kbd> … <kbd>⌘9</kbd> |
| Toggle sidebar | <kbd>⌘B</kbd> |

The jump palette searches folder, workspace, terminal and browser names. Press <kbd>↑</kbd> / <kbd>↓</kbd> to move through the results, and <kbd>tab</kbd> / <kbd>⇧tab</kbd> to jump to the next or previous group, such as from Workspaces to Terminals. Press the shortcut again, or <kbd>esc</kbd>, to close it. Start the text with `!` to search what terminals have printed, scrollback included, and the text of open browser pages instead. Picking a terminal line jumps to that pane and selects the line's last match for your first word; if the line has scrolled away, or an alternate-screen app such as `vim` is showing, the pane just opens. Picking a page line opens the tab's find bar on your first word, at that line's first match, or without a position if the line has changed. Add `$working`, `$reply`, `$finished` or `$idle` to show only terminals whose agent last reported that state; the filter applies as soon as the word is complete, and a shorter `$` word offers the matching states. A `$` word that names no state is searched for as text, so `!echo $HOME` works. A contents search needs at least one word besides the state. While the palette is open, <kbd>⌘1</kbd> … <kbd>⌘9</kbd> pick the numbered row instead of selecting a workspace.

## Tabs

| Action | Shortcut |
| --- | --- |
| New terminal tab | <kbd>⌘T</kbd> |
| New browser tab | <kbd>⇧⌘L</kbd> |
| Rename selected tab | <kbd>⌥⌘R</kbd> |
| Reopen the last closed tab or workspace (with **Reopen closed tabs** on) | <kbd>⇧⌘T</kbd> |
| Previous / next tab in the focused pane | <kbd>⌃⇧Tab</kbd> / <kbd>⌃Tab</kbd> |
| Select tab 1–9 | <kbd>⌃1</kbd> … <kbd>⌃9</kbd> |

## Conversations

| Action | Shortcut |
| --- | --- |
| Send, or queue while the agent is working | <kbd>↩</kbd> |
| Send into the work under way (steer) | <kbd>⌘↩</kbd> |
| Paste an image into the message | <kbd>⌘V</kbd> |
| New line | <kbd>⇧↩</kbd> |
| Stop the current reply | <kbd>esc</kbd> |

<kbd>esc</kbd> leaves background work running. Use **Stop background work** to end that.

## Browser

These commands apply only when the focused pane's selected tab is a browser. They do not intercept the same keystrokes while a terminal is selected.

| Action | Shortcut |
| --- | --- |
| Reload | <kbd>⌘R</kbd> |
| Focus and select the address | <kbd>⌘L</kbd> |
| Back / forward | <kbd>⌘[</kbd> / <kbd>⌘]</kbd> |
| Find on page | <kbd>⌘F</kbd> |
| Zoom out / in | <kbd>⌘-</kbd> / <kbd>⌘=</kbd> |
| Reset page zoom | <kbd>⌘0</kbd> |

**Reload From Origin** and **Stop Loading** remain available in the Browser menu. They intentionally have no global shortcut, so browser commands do not steal the existing rename shortcut or Escape's native cancel behavior.

## Panes

| Action | Shortcut |
| --- | --- |
| Make pane full screen / restore layout | <kbd>⇧⌘↩</kbd> |
| Split right | <kbd>⌘D</kbd> |
| Split below | <kbd>⇧⌘D</kbd> |
| Close focused pane or tab | <kbd>⌘W</kbd> |
| Focus pane left / right | <kbd>⌥⌘←</kbd> / <kbd>⌥⌘→</kbd> |
| Focus pane up / down | <kbd>⌥⌘↑</kbd> / <kbd>⌥⌘↓</kbd> |
| Move selected tab to previous / next pane | <kbd>⇧⌥⌘←</kbd> / <kbd>⇧⌥⌘→</kbd> |
| Browse commands and skills (conversation panes) | <kbd>⌘/</kbd> |

**Move Tab to New Pane on Left / Right / Above / Below** are in the Pane menu and the tab's context menu. They intentionally have no shortcut.

With **Reopen closed tabs** on (Settings > General > Closed tabs, off by default), closing a tab or workspace can be taken back. While a terminal pane has focus, <kbd>⌘Z</kbd> (Edit > Undo) reopens the last closed tab or workspace, and <kbd>⇧⌘T</kbd> does the same from any pane, including a browser page that uses <kbd>⌘Z</kbd> for its own undo. A reopened terminal starts a new shell in the directory the closed one was in, with the closed tab's recent output shown above it. MyTerm keeps the last 25 closes.

Closing a pane, tab, or workspace asks for confirmation when it would terminate a foreground process. Quitting with <kbd>⌘Q</kbd> detaches persistent terminal hosts so work can continue; legacy terminals still require confirmation for foreground processes.

When a terminal pane has focus, MyTerm also handles the text-editing keys below. Apps that enable the Kitty keyboard protocol keep their enhanced key reporting.

| Action | Shortcut |
| --- | --- |
| Insert a newline without submitting | <kbd>⇧↩</kbd> |
| Delete to the start of the line | <kbd>⌘⌫</kbd> |
| Move to the start / end of the line | <kbd>⌘←</kbd> / <kbd>⌘→</kbd> |
| Move to the start / end of the editable text | <kbd>⌘↑</kbd> / <kbd>⌘↓</kbd> |

The number keys count workspaces the way the sidebar lists them: each folder top to bottom, then the workspaces outside a folder, pinned first within each. A collapsed folder's workspaces have no number. The Workspace menu lists the same nine by name. With **Show workspace numbers while ⌘ is held** on (Settings > General > Workspaces, off by default), holding <kbd>⌘</kbd> on its own shows the number beside each workspace. <kbd>⌃⌘[</kbd> and <kbd>⌃⌘]</kbd> step through the same order, including collapsed folders, which open as their workspace is reached.

Folder colors and workspace emoji prefixes, background colors, pinning, moving, renaming, and closing are available from the relevant sidebar context menu. Returning to a workspace restores keyboard focus to the pane that was focused there most recently. Dragging a divider changes the local pane proportions and MyTerm restores those proportions with the workspace.
