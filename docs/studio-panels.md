# boggart-studio -- panels, splits and terminals

**Status: design, drafted 2026-09-05, and largely built since.** Sections marked
"Built" describe the code; the rest is the design as it was written. It builds
on the layout code that already ships (`studio/data/core/rootview.lua`,
`studio/data/core/commands/root.lua`, `studio/data/shell/`) and names the real
API rather than inventing one.

**Shared layout update (2026-10-15):** Structural pane operations now live in
[`lua/bmux/tree.lua`](../lua/bmux/tree.lua), used directly by RootView's node
class. Split/close, tab movement, swaps, direction, resizing, dock bounds and
zoom share that implementation. Studio retains rendering and leaf presentation.
See [the current model contract](bmux-layout.md) and
[Studio Join layout](bmux-studio-layout.md) for the server-owned hierarchy and
actual Studio client. The native [cTUI](bmux-ctui.md) consumes the same tree
(BMUX-31/BMUX-35) and layouts persist and restore (BMUX-33); all three have
landed.

## Context

boggart-studio is a lite-xl fork. lite-xl already has the hard part of a
multi-pane workspace: a `Node`/`RootView` split tree, tabbed leaves, dockable
locked panels, and drag-resize. The studio shell (`shell/init.lua`) sits on top
with a menu bar, three full-screen workspaces (AGENT / EDIT / FLEET), and a
neovim spine (`shell/modal.lua`) that already binds `Ctrl-w h/j/k/l/s/v/q`.

So "neovim on steroids" is mostly a matter of finishing and exposing what is
there, plus one genuinely new capability -- an embedded terminal backed by a
PTY -- and one new principle: **the agent drives the same workspace the user
does, through the same operations.** A pane the user can open, the agent can
open; a terminal the user can type in, the agent can run a command in.

## 1. Scope and vision

A pane is a rectangle holding one view, with a tab strip when it holds more than
one. Panes tile a window through arbitrary horizontal and vertical splits. Every
split is resizable and every pane is closable. Any view class can live in any
pane: editor (`DocView`), markdown preview (`MarkdownView`), agent chat
(`AgentView`), swarm roster (`SwarmView`), an agent-authored panel
(`PanelView`), and the new `TerminalView`.

In scope:

- Arbitrary nested splits, tabs per pane group, drag- and keyboard-resize.
- Keyboard-driven pane navigation, split, move and close (vim `Ctrl-w`).
- A real embedded terminal (PTY-backed), phased.
- Saved and restored layouts, per project.
- An agent control surface over every one of the above.

Out of scope: floating/overlapping windows, detached OS windows, a full tmux
protocol, remote panes, a plugin marketplace. See section 8.

## 2. Layout model

### What already exists

`rootview.lua` is the layout engine. Read it as the source of truth; this is a
description of it.

- A **`Node`** is either a `leaf` or a split (`hsplit` = side by side,
  `vsplit` = stacked). A leaf owns `views` (its tabs) and one `active_view`. A
  split owns two children `a` and `b` and a `divider` ratio in `[0.01, 0.99]`.
- **`Node:split(dir, view, locked)`** turns a leaf into a split. `dir` is one of
  `up down left right`; `type_map` sends `up/down` to a `vsplit` and
  `left/right` to an `hsplit`, swapping `a`/`b` for `up`/`left` so direction
  reads naturally. The old leaf's content moves into one child; `view` (if any)
  goes in the other.
- **`Node:close_active_view(root)`** closes the active tab, and when a leaf's
  last tab closes it collapses the split -- the sibling is consumed into the
  parent. A locked sibling is never swallowed.
- **`RootView:open_doc(doc)`** opens or focuses a document in the primary node,
  choosing `MarkdownView` for `.md` and `DocView` otherwise (`view_class_for`).
- Layout is recomputed every frame by `Node:update_layout`; `divider`, tab-strip
  height, and locked sizes drive it.

