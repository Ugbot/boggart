# Agents started in a BMUX shell

Open **BMUX** and type a detected agent command normally:

```sh
codex
claude
opencode
gemini
boggart --tui
```

Studio creates temporary wrappers for providers found on its startup PATH and
for its sibling Boggart CLI. They register the command in Fleet using the native
wrapper below. Only BMUX child shells receive this PATH; user startup files and
other terminals are unchanged. Aliases/functions or shell startup files that
replace PATH can override this discovery. Absolute provider paths and custom
commands can use the explicit wrapper:

```sh
boggart ctl run --provider codex -- codex
boggart ctl run --provider claude -- claude
boggart ctl run --provider boggart -- boggart --tui
boggart ctl run --provider custom --name 'My agent' -- /path/to/agent argument
```

The command keeps terminal input/output and receives literal arguments after
`--`. It appears in the existing **Fleet** with a **Focus pane** button. Process
liveness is reported separately from unknown agent activity. Exit status and
termination signals come from the wrapper's actual child process. Ctrl-C reaches
the foreground terminal group once; the wrapper remains to report the outcome.
Use **New agent → Boggart TUI** for the existing semantic prompt, interrupt,
approval and worker controls; a manually wrapped TUI currently reports process
lifecycle only.

Detected `claude` commands and **New agent → Claude Code** also receive a private,
session-local plugin. Fleet shows reported working, idle, approval and question
states, with `!` when attention is needed. **Focus pane** acknowledges attention
and takes you to the provider's own controls. These observations do not grant
Fleet approval, prompt or interrupt capabilities. Codex events are observed
too, but Boggart does not install them: point Codex's hooks (SessionStart,
UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse, Stop) at
`boggart ctl notify --provider codex`, or set its legacy
`notify = ["boggart", "ctl", "notify", "--provider", "codex"]`, which reports
only finished turns (the JSON arrives as the last argument). Both map onto the
same states as Claude's hooks, and a Codex end of turn checkpoints a thread
terminal like Claude's Stop. Other foreign providers keep process-only status
until their adapters are implemented. Explicit `ctl run` does not automatically
add a provider plugin.

