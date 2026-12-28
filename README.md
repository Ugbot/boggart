# boggart

A tiny coding agent with a C core and an **embedded Lua runtime that the agent
can rewrite at runtime**. The C side is deliberately dumb — a Lua VM, an HTTP
transport, a line editor, and the baked-in default scripts. Everything
interesting (the agent loop, the tools, the memory, the system prompt) is Lua,
and the model is encouraged to edit that Lua and hot-reload it. It ships as a
single embedded executable.

New here? [docs/first-run.md](docs/first-run.md) is a first run that needs no
account, with the platforms, limits and recovery steps.

Remote and team support is coming. Local Boggart will remain usable on its own.

It feels like `pi` (four core tools, tight context, no product opinion) but,
unlike most harnesses, it can grow its own capabilities: give it a task and it
can write itself a new tool — and, in the desktop app, a new panel to draw the
result in.

It ships as **two front ends over one engine**: `boggart`, a terminal agent, and
`boggart-studio`, a desktop application. Not two products — the same core with a
different focus, the way an editor's CLI and its GUI are the same editor. That
is enforced rather than intended: `ninja core-parity` runs both binaries and
fails the build if the version, API surface, system prompt, limits, scopes,
paths or tools have drifted apart.

Studio also has a **BMUX** mode beside **AGENT / EDIT / FLEET**: interactive
terminal tabs and split panes with visible controls. Click BMUX to open a shell;
its toolbar creates tabs/splits and closes, focuses or zooms panes. Switching
modes keeps the running shells and split layout. See
[BMUX controls](docs/studio-panels.md#bmux-mode).
**New agent** starts Boggart TUIs or external/custom agent commands in those
panes and registers them in the same Fleet roster, with process status and
working focus/stop controls. Launched Boggart TUIs also report their actual
session/model and offer **Send prompt**, **Interrupt**, and live **Approve/Reject**
controls in Fleet. Prompts preserve human drafts; approvals target one current
request. Workers inside those TUIs appear beneath their owner in Fleet, with
**Focus pane** and **Cancel worker** controls. Agents typed by hand into a BMUX
shell register too ([manual agents](docs/bmux-manual-agents.md)).

![The conversation is the application](docs/images/chat.png)

The conversation is the primary surface; files open as tabs beside it. Markdown
and syntax highlighting in the transcript, a diff for every proposed write, and
an approval gate you can answer with a button. Full Unicode: CJK, Cyrillic,
Greek, Hebrew, Arabic and Devanagari all render and measure correctly, through a
system font fallback chain.

### The agent can write the interface

boggart could already write its own tools, memory and skills. The one part it
was locked out of was the window. `draw_panel` closes that: the agent writes a
Lua `draw(ctx)` function, it is compiled into a restricted environment
(drawing, the theme and arithmetic — no io, no require, no network, no
credentials), and it appears as a tab that reloads when the file changes.

![A panel the agent wrote, with hand-drawn diagram primitives](docs/images/panel.png)

The diagram primitives are a rough.js-style sketch engine (`core/sketch.lua`),
rewritten from rough-lua as our own. Hand-drawn on purpose: a diagram a model
produces is a claim about a system, and precise vector output carries an
authority the content has not earned.

### Watching a swarm, and what the agent has learned

![Swarm mode: live actors, bus traffic, per-agent transcripts](docs/images/swarm.png)

![The library: generated tools with provenance, skills, memory, MCP servers](docs/images/library.png)

The library is the self-extension surface made visible: every tool the agent
wrote for itself, its scope (session, project or global), when it was defined
and at which git revision, how often it has been called and how often it failed
— plus full-text search over its memory. A generated tool can be tested,
exported and rolled back to an earlier revision. Learned workflows show why they
ran, their source steps, cost and savings against doing the work by hand, and
mode/disable/rollback controls ([docs/workflow-ui.md](docs/workflow-ui.md)).

## Design

Two references shaped this: antirez's **ds4** agent harness (the loop
*mechanics*) and rxi's **lite** editor, whose C+Lua core boggart-studio grew
out of and now owns outright.

- **The C core knows nothing about the LLM.** `http.request` streams bytes to a
  Lua callback; subprocesses run on the libuv loop from `lua/proc.lua`; that's
  most of it. The Anthropic client, SSE parsing, and tool loop live in `lua/api.lua`.
- **Overlay mutability.** Every module loads from `<data dir>/lua/<name>.lua`
  if present, else from the copy baked into the binary. The agent edits its own
  Lua with the ordinary `write`/`edit` tools and calls `reload` to hot-swap it;
  a syntax error keeps the old code and hands back the error.
- **Tools are data.** `define_tool` lets the model author a new tool (name,
  description, JSON schema, Lua body) that exists on the next turn and persists
  to `<data dir>/lua/tools/<name>.lua`.
- **A golden starting point.** The baked-in Lua *is* the pristine "golden" setup
  the agent forks from — `boggart init` materializes it for editing, `--reset`
  restores it. Its starting toolkit is the `gold` blessed stdlib (`gold.str`,
  `.tbl`, `.fs`, `.pp`, `.args`, `.test`, `.sh`), a global the agent and its
  tools compose instead of reinventing basics.