**Docks are locked leaves.** `shell.attach` docks the menu bar with
`primary():split("up", menubar, true)` and the recents rail with
`split("left", rail, true)`. `core.init` docks the command line and status bar
below. A locked leaf takes its size from its view via `get_locked_size()` /
`set_target_size(axis, value)`, not from the split ratio, which is why panels
resize by their own rule and content panes resize by the divider.

**The pane commands already exist** in `commands/root.lua`, guarded to no-op on
a locked node: `root:split-{left,right,up,down}`, `root:switch-to-{dir}`,
`root:switch-to-{next,previous}-tab`, `root:switch-to-tab-N`,
`root:move-tab-{left,right}`, `root:shrink`, `root:grow`, `root:close`. The vim
spine maps `Ctrl-w h/j/k/l` to the switch commands, `s`/`v` to split, `q`/`c` to
close (`shell/modal.lua` `WIN`). `root:switch-to-{dir}` navigates spatially: it
probes the point just past the current node's edge and focuses whatever leaf is
there.

### What this spec adds

The model is sound. The work is filling gaps, not replacing it.

- **`root:split-*` accepts a target view.** Today split then re-opens the same
  doc (`commands/root.lua`). Generalise so a split can be opened directly onto a
  chosen view class -- the agent surface (section 6) and "open terminal in a
  split" both need this. A thin `RootView:open_view_in(dir, view)` on top of
  `Node:split`.
- **Pane movement, not just tab movement.** `root:move-tab-*` reorders tabs
  within a leaf. Add `root:move-pane-{dir}` that detaches the active view and
  re-splits it into the neighbour, the nvim `Ctrl-w H/J/K/L` gesture.
- **Equalise and zoom.** `root:balance` resets dividers under a subtree to
  `0.5`; `root:zoom` toggles a remembered layout against a single maximised pane
  (nvim `Ctrl-w =` and a `Ctrl-w o` analogue that hides rather than closes).
- **Coexistence with docks is already correct.** Sidebar and agent dock are
  locked leaves the split walk skips (`each_content_leaf` in `shell/init.lua`
  already filters `not node.locked`). Splits happen inside the content block; a
  dock is never split into and never navigated onto (`root:switch-to-*` checks
  `get_locked_size()`). Nothing here changes that contract.

**Built (BSTUD-74).** `RootView:open_view_in` is in `core/rootview.lua`;
`root:move-pane-{dir}`, `root:balance`, `root:zoom`, `root:next-pane` and
`root:previous-pane` are in `plugins/panes.lua`. `move-pane` swaps the pane's
tabs with the neighbour rather than restructuring the tree, so the shape stays
stable. Keys: `Ctrl-w H/J/K/L` move the pane, `Ctrl-w =` balances,
`Ctrl-w o` (or `z`) toggles zoom, and `Ctrl-Alt-arrows/n/p/w/z/b` give the
same commands without the prefix. `tests/studio_bmux_tree.lua` and
`tests/studio_layout.lua` cover them.

### Workspace switches keep split geometry

`shell.switch` used to flatten all content leaves into one tab strip on an
AGENT / EDIT / FLEET switch. It now records the content subtree's **shape**
(split kinds, ratios, each pane's tabs and active tab) with the live views as
tabs, using `shell/layout.lua`, and rebuilds it through `Node:split` when you
come back. The focused pane is focused again. A zoomed layout is unzoomed
first, so the full split comes back. BMUX keeps its own live Node subtree
(zoom included), as before. Persistence (section 5) maps the same shape to
plain data rather than adding a second serializer. `tests/studio_layout.lua`
covers both.

## 3. Embedded terminal

### Feasibility, honestly

Feasible, and a good fit for the runtime. The C layer already links libuv
(`luv_loop`) and already spawns children with `uv_spawn`
(`studio/src/api/system.c`, `system.exec`). The scheduler already pumps the loop
every frame with `uv.run("nowait")` (`core/init.lua`, `run_threads`), and the
codebase's model is "everything is a libuv handle" (memory:
async-event-loop-model). A PTY master fd is just one more handle on that loop.