Fleet actions also work from the keyboard: select an agent with Up/Down or j/k,
Tab/Shift-Tab to a supported action, then Enter/Space to activate. Escape returns
to the roster. See [keyboard controls](bmux-agent-channel.md#keyboard-controls-in-fleet).

Help/version and listed first-argument maintenance commands bypass registration.
The Codex/Claude exclusions were checked against installed `codex-cli 0.162.1`
and `Claude Code 2.1.294` help output. This is a small command profile, not a
full parser for each provider's changing option grammar. Nested agent commands
retain discovery. Explicit wrapping resolves past the private wrapper directory,
including directory aliases and absolute wrapper paths, to keep one execution
owner. New agent uses the real discovered executable even when Studio inherited
a wrapper PATH from another BMUX session.

Set `BOGGART_AGENT_HOOKS=0` when starting Studio to disable automatic wrappers,
or prefix a command with it to skip registration for that launch. Automatic
wrappers use `ctl run --best-effort`: failed/unavailable registration warns and
executes the requested command without Fleet tracking. An actual child exit of
125 is preserved and never causes a second execution. Explicit `ctl run` without
that option requires registration and returns 125 when it cannot register.

```sh
boggart ctl health
boggart ctl agents --offset 0 --limit 64
```

These commands return JSON. Agent listing is scoped to the current shell's pane.
`--socket PATH` before the verb selects a socket explicitly. `ctl` (except
`ctl hooks`) enters native C before loading Lua, opening the model/session store or reading the Lua overlay.

## Registration and lifetime

Studio starts a private HTTP-over-Unix-socket registrar on the existing libuv
loop. BMUX shells receive `BOGGART_SOCKET`, `BOGGART_PANE_ID` and
`BOGGART_PANE_TOKEN`. The socket lives in a fresh private directory beneath the
data directory, with a private `/tmp` fallback for paths too long for Unix
sockets. The socket is mode 0600; the parent directory must be owned by the
current user and inaccessible to group/other users. Accepted peers must have the
same effective UID. Browser Origin headers are refused. Pane and lease secrets
are compared in C and never returned in roster listings.

Registration returns a fresh agent ID, process lease and separate event token.
Only the event identity/token are forwarded to the provider; the wrapper retains
the process lease. The wrapper heartbeats each
second; more than four seconds without a heartbeat changes the registration to
**unreachable**, with process outcome unknown. A paused wrapper can recover its
live lease. Heartbeats preserve the last provider phase; expiry clears that phase
to unknown until another event arrives. Finish invalidates both capabilities;
old heartbeats and hook events cannot revive it.
Closing the pane revokes all its registrations and removes their controls.
Unconfirmed process outcomes remain unknown after retirement and can be evicted
as history under Fleet's bound. A supplied PID is metadata and grants no Stop
capability.

Temporary wrapper files are mode 0700 in a private `bin` directory. Their paths
are shell-quoted and `"$@"` preserves argument boundaries. Installed files are
removed on Studio shutdown only while their filesystem identities match;
replacement or unrelated files are preserved. Starting nested Studio strips its
inherited wrapper directory during discovery. `BOGGART_AGENT_BIN` lets the
native explicit launcher avoid resolving its root command through the wrappers;
child commands keep the injected PATH.

The native transport refuses an existing socket/file/symlink and only removes
the same socket inode it created. Native ownership survives pending callbacks;
CLI, Studio and worker interpreters close transport handles before luv destroys
their loops. `serve.listen{socket=path, body_limit=bytes, handler=fn}` also serves
the existing Lua control route table through `control.start{socket=path}`.
Studio's narrow registrar only exposes health and manual-agent routes.

The Claude plugin adds command hooks through `--plugin-dir`; it never rewrites
user/project settings or bypasses provider trust/policy. Its JSON and private
directories are removed with the wrapper set. `boggart ctl notify --provider
claude` accepts at most 256KiB of JSON on stdin and forwards only bounded event,
session, agent, tool and notification metadata. Prompts, tool input/output,
messages and transcript paths are discarded. It emits no stdout/decision JSON
and exits zero on reporting failures. The private event capability is scoped to
one Fleet record and pane; it cannot heartbeat, finish or approve the process.
Older reports, retired sessions and subagent reports for a bound root are
rejected. A reported SessionEnd is not proof of process exit; native PTY/wrapper
outcomes take precedence. Hooks may be absent, delayed or disabled by policy.

`terminal.open{env={'KEY=value', ...}}` supplies bounded literal environment
overrides: at most 64 unique entries/64KiB, dense indexes and valid variable
names. The native terminal controls TERM/COLORTERM and its inherited private
agent-channel descriptor. No shell startup files are changed.

## Agents started without the wrapper (BMUX-337)

A provider CLI that bypasses the wrapper still appears in Fleet when it runs in
a **server** pane (`boggart serve`). This covers an absolute path, an alias, or
a shell that reset PATH. The pane host's half-second sweep reads a pane's
foreground job from the kernel (`terminal:foreground_process()`: the process
group leader's pid and first arguments, via `KERN_PROCARGS2` on macOS and
`/proc/<pid>/cmdline` on Linux). It lists `claude`, `codex`, `gemini` or
`opencode` it finds there, including one run by `node`/`python`, as a row
marked `discovered`.

Only panes that need it are read: a new pane, one whose PTY produced output
since the last sweep and for two seconds after, and one with a discovered row.
A new foreground job comes with I/O (the typed command's echo, the CLI's own
output), and an idle pane costs nothing, so a server with 100 idle panes sits
at 0% CPU (`tests/bmux_idle_cpu.lua`). A CLI that starts in a pane silent for
two seconds and never prints is not found until the pane has output.

A discovered row is an observation: pid, cwd and the pane's terminal (clients
focus by terminal), with no stop, prompt or approval capability and no event
token. When the job leaves the foreground the row ends `exited`, exit status
unknown, and it also ends when its pane closes. A pane whose wrapper already
registered an agent, and a terminal that a Fleet launch owns, are skipped, so
nothing is listed twice. Studio's local panes are swept the same way, once a
second: a provider CLI that reached one without the wrapper becomes a Fleet
row whose Focus brings that pane forward. A pane a Studio Fleet launch made is
that agent's own row and is not swept. A discovered row is still observation
only: no provider events, prompt, approve or stop.
`tests/bmux_fleet_discover.lua` covers the server sweep and
`tests/studio_manual_agents.lua` the Studio one.