- **One local database.** Everything durable lives in an embedded SQLite DB at
  `<data dir>/boggart.db` (the amalgamation is vendored with FTS5, so it stays a
  single exe): memory is a full-text-searchable table, conversations are saved
  as resumable sessions, plus a key/value table and harness metadata. Exposed to
  Lua as `db.*` and to the model as the `sql` and `kv` tools.
- **Borrowed from ds4:** tool failures are normal `tool_result`s prefixed
  `Tool error:` (the model retries, nothing crashes); there is no artificial
  tool-call ceiling; big command/file output is saved to a temp file and only a
  head is returned; `edit` matches `old` exactly once and returns post-edit
  context; context pressure triggers a summarize-and-keep-tail compaction.
- **Borrowed from lite:** the `bog.try` xpcall funnel, `strict.lua` (misspelled
  globals become loud errors — invaluable for model-written Lua), and the
  `package.path` + custom-searcher overlay.

## Build

```sh
cmake -B build -G Ninja     # configure
cmake --build build         # -> ./boggart and ./boggart-studio
ctest --test-dir build      # fifteen Lua suites, each against a throwaway HOME
```

Both binaries are **genuinely self-contained**. The Lua harness, the studio's
61 Lua files and its three fonts are baked in; SDL3, libcurl, mbedTLS
and FreeType are fetched at configure time (pinned by SHA256) and linked
statically. Copy `boggart` or `boggart-studio` alone into an empty directory
and it runs: no `data/` beside it, no `SDL3.dll`, no `libcurl.dylib`, no
`brew install` of anything. `otool -L` shows system frameworks, nothing else.

`-DBOGGART_SDL_FROM_SOURCE=OFF` uses a system SDL3 instead, which is the right
choice for a distribution package: a distro wants to own and patch its own SDL.

Beyond the fifteen ctest suites there are three checks that need a window, so
they are ninja targets rather than tests:

```sh
ninja -C build ui-check      # renders nine scenarios and asserts what a frame shows
ninja -C build ui-bench      # frame-rate invariants: drawing must not scale with the transcript
ninja -C build core-parity   # the CLI and the studio are one engine
```

Requires CMake ≥ 3.24 (Ubuntu 22.04's 3.22 is refused at the first line of
configure, before anything is downloaded), Ninja, and a C compiler. libcurl, mbedTLS (Unix)
and SDL3 are fetched and linked statically; on Windows curl uses Schannel.
Lua 5.5, SQLite, cJSON, libuv, luv and isocline are vendored under `src/vendor/` and built
statically. The binary is written to the source root so the invocations
below work as documented; everything else stays in `build/`.

On Apple silicon the build re-signs the binary ad-hoc after linking — a stale
linker signature is what makes macOS `SIGKILL` a freshly built arm64 exe.

There is no longer a plain-`make` fallback: the build now pulls in libuv, luv
and isocline, all with their own flag sets, and maintaining a
second description of that by hand was a standing source of drift.

## Use

Auth: set `ANTHROPIC_API_KEY`, or log in once with the `ant` CLI (`ant auth
login`) and boggart will use that token.

```sh
./boggart                 # interactive REPL — a coordinator that can spawn a fleet
./boggart --tui           # full-screen chat: scrolling transcript + live agents pane
./boggart bmux --socket /path/to/private/control.sock  # attach shared terminal workspace
./boggart "one-shot task" # run a single prompt and exit
echo "task" | ./boggart --headless   # scriptable: prompt on stdin, reply on stdout
./boggart swarm           # swarm coordinator that fans out to sub-agents
./boggart swarm "task"    # one-shot multi-agent orchestration
./boggart swarm --tui     # swarm, watched full-screen in the cTUI
./boggart swarm --resume  # redeliver unprocessed journalled messages and continue
./boggart init            # copy the default Lua into the data dir to edit
./boggart --reset [file]  # revert an overlay file (or all) to the baked-in default
./boggart doctor          # check the install and say, in plain words, what is wrong
./boggart review 123      # review a GitHub PR; findings posted as line comments (docs/review.md)
./boggart update --check  # a newer release on the feed? `update` installs it, `--rollback` undoes (docs/install.md)
./boggart build 42 --verify "make test"  # issue to a PR with green CI (docs/build.md)
./boggart --help          # every flag, subcommand and environment variable

./boggart-studio          # the desktop app; ./boggart-studio <dir> opens a project
# BOGGART_STUDIO_LEGACY=1 restores the old single-primary-node + sidebar layout
```

A scripted run (`--headless`, `-p`, a bare prompt, `swarm`) has nobody to
type `/effort`, so the session settings that matter for an unattended task
are flags, each with an environment variable for when the command line is not
yours to change (a flag beats its variable):

```sh
echo "task" | ./boggart --headless --effort high --context-window 131072 --max-output 32000
BOGGART_EFFORT=high BOGGART_CONTEXT_WINDOW=131072 BOGGART_MAX_OUTPUT=32000 ./boggart -p "task"
```