One thing that exists is easy to mistake for the answer and is not.
`src/termctl.c` (`docs/cli-plan.md` B0) is boggart's own full-screen terminal
**control** layer: raw mode, alternate screen, a double-buffered cell grid, and
ANSI **emission**, driving the real tty for `boggart --tui`. It points the wrong
way for an embedded terminal. An embedded terminal is a **host**: it spawns a
child on a PTY and **parses** the child's ANSI into a grid it draws itself.
termctl emits ANSI to a terminal; TerminalView consumes ANSI from a child.
Reuse its ideas -- `tc_wcwidth` for display width, its cell-grid layout, its
knowledge of which sequences matter -- not its code path.

The studio GPU renderer is the other half and it is ready: `renderer.draw_text`
and `renderer.draw_rect` (`studio/src/api/renderer.c`), a monospace
`style.code_font`, and the same per-view `push_clip_rect` every other view uses.
A terminal is a grid of monospace cells; drawing it is drawing runs of cells
with those two calls.

### Pieces

**Current implementation (2026-10-14):** the v1 split below is historical.
TerminalView now presents native `terminal.open` grids, using `src/bpty.c` and
the shared C VT core. The production Lua byte parser and frame-polled PTY
module are removed. A single SDL/libuv waiter wakes main-thread dispatch;
native encoders handle keyboard/IME, paste/focus and mouse. RGB/256 colors,
alternate screen, scroll regions, wide clusters and reflow come from the C
core. See [process-backed terminals](terminal-process.md) and the
[integration plan](superpowers/plans/2026-10-14-bmux-libuv-pty.md). Batched cell
rendering and positioned cell shaping are implemented. Selection, copy,
search, link opening and font zoom are covered under
[Selection, search, links and zoom](#selection-search-links-and-zoom); the
remaining terminal presentation gates stay separate work.

### BMUX mode

Click **BMUX** beside AGENT / EDIT / FLEET, or use **Ctrl+Alt+4**
(**Cmd+Option+4** on macOS). The first visit opens an interactive shell in the
project directory. Its toolbar exposes **New terminal**, **New agent**, **Attach**, **Split right**,
**Split down**, **Close**, **Zoom** and **Next pane**. New terminals open tabs in
the focused pane; splits create independent shells. Click a tab/pane to focus it
and drag dividers to resize. On macOS, **Cmd+T** opens a terminal tab,
**Cmd+D** splits right, **Cmd+Shift+D** splits down and **Cmd+W** closes the
focused terminal. **Ctrl+Alt+arrows** moves pane focus. Toolbar controls wrap
in narrow windows; mode buttons move below the menus when their rows would overlap.

Switching modes keeps BMUX's running shells, tabs, split proportions, focused
pane and zoom state. New shells inherit a valid directory reported by OSC 7,
falling back to their originating project directory. These new local shells are
owned by Studio. **Attach** (also **Ctrl-Alt-A**) connects a thin pane to a
server-owned terminal over a trusted private UDS, with read-only observation,
explicit controller actions and same-process detach/reattach. See
[attached Studio terminals](bmux-studio-attachment.md). Persistent restoration,
the shared layout and the cTUI attached view have landed (BMUX-31/33/35). The
rest of the cmux roadmap has its own tracker gates.

### Selection, search, links and zoom

These work in every Studio terminal pane, local or attached (BMUX-26):

- **Select.** Drag selects text when the application has not asked for the
  mouse, or when the pane is scrolled back into history. When the application
  does take the mouse (vim, htop, tmux), hold **Shift** to select anyway.
  Double-click selects a word (paths, URLs and flags stay whole), triple-click a
  line, and **Alt**-drag a rectangle. Dragging past the top or bottom edge
  scrolls. A click, typing, a change of width (the grid reflows) or a switch
  to or from the alternate screen clears the selection.
- **Copy.** **Cmd+C** (**Ctrl+Shift+C** elsewhere) copies the selection.
  Trailing blanks are trimmed and a soft-wrapped line comes back as one line.
  With nothing selected the chord is not claimed.
- **Search.** **Cmd+F** (**Ctrl+Shift+F**) asks for text and searches the whole
  retained history, newest first, as plain ASCII case-insensitive text. The
  match is selected and scrolled into view. **Cmd+G** steps to the next older
  match and **Cmd+Shift+G** (**Ctrl+Shift+G**) steps back. A local pane scans
  the C grid; an attached pane searches the rows it holds.
- **Colours.** A program that asks for the terminal's colours (OSC 4, 10, 11
  and 12) gets the ones the pane is drawn with, so vim, delta and others can
  pick a light or dark theme. A program may also set them; OSC 104, 110, 111
  and 112, or a reset, bring yours back. An attached pane shows colours a
  program sets, but its program gets no answer for the foreground, background
  and cursor: it runs on the server, which has no theme.
