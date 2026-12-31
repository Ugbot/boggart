# Bmux in a terminal

Start a Boggart server on a private Unix socket, then attach from a terminal:

```sh
boggart serve --socket /absolute/private-directory/control.sock
boggart bmux --socket /absolute/private-directory/control.sock
```

The directory and socket must be owned by you with no group/other permissions.
Use `--token` when the server requires one. Studio's **Join layout** can use the
same socket: both clients observe and edit the same workspace/surface/pane tree.
The older `boggart --tui` remains the agent conversation front end.

Press **Ctrl-B**, release it, then a command:

| Key | Action |
| --- | --- |
| `T` | Open Threads: sidebar, turn, diff, approvals, commit/push/PR |
| `f` | Open server Fleet |
| `A` | Jump to the next agent that needs you: opens Fleet on it and brings its pane forward |
| `K` | Open the tracker pane (read-only): projects, tickets, one ticket with its criteria |
| `F` | Read along with a [shared session](team.md#session-shares): paste a `#follow=` link, or pick a share this machine follows |
| `R` | Open the Runs view: the server's code-mode runs ([be-driven.md](be-driven.md#watching-runs-runs-bbone-175)), live ones and those it still remembers, with status, elapsed time against the budget, caller and intent. Enter shows one with the head of its program and its output so far, following the end as it grows; `x` asks and then cancels it; `o` leaves only the running ones. The view reads the server once a second while it is open |
| `Y` | Open [the trace](#the-trace-bbone-181) on every recorded call |
| `L` | Open [the saved tools](#saved-tools-bbone-180): private and shared, revisions and their diff, ask to publish |
| `a` | Launch a server agent |
| `e` | Sessions: status, checkpoint files, saved-session inspection |
| `t` | New server terminal; initializes an empty host |
| `%` / `"` | Split with a new terminal right / down |
| `U` | Open an address in a [browser pane](browser.md#the-browser-pane) beside this one (`@name` shows a running session) |
| `n` / `p` | Next / previous pane |
| `h j k l` | Directional focus |
| `[` / `]` | Previous / next tab |
| `z` / `=` | Toggle zoom / balance splits |
| `x` | Close the tab reference; keep its server process |
| `w` / `s` | Next workspace / surface |
| `W` / `S` | Create workspace / surface |
| `b` | Toggle the workspace sidebar (BMUX-43): every workspace with its branch, dirty file count, ahead/behind, diff size, path and listening ports; a click on a line selects that workspace. See [Workspace sidebar](#workspace-sidebar) |
| `c` | Request input control |
| `!` | Explicitly take control from another client |
| `v` | Release control and reattach read-only |
| `r` | Refresh or reconnect observations (a first connection that a busy server does not answer in time is tried again by itself) |
| `u` | Retry the exact uncertain terminal command |
| `?` | Help; Escape closes help |
| `:` | Command palette (BMUX-53): every Ctrl-B action by name and key; type to filter (case-insensitive subsequence), Up/Down select, Enter runs it as its key would, Escape closes. "Reload config" re-reads the keybindings. In Threads, `:` lists the Threads actions and the repository's project commands |
| `/` | Find in the focused pane's history (BMUX-27): type, Enter searches newest first; then `n` older, `N` newer, `/` edits, Escape ends. Matches are reversed and underlined; keys go to the finder, not the application, until it ends. It searches the history this client holds (the attached tail and the screen) first; going older than the tail asks the server (`GET /terminals/:id/find`) and shows that match's line number and text in the find line, since the client cannot scroll to rows it does not hold. Before each step the match is re-validated against the current rows, so output that moved it never makes `n`/`N` step from a shifted row (BMUX-289) |
| `{` `}` | Jump to the previous / next shell prompt (BMUX-27). A shell that marks its prompts with OSC 133 (`ESC ] 133 ; A`) gets a mark on that grid row; the server keeps it on the row through history and reflow and sends it with the replicated row (`mark: "prompt"`). `{` scrolls the pane to the prompt above the top line, `}` to the next one, and past the newest prompt back to the live screen. Older than the attached tail, the server is asked (`GET /terminals/:id/find?mark=prompt`) and the prompt's line and text are shown on the message line. Studio terminal panes jump the same way with cmd+up / cmd+down; a remote Studio pane also asks the server past its attached tail, shows that prompt's line and text in the status bar and keeps stepping there until cmd+down comes back into the tail |
| `C` | Clear the focused terminal's scrollback on the server (`POST /terminals/:id/clear`); needs input control (`c`) |
| `y` | Copy mode (BMUX-323): a cursor on the pane's history and screen. `h j k l`/arrows move, `0`/`$` line start/end, `g`/`G` top/bottom, PageUp/PageDown or Ctrl-U/Ctrl-D half a pane; `v` selects characters, `V` whole lines; `y` or Enter yanks, Escape or `q` leaves. The yank goes to the outer terminal's clipboard (OSC 52) and to the cTUI's own buffer |
| `P` | Paste the last yank into the pane (needs input control) |
| `,` / `.` / `$` | Rename the focused tab / the surface / the workspace (`view_rename`, `surface_rename`, `workspace_rename`); Escape cancels |
| `&` | Remove the surface after a `y`; its terminals keep running. The server keeps a workspace's last surface. "Remove the workspace" is in the palette |
| `o` / `O` | Swap the pane's contents with the next / previous pane; focus moves with them |
| `<` `>` / `-` `+` | Move the nearest side-by-side / stacked divider by a twentieth |
| `X` | Kill the focused terminal after a `y`: the server ends its process, then the tab goes (`x` only drops the reference). On a browser pane it stops the browser session |
| `D` | Detach this pane only (BMUX-325): its stream closes and the pane says so, the terminal keeps running and the other panes keep streaming; `D` again reattaches |
| `q` | Detach; server terminals keep running |
| Ctrl-B | Send a literal Ctrl-B to the controlled application |

PageUp/PageDown browse the attached history tail locally. Mouse clicks focus
panes. Wheel events reach a controlled application with mouse reporting enabled,
otherwise they scroll local history. The active controller resizes the PTY to
its pane; observers clip without changing server geometry. Narrow windows show
the focused pane and retain the canonical split tree for navigation and later
expansion.

## Workspace sidebar

**Ctrl-B b** opens a column on the left listing every workspace (BMUX-43..45):

```
▸ 1 Checkout
   ! 1 needs you: Build done
   ⎇ side/x ● 2 ↑1 +12 -3
   PR #7 ok
   ~/src/app
   ⇄ :3000 :5173
  2 Docs
```

`▸` marks the selected workspace; `⎇` the branch (a detached head shows its
short sha and says "(detached)"), `● n` the files git reports changed or
untracked, `↑`/`↓` commits ahead of / behind the upstream, `+a -r` the lines
changed against HEAD, `PR #n` the pull request of the thread whose worktree
the pane sits in, while it is still on the thread's branch (`ok`, `x2` for two
failing checks, `..` pending, `merged`, `closed`: the thread list's badge),
`⇄` the TCP ports the workspace's processes listen on.
The focused pane speaks for its workspace's path and git state; ports are
every terminal's in the workspace. A long path keeps its end. An agent pane
counts as the terminal its Fleet record runs in; `! n` says how many of the
workspace's agents need you, followed by the last OS notification one of them
posted (one that needs you wins), and `✉` shows that notification once they
are all seen.

Where it comes from: the server's terminal list gives each pane's shell pid.
`sys.proc_tree` (src/lproctree.c) reads that shell's current directory, its
descendants and their listening sockets from the kernel (libproc on macOS,
`/proc` on Linux; no `lsof`). `lua/gitwatch.lua` reads `git status` and
`git diff --numstat HEAD` for each repository once, on libuv's threadpool, and
again when its git directory, common directory or working tree changes (file
events), with a 5 s poll only as a fallback for what the platform's watch
misses. The thread list (`GET /threads?view=active`) is read in the same look
as the terminal list, for the PR field. A branch switch shows within about 10 ms: on a change in the git
directory it reads `HEAD` itself before the `git status` that follows
(`tests/gitwatch.lua` holds it under 100 ms). The process scan runs when the sidebar draws (a pane's output, a
layout change, a git change), at most once a second, so idle panes cost
nothing; closing the sidebar drops every watch. The rows come from one view
model, `lua/bmux/workspaceview.lua`, which also draws a one-line horizontal
tab variant (`tabs`). **Ctrl-B B** shows that line in the title row instead of
the title (`▸1 Checkout ⎇side/x● !1   2 Docs`), so the panes keep every
column; a click on a tab selects its workspace. The two toggle independently.

The studio draws the same rows. In its BMUX workspace, **Ctrl-Alt-S** (or the toolbar's **Sidebar**, or
`bmux:toggle-workspace-sidebar`) docks the column on the left;
`studio/data/core/workspacesidebar.lua` lays out `workspaceview.lines` in cells
of the code font and computes nothing itself, and a click on a line selects
that workspace on the server. With no server layout joined (the project
server off or unreachable) it lists the window's own terminals as one
workspace, "This window", with the same cwd, git and ports fields. **Ctrl-Alt-Shift-S** (or the toolbar's **Tabs**,
or `bmux:toggle-workspace-tabs`) shows the horizontal variant, the same
`workspaceview.tabs` line the cTUI's Ctrl-B B draws, as one row over the panes
(`studio/data/core/workspacetabs.lua`); a click on a tab selects that
workspace. The two share one metadata source, which sleeps only when both are
hidden. `tests/studio_bmux_sidebar.lua` checks that at every width from 0 to 60
cells the studio's lines and tabs are exactly the view model's and fit.

Idle costs nothing: with 100 idle panes and the sidebar open, the cTUI and
`boggart serve` stay under 0.5% of a core, 1% on x86_64 (`tests/bmux_idle_cpu.lua`; measured
0 ms and 10 ms over 8 s).

**Ctrl-B e** opens the [session controls](bmux-session-transfer.md). Export to a
new private file, import a regular checkpoint file as a new inactive saved
session, inspect a saved name or refresh persistence/recovery status. Use e/i/c/r
or Up/Down and Enter; Escape cancels a field, then closes the modal. Closing
the dialog or client leaves server processes running. Imported output remains
inactive when its named session is started explicitly and joined again.

## Agents and Fleet

**Ctrl-B a** opens the server agent launcher: Boggart TUI, resume a Boggart
session, Codex, Claude Code or a custom executable with quoted literal arguments.
Resume lists the sessions of the server's threads (`GET /threads`) by title,
branch and state; Enter opens the picked one in its thread's directory. One
whose turn is running or that another process holds is marked `[in use]` and is
refused, since two drivers would interleave turns in one transcript; the last
entry takes a typed session ID, for a session no thread names.
Other profiles run in the server's working directory. An empty host gets its first
workspace automatically. **Ctrl-B f** opens Fleet, showing the server's common
roster across providers, including workers, foreign processes and Boggart TUIs started by hand in a pane (provider `attached`, BMUX-162; see bmux-manual-agents.md).

A live agent whose directory is in a git repository shows its branch, changed
files, commits ahead/behind and diff size (`⎇ main ● 3 ↑1 +12 -3`), kept current
by the server from file events (`lua/gitwatch.lua`, BMUX-44).

Use Up/Down or j/k to select a row. Pointer clicks select rows and activate the
displayed actions; the wheel changes selection. Available actions follow the
provider's published capabilities:

| Fleet key | Action |
| --- | --- |
| Enter | Focus the agent's existing pane, or reopen its terminal reference |
| `p` | Compose a structured prompt |
| `i` | Interrupt the current turn |
| `a` / `r` | Approve / reject the exact observed request; the change or command it asks to run is drawn under the list |
| `v` | Read the whole request (j/k scroll, `q` back) |
| `x`, then `y` | Stop the process or cancel the selected worker |
| `x`, then `y`, on a stopped row | Remove it from Fleet, with its pane; it does not come back after a restart |
| `X`, then `y` | Remove every stopped agent |
| `e` | Resume a saved agent under its id after a server restart (BMUX-335) |
| `d` | Diff the agent's uncommitted work in its cwd (j/k scroll, `q` back) |
| `c` | Commit everything in the agent's cwd: a message, then `y` (Boggart-Agent trailer) |
| `P` | Push the agent's branch to origin after `y` (never main or the default branch) |
| `o` | Open a pull request from the agent's branch: a title (empty: from its commits), then `y`. It pushes first and is linked to the thread the cwd belongs to, if any |
| `t` | Open the agent team: a pane per live worker beside its Boggart TUI |
| `!` | Select the next agent that needs you (rows marked `!`), wrapping |
| `m` | Mark the row read (unread `•`, failed `x`) |
| `n` | Open the server launcher |
| `R` | Refresh/reconnect Fleet observation |
| `u` | Explicitly retry the exact pending agent command |
| Escape / `q` | Close Fleet |

### Agent teams: workers as splits (BMUX-57)

On a Boggart TUI row, or on any of its workers, **t** opens the team: the
parent's pane is shown (created if needed), and each live worker gets its own
pane split beside it, the first to the right and the rest stacked below it.
Focus goes back to the parent. Pressing **t** again adds only workers that are
not shown yet. A worker runs inside its parent's process and has no terminal of
its own, so its pane is a read-only panel of its roster row: name, state,
activity, model, a pending approval and its error, then the end of its
transcript: its last six lines (task and prompts as `> ...`, its text, and
`[tool] NAME` for each tool call), newest last, updated as the worker works
and kept after it ends.

The team also opens by itself when a swarm spawns: a new live worker whose
Boggart TUI is on screen in the selected surface gets its pane without a key
press, and focus stays in the pane you were in. Each worker is offered once, so
a team pane you closed stays closed. `BOGGART_BMUX_AUTO_TEAM=0` turns this off.

Closing a team pane (Ctrl-B x) cancels its worker, after a `y` confirm: the
pane is the worker's only presentation, so it is the same stop as Fleet `x`.
A worker that has already ended closes like any other tab.

In Fleet (`GET /fleet`) a worker row carries `parent`, its Boggart TUI's Fleet
id, and `parent_id`, that TUI's thread id, the same field a swarm row in the
roster carries, and `tail`, the transcript lines above (at most 8 lines of 256
bytes, display-safe; the TUI sends 6 of 160). `tests/bmux_agent_team.lua`
covers the whole path; `tests/fleetworkers.lua` the tail's shape and bounds.
A Claude Code lead's teammates get panes another way:
[a Claude Code team in panes](bmux-manual-agents.md#a-claude-code-team-in-panes-bmux-57).

### One attention state per agent (BMUX-41)

The server gives every Fleet row one `attention_state` (`lua/fleet.lua`
`attention_state`), in `GET /fleet` and on `/fleet/stream`:

| State | When | Fleet mark |
| --- | --- | --- |
| `needs_you` | its approval or question, its provider's notification, or an undecided inbox item for its thread | `!`, listed first |
| `error` | its process failed (a non-zero exit) | `x` |
| `unread` | a turn ended, a command finished in its pane (OSC 133 D after C), a bell or an OSC 9/777 notification, not seen yet | `•` |
| `running` | a turn is under way | |
| `idle` | nothing to look at | |

`POST /fleet/seen` turns `unread` and `error` into `idle`, as does focusing the
pane for `unread`; a new turn clears `unread` by itself. A finished turn or
command alone sends no OS notification. The older boolean `attention` is still
sent and still drives notifications. Scheduler actors (`source: "swarm"`) are
idle between any two messages, so they never turn `unread`.

### Threads that are stopped on something (BSWARM-45)

A thread that will not move by itself has a row of its own in Fleet
(`source: "thread"`, id `wait:<thread>`), with `wait: {kind, since, reason?}`:

| `wait.kind` | State | Row | Keys |
| --- | --- | --- | --- |
| `interrupted` | `interrupted` | `interrupted (crash) 5m` | `e` Resume: `POST /threads/:id/resume` |
| `approval` | `waiting_for_approval` | `waits on approval 2m` | `a` Approve, `r` Reject: the inbox's allow and deny |
| `question` | `waiting_for_answer` | `waits on question 1h` | answer it in the threads view |
| `ci`, `review`, `timer`, `external` | `waiting` | `waits on ci 3h` | |

The first three also need you. The rows are read from the threads, the inbox,
the open questions and the waitpoints on each refresh; nothing is stored for
them, so after a restart they say what the store says. One thread has one row:
an approval before a question before a waitpoint before the interruption. The
threads view and Studio show the same text (`bmux.threadview` `wait_text`), and
offer Resume (`E` in the threads view) on an interrupted thread.

### Needs you: rings, jump and OS notifications (BMUX-42)

An agent needs you when its provider reports a finished turn or an approval
ask, or when its pane rings the bell or sends an OSC 9/777 notification. Fleet
marks the row `!` and shows the notification text under the list. `!` in Fleet
selects the next such row; **Ctrl-B A** goes straight to it and shows its pane.
The server (`lua/bmux/attention.lua`) counts an agent as read once its view is
the focused pane of the selected surface while a client is attached whose window
may be in front, and it never flags or notifies for the pane already in front of
you. Studio reports its window's focus, and the cTUI reports its terminal's
(mode 1004; under tmux this needs `focus-events on`), so an agent in the focused
pane of a window behind others does notify, and bringing the window forward
marks it read. A client or terminal that never reports focus counts as in front
while attached.

The server also sends an OS notification on each needs-you edge
(`lua/notifier.lua`): "<agent> needs you" with the reason. One per agent per 30
seconds at most, none for the focused pane. It uses `osascript` on macOS and
`notify-send` where that is on `PATH`; `BOGGART_NOTIFY=off` turns it off (ctest
sets this for every test). Studio's approval announcement uses the same sink.

An approval or a question parked in the inbox by a thread or a serve job is
announced later, once: after ten seconds with no answer (BBONE-147), so an ask
somebody is already answering interrupts nobody. Several that come due together
are one notice. It goes to the same OS sink, and to every client of `GET
/events` as `inbox:waiting {title, body, count, open: "inbox", link, id?,
thread_id?}`: a web page subscribes with `?topics=inbox:*` and shows it with the
browser's own `Notification`. It opens the inbox and nothing else; no notice
carries a decision or a way to make one. A browser whose page is closed can be
told too, once it subscribes: [web-push.md](web-push.md).

**The link.** A notice about one ask carries `bmux://inbox/<id>`, as the last
line of the OS notification and as `link` in the event; one about several
carries `bmux://inbox`. It opens the item and never answers it:

- `boggart bmux bmux://inbox/<id> --socket PATH` opens the inbox with that ask
  selected, or the thread that asks when the id is a question's. If the ask is
  gone it says so and selects nothing, so the next key cannot answer another.
- Boggart Studio's app registers the `bmux` scheme on macOS, so a click on the
  link anywhere opens its Inbox tab on the ask. Elsewhere, have the desktop run
  `boggart-studio <link>` for the scheme. Studio has to be joined to the server
  that holds the ask.

**A click on the notice.** On Linux, clicking it opens the link when the desktop
has an application for `bmux` links (`xdg-mime query default
x-scheme-handler/bmux` names one) and its `notify-send` has `--action`;
otherwise the link is in the text. On macOS a click cannot open it: `osascript`
has no way to say what a click does, and macOS lets only a bundled app act on
its own notifications, so there the link stays in the text.

An id is letters, digits and `. : _ -`, at most 128 of them. A link with
anything else in it, a query or a further path included, is refused.

A client that knows the person has seen an agent somewhere the server cannot
observe marks it read with `POST /fleet/seen` (`{"agent_ids": [...]}`, or
`{"all": true}` for mark-all-read; `FleetClient:mark_seen`). It answers the ids
that were unread; the same reported event cannot raise them again.

In Studio, any terminal pane that rings the bell or posts an OSC 9/777
notification while it is not the active view of a focused window gets a ring
round its edge and a bar on its tab, and lands unread in the notification panel
(`attention:notifications`, Cmd-Shift-I): newest first, click a row to go to
its pane, click its dot (or Space) to toggle read/unread.
`attention:jump-to-unread` (Cmd-Shift-U) focuses the newest unread pane and
`attention:mark-all-read` clears them all; looking at a pane marks it read
(`studio/data/core/attention.lua` over `lua/terminal/attention.lua`). This is
Studio-local state for plain panes. For a joined server's agent view the
server's state above is the truth: once it no longer asks for you, because
somebody read it in another client, the ring goes out here too. When the
pane read is a joined server's agent view (by looking, jumping, the panel's
toggle or mark-all-read), Studio also sends `POST /fleet/seen` for that agent,
so the cTUI and other clients stop flagging it.

Worker Focus reveals its owning TUI. Ordinary foreign executables expose process
observations and Stop; Bmux does not infer prompt/approval semantics from text.
An agent layout reference attaches to its published native terminal, initially
read-only. Focus does not create another execution owner.

The prompt editor uses the shared grapheme composer: arrows/backspace/delete
operate on complete emoji/combining sequences. Enter sends, Ctrl-J inserts a
newline, and Escape cancels. Drafts are bounded to 16,384 bytes. Local completion
is disabled for these server-directed fields. The editor captures the observed
runtime, conversation and input revision; stale or conflicting input cannot
overwrite a human draft. Modal keys, mouse and paste are consumed before PTY
input. On narrow displays, rows/actions clip or wrap while keyboard actions
remain available.

Known refusals retain the editor text. An ambiguous acknowledgement blocks
another agent mutation. Escape closes the editor; **u** in Fleet or the launcher
explicitly retries the original bytes. Refresh and reconnect never replay it.
If launch succeeds but layout placement fails, use Fleet Focus to find the
retained runtime. **Ctrl-B u** outside Fleet still retries terminal input/control.

Closing the tab reference or detaching leaves server agents alive. Hidden views
release their readers and input leases; reopening starts read-only on the same
process/session. Studio and terminal Bmux can observe and control the same agent
through this shared server. See [Studio agents](bmux-studio-agents.md) and
[verification](benchmarks/2026-10-16-ctui-fleet-verification.md).

## Keybindings (BMUX-53)

`BOGGART_HOME/bmux/keys.json` rebinds Ctrl-B keys to action names (the names
the palette shows in parentheses): `{"g": "threads", "?": "none"}`. An action
moves to its new key (the old key stops running it); `"none"` unbinds a key.
An unknown action, a key that is not one printable character, or `:` (the
palette is always reachable) is refused with a message naming it, and that
entry keeps its default. A file that does not parse keeps the bindings in use.
Opening the palette re-reads a changed file, and the palette's "Reload config"
re-reads it on demand: no restart.

The `bmux` table of the keybindings overlay file
(`~/.boggart/lua/keybindings.lua`, docs/keybindings.md) uses the same names and
rules and is applied on top of keys.json; it is reloaded the same way.

## Threads

**Ctrl-B T** opens Threads, the home for the thread loop: each thread is a
worktree on its own branch, served by `boggart serve` through the
[/threads API](serve-threads-api.md). The left column lists the active
threads, pinned first, then by activity. Each row shows a state mark (`*`
running, `.` draft), the title and badges: the turn (`queued`/`running`), a
commit/push/PR in flight, `!N` pending approvals, `+A -R` the branch's diff
against its base, `*` uncommitted changes and `#N` its newest pull request.
The second line is the branch and state. The right pane shows the selected
thread's live turn (prompts, streamed text, tool calls, approvals, git
results) or its diff panel (file list with A/M/D status, untracked files
included, then every hunk). The diff panel has four modes, `m` cycles them
and the pane's tab names the one shown: `branch` (the worktree against the
thread's base: committed and uncommitted work), `uncommitted` (the worktree
against HEAD), `turn` (one turn's change between its checkpoints, exactly
what that turn did; the newest turn unless one was opened from the turn
list) and `commits` (one of the thread's own commits against its parent,
newest first). In `turn` and `commits` mode `<` and `>` step to the
earlier or later turn or commit. A thread this client has seen no turn of (after
a restart of serve or bmux, whose live feed starts empty) shows its stored
transcript from `GET /threads/:id/history` (the last 200 messages, newest
last) and the last turn's state from `recent_turns`; live events follow below
it. An approval bar appears above the actions while the thread has a parked
ask.

Child threads (sub-agents a thread's turn spawned, BMUX-206) are listed right
under their parent, marked `└` and named `<child name>: <title>`; a child
whose parent is not in the list stays at the top level. In the inbox a
child's ask reads `child <name> of <parent thread>`, and Enter opens the
child. A `qN` badge counts follow-ups queued for the thread's next turns.

| Threads key | Action |
| --- | --- |
| Up/Down or `j`/`k` | Select a thread (the sidebar) |
| Enter | Show the selected thread's turn pane (narrow windows: open the pane) |
| `n` | New thread: title, repository (absolute path), then the base (blank: HEAD) with any of `branch=NAME`, `model=ID` and `provider=NAME` after it on the same line, e.g. `main model=claude-opus-4-5`; what is left out is the server's choice |
| `/` | Filter the thread list: title, branch, `#PR`, message text; `"a phrase"` matches exactly; blank clears. The server answers (`GET /threads?q=`), so `boggart thread list --q` lists the same threads |
| `p` | Prompt the thread; its asks park for you to answer. Up in the empty composer recalls the previous prompt; a paste over 32 KiB becomes an attachment (shown as a chip in the title) instead of inline text; `@thread:<id>` and `#42` in the text are references (docs/serve-threads-api.md) |
| `a` / `r` | Approve / deny the oldest parked ask |
| `m` | Set the thread's permission mode (`auto`, `edits`, `smart`, `manual`, `chat`, `plan`, `process`); the sidebar shows it, in parentheses when it is the serve's |
| `L` | Plan: a read-only turn that ends in a plan (the row shows `plan`) |
| `y` / `N` | Accept the proposed plan (back to the earlier mode; a turn carries it out) / reject it |
| `?` | Answer the agent's open question: a letter picks an option, words answer in your own words |
| `I` | Open the approval inbox: every pending ask across threads, serve jobs and Fleet agents |
| `A` | Open the tool rules: the saved Allow/Ask/Block table |
| `T` | Start a thread from a tracker ticket: pick one of the open tickets (`/` filters by title), give the repository, and the thread opens on `<key>-<slug>` with the ticket as its seed (Enter opens it, `s` opens it and sends the ticket as the first turn). The row shows the key |
| `i` | Cancel the thread's queued or running turn |
| `p` during a turn | A follow-up (BMUX-196): the composer opens in `queue` mode (held for the next turn); Tab switches to `steer` (folded into the running turn's next request) and back |
| `Q` | The thread's queued follow-ups, oldest first: `S` sends the selected one now (steered into the running turn, or the next turn when none runs), `e` edits its text in place (`PATCH /threads/:id/queue/:qid`), `x` removes it, `q` back |
| `s` | The thread's terminal: focus the pane showing it, show it in a split, or open a new server terminal in the thread's worktree (the row shows `>_` while it has one). Threads closes so the pane is in view |
| Tab / `d` | Cycle turn, diff and turns; `d` reloads the diff |
| `t` | Turns: the thread's per-turn checkpoints, newest selected |
| PageUp/PageDown or `K`/`J` | Scroll the pane |
| `[` / `]` | Diff: previous / next file |
| `m` | Diff: next mode (branch, uncommitted, turn, commits) |
| `<` / `>` (or `,` / `.`) | Diff, turn and commits modes: the earlier / later turn or commit |
| `/` | Diff: find text, jump to the next match (wraps) and name its file and hunk; `/` Enter finds the next |
| Ctrl-E / Ctrl-Y, `{` / `}` | Diff: move the cursor (the panel's top line, shown reversed) a line, or to the previous / next hunk |
| `C` | Diff (branch mode): a pending review comment on the cursor's line (`path:line`, `(old)` for a removed line) |
| `S` | Diff: send every pending comment to the agent as one turn |
| `D` | Diff (branch mode): discard the cursor's hunk, or on a file header the whole file, back to the base, `y` to confirm (a `pre-reject` ref keeps it) |
| `[` / `]` | Turns: select an earlier / later turn |
| Enter / `d` | Turns: open the selected turn's diff (turn mode) |
| `R` | Turns: revert files and conversation to the selected turn, `y` to confirm; unpushed commits or edits no turn made ask you to type `yes`, a conversation compacted or rewritten since asks you to type `files` (files only). The revert runs on the server; the status line says when it is done |
| `b` | A multi-repo thread (BMUX-221): step through its repositories, then back to all. A picked repository scopes the diff panel (`[diff:branch @lib]`) and `c`, `P`, `o`; with all, the diff is the first repository's and commit, push and PR act on every repository, the result line naming each (`app, lib FAILED`) with the server's warning when one failed |
| `c` | Commit everything: message, then `y` to confirm |
| `P` | Push the branch to origin, `y` to confirm (never the default branch) |
| `o` | Push and open a pull request with `gh` (blank title: first commit subject), `y` to confirm |
| `x` | Remove the thread (worktree removed, branch kept); a dirty worktree asks you to type `yes` |
| `X` | Clean up the thread if it has landed (worktree and branch removed, refs kept at `refs/boggart/archive/<id>`), `y` to confirm; an unlanded thread is refused; the thread the server is bound to (the one its last turn ran in) takes a typed `yes` too |
| `G` | GC: clean up every landed thread and old job worktree, `y` to confirm |
| `R` | Outside the turn list: reconnect the thread feed and refetch the list |
| `v` | Turn pane: cycle the tool calls shown, show all / hide successful (a bash call that exited non-zero is not a success; running calls stay) / hide tool calls (BMUX-223) |
| `[` / `]` | Turn pane: select the previous / next tool call |
| `e` | Turn pane: expand or collapse the selected tool call: its input, its exit code and the output it streamed while it ran (`tool:output` events; the last 200 lines), else the result |
| Escape / `q` | Close Threads (narrow: back to the list first) |

The confirmation is the person's yes: commit, push and PR go out with
`confirm: true`, and perm still decides (a deny is shown, never retried).
The pull request runs `gh` on the server host, through `proc` with a timeout,
as an argv; its URL is stored on the thread and shown in the row. Nothing is
polled: the client follows `GET /threads/events` and refetches the list when
a thread event arrives. Views are built by `bmux.threadview`, a pure view
model meant to be shared with Studio.

**The inbox** (`I`, BMUX-164) lists every pending approval the server holds
(`GET /approvals`, see [approvals.md](approvals.md)), oldest first: serve
turns, plain serve jobs, Fleet agents, and asks parked before a serve restart
(marked "parked before a restart"). The selected row shows its hunk.

| Inbox key | Action |
| --- | --- |
| Up/Down or `j`/`k` | Select an ask |
| `a` | Approve it |
| `r` | Deny it |
| `A` `A` | Approve it and stop asking for that tool: in the thread (or, for an ask from no thread, the serve process) unless Tab between the presses picks the project or everywhere |
| `B` `B` | Deny it and block that tool, with the same choice of where |
| Enter | Jump to the ask's thread |
| `R` | Refetch the inbox |
| Escape / `q` | Back to Threads |

**The tool rules** (`A` in Threads) are the saved per-tool table
([policy.md](policy.md), "The persisted per-tool table"), one row an entry with
its verdict, provider, tool and scope. It edits the table through
`GET`/`POST /permissions/tools`.

| Rules key | Action |
| --- | --- |
| Up/Down or `j`/`k` | Select an entry |
| `a` | Allow (asks for a `y` first) |
| `s` / `b` | Ask / block |
| `x` | Clear the entry; the tool follows the mode again |
| `n` | New entry: `allow\|ask\|block [provider/]tool [in project]` |
| `R` | Refetch |
| Escape / `q` | Back to Threads |

## Ownership and limits

The C termctl canvas owns raw terminal mode, input decoding, cluster storage and
cell diffs. `bmux.canvas` uses the shared structural tree and validated snapshot
projection. `bmux.tui` routes commands and bounded pending input. The shared
`terminal.remote` module owns attachment leases, queueing, native semantic input
and exact uncertainty retry; Studio supplies its image adapter to that module.
`bmux.tuifleet` supplies modal Fleet presentation through `bmux.fleetclient` and
mounts remote records in the common registry through `bmux.fleetsource`.
Extensions add their own rows to the Fleet pane with `tuifleet.add_section`
(see [extending.md](extending.md), core hooks).
`bmux.agentviews` shares existing-runtime pane lookup with Studio. Fleet painting
skips the obscured terminal frame and preserves the grapheme under the caret.

### The trace (BBONE-181)

The tool calls the server has recorded, as a tree of what called what, over
`GET /trace` ([invocation.md](invocation.md#reading-it-the-trace-bbone-181)).
`Y` opens it on the selected row's calls: in Threads the thread's, in the inbox
those of the thread (or session) that asks, in Fleet the agent's, in Runs those
of the run's task. Ctrl-B `Y` opens it on every call. Escape or `q` goes back to
where it was opened from.

| Trace key | Action |
| --- | --- |
| Up/Down or `j`/`k` | Select a call; its status, time, name, error and caller are on the row |
| Enter | The call's arguments and result, credentials redacted; `q` back |
| `f` | Only failed calls, and back |
| `/`, `c` | Only calls of one tool, by one caller |
| `u` | No filters |
| `o`, `R` | Older calls, the newest again |

### Saved tools (BBONE-180)

The tools agents wrote and kept, over `GET /tools/saved`
([workflow-ui.md](workflow-ui.md#private-and-shared-tools-publish-and-removal)).
Private ones (session, project, global) are listed first, shared ones below.
Enter shows a tool's revisions, newest first, and what the selected one changed
from the one before it.

| Saved tools key | Action |
| --- | --- |
| Up/Down or `j`/`k` | Select a tool, or a revision |
| Enter | The tool's revisions and diff; `q` back |
| Space / PageUp | Scroll the diff |
| `P` | Ask to publish a private tool. Type the arguments for one test run as JSON, or `none` to rely on its recorded calls |
| `I` | Open the approval inbox, on this tool's ask when one waits |
| `R` | Refetch |

`P` writes nothing. The source waits in the approval inbox as a diff against
what is shared now, and an allow there publishes it. The pane says whether it
waits, was published or was not, and why.

Observation is stream driven; there is no idle screen/layout polling timer.
SIGWINCH wakes libuv, and incomplete Escape input has a one-shot 30 ms ambiguity
timeout. Draws are paced by `terminal.pacer` (BMUX-28): at most `fps` (default
120) a second, the first change after a quiet frame drawn at once and a burst
collapsed into one trailing draw, so a flooded pane cannot starve input. Input is
drained before every draw. Input waits for outstanding layout commands, then resolves against the
confirmed tree. Conflict/disconnection clears queued input rather than replaying
it against a changed layout.

At most 32 visible active terminal views attach per client. Hidden views detach;
visiting them again creates a fresh reader without restarting the process.
Each reader retains up to 256 history rows subject to the existing host budget.
If a history request exceeds that budget, the pane retries read-only attachment
once with zero history. The screen must still fit the host's frame limit. This
observation fallback never replays a terminal input or agent command.
Clusters retain the native 65-scalar limit and authoritative cell width; terminal
font and width-policy support still determines how an external terminal paints
those bytes. Pane cells keep bold, faint, italic, underline, inverse and
strikethrough. RGB colors go out as 24-bit SGR when the host terminal advertises
truecolor (`COLORTERM=truecolor` or `24bit`) and as the nearest of termctl's
256-color palette otherwise (`tc.truecolor(on)` overrides the detection).
SDL shaping and color glyph rendering remain Studio features.

What a cTUI pane cannot show: the terminal core keeps overline, blink, the
underline styles (double, curly, dotted, dashed) and an underline colour, but
termctl's cell has only bold, faint, underline, inverse, italic and strike
(`src/termctl.h`). Overline and blink are dropped, every underline style is
drawn as a plain underline, and the underline colour is ignored. Hidden text
(SGR 8) is drawn as blanks. Inline images (kitty graphics, sixel, iTerm2) are
not drawn in the cTUI: the canvas has no image path. The attachment stream
carries them, and Studio terminal panes, local or attached, draw them
([terminal-core.md](terminal-core.md#inline-images-bmux-330)).

Agent references without a published terminal show an unavailable notice.
[Server restart restore](bmux-journal.md) now reconstructs saved sessions with
fresh native owners. Sessions supplies file import/export, inspection and
[explicit archive recovery](bmux-recovery.md) through **Ctrl-B e v**. Richer
foreign-provider adapters remain follow-ups. Studio local agents retain their owners.