| flag | variable | meaning |
|---|---|---|
| `--effort <level>` | `BOGGART_EFFORT` | reasoning effort: `minimal`, `low`, `medium`, `high`, `xhigh`, `max` |
| `--context-window <n>` | `BOGGART_CONTEXT_WINDOW` | the model's window in tokens; compaction runs at the window minus 15% (at least 16k tokens) |
| `--max-output <n>` | `BOGGART_MAX_OUTPUT` | longest reply in tokens; default the catalog's figure for the model, else 16,000 |
| `--memory <tier>` | `BOGGART_MEMORY` | how a long conversation is compacted: `summary` (default), `local`, or a registered backend's name |

Without `--context-window` the window is the model catalog's. A provider that
refuses a request as too long and states its window ("prompt is too long:
230000 tokens > 200000 maximum") is believed: the number is kept for that model
(kv `learned.context`; an entry in `config.context` overrides it), the
conversation is compacted, and the request is sent once more. `/doctor` prints
the window in force and where it came from.

`boggart config set compact_at_tokens 200000` compacts at that many tokens when
the window would allow more, for cheaper turns on a 1M-token model.

Each request's reply limit is lowered to the room the prompt leaves in the
window (never below 1,024), so a provider that enforces prompt + reply <=
window is never sent a request it must refuse. Sub-agents inherit all three.
A value that is not a known level or a positive whole number stops the run
with exit status 2 before any request is sent.

**Memory tiers.** `BOGGART_MEMORY` (or `--memory`) picks what happens when the
conversation reaches the compaction threshold. `summary` asks the model for a
prose summary of everything but the recent tail. `local` makes no model call:
the old part is collapsed into a graph in the local store (steps, spans,
files with their versions, packages, commands, tests, errors, claims) and
replaced by an outline of one-line stubs with ids; the model gets `expand`,
`graph_recall` and `note` to bring records back, search them and add facts
(and `note_state` to say a fact was shown true or false, which asks),
and the harness expands a collapsed file, package or error itself when a new
step names it (`BOGGART_GRAPH_AUTOEXPAND=0` turns that off). Any other value
names a graph backend an extension registered at runtime; asking for one that
is not installed stops a headless run with exit 2 (the REPL stays on
`summary`). See [docs/graph-memory.md](docs/graph-memory.md).

Bmux's [terminal client](docs/bmux-ctui.md) and Studio **Join layout** share a
server's panes and PTYs. Press Ctrl-B then `?` for terminal workspace controls.
`boggart ssh HOST` attaches the workspace of a serve on another machine over
ssh, starting one there if none answers ([docs/bmux-ssh.md](docs/bmux-ssh.md)).

The studio's composer shares the cTUI's engines: **Tab** completes `/` commands and skills and `@` file mentions (typing `@` opens a filterable file menu), a leading `/command` runs the same handler the REPL uses (`/help`, `/tdd`, `/clear`, `/mode`, …), **`!command`** runs a shell command, and **Shift-Tab** cycles the shared permission modes (auto / edits / smart / manual / chat). Both surfaces persist composer history to the same file.

The studio's code editor has an optional **neovim-style modal layer** (modes,
motions, operators, text objects, `:` ex-commands, search, dot-repeat,
visual-block and multi-cursor) — off by default, enabled with `config.vim_mode`,
the `vim:toggle` command, or `:set vim`. See [docs/vim.md](docs/vim.md).

These are not separate programs — they are **interfaces onto one swarm runtime**.
Every turn runs as a libuv-driven scheduler coroutine that may spawn more, so a
plain `boggart` chat is simply a swarm whose fan-out starts at one and grows when
the model decides to delegate (cap `BOGGART_MAX_AGENTS`, default 16). While a
turn's fleet is running you keep the foreground: **Ctrl-C** cancels the turn, **p**
pauses and resumes the whole fleet, **k** kills the newest sub-agent — the same
scheduler primitives the cTUI's agents pane draws.

By default every agent is offered the whole tool registry. `BOGGART_TOOLS=coding`
opts into a short list instead (bash, read, write, edit, list, code_search,
spawn, await, define_tool) plus `load_tools`, which lists the other tools and
adds the ones the agent asks for. Loaded tools are appended to the end of the
list, so the start of the prompt stays byte-identical and prefix caches keep
hitting. Agents whose skills name their tools are not affected.

A model request has no limit on its total length: a slow local model or a long
reasoning phase may stream for as long as it keeps producing. It ends when the
endpoint goes silent for `BOGGART_IDLE_TIMEOUT` seconds (default 600, and this
includes the wait for the first byte while a large prompt is processed).
`BOGGART_REQUEST_TIMEOUT` sets a total limit in seconds (default 0, none) and
`BOGGART_CONNECT_TIMEOUT` the connection limit (default 30).