- **Links.** **Cmd**-click opens an OSC 8 hyperlink's target, or a URL written
  in plain text, even when the application owns the mouse. The pointer becomes
  a hand over a link while Cmd is held. Only `http`, `https`, `mailto` and
  `ftp` are opened. A `file:` link or any other scheme is refused, so output
  from a program in the pane cannot launch local files with one click. The URL
  goes to `open` (macOS) or `xdg-open` as a single argument, never through a
  shell.
- **Zoom.** **Cmd+=** / **Cmd+-** change the pane's font a point at a time and
  **Cmd+0** resets it (**Ctrl+Shift+=/-/0** elsewhere). Only that pane changes.
  The PTY is resized to the cells that now fit.

`tests/studio_terminal_select.lua` drives all of this through Studio's real
mouse and key dispatch.

`tests/studio_bmux.lua` exercises real Studio mouse/keyboard dispatch and native
PTYs, including output while hidden, mode roundtrips, tab closure and narrow
controls. `shell.workspaces.bmux` owns terminal actions and
`shell.bmuxtoolbar` owns their visible controls; the existing Node tree remains
responsible for tabs, dividers and layout.

### Agent TUIs in Bmux and Fleet

**New agent** opens a profile chooser for **Boggart TUI**, **Resume Boggart TUI**,
**Codex**, **Claude Code** and **Custom agent command**. It runs the actual
executable in a native terminal tab. Custom commands support quoted arguments;
variables, backticks, globs and pipelines are passed literally rather than
expanded by a shell. An explicit shell executable can be selected when wanted.
The Boggart executable is found beside Studio, in a source checkout or on PATH.

Launched agents register in the existing **FLEET** view alongside Boggart's
scheduled workers. External entries show their provider, cwd, process ID and
exit/failure status. **Focus pane** switches to the original Bmux pane, including
a pane hidden by zoom. **Stop** closes its native PTY without switching away
from Fleet. Closing a Bmux agent tab retires its controls; natural exit preserves
the native screen for inspection. Known live resumed Boggart sessions are focused
instead of launched twice. A session another process drives (a serve that has
its thread bound, a running agent elsewhere) is not resumed: the launcher, and
the server-mode Resume picker, which marks such threads `[in use]`, refuse it
and point at the Threads view.

Process liveness and agent activity are separate: external rows say
**alive / unknown** until a runtime integration supplies semantic status. The
launcher does not infer tasks, model names, approvals or completion from screen
text. Launched **Boggart TUIs** use a private native channel to report their
actual session/model and idle/running/approval/question state. Select their
Fleet row to **Send prompt**, **Interrupt** a running turn, or **Approve/Reject**
the displayed tool request. The result of each action appears in the details.
Prompts use the same conversation and refuse to overwrite a human draft or
enter an owned dialog; a draft changed since the prompt dialog opened is also
rejected. A running session accepts steering into its existing inbox.