## Verification and remaining work

`tests/control_unix.lua` exercises real requests, native health, permissions,
Host/Origin/body limits, collisions/replacements, pending-write GC, process exit
and worker shutdown. `tests/manualfleet.lua` checks cross-pane/lease rejection,
expiry/recovery, terminal outcomes and bounded retirement.
`tests/terminal_environment.lua` checks literal overrides and validation.
`tests/studio_manual_agents.lua` uses the actual application loop and PTYs to
exercise typed commands, a data home unusable by Lua/store startup, literal
Unicode arguments/stdin, native paginated listing, visible Fleet focus, exit 7,
launch failure, Ctrl-C, killed wrappers and pane retirement.

The original 16 focused control/worker/PTY/Fleet tests pass in normal (8.35s) and
ASan/UBSan (11.93s) builds. The final listing extension passes the Studio test
again in both builds. A real SDL/Metal run also passes the workflow.

![A foreign command typed into a BMUX shell appears in Fleet](images/bmux-fleet-manual.png)

The [latency ledger](benchmarks/2026-10-15-control-unix.json) keeps narrow and
full control routes separate: registrar median 10.125µs/p99 16.75µs versus full
policy-scoped health median 574.542µs/p99 2952.084µs. These measure 1,000 warmed
same-process libuv connection/response round trips, excluding process startup
and Studio frame scheduling. The full control route still misses the provisional
100µs target; BMUX-36/11 remain open.

Where the full route's time goes (2026-12-22, `tests/bench_control_unix.lua`,
which now also reports process CPU and evidence records per request): every
control route runs as an invocation, and each `/health` writes three durable
evidence records (invocation start, admission, terminal), each its own
committed SQLite transaction. Profiling `evidence.begin` + `evidence.finish`
alone gave about 400µs CPU per pair, of which the two COMMITs were about 150µs
and secret redaction (13 passes) about 70µs; the registrar route, which writes
no evidence, costs about 16µs CPU. Trimming queries and redaction passes cannot
reach 100µs while three commits stay on the path. Meeting the target needs a
decision on how read-only control routes are recorded (for example one record
written after a pure read, or none for liveness probes), which is a change to
the evidence contract rather than to the socket. BMUX-39 still needs the broader hot verbs
and shell completion. Additional provider hooks and approving foreign agents
from Fleet (BMUX-334) remain roadmap work; server-owned persistent terminals are built
([bmux-server-terminals.md](bmux-server-terminals.md)).
Commands reached through the installed wrappers or explicit wrapping register
through this manual-shell path. Arbitrary unknown programs, external absolute
paths and existing background/daemon agents are not automatically discovered.

`tests/agenthooks.lua` covers provider discovery, private script creation,
literal Unicode/quotes/spaces, utility/opt-out bypass, collisions, nested PATH,
replacement-safe cleanup and unavailable-socket fallback. The actual application
loop in `tests/studio_agent_hooks.lua` exercises all four foreign fixture CLIs,
real Boggart TUI start/quit, bare/aliased/absolute/explicit command resolution,
nested agents, New agent deduplication, rejected-pane fallback, real exit 125,
per-launch/whole-Studio opt-out and cleanup. No model service is called.
See the [automatic-wrapper verification ledger](benchmarks/2026-10-15-agent-hooks-verification.md)
for exact normal/sanitizer outcomes and the loaded-host timing failures.

`tests/providerevents.lua` and `tests/provider_notify.lua` exercise event
authentication, metadata projection, ordering, heartbeat preservation, expiry
and native outcomes. `tests/studio_provider_events.lua` runs the actual generated
plugin commands in ordinary and managed launches through the application loop.
The opt-in `tests/provider_claude_loader.lua` checks the installed provider's real
plugin loader using an isolated home and `--init-only`, without a model turn.
See [provider event verification](benchmarks/2026-10-15-provider-events-verification.md)
for exact commands, outcomes, official sources and remaining adapter work.

## In a server pane (BMUX-179)