On a new install the studio opens on a welcome screen rather than an empty
conversation it has no credentials to run: paste an API key, or point it at a
local server (`http://127.0.0.1:8000` speaks the Messages API), pick a model
from the ones that server reports, and test the connection before committing to
it. The test runs a real turn through `lua/api.lua`, so its verdicts come from
the same error taxonomy the agent itself uses.

REPL commands (Tab-completed; `/help` is generated from the registry, so it is
always current): `/help /tools /auth /doctor /memory /sessions /resume <id>
/reload /reset [file] /model /until <task> /react <task> /new /clear /compact
/cost /copy /mode /quit`. `/until`
and `/react` run turns toward a goal until it is met or a turn budget is spent
(`/until <shell-check> :: <task>` stops when the command exits 0; `/react` is
the same loop with Thought → Act → Observe prompts). `--deadline <seconds>` and
`--usd <dollars>` before the task bound a goal by wall clock and estimated spend
as well. Every goal is stored: `/goal` lists them, `/goal status <id>` shows its
workers, what they wait on, their commits and any side effect left uncertain
by a crash, and `/goal resume <id>` or `/goal replan <id>` continue it (only
when you ask). `/cost` lists each sub-agent's estimated spend and the total. `/model` shows the running model and
whether it is local or remote; `/model <id>` switches. `/mode` sets the shared
approval policy (auto / edits / smart / manual / chat). `!command` in the TUI or studio
composer runs a shell command without a model turn.
Swarm commands: `/help /threads /journal [n] /agents /model <id> /quit`.

### Where boggart keeps its files

One directory holds everything: the SQLite store (`boggart.db`), the credential
file (`auth`, 0600), your overlay Lua (`lua/`) and the REPL history. It is
chosen once, in C (`src/bogpaths.h`, `sys.paths()`), by this order:

1. **`$BOGGART_HOME`**, verbatim — moves the store, the credentials and the
   overlay together. A second install, a test, a shared home: one variable.
2. **An existing `~/.boggart`**, if you already have one. Boggart never
   relocates a directory you are already using.
3. Otherwise the platform location, for a new install:
   - **Linux** `$XDG_DATA_HOME/boggart`, defaulting to `~/.local/share/boggart`
   - **Windows** `%LOCALAPPDATA%\boggart` (not `%APPDATA%` — a multi-megabyte
     store with a WAL sidecar has no business roaming)
   - **macOS** `~/.boggart`, deliberately not `~/Library/Application Support`:
     this directory is the agent's own editable source and a credential file,
     i.e. things people grep, diff and back up, and a Finder-hidden path with a
     space in it is hostile to all three.

The database alone can be put elsewhere with **`$BOGGART_STORE`** (a full
path to the `.db` file), or by an embedder setting `bog.store_path` before boot;
credentials and overlay stay in the directory above. Hosts with no lasting disk
of their own can also snapshot the store with `conn:serialize()` and load it
back with `db.deserialize(bytes)`, and can put their own file backend behind
the file tools with `require("toolfs").use(backend)`: read, write, edit,
multi_edit, apply_patch and list, generated tools' `sys.read`/`sys.write`/
`sys.glob` and friends, and the grep that code_search and symbol_search fall
back to (lua/toolfs.lua lists what a backend provides).

Everything in it is created on demand, on every start — directories, database,
schema. Missing pieces are the normal state of a new machine, not an error.
A database that fails `PRAGMA integrity_check` is moved aside to a timestamped
`boggart.db.corrupt-<stamp>` and recreated, loudly: sessions and memories in it
are gone, and boggart says so rather than pretending it recovered them. Nothing
is ever deleted. A store written by a *newer* boggart is refused, untouched,
with an explanation.

The API keys and named secrets in `auth` are sealed with AES-256-GCM, each bound
to its record name, so a copy of the file carries no usable key. The master key
is kept apart from it: in `auth.key` beside it (0600; `$BOGGART_AUTH_KEYFILE`
moves it), or on macOS in the login Keychain if you ask for that with
`auth.migrate("encrypted", "keychain")` or `BOGGART_AUTH_KEYSTORE=keychain`
when the store is first sealed. It is not the macOS default because a locally
built binary is re-signed on every build, and the Keychain would prompt each
time. A file written by an older boggart is sealed on the first start that
sees it; `auth.migrate("plaintext")` reverses that and keeps it that way. If
the master key is lost, or a sealed value has been edited or moved to another
record, the store **locks**: no stored key is used, writes are refused, and
`boggart doctor` says why. Put the key back to unlock it, or `/auth clear` to
start over. This protects copies of the file, not a running session: an agent
with a shell can read the key file as easily as the store.

`boggart doctor` reports all of it — which directory and why, whether it is
writable, database size/integrity/schema, whether a credential is set **and
where it came from** (`ANTHROPIC_API_KEY` in the environment silently beats the
stored file), the endpoint, MCP servers configured versus actually connecting,
overlay files shadowing built-in modules, and free disk. It exits non-zero when
something is genuinely broken, so `boggart doctor >/dev/null || ...` works in a
script. `/doctor` prints the same report inside the REPL.

## Optional: the tier ladder (and Jev)