The TUI remains interactive in its BMUX pane. Interrupt cancels its turn and
keeps that process/session open; Stop closes the process. Approvals identify
the exact live request and never synthesize terminal keys or enable blanket
approval. Workers started inside that TUI also register beneath it, including
workers that complete or fail between UI polls. Their details show the actual
worker session/model and native parent session. **Focus pane** opens the owning
TUI; **Cancel worker** stops only that worker, preserving its coordinator and
other workers. Finished rows remain inspectable within bounded Fleet history.
Losing the control channel marks live workers unreachable and removes Cancel;
closing the owning pane retires their controls. They share the TUI's terminal.
Hooks for agents started manually in shells and rich foreign-provider adapters
remain subsequent stages.
See [channel ownership and protocol](bmux-agent-channel.md).

### Worker panes

**Open pane** on a running worker's Fleet row (or `fleet:open-worker-pane` for
the selected row) pins that worker in its own pane beside the roster. The first
pane splits beside Fleet; later ones stack under the newest worker pane, one
pane per worker. Fleet keeps the keyboard. The pane shows the worker's status
and, for a sub-agent of the window's own scheduler, its live transcript, the
same text Fleet's detail pane streams from `lua/swarmfeed.lua`. A worker inside a
Boggart TUI keeps its transcript in that process, and the control channel
reports only state and activity, so its pane shows a timeline of those. When
the worker ends the pane closes itself, and the finished record stays in Fleet's
history. `core.workerview` owns the pane; `tests/studio_worker_panes.lua`
covers both kinds of worker, live output, stacking and closing.

`lua/fleet.lua` owns bounded metadata, adapter capabilities and generation checks;
`core.fleetagents` connects native PTYs and cached scheduler records to that
model. Polling reads an in-memory revision before allocating process metadata.
Ended, released history can be evicted at capacity; live records and open panes
cannot be silently evicted. `core.agentlauncher` owns profiles and literal argv.
`tests/studio_fleet_agents.lua` verifies the actual chooser, Boggart TUI keyboard
quit/resume, foreign processes, Fleet focus/stop, hidden exit and literal arguments.

1. **PTY host (new C).** Add `openpty`/`forkpty` (or `posix_openpt` +
   `grantpt`/`unlockpt`) behind a small Lua surface, e.g. `sys.pty.open{cmd,
   args, env, cwd, cols, rows}` returning a handle. Wrap the master fd in a
   `uv_pipe_t` (via `uv_pipe_open(fd)`) or a `uv_poll_t` so reads wake the loop.
   Child exit arrives through the same `uv_spawn` exit path
   `system.exec` already uses. This is the only mandatory new C.
2. **ANSI/VT parser (new Lua).** A state machine consuming child bytes into a
   cell grid: CSI/SGR (colour and attributes), cursor addressing, erase,
   scroll regions, `\r \n \b \t`, and UTF-8 decode with wide-char width. Keep it
   a pure function of bytes so it is testable headless with no PTY.
3. **`TerminalView` (new Lua, `core/terminalview.lua`).** A `View` subclass
   holding the grid, drawing visible rows with `code_font`, a block cursor, and
   a scrollback ring. `get_name()` returns the command or `"terminal"`. It is an
   ordinary view: it lives in any pane, tabs, splits, and closes like the rest.
4. **Input routing.** When focused and in raw mode the view encodes keystrokes
   to PTY bytes (arrows to `\e[A` etc, `Ctrl-C` to `0x03`) and writes the master
   fd. See section 4 for how the modal spine yields to it.
5. **Resize.** On layout change, compute `cols`/`rows` from pixel size and
   `code_font` metrics, `ioctl(TIOCSWINSZ)` the master, which raises `SIGWINCH`
   in the child. Debounce to the settle cadence, not every frame.