A terminal owned by `boggart serve` (bmux panes, `POST /terminals`, a thread's
terminal) gets the same pane context as a Studio pane: `BOGGART_SOCKET` (a
private `0600` socket in a `0700` directory under `$BOGGART_HOME`, or `/tmp`
when that path is too long), `BOGGART_PANE_ID` and `BOGGART_PANE_TOKEN`. So
`boggart ctl agents` and `boggart ctl run ...` work inside it, and the wrapped
agent shows in the server's Fleet. The pane also gets the serve's own address
(`BOGGART_SERVE_SOCKET` for a socket serve, `BOGGART_SERVE_URL` for TCP; the
token stays in `$BOGGART_HOME/serve/<port>.token`, which `boggart thread`
already reads), so `boggart thread ...` in the pane talks to the serve that
owns it. An agent started through `boggart ctl run` (or a persistent wrapper)
does not get that address, nor any `BOGGART_SERVE_TOKEN` or
`BOGGART_SERVE_TOKEN_FILE` of the shell's: over that API it could answer the
approvals parked for a person. `boggart ctl`'s terminal, layout and browser
verbs and `boggart thread` therefore need the serve named (`--socket`) inside
such an agent; to hand it over on purpose, set it in the command:
`boggart ctl run --provider claude -- env
BOGGART_SERVE_SOCKET="$BOGGART_SERVE_SOCKET" claude`. This keeps the API out of
an agent's reach by default; it is not a sandbox, since any process of the same
user can open the socket. An outer pane's `BOGGART_AGENT_ID`/`BOGGART_AGENT_EVENT_TOKEN` are
cleared. The pane's own terminal id is `BOGGART_TERMINAL_ID`, the default
target of the terminal verbs below; a Studio pane clears it.

A client cannot set these names: a `POST /terminals` whose `env` names one of
them is `400`. The token is in the child's environment only, never in a route
response, an event or a log. Closing the terminal, or its shell exiting,
retires the pane: its token is refused (`403`) and its wrapped agents are
retired as in Studio. A server pane has no local view to raise, so its agents
carry no Fleet focus action; clients focus the terminal by id. Automatic
provider wrappers (the PATH shims) are a Studio feature and are not installed
in server panes; use `boggart ctl run` explicitly, or install a persistent set
once with `boggart ctl hooks setup` (below).

## A Claude Code team in panes (BMUX-57)

Claude Code can work as a team: a lead starts teammates, each a Claude Code of
its own, and gives each a pane when it runs inside tmux. In a server pane it
gets bmux panes instead:

```sh
boggart ctl run --teams --provider claude -- claude       # in a server pane
boggart ctl launch --split right --teams --provider claude -- claude   # from anywhere
```

The first teammate opens to the right of the lead with 70% of the width, and
the next ones below it at equal heights. The focus stays where you are. Each
teammate is listed in Fleet under its lead, with its exit status and a **Stop**.
A teammate that ends well closes its pane; one that fails leaves it open so you
can read why. When the lead quits, it closes its team's panes.

Without `--teams` nothing changes, and Claude Code runs teammates inside its
own screen or not at all. Teams are an experimental feature of Claude Code:
`--teams` turns it on for that one process
(`CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1`). Every teammate is a full session
that spends as one.

How it works: `--teams` puts a `tmux` first on the lead's PATH, with `TMUX` and
`TMUX_PANE` set. It is `boggart ctl tmux`, and the server answers it over the
pane's private socket (`lua/bmux/teampanes.lua`) for the commands a team uses:
`split-window`, `respawn-pane`, `kill-pane`, `list-panes`, `select-pane -T`,
`select-layout`, `resize-pane`, `display-message`, `show-options` and
`set-option`. A command about anything else, such as `tmux new-session -d -s
app` or `tmux send-keys -t app`, runs the tmux you have installed.

What a lead may do through it:

- It names only its own pane and those its team opened, at most 16 at a time.
  It cannot close or replace its own. A teammate has no team of its own.
- It cannot type into a pane. The questions on its own screen and on a
  teammate's are for you.
- The programs it opens run as you, outside of any sandbox, as they do with
  tmux. So a lead in a sandbox gets no team, and a sandboxed command of an
  unsandboxed lead is refused.
- A teammate is not given the serve's address, and nor is a lead started with
  `ctl run`: with it they could answer approvals meant for you. An agent the
  lead starts itself does not lead the team either.