**You do not need Jev, a TypeSafe key, or any extra model to use boggart.** Everything
in this section is off by default, and with it off boggart behaves exactly as described
everywhere else in this README. Nothing phones home, nothing routes differently, and no
setting is required.

What it is: a way to answer small decisions *below* a full chat-model turn. Each decision
site is a stack of stages, cheapest first — **code** (plain Lua rules and a memo of
decisions that have been proven), then **Jev** (a typed judge that returns probabilities
instead of prose; see [TypeSafe](docs/typesafe.md)), then your normal chat model. If a stage
is unavailable, unsure or errors, the next one answers, so the worst case is the model
doing what it always did.

| Setup                               | What you get                                                         |
|-------------------------------------|----------------------------------------------------------------------|
| nothing (default)                   | boggart as always                                                    |
| `/ladder on <site>`, no Jev key     | the **code** tier only: rules and hardened memos; no network use     |
| `/ladder on <site>` + a Jev key     | code, then Jev, then the model                                       |

Sites you can switch on individually: `tool.triage`, `tool.narrow`, `tool.force`,
`tool.skip` (tool choice), `swarm.supervise`, `coding.verify`, `tracker.classify`,
`story.judge`.

```
/ladder                        list sites and their state
/ladder on|off [<site>]        master switch, or one site
/ladder threshold|sample <site> <0..1>
/harden                        what has been folded into plain code, per site
/harden off                    kill switch for that folding
/auth key typesafe <key>       only if you want the Jev tier (or set TYPESAFE_API_KEY)
```

Design, the full site list and the safety rules (routing never widens what a tool is
allowed to do) are in [docs/jev-ladder.md](docs/jev-ladder.md). A planned local
alternative to the hosted Jev is described in [docs/local-judge.md](docs/local-judge.md).

## Swarm mode — all agents are actors

A separate mode adds lightweight **agentic fan-out**. The unit is an *agent*, which
is just a conversation **session** plus its own **journal** (its slice of the
message log), a **skills** list (bundles of instructions + a permitted tool
set), a **mailbox**, and its **tool calling**. Every agent — the coordinator and
every sub-agent — is an actor on one internal pub/sub bus; they differ only by
spec and lineage. Fan-out is the coordinator spawning child agents that run
**concurrently** (async `curl_multi` plus a libuv loop under a cooperative
scheduler — no OS threads for actors) and report back.

- **Messaging machinery is in C** (`src/lswarm.c`): per-agent FIFO mailboxes,
  topic pub/sub, and a write-through **journal** to the same SQLite DB. Lua owns
  only agent *behaviour* and a ~60-line scheduler (`lua/sched.lua`).
- **Standard agents** (`lua/agents/*.lua`: coordinator, researcher, coder,
  critic) and **skills** (`lua/skills/*.lua`: core, comms, orchestrate, memory,
  data, selfmod, plus gold engineering skills like tdd / code_review / grilling)
  data, selfmod) are overlay-mutable like everything else.
- **Coordination tools**: `spawn`, `await`, `send`, `publish`, `subscribe`,
  `inbox`, `threads` — an agent only gets the tools its skills permit.
- **Durable + resumable**: agents are persisted sessions; every bus message is
  journalled with a `processed_at` stamp, so `--resume` reloads and redelivers
  anything unhandled.

There is **one runtime, not two**. The scrolling REPL, `--tui` and `swarm` all
stand it up the same way (`bog.activate_agents`) and run every turn as a
libuv-driven scheduler coroutine that can spawn more — a lone chat is a swarm
whose fan-out stayed at one. The interfaces differ (a scrolling transcript, a
full-screen cell grid, a dashboard); the engine — scheduler, bus, journal,
coordination tools — is shared, and reads its live fleet from one place
(`bog.sched.actors`), so the REPL's roster line and the cTUI's pane cannot
disagree.

## MCP (Model Context Protocol)