### v1 versus deferred

v1 (a usable shell that runs `git`, `ls`, `make`, and the boggart CLI):

- One child on one PTY per view; spawn, read, write, resize, reap.
- SGR: 8/16 colours, bold, underline, reverse, mapped to theme colours.
- Cursor addressing, line/screen erase, scroll region, autowrap.
- UTF-8 with wide-char cells; a fixed scrollback ring.
- Keyboard input, block cursor, focus follows the pane.

Deferred, called out so v1 is honest about what breaks (all of these have
since landed in the native core; see "Current implementation" above and
[terminal-core.md](terminal-core.md)):

- Full 256-colour and truecolor (v1 approximates to the theme's 16).
- Alternate-screen apps (vim, htop, tmux). v1 may render them wrong or refuse
  the private-mode switch. This is the line most worth drawing early.
- Mouse reporting, bracketed paste, sixel/images, reflow on width change
  (v1 re-lays-out but does not rewrap history).

## 4. Focus and input model

One focused pane at a time -- `core.active_view`, unchanged. Keys route through
the existing chain: `keymap.on_key_pressed`, wrapped first by the modal spine
(`shell/modal.lua` `intercept`), then the view.

The spine already gates itself on **`typing()`**: it never claims a stroke while
the focused surface is taking typed text, asking each view a uniform
`is_text_input()` (`DocView` via vim, `AgentView` via `edit_mode`, the command
line always). `TerminalView` joins that contract:

```lua
-- A terminal in raw mode is taking every key; the spine must not eat Ctrl-w.
function TerminalView:is_text_input()
  return self.raw_mode  -- child put the tty in raw mode
end
```

This is the crux. In raw mode the terminal owns `Ctrl-w`, `j`, `k`, `Ctrl-d`,
everything -- exactly as the composer does -- so the child program, not the pane
navigator, sees them. To leave a raw terminal by keyboard the user needs a
prefix the spine still sees; reserve one escape stroke (proposal: `Ctrl-w`
routed to the spine only after a leading `Ctrl-\`, or a fixed `Ctrl-w w` grab
window) and document it. A cooked-mode terminal (a plain prompt reading a line)
can let the spine keep `Ctrl-w` since the shell is not in raw mode.

The vim layer over editors is unchanged (`core/vim.lua`); it already answers
`is_text_input()` false in normal mode, which is why `Ctrl-w` navigation works
over a `DocView` today and will work identically next to a terminal.

## 5. Persistence

A layout is the content subtree's shape plus each pane's contents. Persist it
**per project**, because the project is the unit of context (`docs/projects.md`,
`lua/project.lua`): projects are named, own roots, and already round-trip
through the store (`bog.store.project_put` / `project_get`). A layout is one
more field on the project.

Serialize the subtree the workspace-switch code already needs to stash
(section 2):

```lua
-- Recursive, mirrors the Node tree. Docks are excluded; they re-attach on load.
{ type = "hsplit", divider = 0.5,
  a = { type = "leaf", active = 1, tabs = {
          { view = "doc", path = "src/main.c" },
          { view = "terminal", cmd = "zsh", cwd = "." } } },
  b = { type = "leaf", active = 1, tabs = {
          { view = "agent" } } } }
```

Rules:

- Save on layout change (debounced) and on quit; load on project switch and
  launch, after docks attach.
- A `doc` pane restores by `RootView:open_doc`; a missing file degrades to an
  empty pane with a note, never an error.
- A `terminal` pane restores as a **fresh** shell in the saved `cwd`. Terminal
  scrollback and live child state are not persisted -- a restart is a restart.
- `agent`/`swarm`/`panel` panes restore to their single live instance
  (`studio.view`, the swarm surface, the named panel file).
- One serializer, three callers: quit-save, per-project layouts, and
  workspace-switch geometry. They must not drift.

`global` is a project too, so a user who never names a project still gets their
layout back.

**Built (BSTUD-77).** `shell/layout.lua` implements this with these choices:

- The layout lives in the key/value store under `studio.layout.<project>`
  rather than as a column on the project row, so the projects table and its
  manifest are unchanged. Entries carry a `version`; a garbled or foreign entry
  is ignored.
- Every workspace except BMUX is saved, each as its own shape. BMUX keeps its
  live tree and its restore stays with the BMUX layout work.
- Saved tabs are `{ view = "doc", path = ... }` (editor or Markdown preview,
  reopened in the class `open_doc` would choose) and `{ view = "agent" }`
  (the one conversation view). Other views are not saved.
- Save is a change check every two seconds (one write per burst of edits), on
  quit, and on leaving a project. Load happens at launch, before the welcome
  screen, and on entering a project.
- On a project switch the new project's layout replaces the window. A project
  with nothing saved gets an empty window. Views a layout cannot bring back,
  and buffers with unsaved edits, are never dropped: they move to the first
  pane of the new layout, unless that layout already shows the same buffer.
- Scripted runs (`BOGGART_STUDIO_SCRIPT`) skip the launch load and the save
  hooks, so test suites start from the same window every time.
  `tests/studio_layout.lua` installs them itself.

## 6. Driving it with the agent

**Principle: the agent operates the workspace through the same operations the
user does.** Not a parallel path -- the same `root:*` commands, the same
`open_doc`, the same `sys.pty`. Anything the agent can arrange, a person could
have arranged by hand, and vice versa. Two directions:

### Results land in panes (pull)

The agent already produces pane-shaped output; route it into the layout instead
of only inline in the chat.

- **A file the agent opens or edits** opens a `DocView`/`MarkdownView` via
  `RootView:open_doc`, landing in the primary content node (the same call the
  file tree uses). `AgentView` already renders `write`/`edit` results as inline
  diffs (`core.diff`, patience); "open it in a pane" is opening the target doc
  beside the chat and, optionally, scrolling to the hunk.
- **A shell/`bash` tool result** surfaces in a `TerminalView`. `AgentView`
  already runs `!cmd` and captures output through `take.run_bash` with the
  `("proc", handle)` scheduler protocol; a long-running or interactive command
  is handed to a PTY-backed terminal pane instead of captured inline.
- **A diff review** opens a diff pane; a plan or report opens a `MarkdownView`.

### The agent arranges the workspace (drive)

Expose the pane operations as agent-callable actions so the agent can compose a
layout for a task, the way it composes a plan. Thin wrappers over what section 2
defines, so there is nothing new to keep correct:

- `workspace.split(dir, view_spec)` -- split and open a view (editor, markdown,
  terminal, agent, panel) in the new pane.
- `workspace.open(view_spec)` / `workspace.focus(selector)` /
  `workspace.close()` -- open, focus, close panes.
- `workspace.terminal(cmd, {cwd, split})` -- open a terminal and run a command,
  reading its output back (the drive-side of the bash tool).
- `workspace.layout.save(name)` / `workspace.layout.load(name)` -- name and
  recall a layout (section 5), so the agent can set up "reviewing" versus
  "debugging" arrangements and switch between them.
- `workspace.workspace(name)` -- switch AGENT / EDIT / FLEET
  (`shell.switch`).

These are the existing `root:*` commands and `RootView` methods with an
argument surface, registered like every other tool. Guard them with the same
approval gate spawned agents already honour (`shell/agent/approval`), so
"the agent rearranged my panes" is a reviewable action, not a surprise. The
result: a user can hand the agent a task and watch it open the file on the left,
a terminal running the test on the lower right, and the diff in the middle --
then take the keyboard and drive the same panes itself.

### What is built (phases 5 and 6)

`studio/data/core/agentpanes.lua` holds both directions.

- **Pull.** After a coordinator tool returns, `AgentView`'s `run_tool` calls
  `agentpanes.pull`. A successful `write`/`edit`/`multi_edit` opens the file in
  the *pull pane* beside the chat, scrolled to the first changed line. The pull
  pane is the pane the last pull used, then any content pane that is not the
  chat's; only when the chat is alone is its pane split to the right, once. A
  `bash` result is appended to one read-only **agent shell** pane (a
  `TerminalView` over a parser-only `terminal.new`, so the captured output keeps
  its colours and scrollback). A turn that edited files ends with the
  cross-file **Review** list (`core/reviewview.lua`, the studio's one Review
  view, moved out of the chat's pane if it sits there) showing in the pull pane,
  so every hunk the turn left is reviewed in one place. A `bash` command that
  needs a terminal -- a pager or editor (`less`, `vim`, `man`), a monitor
  (`top`, `watch`), `tail -f`, a bare REPL -- is not run captured, where it
  would wait on a tty until the timeout: once the gate has approved it, it runs
  in a live PTY pane beside the chat and the model gets the pane id to `read`.
  Only a plain command line is handed off; a pipeline, redirect or `&&` list
  already has its output taken and runs captured. Focus stays in the chat.
  Turn each part off with `config.agent_pull_files`, `config.agent_pull_shell`,
  `config.agent_pull_review` or `config.agent_pty_handoff = false`.
- **Drive.** One `workspace` tool (tool names cannot contain dots) with an
  `action`: `list`, `split` (dir, kind `file`/`terminal`/`empty`, path, line,
  command, cwd, pane), `open`, `focus`, `close`, `read` (a terminal's output or a
  file's buffer), `terminal` (run a command in a new PTY pane and read it back),
  `workspace` (`shell.switch`), and `layout_save` / `layout_load` (a named
  layout, or the current project's when no name is given, through the
  section-5 serializer: loading keeps unsaved buffers and views a layout
  cannot describe, as a project switch does). Panes are named by the id `list` prints or by
  a path/name fragment. The chat pane and a doc with unsaved changes are never
  closed by the agent. It is gated with `perm.gate`: under smart and manual
  approval every action except `list` and `read` asks, and the ask reads
  `terminal command=... dir=down`.

## 7. Build order

Each phase ships on its own.

1. **Finish splits.** `open_view_in`, `move-pane-*`, `balance`, `zoom`; confirm
   `Ctrl-w` fidelity. Pure Lua over the existing tree.
2. **Preserve split geometry across workspace switch.** Write the subtree
   serializer (`shell.switch` stops flattening). Unlocks phase 5.
3. **Terminal v1.** PTY host in C (`sys.pty`), the ANSI parser, `TerminalView`,
   input, resize. The one phase with new C; ship it behind a flag.
4. **Layout persistence.** Reuse the phase-2 serializer; save/load per project.
5. **Agent pull.** Route file opens, diffs, and shell results into panes.
6. **Agent drive.** The `workspace.*` action surface behind the approval gate.
7. **Terminal polish.** Alt-screen and full-colour, promoting real editors and
   `htop`/`tmux` from "deferred" to "works".

## 8. Non-goals

- **No tmux/screen control protocol.** Studio panes can attach to the native
  Bmux terminal host; they do not control an external tmux/screen server.
- **No network remote pane transport.** Host attachment uses a same-user private
  UDS. Network remote work uses SSH inside a terminal.
- **No floating or OS windows.** The tree tiles; panes do not overlap and do not
  detach into separate OS windows.
- **No terminal multiplexer semantics inside a pane.** One child per terminal
  view. Want two shells, open two panes.
- **No plugin marketplace.** View classes are code in the tree, not installable
  third-party packages.
- **The composer contract holds.** "Type a message and press Enter" never
  breaks (`docs/tui-vim.md`). A user who never splits a pane or opens a terminal
  sees today's studio.