A Studio pane that no server owns has no layout to open panes in: `--teams`
says so there and starts the program without them.
`tests/bmux_team_panes.lua` sends the commands Claude Code 2.1.358 sends, over
a real serve. That version was also run as the lead of two teammates, with a
stand-in for the model.

## A Boggart TUI started by hand (BMUX-162)

A `boggart --tui` that Fleet launched has its own agent channel. One a person
starts in a pane (a server pane or a Studio pane) has none, so it joins
through the pane socket instead (`lua/tui/fleetattach.lua`,
`lua/manualfleet.lua`): it registers as provider `attached` (source
`attached`, with the pane's terminal id and its pid) and then syncs every
0.3 s, sending its agent-control frames (state, approval request, command
results) and taking the server's (bind, prompt, interrupt, approve) in the
reply. These are the frames a launched TUI exchanges over its channel, so a
Fleet prompt, interrupt or approval passes the same checks in the TUI's
bridge: the input revision, an empty draft, no open dialog, the approval id.
The server cannot stop the process, which it does not own.

The row leaves the roster, with no history kept, when the TUI quits (it says
goodbye), when its process is gone (checked every 0.5 s, so within a second),
when its pane closes, or after 10 s without a sync. `boggart config set
bmux.join off` (or `BOGGART_BMUX_JOIN=0` in its environment) keeps a TUI out
of Fleet. Routes on the pane socket, all with `pane` and `pane_token`:
`/bmux/agents/attach {name, cwd?, pid?}` -> `201 {agent_id, generation,
lease}`; `/bmux/agents/sync {agent_id, lease, seq?, frames}` -> `{frames}`;
`/bmux/agents/detach {agent_id, lease}`.

A slow server does not push an agent out of Fleet. The TUI waits up to 2 s
for its attach answer before it draws; one that comes later still joins it.
Each sync carries a number, `seq`. One whose answer timed out is sent again
unchanged, and the server answers a repeat of its last `seq` with the frames
it sent then, without taking the frames a second time, so a lost answer
loses no prompt and doubles no result. After 10 s of timed-out syncs the
agent stops syncing; a refusal or a closed socket stops it at once.

Studio's embedded agent view runs in no pane, so it joins over the server's
own control socket instead, with the token Studio already holds for the
project server (`studio/data/core/agentjoin.lua`, `lua/fleetjoin.lua`,
`lua/agentviewbridge.lua`): `POST /fleet/attach {name, cwd?, pid?}`, then
`/fleet/attach/sync` and `/fleet/attach/detach`, the same three steps as the
pane routes, matched by lease alone. A scoped serve token cannot attach. The
row is `attached` with no terminal and is marked `structured`: clients
control it through `/fleet/commands`, not a pane. A Fleet prompt goes into the
view's composer queue and is submitted when the view is idle with no draft
and no dialog open; one sent during a turn waits there until the turn ends.
Interrupt cancels the turn; approve answers the approval the view is waiting
on. `bmux.join off` (or `BOGGART_BMUX_JOIN=0`) keeps Studio's view out as
well. It leaves the roster when Studio leaves the server, when its process is
gone, or after 10 s without a sync.

## Persistent wrappers (BMUX-47)

```sh
boggart ctl hooks setup [--dir DIR]    # wrappers in DIR/bin (default: the data dir)
boggart ctl hooks remove [--dir DIR]   # delete what setup wrote
```

`setup` writes the same wrapper set Studio installs per launch (codex, claude,
opencode, gemini, boggart: whichever are on PATH) plus the Claude Fleet
plugin, to a directory that stays, and prints the `export PATH=...` line to
put it first on PATH. It never edits a provider's own configuration
(`~/.claude`, `~/.codex`, ...): Claude gets the plugin through `--plugin-dir`
on the wrapped command line. It is idempotent: a rerun leaves byte-identical
files and rewrites only a wrapper whose target moved, by rename, so a running
shell never execs a half-written file. A file at a wrapper path that setup did
not write is never replaced; setup stops and says so. `remove` deletes only the
marked wrappers and the plugin's two files, and the directories if they are
then empty.

A persistent wrapper runs the real command directly when the shell has no
`BOGGART_PANE_ID` (a terminal BMUX did not start), so it costs nothing and
prints nothing outside BMUX. In a server or Studio pane it registers through
`ctl run --best-effort`. Wrapper discovery, for both sets, skips files marked
as BMUX wrappers, so a Studio started from a shell with the persistent set on
PATH still resolves the real agents. `ctl hooks` is the one `ctl` verb that
loads Lua: the wrapper profiles live in `lua/agenthooks.lua`. Verified by
`tests/ctl_hooks_setup.lua`.

## Driving terminals from a script (BMUX-38)

`boggart ctl` also drives and reads a socket serve's terminals with no GUI, for
scripts and agents. These verbs talk to the serve's private socket
(`BOGGART_SERVE_SOCKET`, or `--socket PATH` before the verb; like the pane
socket it must be ours alone: `0600` socket in a `0700` directory) and use the
same `/terminals/:id/...` routes an attached client uses, so input leases and
generations apply. `-t ID` picks the terminal; inside a server pane it defaults
to the pane's own (`BOGGART_TERMINAL_ID`).

```sh
boggart ctl terminals                       # JSON list, to find ids
boggart ctl send-text -t ID $'make test\n'   # exact bytes; '-' reads stdin
boggart ctl send-keys -t ID C-c             # tmux-style key names
boggart ctl send-keys -t ID --wait-prompt 'ls' Space '-l' Enter
boggart ctl read-screen -t ID               # visible screen as plain text
boggart ctl read-screen -t ID --json        # {lines, cursor, prompts, ...}
boggart ctl screenshot -t ID -o shot.svg    # the screen with colours, as SVG
boggart ctl screenshot -t ID --format ansi  # or as truecolour ANSI text
boggart ctl wait-for -t ID --timeout 5000 'PASS'
boggart ctl wait-for -t ID --regex '^[0-9]+ passed$'
boggart ctl wait-for -t ID --prompt         # the next OSC 133 prompt
eval "$(boggart ctl completion bash)"       # or zsh
```

`send-keys` takes one key per argument: `Enter`, `Escape`, `Tab`, `BSpace`,
`Space`, arrows, `Home`/`End`, `PageUp`/`PageDown`, `Insert`/`Delete`,
`F1`..`F25`, any native key name (`kp_enter`), or one character, each with
optional `C-`, `M-` and `S-` prefixes. A longer word is typed literally. Keys go
through the terminal's own encoder, so `Up` honours application cursor mode
and kitty keyboard flags; `M-` is always an ESC prefix.

`read-screen` blanks concealed (SGR 8) text and replaces control bytes, so its
output is safe to print. `screenshot` reads the same cell grid with its styles:
`--format svg` (the default, to stdout or `-o FILE`) draws each run of cells in
one style as a background rect and a text run stretched to its cells, so the
grid holds in whatever monospace font the viewer has, with palette and
truecolour, bold, italic, faint, underline, strike and inverse, and the cursor;
`--format ansi` writes the same runs as truecolour SGR lines, as
`tmux capture-pane -e` does. Neither needs a GUI or a font on the machine. The
16 base colours are the cTUI's palette, unless the program set its own with
OSC 4, 10 or 11. `wait-for` polls the visible screen (default every
100 ms, `--interval`) until the text or POSIX extended regex appears, exiting
0, or `--timeout` ms pass (default 10000), exiting 1.

Waiting for a prompt uses a counter, not row positions: the terminal counts
every OSC 133 prompt start (`A`, `N`, `P` without `k=c|s`) and never resets it
(`prompts` in the screen state). `wait-for --prompt` waits until it passes its
value at start, or `--since N`. `send-text`/`send-keys --wait-prompt` read the
counter before sending, so a command that finishes before the first poll still
counts. The shell must emit OSC 133 marks (shell integration, or a prompt that
includes `\e]133;A\a`).

## Building layouts and launching agents from a script (BMUX-37)

The same serve socket edits the workspace > surface > pane hierarchy that
Studio and the cTUI show ([the layout host](bmux-layout-host.md)), and launches
agents into it through the server's Fleet
([server agents](bmux-server-agents.md)). Verb names follow cmux's where they
were free.

```sh
boggart ctl tree                            # one line per workspace, surface, pane and view
boggart ctl tree --json                     # the exact GET /layout snapshot
boggart ctl new-workspace --title build     # prints the new workspace id
boggart ctl new-split right                 # prints the new pane id
boggart ctl launch -p 2 --name tests -- /bin/sh   # JSON: agent_id, terminal_id, pane_id, ...
boggart ctl launch --split down --provider boggart  # a Boggart TUI beside the focused pane
boggart ctl launch --split right --teams --provider claude -- claude   # a Claude Code whose teammates get panes
boggart ctl attach -p 1 --terminal ID       # show an existing terminal (or --agent ID, --browser SESSION [--url URL])
boggart ctl new-surface --title logs        # prints the new surface id
boggart ctl focus-pane -p 1                 # zoom-pane, swap-pane TARGET, balance
boggart ctl move-view -p 2 --index 1 3      # pane 2's tab (or --view V) to pane 3, as its first tab
boggart ctl resize-split 4 0.65             # split id and ratio as `tree` prints them
boggart ctl rename-workspace build-2        # rename-surface, rename-view [--view V]
boggart ctl close-view -p 3                 # close-surface, close-workspace
```

Scope options are `-w WORKSPACE`, `-s SURFACE` and `-p PANE`. Run inside a
server pane, each one left out is the caller's own: the pane that shows
`BOGGART_TERMINAL_ID`, directly or as an agent view, whatever the person has
selected since. A script in a pane that works on a workspace or surface it has
just made therefore names it with `-w` or `-s`. Anywhere else, or when that
terminal is not on show, they are the selected workspace, its selected surface
and that surface's focused pane.
`select-workspace`, `select-surface` and `focus-pane` must name their target.
Each edit reads the snapshot, resolves the scope and sends one command with the
snapshot's `host_id` and `revision`. A stale revision (409) changed nothing on
the host, so the command is rebuilt against a fresh snapshot and sent again, at
most four times; any other failure is reported and never retried.

`launch` sends `POST /fleet/launch` (a command after `--` makes a `custom`
agent unless `--provider` says otherwise; none launches a Boggart TUI) and then
shows the agent's view in the scoped pane, or in a new split with `--split
DIR`; `--no-view` only launches. The pane is checked before anything starts.
Closing a view drops the reference only: the agent and its terminal keep
running until stopped. The launched terminal is a server pane, so
`boggart ctl run` and `ctl notify` inside it report to the same Fleet.

## Commanding agents from a script (BMUX-39)

```sh
boggart ctl launch --no-view --provider boggart w1   # NAME as --name does
boggart ctl prompt w1 "fix the test"        # '-' reads stdin
boggart ctl interrupt w1                    # end the turn
boggart ctl approve w1 --pending reject     # the request it waits on, or --request ID; approve|reject
boggart ctl stop w1                         # end the agent
boggart ctl remove w1                       # take an ended agent out of Fleet; --stopped takes them all
boggart ctl sessions --limit 5              # stored conversations, newest first
```

An agent is named by its Fleet id, or by its name when exactly one live agent
has it. Each verb prints the server's JSON receipt and exits 0 once the agent
has taken the command (`stop`: once it has ended). It exits 1 with the reason
when there is no such agent, the agent refuses, or nothing is heard within
`--timeout` ms (default 10000), and 2 on a usage error. `prompt` also waits
that long for an agent that has only just been launched; `approve` waits for a
request only when `--timeout` is given. `approve --pending` prints the request
it decided on. `remove` takes the name of an ended agent, never of a running
one, and prints what it removed and what it kept.

The Fleet takes 128 command clients and keeps each one's last receipt, so all
`ctl` commands on one socket are one client. Its id and sequence are kept in
`BOGGART_HOME/ctl/<hash>.json` (0600, in a 0700 directory), and commands sent
at once take turns. A restarted serve, or a file that is lost or out of step,
starts a new client by itself. `launch` uses the same client.

`tests/bmux_ctl_layout.lua` is the no-GUI gate script: it creates a workspace,
splits it, launches an agent, sends input, reads the screen, waits for a
prompt and has a hook in the agent's pane report a notify that the Fleet shows
as attention, all over the socket; then it exercises the remaining verbs and
their refusals. `tests/ctl_fleet.lua` does the same for the Fleet verbs.