boggart can connect to MCP servers; the **client lives in C** (`src/lmcp.c`) and
speaks three transports — **stdio** (launches the server as a subprocess),
**Streamable HTTP** (via libcurl) and the legacy **HTTP+SSE** transport
(`transport="sse"`: a GET event stream that names the endpoint requests are
POSTed to, and only on the stream's own origin). The philosophy is "MCP servers are just
tools": on connect, each server tool is registered as an ordinary tool named
`mcp__<server>__<tool>`, so it flows through the normal tool loop with no
special-casing. A thin Lua module (`mcphost.lua`) does the registration.

The differentiator is **per-agent tool management**: because MCP tools are
normal registry entries gated by skill allowlists, you can have many servers
connected while each agent sees only the slice its skills grant — a whole server
via a wildcard (`mcp__github__*`) or individual tools (`mcp__github__create_issue`).
This keeps each agent's tool surface (and context) small.

Connect servers at startup by declaring them in `~/.boggart/lua/mcp_servers.lua`
(a Lua module returning `{ {name=, command=, args=}, {name=, transport="http",
url=, headers=}, ... }`), or at runtime with the `mcp_add` tool; `mcp` lists
connected servers. The servers and skills you already set up for Claude Code
(`~/.claude.json`, installed plugins, `~/.claude/skills`, and a repository's
`.mcp.json` once you approve it) are picked up too: see
[docs/use-what-you-have.md](docs/use-what-you-have.md).

A server that dies (its process exits, its stream closes, an HTTP server
restarts) keeps its tools registered and reconnects on its next call; a call
that was in flight when it died is reported, not retried, and a reconnect that
fails waits 1, 5, then 30 s before the next attempt. A server that sends
`notifications/tools/list_changed` is re-listed before the next model request.
These raise the events `mcp:down`, `mcp:up` and `mcp:tools_changed`. What a
server's `initialize` (or `server/discover`) says in `instructions` goes into
the system prompt, after the cached head, in server-name order and capped per
server and in total.

Beyond tools, a server's **resources** reach the model through one generic
tool, `mcp_resource` (`op="list"` or `op="read"` with a `uri`), and its
**prompts** are the user's: `/mcp prompts NAME` lists them with their
arguments, and `/mcp:<server>:<prompt> key=value ...` has the server expand one
into the next user message. A server that does not offer the capability says
so (`server mock does not offer resources`) and is asked nothing.

On the handshake generation the client declares **roots**, **sampling** and
**elicitation**, and answers each request a server sends mid-call (stdio and
SSE): `roots/list` with the project directory; `sampling/createMessage` with a
model call on the session's route, behind the same approval a gated tool gets
(allowed in auto mode or by a person, refused where nobody can approve, with
the spec's user-rejected code); `elicitation/create` by asking the person (the
REPL asks field by field), or declined in a headless run rather than left to
hang. `ping` is always answered, and with no handler installed anything else is
refused at once. OAuth, and the studio's own sampling and elicitation prompts,
are future work.

### Two protocol generations, negotiated per server

MCP `2026-07-28` deleted the handshake. There is no `initialize`, no
`notifications/initialized` and no session: the protocol is stateless, so every
request restates the protocol version, the client's capabilities and its
identity in `params._meta`, and on HTTP mirrors its method and name into
required `Mcp-Method` / `Mcp-Name` headers. boggart speaks **both** that and the
older handshake generation (`2025-11-25` and earlier), and works out which per
connection rather than being told:

    connect -> server/discover ---- result ------> modern: pick a version from
                    |                              supportedVersions, go stateless
                    +--- spec error (-3202x) ----> modern too: retry its version,
                    |                              do NOT fall back
                    +--- any other error, or ----> legacy: initialize handshake
                         no answer at all

`server/discover` is the probe because modern servers MUST implement it and its
answer doubles as the version list. The fallback is deliberately not keyed to
one error code: legacy servers answer an unknown pre-`initialize` method with
whatever they like (`-32601` and `-32602` are both common) or with nothing.
`conn:info()` reports what was negotiated (`{era="modern"|"legacy", protocol=…}`),
and `bog.mcphost.list()` carries it per server, so `boggart doctor` and the
studio can show which generation each one is speaking.

Results in the new generation are polymorphic: `resultType` is `"complete"` or
`"input_required"`. An older server sends none, which clients must read as
`"complete"`. **boggart does not implement MRTR** (multi round-trip requests —
the server asking for an elicitation, a sampling turn or the roots list before
it can answer). On this generation it declares no client capabilities, so a
conforming server has no legal input request to make of it; if one arrives
anyway the call fails with a tool error naming what was asked for. It is never passed off as the answer —
an `input_required` result carries content blocks that read like a real reply,
and handing those to the model would be a fabrication. The `x-mcp-header`
extension (mirroring nominated tool *parameters* into `Mcp-Param-*` headers) is
also not implemented: the annotation lives in the tool's input schema, which the
Lua registration layer holds and never passes to the C client.

Verified against real third-party software, not only the mock server in
`tests/mcp.lua` (which plays either generation, over stdio or HTTP, and traces
every message it receives so the tests can assert on the wire rather than on the
client's own account of itself): connected to Chrome DevTools MCP
(`npx chrome-devtools-mcp`, which negotiates down to legacy `2025-11-25`),
which registered 29 tools as `mcp__devtools__*`; loaded a page, read the element
uid out of the accessibility snapshot, clicked a button and confirmed the page
changed as a result; then asked the model to use `mcp__devtools__list_pages`,
which it chose on its own and answered from correctly.

Default model is `claude-opus-5` (adaptive thinking; no sampling params).

## Events — autocommands for the agent

Every other extension point in boggart runs one way round: the agent calls a
tool, the agent draws a panel. `lua/events.lua` is the inversion, taken from
Neovim's autocommands — Lua **registers interest** and the harness calls it:

```lua
local events = require("events")            -- or bog.events

local h = events.on("tool:*", function(name, data)
  events.notify(name .. " " .. data.name)   -- vim.notify, both worlds
end, { desc = "trace tool calls", once = false })

events.off(h)                               -- or events.off(h.id)
events.list()                               -- every registration, in firing order
events.emit("my:event", { ... })            -- your own events are fine too
```

Patterns are **globs, not Lua patterns**: `*` is the only metacharacter
(`"tool:*"`, `"file:write"`, `"*"`). Handlers fire in registration order.

| event | payload |
| --- | --- |
| `session:created` / `session:saved` / `session:resumed` | `{ id, count }` |
| `turn:start` | `{ session, preview, chars }` — preview is the first 200 chars |
| `turn:text` | `{ session, text }` — one streamed delta (hot) |
| `turn:end` / `turn:error` | `{ session, stop }` / `{ session, message, kind }` |
| `tool:before` / `tool:after` | `{ name, input }` / `{ name, error, bytes }` |
| `tool:refused` | `{ name, reason }` — a permission gate stopped it |
| `context:compacted` | `{ session, before, after, mode, outline_bytes }` (chars) |
| `graph:compacted` / `graph:expand` / `graph:recall` / `graph:note` | graph memory; see [docs/graph-memory.md](docs/graph-memory.md) |
| `file:write` / `file:edit` | `{ path, bytes, lines }` |
| `swarm:actor_started` / `swarm:actor_stopped` | `{ id }` / `{ id, reason }` |
| `serve:starting` / `serve:started` | `{ control, server, url }` / `{ url, authenticated }` |
| `serve:stopping` / `serve:stopped` / `serve:revoked` | `{ url }` / `{}` / `{ binding }` |
| `tui:idle` | `{}` — the TUI is between turns, about to wait for input |
| `notify` | `{ msg, level }` |

Payloads carry identifiers and sizes, never transcripts or file contents: an
event nobody can afford to subscribe to is an event nobody subscribes to.
`events.EVENTS` is the same table, in the binary.

**Registering from your own Lua**: drop a file in `~/.boggart/lua/events/`
(*not* `~/.boggart/lua/events.lua` — that path is the overlay copy of the module
itself). Each file is called with the module as its only argument and is re-read
on every `reload`:

```lua
-- ~/.boggart/lua/events/audit.lua
local events = ...
events.on("file:*", function(ev, d)
  bog.store.kv_set("last_" .. ev, d.path)
end, { desc = "remember the last file touched" })
```

**Registering from the agent**: the `on_event` tool is `define_tool`'s mirror
image (`op = on | off | list`). Those handlers are **session-only** and
deliberately so — a persisted tool waits to be called in a conversation someone
is watching, while a persisted handler would run on every future start, on every
matching event, with no approval gate to put in front of it. Durable reactions
go through a file the user can see, which the agent may write with `write`.

**Isolation**: each handler runs in its own coroutine. Throwing affects neither
the emitter nor the other handlers (it is reported through `notify`, and five
failures unsubscribe it); yielding — `sys.exec` under the swarm scheduler —
gets the handler dropped rather than allowed to suspend the agent's turn. Each
`emit` and `ask` callback has a five-million-Lua-instruction ceiling composed
with the caller's enclosing hook. A local limit trip is reported as a handler
failure and later `emit` handlers continue; an exhausted enclosing budget
propagates to the caller. This is an instruction limit, not a wall-clock or
native-call timeout, so handlers still must not block.
Emitting with nothing subscribed costs one comparison, so the hot events
(`turn:text`) are free when nobody is listening.

## Layout

```
src/            C core: boggart.c (main), lhttp.c (curl: blocking + async multi),
                lsys.c (os), ldb.c (SQLite), lswarm.c (bus+journal),
                lmcp.c (MCP client: stdio + Streamable HTTP + SSE), embedded.c (generated)
src/vendor/     vendored Lua 5.5 + sqlite (FTS5) + cJSON + libuv + luv
                + isocline
studio/         boggart-studio, the desktop app: an SDL window whose main
  src/            surface is the conversation, with an editor behind it.
  data/shell/     DEFAULT window: menu bar + AGENT/EDIT/FLEET workspaces
  data/core/      agentview (chat), agentcomplete (Tab/@//), studio (commands;
                  attach() is LEGACY chrome), sidebarview (LEGACY rail),
                  widgets, recipes, diff. Default window is data/shell/;
                  BOGGART_STUDIO_LEGACY=1 restores the old layout.
lua/            the golden default harness, baked into the binary:
  boot.lua        overlay loader, wiring, hot-reload, sessions, REPL, dispatch
  api.lua         Anthropic client: shared SSE decoder + sync & async transports + turn loop
  tools.lua       read/write/edit/bash/list + define_tool/on_event/reload + sql/kv + memory
  events.lua      autocommands: on/off/emit/notify, glob patterns, <data dir>/lua/events/
  store.lua       SQLite store: memory(FTS5), sessions/threads, journal, kv, meta
  lifecycle.lua   install, first run, self-repair, `doctor` (also callable from the GUI)
  memory.lua      durable memory (backed by store) + prompt index
  prompt.lua      system prompts (single-agent discipline + swarm coordinator)
  util.lua json.lua strict.lua      helpers, JSON, undefined-global guard
  gold.lua gold/  golden stdlib: str, tbl, fs, pp, args, test, sh
  sched.lua       cooperative actor scheduler (swarm)
  thread.lua      an agent = session + journal + skills + mailbox + tools (swarm)
  skills.lua skills/    skill bundles (core, …, gold: tdd, diagnosing_bugs, code_review, …)
  agents.lua agents/    standard agents (coordinator, researcher, coder, critic)
  tools_swarm.lua swarmmode.lua      swarm tools + the swarm mode entry
  mcphost.lua     MCP glue: register server tools as mcp__<server>__<tool>
tools/          bake_embedded.cmake / bake_assets.cmake  bake lua/ and studio/data
                  into the binaries; genwidth.py generates the Unicode width table
                uishot.lua / uibench.lua                  the checks that need a window
                fingerprint.lua / parity.cmake            proof the CLI and studio agree
tests/          fifteen suites, each against a throwaway HOME. lifecycle.lua drives
                the real binary: corrupt stores, unwritable homes, doctor's exit code
docs/images/    the screenshots above, rendered by the app itself
```

## Credits & licenses

- Lua 5.5 — MIT (© Lua.org, PUC-Rio), vendored in `src/vendor/lua/`.
- SQLite — public domain, amalgamation vendored in `src/vendor/sqlite/`.
- libuv — MIT, vendored in `src/vendor/libuv/` (event loop, processes, fs).
- luv — Apache-2.0 (© the luvit authors), libuv bindings for Lua.
- isocline — MIT (© Daan Leijen), the line editor; replaced linenoise, which
  had no Windows port.
- cJSON — MIT (© Dave Gamble), vendored in `src/vendor/`.
- libcurl — MIT/curl, fetched at configure time (pinned by SHA256) and linked
  statically. TLS is Schannel on Windows and mbedTLS (Apache-2.0) elsewhere.
- SDL3 — zlib, fetched at configure time (pinned by SHA256) and linked
  statically, so `boggart-studio` has no runtime SDL dependency at all.
- libpng 1.6.59 and zlib 1.3.2 — libpng/zlib licenses, pinned and linked
  statically into FreeType for installed color emoji bitmap strikes. Notices
  are in `THIRD_PARTY/libpng-LICENSE` and `THIRD_PARTY/zlib-LICENSE`.
- stb_truetype — public domain / MIT (© Sean Barrett), the glyph rasteriser,
  vendored in `studio/src/lib/stb/`.
- **rxi/lite** — MIT (© rxi). `boggart-studio` grew out of its C+Lua editor
  core and now owns it outright: renamed, re-themed, Lua 5.5, a widget layer,
  a font fallback chain, a line primitive and a chat-first layout it never had.
  `strict.lua` and several harness patterns in the CLI come from there too.
- `core/sketch.lua` is our own implementation of the hand-drawn geometry in
  **rough.js** (MIT, © Preet Shihn), by way of **rough-lua** (MIT, © Didier
  Willis), whose port I read closely before rewriting it. Both notices are kept
  in `studio/LICENSE-rough`; the algorithms are theirs, the code is ours.
- Unicode width data derived from Unicode 16.0.0 `EastAsianWidth.txt` and
  `emoji-data.txt` by `tools/genwidth.py`, following Markus Kuhn's `wcwidth`
  rules.
- Autocommands, extmarks and `:checkhealth` are ideas taken from **Neovim**;
  the welcome screen's shape is taken from **Claude Desktop**; the workflow
  builder's from **MindStudio**. No code from any of them.
- Loop mechanics studied from antirez/ds4.

## Licence

boggart is **source-available, not open source**: [Business Source License
1.1](./LICENSE) (`SPDX: BUSL-1.1`).

Read it, change it, run it — including commercially and inside your
organisation. The single restriction is that you may not offer boggart to third
parties as a competing hosted or embedded product. Every version converts
automatically to **GPL-3.0-or-later** on **2030-09-04**, or four years after that
version was first published, whichever comes first; that conversion cannot be
revoked.

Two notes on the parameters, because both were deliberate:

- The **Change License is GPL-3.0-or-later, not the GPL-2.0 the BSL template
  suggests.** boggart links Apache-2.0 work (luv, mbedTLS) and FreeType,
  neither of which is GPL-2.0-compatible, so a v2 conversion would arrive
  already broken. BSL's covenant asks for "GPL 2.0 or any later version", which
  v3 satisfies.
- Running boggart **for your own work is always permitted**, at any scale. The
  grant is aimed at someone reselling it as an agent service, not at users.

The third-party components listed above keep their own licences — this one
cannot and does not change them. Their notices are reproduced in [`LICENSE`](./LICENSE),
[`studio/LICENSE-lite`](./studio/LICENSE-lite) and
[`studio/LICENSE-rough`](./studio/LICENSE-rough), and must travel with any copy.

Contributions are taken under the [Developer Certificate of Origin](./DCO) —
`git commit -s`. See [CONTRIBUTING.md](./CONTRIBUTING.md).
