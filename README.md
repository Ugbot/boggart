# boggart

Boggart is a coding agent that runs on your own machine. It has a small C core
and a harness written in Lua, compiled into the binary. The agent loop, the
tools, the memory and the system prompt are all Lua, and the agent can read,
edit and hot-reload that Lua while it runs. When it needs a tool it does not
have, it can write one.

It comes as two programs built from one engine:

- **`boggart`** is the command line agent: a REPL, a full-screen terminal UI, a
  one-shot command for scripts, and a server.
- **`boggart-studio`** is the desktop app: the conversation, a code editor, a
  view of running agents, and terminal panes.

It works with Anthropic, OpenAI and a dozen other model providers, or with a
model server on your own machine. Sessions, memory and settings stay in a local
SQLite database.

![Studio's AGENT mode: a reply, a proposed diff and the approval buttons](docs/images/chat.png)

**Status.** Version 0.2.0, under active development. There are no published
releases yet, so you [build it from source](#build). The licence is
source-available ([BSL 1.1](#licence)), which is not an open source licence.

**Where to go next**

- [First run](docs/first-run.md): a tour that needs no account, plus platforms,
  recovery steps and known limits
- [Every way to drive Boggart](docs/driving.md): choosing between the CLI,
  HTTP, MCP and ACP
- [Release notes](docs/release-notes.md)

## What it does

### Works on code, and asks first

It reads, searches and edits files, runs commands, uses git, browses the web and
drives a headless browser. Before a tool that changes something runs, the
permission mode decides whether to ask you:

| mode | what runs without asking |
|---|---|
| `auto` | nearly everything; it still asks before touching files outside the workspace |
| `edits` | reading, and edits inside the workspace |
| `smart` (default) | reading, web pages, plans, memory and sub-agents; it asks before writes, edits and commands |
| `manual` | nothing |
| `chat` | no tools at all |

`/toolpolicy` sets a standing allow, ask or block for one tool. With nobody at
the terminal, a call that would ask is refused and reported. `boggart serve` can
hold it in an approval inbox instead.

Commands can also run inside an operating system sandbox that confines writes to
the workspace and temporary directories and blocks access to other machines. It
uses Seatbelt on macOS and Landlock on Linux; Windows has none. It is on by
default for unattended runs and off for interactive ones
([approvals](docs/approvals.md), [sandbox](docs/sandbox.md)).

### Extends itself

- **Tools.** `define_tool` takes a name, a schema and a Lua body. The tool
  exists on the next turn, for this session, this project or everywhere.
- **Skills.** A skill is instructions plus the tools they need, and can carry
  code that prepares the work and checks the result ([skills](docs/skills.md)).
- **The harness.** A built-in Lua module can be overridden by a file of the same
  name in the data directory, except the four that run before that directory is
  read: `boot`, `strict`, `ext` and `work`. If a reload meets a syntax error, the
  old code keeps running; at start-up the error stops Boggart. `boggart --safe`
  starts without any overrides, and `--reset` removes them.
- **Panels.** In Studio the agent can draw its own tab with a Lua `draw(ctx)`
  function. It runs in a restricted environment with no files, network or
  credentials.
- **Packs and native plugins.** [Packs](docs/extensions.md) are versioned Lua
  extensions. [Native plugins](docs/native-extensions.md) use a C ABI.

![The library: a tool the agent wrote, with its source, scope and usage](docs/images/library.png)

![A panel drawn by a Lua function](docs/images/panel.png)

### Runs several agents

Every conversation runs on the same scheduler, so any chat can hand work to
sub-agents and wait for them. Each has its own transcript, mailbox, skills and
permitted tools. They run concurrently, message each other over an internal bus,
and are journalled so an interrupted swarm can resume: `boggart swarm --resume`
goes on with the same coordinator and its unfinished workers, from their saved
transcripts ([how](docs/driving.md#a-swarm-that-was-cut-off)). The built-in agents are a
coordinator, planner, researcher, coder and critic. The cap is 16 at once unless
you set `BOGGART_MAX_AGENTS`. Children can also run on
[your other machines](docs/machines.md), with their approvals and their work
coming back to this one.

![Fleet: four agents, their state, and controls for the selected one](docs/images/swarm.png)

### Keeps work apart in threads

A [thread](docs/threads.md) is a conversation with its own git worktree and
branch. Every turn is checkpointed, and you can put the files and the
conversation back to any earlier turn. A thread can commit, push and open a pull
request. The terminal, Studio, the HTTP API and editors that speak ACP all see
the same threads.

### Holds terminals as well

BMUX is a terminal multiplexer with tabs and splits, built on Boggart's own
terminal emulator. It runs inside Studio, or on a server that you attach to from
a [terminal](docs/bmux-ctui.md) or [over ssh](docs/bmux-ssh.md). Other coding
agents can run in its panes and appear in the Fleet list beside Boggart's own.

![BMUX in Studio with three terminal panes](docs/images/bmux.png)

### Remembers

Memory is a full-text index in the local database, scoped to a project or
global. When a conversation nears the model's context limit it is summarised, or
with `--memory local` collapsed into a [graph](docs/graph-memory.md) whose
records can be brought back later.

### Works with other tools

| | |
|---|---|
| [MCP](docs/mcp.md) | connects to MCP servers over stdio, HTTP and SSE, with OAuth, and can act as one itself |
| [Claude Code](docs/use-what-you-have.md) | picks up the MCP servers and skills you already configured there |
| [ACP](docs/acp.md) | runs as an agent inside editors such as Zed, and in the [VS Code extension](docs/vscode.md) |
| [OpenAPI](docs/api-import.md) | turns a service's published API into tools |
| GitHub | [`boggart review`](docs/review.md) reviews a pull request; [`boggart build`](docs/build.md) takes an issue to a pull request with passing checks |
| [Slack](docs/slack.md) | answers mentions and takes approvals in a channel |
| [Telegram](docs/telegram.md), [DingTalk](docs/dingtalk.md) | the same in a chat or a group |
| [OpenTelemetry](docs/otlp.md) | exports traces to a collector |

### Also in the box

- [`boggart test`](docs/testrun.md): one verdict from a project's own test suites
- [a project tracker](docs/tracker.md): tasks, dependencies and acceptance criteria
- [`boggart story`](docs/story-model.md): books, chapters and prose style checks
- [teams](docs/team.md): shared skills, roles, secrets and handoffs through a hub
  one of you runs; that page lists what is still open
- [learned workflows](docs/workflow-ui.md): repeated work compiled into Lua; off
  by default, and a learned workflow stays inactive until it is promoted

## Build

You need CMake 3.24 or newer, Ninja and a C and C++ compiler. The first
configure downloads its dependencies, each pinned by SHA-256.

```sh
git clone https://github.com/Ugbot/boggart
cd boggart
cmake -B build -G Ninja
cmake --build build          # writes ./boggart and ./boggart-studio
./boggart doctor             # checks the install and says what is missing
```

Changes are tested on macOS before they reach `main`. Linux is checked from
time to time in a container ([records](docs/research/qualification/README.md)).
There is a workflow for macOS, Linux and Windows, but GitHub Actions is switched
off for this repository, so treat Windows as untested for now.

On Linux, Studio also needs the X11, Wayland and OpenGL headers; [the CI
file](.github/workflows/ci.yml) has the package list. Without SDL3 only the
command line program is built.

| option | default | effect |
|---|---|---|
| `BOGGART_BUILD_APP` | on | build Studio |
| `BOGGART_SDL_FROM_SOURCE` | on | fetch SDL3; turn it off to use the system's |
| `BOGGART_VOICE` | off | voice input with whisper.cpp, and [talking with the chat](docs/voice-talk.md); on macOS, system audio too when built with SDK 14.2 or later |
| `BOGGART_ZMQ` | off | the ZeroMQ transport |
| `BOGGART_STATIC` | off | a [fully static Linux binary](docs/static-build.md), without Studio |

The Lua, fonts and third-party libraries are linked into each binary, so you can
copy one elsewhere and run it. There is one exception: if CMake finds `libssh2`
on the build machine, which it will if Homebrew installed it, curl links to it
dynamically. Configure with `-DCURL_USE_LIBSSH2=OFF` to prevent that.

## Use

Set a key, or start `boggart` and use `/auth` and `/model` to choose a provider
or a local server. Studio's welcome screen does the same.

```sh
export ANTHROPIC_API_KEY=...
./boggart                          # interactive REPL
./boggart --tui                    # full-screen terminal UI
./boggart -p "fix the failing test"            # one task, then exit
./boggart -p "..." --output-format json        # the same, for a script
./boggart swarm "survey the parser and propose a cleanup"
./boggart serve                    # HTTP API, webhooks and approvals
./boggart thread --help            # threads from a shell
./boggart-studio ~/code/project    # the desktop app, opened on a project
```

The default model is `claude-opus-5-5`. To use a local server, point
`ANTHROPIC_BASE_URL` at it and say which protocol it speaks with
`ANTHROPIC_WIRE` (`anthropic`, `openai` or `responses`). `ANTHROPIC_API_KEY` goes
with it over the `anthropic` wire when the host is no known provider's; a
server on this machine reads `LOCAL_API_KEY`.

In a conversation, `/help` lists the commands and `@path` mentions a file. In the
full-screen UI and Studio, `!command` runs a shell command without the model and
Shift-Tab changes the permission mode. `/until <check> :: <task>` keeps working
until a shell command succeeds, and `/goal split GOAL; TASK; TASK; verify CMD`
gives each task to an agent of its own and merges what passes review. In a
terminal, while agents run, Ctrl-C cancels, `p` pauses and `k` stops the newest.

`boggart --help` lists the commands, the flags and the main environment
variables. [Run settings](docs/run-settings.md) covers effort, context window,
memory tier, tool lists and timeouts.

### Studio

The menu bar switches between four modes. **AGENT** is the conversation, with
files as tabs beside it. **EDIT** is the code editor, with optional
[vim-style editing](docs/vim.md). **FLEET** lists every running agent, with
controls to prompt, pause, approve or stop one. **BMUX** is the terminal
workspace. Right-to-left and complex scripts such as Arabic, Hebrew and
Devanagari are shaped properly, using your system's fonts where the built-in ones
lack the letters.

The conversation and the agents in the screenshots above are staged by
`tools/uireadme.lua`, which calls no model. The rest of each window is live.

## Where your data lives

Everything is in one directory, `~/.boggart` on macOS (or wherever
`BOGGART_HOME` points): the database, your Lua overrides, history and
credentials. Linux and Windows use their usual locations on a new install.

Stored API keys are encrypted with a master key kept in a separate file, or in
the macOS Keychain if you choose. This protects copies of the file. An agent
with a shell on your machine can still read both. Upgrades copy the database
before migrating it, and a damaged one is moved aside and kept.
[The data directory](docs/data-directory.md) has the details.

Boggart has no analytics service. It records run statistics in the local
database, and exports them only if you configure an OpenTelemetry collector.
Requests go to the model provider you chose, and to whatever the tools you allow
contact.

## How it is put together

```
src/            the C core: HTTP, SQLite, processes, event bus, MCP client,
                terminal emulator, OS sandbox, HTTP server
src/vendor/     Lua 5.5, SQLite, libuv, luv, isocline, cJSON, tree-sitter,
                miniaudio, stb
lua/            the harness, compiled into the binary
  boot.lua        start-up, the overlay loader, the REPL
  api.lua         model requests and the turn loop
  tools.lua       the built-in tools
  perm.lua        permission modes
  sched.lua       the agent scheduler; thread.lua is one agent
  store.lua       the database
  skills/ agents/ the built-in skills and agents
  bmux/ terminal/ tui/ story/ learning/ testrun/   larger subsystems
studio/         the desktop app: SDL window, renderer, and its Lua in data/
docs/           reference documentation and design notes
tests/          the test suites
editors/ sdk/ packs/ examples/    VS Code and Claude Code plugins, a Python
                client, bundled packs, sample workflows and a CI job
```

The C core handles bytes, processes and the operating system. Anthropic, OpenAI
and other protocols, the turn loop and every policy decision are in Lua. Tool
failures go back to the model as ordinary results, so it can try again. A turn
that is still calling tools after 80 rounds is stopped and reported as a failure.

Two smaller mechanisms are worth knowing about when you extend it:
[event handlers](docs/events.md#handlers-in-lua), which run your Lua when
something happens, and the optional [tier ladder](docs/jev-ladder.md), which
answers small decisions with rules or a small typed judge before asking the chat
model. The ladder is off by default.

[Extending Boggart](docs/extending.md) is the map for writing tools, skills and
plugins.

## Test

```sh
ctest --test-dir build --parallel 4 --output-on-failure
ctest --test-dir build -L quick          # the faster subset
ninja -C build core-parity               # both programs share one core
ninja -C build ui-check ui-bench         # these open a window
```

Suites run against a throwaway home directory. `core-parity` runs both binaries
and fails if their version, API, prompt, limits, paths or tools differ.

[CONTRIBUTING.md](CONTRIBUTING.md) covers the rest. Contributions are taken under
the [Developer Certificate of Origin](DCO), so sign commits with `git commit -s`.

## Licence

Boggart is source-available under the [Business Source License 1.1](LICENSE)
(`BUSL-1.1`). You may read it, change it and run it, including commercially and
inside your organisation at any scale. You may not sell it to third parties as a
competing hosted or embedded product; the additional use grant in the licence
has the exact terms.

Each version becomes **GPL-3.0-or-later** on 2030-09-04, or four years after
that version was first published, whichever comes first. The change licence is
GPL 3 because Boggart links Apache-2.0 code, which GPL 2 does not allow.

## Credits

`boggart-studio` grew out of [rxi/lite](https://github.com/rxi/lite) (MIT), and
`strict.lua` and several harness patterns come from it too. The terminal
emulator ports modules from [Ghostty](https://github.com/ghostty-org/ghostty)
(MIT). The hand-drawn diagrams follow the algorithms of rough.js (MIT, Preet
Shihn) by way of rough-lua (MIT, Didier Willis). The agent loop was studied from
antirez's ds4, and the event handlers from Neovim's autocommands.

| component | licence |
|---|---|
| Lua, libuv, isocline, cJSON, tree-sitter | MIT |
| luv, mbedTLS, the Roboto fonts | Apache-2.0 |
| SQLite | public domain |
| curl | curl licence |
| SDL3, zlib | zlib licence |
| libpng | libpng licence |
| FreeType | FreeType licence |
| HarfBuzz | Old MIT |
| stb, miniaudio | public domain or MIT |
| whisper.cpp (`BOGGART_VOICE`) | MIT |
| ZeroMQ (`BOGGART_ZMQ`) | MPL-2.0 |

Notices are in [LICENSE](LICENSE), [THIRD_PARTY](THIRD_PARTY),
[studio/LICENSE-lite](studio/LICENSE-lite) and
[studio/LICENSE-rough](studio/LICENSE-rough), and must travel with any copy.
