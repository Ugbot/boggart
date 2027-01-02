# boggart — control surfaces, and the C/Lua line

**Snapshot: 2026-09-04.** What boggart can be *controlled through*, what it can
be *woken by*, and — the question this document exists to answer precisely —
**which parts of that are C, which are Lua, and why each C part has to be C.**

The companion documents: [`comparisons.md`](./comparisons.md) is the field
study, [`feature-gaps.md`](./feature-gaps.md) is the ranked backlog,
[`peers.md`](./peers.md) is the product snapshot. This one is the architecture
rule and the ledger that follows from it.

---

## 1. The rule

boggart's whole thesis is that the harness is rewritable at runtime. Every line
that is C is a line the agent **cannot** rewrite, so C is not where code goes to
be fast or tidy — it is where code goes to be **impossible to route around**.
Something belongs in C only if at least one of these is true:

1. **Lua cannot express it.** Sockets, syscalls, the event loop, process
   control, entropy, terminal control, pixels. No amount of self-modification
   adds a listening TCP port to a language with no sockets.
2. **It must be non-negotiable.** An enforcement point that the agent's own
   mutable Lua could edit is not an enforcement point. This is the existing
   house rule — `sys.rmtree` refuses `/` in C, `proc.run` bounds its output in
   C, `getenv` refuses secret-ish names in C — applied consistently.
3. **The cost is structural.** A hot path where the per-call overhead is the
   feature: glyph rasterisation, the dirty-rect cache, the pub/sub bus.

And the converse, which matters just as much: **anything that a reasonable
person would want to change should be Lua.** Routes, policy tables, payload
shapes, schedules, prompts, panels, skills, what a trigger means. If it is in C
and it is none of the three things above, that is a bug in the design, not a
detail.

The test for a proposed C addition is one sentence: *"what breaks if the agent
rewrites this?"* If the answer is "nothing, it just behaves differently", it is
Lua.

---

## 2. The ledger

Every C module in `src/`, why it is C, and what would be lost if it were not.

| Module | What it is | Why C | If it were Lua |
|---|---|---|---|
| `lauth.c` (routing) | the credential for the endpoint a request is **actually going to** | (2) the key must never be readable from Lua: Lua names a url, C picks the key | a fleet spanning two providers would send one's key to the other's host |
| `lserve.c` | **inbound control plane**: TCP listen/accept, HTTP/1.1 framing, SSE pump, bind rule, token check | (1) Lua has no sockets; (2) the loopback-default and the constant-time token compare must not be editable | there would be no inbound at all — and an auth check the agent can rewrite is decoration |
| `lwebpush.c` | the encryption of one Web Push message (RFC 8291) | (1) mbedTLS; (2) the key made for each message stays out of Lua | no push: its messages must be encrypted |
| `lhttp.c` | outbound HTTP + SSE streaming (libcurl) | (1) TLS and sockets | no model calls |
| `lsys.c` | fs, exec, paths, globs, process caps — **with the refusals in it** | (1) syscalls; (2) `rmtree` refusing `/`, `getenv` refusing secrets | the capability boundary would have a hole in exactly the places it matters |
| `ldb.c` / `lrepo.c` | SQLite store; the semantic data API behind a vtable | (1) the C library; (3) every session write | slower, and the store's integrity rules become suggestions |
| `lswarm.c` | agent mailboxes and topics (on `lbus.c` queues), the **journal** write-through | (2) the journal is the audit record; (3) hot | a self-modifying agent could edit its own audit trail |
| `lbus.c` | messaging fabric: pub/sub + work queues, one mutex, cross-thread safe | (1) threads and mutexes; (3) hot | no worker threads could publish |
| `lmcp.c` | MCP client: stdio + Streamable HTTP + legacy SSE, both protocol generations | (1) subprocess pipes and sockets | no MCP |
| `lworker.c` | real OS worker threads, each with its own Lua state | (1) threads | cooperative concurrency only |
| `lgit.c` | git plumbing, checkpoints confined to `refs/boggart/` | (2) the ref-prefix confinement is enforcement | an agent could write any ref, including yours |
| `lauth.c` | credential storage and endpoint/wire resolution | (2) credentials | keys reachable from generated tool code |
| `lvoice.c` (+ `voice_systap_mac.m`) | whisper.cpp + audio capture, mic or system audio (opt-in) | (1) audio devices, the Core Audio process tap; (3) resampling on the IO thread | no voice |
| `lstation.c` | LLM Station's ZMQ wire (opt-in): DEALER frames, msgpack envelope, correlation, deadlines | (1) libzmq sockets; (2) the frame layout and the ack-holds-the-handle rule are protocol facts, not policy — get them wrong and calls hang or results vanish silently | no native station transport; the MCP detour and its latency come back |
| `lterm.c` / `termctl.c` / `ltermctl.c` | tty control, line editing, the full-screen cell grid | (1) termios/ioctl; (3) per-keystroke | no TUI |
| `lmem.c` | memory/FTS5 surface | (3) hot; (1) the C library | slower search |
| `jwriter.c` | lock-free journal ring buffer | (3) hot; (1) atomics | dropped records under load |
| `bogembed.c` | the baked-in Lua and the shared `boggart_open_libs` | (1) it *is* the embedding | no single-binary story |
| `studio/src/*` | renderer, rencache, fonts, assets | (1) GPU/FreeType/SDL; (3) every frame | no window |

**Deliberately NOT in C**, and the reasons are the mirror image:

| Surface | Where it lives | Why not C |
|---|---|---|
| The agent loop, streaming, tool dispatch, compaction | `lua/api.lua` | the thing most worth rewriting |
| Permission **policy** — rules, guards, agent narrowing | `lua/perm.lua` | a policy table is data, and people must be able to read and change theirs |
| Control-plane **routes** | `lua/control.lua` | endpoints change weekly; a compiled-in route list would be a different project |
| **Triggers** — schedules, event bindings, what firing means | `lua/triggers.lua` | "every 5 minutes" is not a syscall |
| Tools, skills, agents, prompts, panels | `lua/*`, `lua/skills/*` | the self-extension story |
| Studio menus, views, keymap | `studio/data/**` | discoverability is content, not machinery |

---

## 3. What shipped in this pass

### 3.1 Permission policy engine — Lua (`lua/perm.lua`)

The four modes (auto/smart/manual/chat) answered *how much should it ask?* and
nothing else, so "git is fine, never touch `~/.ssh`" had nowhere to live. Rules
add the missing axis — **which call** — as plain data:

```lua
permissions = {
  ["*"] = "ask",
  bash  = { ["*"] = "ask", ["git *"] = "allow", ["sudo *"] = "deny" },
  edit  = { ["src/**"] = "allow", ["~/.ssh/**"] = "deny" },
  read  = { ["**/.env"] = "deny" },
}
```

Resolution, first answer wins: an explicit per-tool entry (the runtime
`tool_policy`, then the persisted Allow/Ask/Block table below) → a guard
verdict → a rule match (last match wins; a tool's own table beats a tool-name
glob such as `mcp__panel__*`, which beats `"*"`) → the mode enum, unchanged.
A `bash` rule is matched against every command on the line: an allow has to
cover them all (docs/policy.md, "Rules of your own").
Tool names in `tool_policy` and rules may be globs (see docs/policy.md). Three
guards ship on by default because every peer has them and boggart had none:
**secrets** (`perm.SECRETS`: `.env`, ssh keys, `.aws/credentials`,
`.git-credentials`, `gh`'s `hosts.yml`, docker and kube configs and the like,
matched on the path as written and where it really lands — denied, and no rule
can open them), **outside the workspace** (asks), and **doom loops** (the same
call, with the same arguments, three times running asks). Two more refuse what no rule should allow: a
path tool aimed at a FIFO, socket or device is denied (opening one blocks the
agent), and a `kv`/`sql` write to a `config.*` key asks.
`st.guards = false` turns them off per project.

Two properties are load-bearing. **Segmentation follows the subject, not the
pattern**: `*` stops at `/` for a path and crosses it for a shell command, so
`src/*` means one directory level and `sudo *` still matches `sudo rmdir /tmp/x`.
And **an agent may narrow what it inherited, never widen it** — a sub-agent
profile can turn allow into deny, never the reverse, which is what makes a
per-agent profile a safety property instead of a suggestion.

The invariant that keeps this additive: **with no rules configured, every
decision is exactly what the mode enum gave before.** `tests/perm.lua` asserts
that across all four modes and five tools.

### 3.2 A veto channel — Lua (`lua/events.lua`)

`events.emit` notifies and discards every return value, which is right for an
observer and useless for a gate. `events.ask(name, data)` dispatches the same
handlers and returns the **first non-nil answer**, so a hook can refuse:

```lua
bog.events.on("tool:authorize", function(_, ev)
  if ev.tool == "bash" and ev.input.command:match("push %-%-force") then
    return { deny = true, reason = "this repo forbids force-push" }
  end
end)
```

The invocation gate calls this channel with `fail_closed=true`: every veto
is considered, and a throwing or over-budget authorizer refuses admission.
The reason reaches the model in the `permission_error`. Observation handlers
remain on `tool:before`; existing veto handlers must move to `tool:authorize`. This is Claude Code's `PreToolUse` exit-2 idea, in
the language the harness is written in.

Both `emit` observers and `ask` gates have a five-million-Lua-instruction
callback ceiling. An ordinary callback error or local ceiling trip is reported
without stopping later observers; an exhausted enclosing execution budget
propagates instead of being swallowed by event isolation. The limit is not a
wall-clock or native-call timeout, so handlers must remain non-blocking and
must not yield.

### 3.3 The inbound control plane — C transport + Lua routes

**C (`src/lserve.c`, ~600 lines).** `uv_tcp` listener on the existing loop,
HTTP/1.1 request framing (request line, headers, `Content-Length` body — no
chunked, no pipelining, because every feature parsed is a feature that can be
malformed at you), SSE keep-alive and broadcast, size caps, `uv_random` tokens.
It also does WebSocket upgrades (RFC 6455): a route that returns
`"websocket", fn` gets a socket whose whole messages arrive as
`fn("message", id, data, binary)`, and answers with `srv:ws_send(id, data)`.
C owns the handshake and the framing rules a peer can break: the token is
checked before the upgrade (a tokenless upgrade is 401, never 101; a browser
may send it as `?token=`), client frames must be masked (1002), messages over
`ws_max_message` are 1009, invalid UTF-8 text is 1007, ping gets pong,
`srv:ws_revoke(token_id)` closes a scoped token's sockets with 1008 and ends
its event streams, and `srv:stop()` closes every socket with 1001. Which paths upgrade is Lua's.
Plus the two rules that must not be Lua:

- **loopback by default**, and a non-loopback bind **with no token is refused
  outright** — in C, with a message, not a warning in Lua;
- the bearer token is compared in **constant time**, before any route is
  reached, so no route can forget to check it.

**Lua (`lua/control.lua`).** The routes, and nothing else:

| Route | What it does |
|---|---|
| `GET /health` | version, mode, model, session, fleet size, client count, integration status |
| `GET /integrations` | MCP servers (name, source, state, tools), station link, tracker backend, and the one-line summary the cTUI status row shows; never an env, header, token, command or URL value |
| `GET /routes` | describes itself — a control plane you must read the source of is not one |
| `GET /tools` | the live registry |
| `GET /sessions`, `GET /sessions/search?q=&limit=` | recent sessions; the ones whose title or transcript matches |
| `GET /sessions/:id` | its messages, oldest first: `?since=` (how many you have) and `?max_bytes=` (1 MB, at most 8), with `next` and `more`; a message over the cap is named with its size, not sent |
| `POST /sessions/:id/resume` | make it the active session, in its thread's worktree when it has one; 409 while a turn runs or another process has it |
| `POST /sessions/:id/model` | `{model}` for that session only; a model that is in neither the catalog nor the presets is a 400 |
| `POST /models/default` | `{model}` for new sessions, agents and threads; the active session keeps its own (`POST /model` changes both) |
| `GET,POST /permissions` | read or set the mode **and the rule table**, over the wire |
| `GET,POST,PUT /permissions/tools` | read, set one entry of, or replace the persisted per-tool Allow/Ask/Block table |
| `GET /agents`, `POST /cancel` | the live fleet, each agent with its `skills` and, for those from a pack or a team, `skill_sources`; stop it |
| `POST /prompt` | queue a turn (async — watch `/events`); `thread` runs it in a thread, `sid` in a session (`"new"` starts one) |
| `/threads…` | the thread loop every client shares: open, prompt, approve, cancel, diff, commit, push, archive, remove; contract in [serve-threads-api.md](serve-threads-api.md) (threads/1) |
| `POST /hooks/<name>` | **an outside event becomes `hook:<name>`**; a GitHub delivery also becomes `hook:github.<event>` |
| `GET,POST,DELETE /triggers…` | schedules and event bindings |
| `GET /runs`, `GET /runs/<id>`, `POST /runs/<id>/cancel` | code-mode runs: list, one with its output, stop it ([be-driven.md](be-driven.md#watching-runs-runs-bbone-175)) |
| `GET /tools/saved…`, `POST /tools/saved/<scope>/<name>/publish` | the tools agents saved, their revisions and diffs; ask to publish one, answered in the approval inbox ([workflow-ui.md](workflow-ui.md#private-and-shared-tools-publish-and-removal)) |
| `GET /trace`, `GET /trace/<invocation_id>` | recorded tool calls as a tree, one with its arguments and result ([invocation.md](invocation.md#reading-it-the-trace-bbone-181)) |
| `GET /events` | SSE: every event on the bus, live; `?topics=` globs filter, `Last-Event-ID` replays ([events.md](events.md)) |

**Static mounts.** `control.static(prefix, dir, {public=, index=, page=})` serves the
files under `dir` at `prefix` (`/ui` covers `/ui` and `/ui/...`, never `/uix`);
`control.unstatic(prefix)` removes it. GET and HEAD only (anything else is
405). The bare prefix redirects to `prefix/`, a path ending in `/` serves
`index` (default `index.html`, `false` for none) with `Cache-Control:
no-store`, and a file is served only if its real path lies inside the mount's
real directory, so `..` (encoded or not) and symlinks out of it are 404. A
mount owns its prefix: routes under it are not reached. A **public** mount is
the one exception to the token rule, and C draws it: Lua hands the listener
the public prefixes (`srv:set_public`), and C lets a tokenless GET/HEAD under
one through as `req.authenticated = false`; such a request reaches the
mount's files and no route. With no public mount every tokenless request is
401 as before. `GET /routes` lists mounts (prefix, public, index, page; never
the directory).

A mount made with `page = "<name>"` is a page for a person to open. `boggart
serve` prints `<name>: <address>` for each one that is mounted and has its
index file, and Studio's `service:copy-url` copies the first; the address
carries the token in its fragment where the token itself may be shown. Mount it
in `serve:starting`, so that it is there when the banner is written. A build
with no such page prints no address for one.

**Lifecycle events.** `serve:starting {control, server, url}` fires after the
socket is bound and before any request is answered, so a handler can add
routes and mounts that exist for the first request (the payload holds live
objects; it is for in-process handlers). `serve:started {url,
authenticated}` follows. `serve:stopping {url}` fires when stop begins, while
routes, streams and the token still exist; `serve:stopped {}` after the
listener closes. `serve:revoked {binding}` fires once per serving session when
the control client's authority is revoked.

**Signed webhooks.** A hook with a secret accepts only a body signed with it,
GitHub's way: `X-Hub-Signature-256: sha256=<hex HMAC-SHA256 of the raw body>`.
A missing, wrong or doubled signature is a 401 and no event fires. Because a
webhook sender cannot hold a bearer token, a correctly signed `POST
/hooks/<name>` needs none: C asks the Lua verifier and lets it in with scope
`hook`, which reaches that route and no other. The secret is read, first found
wins, from `$BOGGART_HOME/serve/hooks/<name>.secret` (that hook only),
`BOGGART_HOOK_SECRET_FILE` or `BOGGART_HOOK_SECRET` (every hook). A hook with
no secret behaves as before: the bearer alone admits it.

When the request carries `X-GitHub-Event`, `hook:github.<event>` is emitted
too, with `{ name, event, action, ref, repository, sender, delivery, verified,
body }` (`repository` is `full_name`, `sender` is the login). So `{ on =
"hook:github.pull_request" }` binds a trigger to every PR a repository's
webhook reports.

**A webhook that starts `boggart review` or `boggart build`.** A trigger whose
`run` is a table runs one of those two commands on the serve's own machine, in
a clone you name, instead of queueing a prompt (`lua/triggerrun.lua`, test
`tests/trigger_github.lua`). Nothing is started until you set one:

```sh
# one secret, given to the serve and typed into GitHub's webhook form
mkdir -p ~/.boggart/serve/hooks && openssl rand -hex 32 > ~/.boggart/serve/hooks/github.secret
chmod 600 ~/.boggart/serve/hooks/github.secret

# review every pull request that is opened or pushed to
curl -X POST -H "Authorization: Bearer $TOKEN" $SERVE/triggers -d '{
  "name": "reviews", "when": {"on": "hook:github.pull_request"},
  "run": {"command": "review", "repo": "/src/app", "github": "me/app", "args": ["--swarm"]}}'

# work every issue that is given the label boggart-build
curl -X POST -H "Authorization: Bearer $TOKEN" $SERVE/triggers -d '{
  "name": "builds", "when": {"on": "hook:github.issues"},
  "run": {"command": "build", "repo": "/src/app", "github": "me/app", "args": ["--verify", "make test"]}}'
```

On GitHub, add a webhook with the payload URL `https://<your serve>/hooks/github`,
content type `application/json`, that secret, and the events *Pull requests*
and *Issues*. The serve has to be reachable from GitHub (a tunnel or a proxy
with TLS), and `gh` has to be signed in as the user the serve runs as.

| Field of `run` | |
|---|---|
| `command` | `review` or `build` |
| `repo` | the clone the command runs in, an absolute path |
| `github` | `owner/name`: deliveries for any other repository are ignored |
| `args` | the command's own options ([review](review.md), [build](build.md)); a build needs `--verify`. Name a model with `--model`, or the configured default is used, not the model `boggart serve --model` was given |
| `label` | build: the label that starts one (default `boggart-build`) |
| `forks` | review: `true` reviews pull requests from forks too, which lets a stranger spend your model's time |
| `timeout_s` | 60 to 21600; default 1800 for a review, 7200 for a build |

*What starts one.* A review: a pull request opened, reopened, pushed to or
marked ready, that is open, not a draft and not from a fork. A build: the label
being put on an open issue, which on GitHub needs triage rights. The delivery
must be signed. It decides the number and nothing else. Any other delivery is
skipped, with the reason in the trigger's `last_skip`.

*What it may do.* The trigger is not a permission. The start is judged as the
`bash` call an agent would make for the same command, such as `boggart review
7 --swarm`: in smart, accept edits and manual mode it waits in the approval
inbox (for `BOGGART_SERVE_PARK_TIMEOUT` seconds, default 600), chat mode
refuses it, and `BOGGART_HEADLESS_POLICY=deny` refuses it without asking.
To let it run unattended, name the command in `~/.boggart/lua/permissions.lua`
and restart the serve:

```lua
return { bash = {
  ["boggart review * --swarm"] = "allow",
  ["boggart build * --verify 'make test'"] = "allow",
} }
```

"Always" on such an ask allows that one start only; "block" turns the trigger
off. A build's agent then works under the fixed permissions a build has from a
terminal ([build](build.md)). Setting a trigger of this kind needs the
serve's own token: a paired or scoped token gets a 403. The command does not
see the hook's secret or the serve's token.

*Bounds.* Two commands run at once and sixteen wait; past that a delivery is
refused, which `GET /triggers` shows as the trigger's `error`. A pull request
or issue has one at a time, and a newer push takes the place of a review still
waiting. A delivery whose run is queued, running or done starts no second one.
One that failed, was refused or was cut off by the serve stopping
(`interrupted`) is started again by *Redeliver* on GitHub, not by itself.
Removing the trigger, or turning it off, stops what it has running.

`GET /triggers` lists the last ten runs of each such trigger with their state,
exit code and the end of their output. `trigger:delivered {name, run, command,
number}` says one was queued and `trigger:done {name, run, command, number, ok,
state, why?, exit?}` that it is over.

### 3.4 `boggart serve` — the daemon

The always-on mode every comparison study kept naming as the missing piece.
`boggart serve [--port N] [--host H] [--token T]` stands up the same runtime as
every other mode, keeps the process alive, restores persisted triggers, and
serialises inbound prompts through one queue.

One design note worth keeping: **the daemon is a scheduler actor, not a uv timer
callback.** A turn yields (on HTTP, on a subprocess), and yielding is only legal
inside a coroutine the scheduler drives — running a turn from a timer callback
re-enters `uv.run` and kills the process on its first job (it did, before this
was fixed). As an actor it yields like any other agent, and because it never
returns, `sched.run` keeps turning the loop, so the C listener keeps accepting
while a turn is in flight.

### 3.5 Triggers — Lua (`lua/triggers.lua`)

What starts work when nobody is typing. A trigger names an occasion and what to
do about it:

```lua
triggers.add("nightly",  { at = "09:00" },     "summarise yesterday's commits")
triggers.add("poll",     { every = 300 },      "check the deploy queue")
triggers.add("on-push",  { on = "hook:push" }, "review the pushed diff")
```

`every` and `at` are clock-driven from **one** uv timer (a hundred schedules
should not be a hundred handles); `on` binds any event, which includes every
webhook that arrives through the C listener. String bodies queue a prompt
through the same door a human or a webhook uses — a timer callback is not a
place to spend minutes. String-bodied triggers persist in the store and are
restored on start; function bodies are honestly dropped rather than half-saved.

### 3.6 Studio discoverability

"Some features are too hard to find" turned out to be measurable: **248
commands, 76 in a menu.** Recipes, voice, agent-authored panels, the library's
verbs, project search and the swarm controls were reachable only if you already
knew the keystroke — and three menu rows pointed at commands that did not exist,
which draw fine and do nothing.

Now **101 menu rows and every one of the 81 product-surface commands reachable**,
including a new **Service** menu for the control plane (start / stop / status /
copy URL). `ninja ui-discover` keeps it that way: it fails on a dead menu row,
and on any `agent:`/`studio:`/`shell:`/`service:`/`automations:`/`library:`/
`swarm:` command with no menu home unless it is listed as internal *with a
reason* (in-widget editing keys; clipboard verbs already in Edit).

### 3.7 Structured returns, budgets and per-agent profiles — Lua

Three things that turn fan-out from a demo into something a coordinator can
actually drive, all on `spawn`:

```lua
spawn{
  task   = "review the auth change",
  schema = { type = "object", required = { "verdict", "findings" } },
  budget = 40000,                                  -- output tokens
  perms  = { bash = { ["*"] = "deny" } },          -- a read-only reviewer
}
```

- **`schema`** — the child must end its reply with a matching JSON object. The
  check is part of the **exit contract**, not a parse-and-hope: a prose-only
  answer fails and the existing bounded retry feeds the failure back and asks
  again. The parsed object rides the bus to the parent as `result`, so a
  coordinator branches on a value instead of re-reading English. Extraction is
  last-object-wins with a real brace scanner that respects string literals and
  escapes — models narrate before they answer, and a `}` inside a command string
  must not end the object.
- **`budget`** — output tokens for that child. `api.lua` already enforced
  `token_budget` and reported `stop = "token_budget"`; the only thing missing
  was a way for the coordinator to *set* it per child. A runaway worker can no
  longer spend the whole run.
- **`perms`** — a permission profile for one child. The skill allowlist answers
  *may this agent use this tool*; a profile answers *may it make this call*. It
  can only **narrow** what the run already permits (`perm.decide` takes the
  stricter of the two), so a spawn can never hand a child more authority than
  the coordinator has. That direction is the whole point.

### 3.8 Per-agent and per-call models — C credential routing + Lua routes

`model` was per-session, but the endpoint, the wire and the key were **global**,
so "use a different model" only worked if the other model happened to live on
the same server behind the same protocol. A fleet could not put a cheap local
critic next to a strong cloud coder — the obvious thing to want the moment there
is more than one agent.

A **route** is the whole destination — `{ model, url, wire }` — resolved per
request rather than read from global state:

```lua
spawn{ task = "review this diff", model = "ds4" }        -- a whole provider, in one word
spawn{ task = "rename the symbol", model = "cheap" }     -- somewhere else entirely
route.resolve("ds4/deepseek-v4-pro")                     -- that endpoint, a specific model
```

A spec may be `nil` (unchanged behaviour), a bare model id (same endpoint), the
name of an endpoint **preset** — which already bundled exactly this trio — or
`preset/model-id`. An unknown name is treated as a model id rather than an
error, because failing a turn over a typo is worse than letting the endpoint say
it does not know that model. The effort saved in a preset is used for a turn
routed to it when neither the call nor the session (nor a child's parent) set
one.

**`/model <preset>` asks before it switches.** It requests the endpoint's
`/v1/models` (2 seconds) and stays where it is when there is `no answer from
<url>`, when the answer is not a model list (`not an LLM endpoint`), or when a
local server's list does not have the preset's model (`not served at <url>`). A
remote endpoint that answers with an error status is accepted, since not every
hosted service publishes a list, and so is a model its list does not have, with
a note: the list may be one page of several, or name only the dated id behind an
alias.
`/endpoint <preset>` switches without asking.

**Presets from another program.** `boggart config set presets.catalog <file>`
names a JSON file in the shape of `presets.json`, and an extension can call
`require("presets").register_provider(name, fn)` with a function returning the
same table. Their entries are merged read-only under the user's own (a user
preset of the same name wins) and never written to `presets.json`. An entry may
say `"active": true` or `false`; without it `/endpoint` lists it as `unknown`.

**The C part, and why it had to be C.** `boggart_auth_header()` derived the
credential from the *globally configured* base URL. That is fine with one
endpoint and wrong with two: a fleet spanning a local port and a cloud host
would have sent one provider's key to the other's server. `lauth.c` already
warned about exactly this — *"a stored provider can disagree with the URL the
request is actually going to, and that disagreement is invisible at exactly the
moment it matters"* — so `boggart_auth_header_for(url, wire)` is the correctness
fix and the feature at once. It stays in C for rule 2: **the key must never be
readable from Lua**, so Lua names a destination and C picks the credential
registered for it. The store was already keyed per provider; nothing new is
stored.

Two things fall out for free. **Compaction gets the cheap seat**: summarising a
transcript is bookkeeping, not judgement, so if a `cheap` (or `fast`) preset
exists the summary goes there while the conversation stays put — the one place
per-call routing pays for itself on every long session. And `GET /models` on the
control plane reports the current destination, the utility route and every named
one, so a client can see where each agent is pointed. It reads `presets.json`
on every call, so an edit to that file shows at once; a running serve watches
the file and sends `models:changed` on the event stream, so a client knows to
ask again.

Precedence, once, because it is the whole contract: **what this call asked for**
(`opts.model` / `opts.route`) → **what this agent was given** (`sess.route` /
`sess.model`, from `spawn{model=}` or the agent's own spec) → **the configured
endpoint**. With nothing specified anywhere, every request goes exactly where it
went before.

### 3.9 The model catalog — DB-backed, C-enforced, JSON-portable

Adding Grok used to mean knowing that xAI is at `https://api.x.ai/v1`, speaks
the OpenAI wire and wants a Bearer token, and typing all four into a preset.
Adding GLM also meant knowing Z.ai's Anthropic-compatible endpoint takes a
**Bearer** token rather than `x-api-key` — a combination nothing in the code
could express, because the header shape was derived from the wire.

**The store is the truth.** Three tables (`providers`, `models`, `roles`) with
their schema beside every other table in `lua/store.lua`, and their operations
in C (`src/lrepo.c`) on the existing vtable seam. Rows rather than a blob
because "which models do vision above 500k context" is then a query, the agent
can already read and edit them through the `sql`/`kv` tools it has, and
telemetry can join against them. **JSON is the exchange format**, not the store:
`boggart models import|export|refresh`, with the baked `lua/models.json` seeded
on first open — so the seed, the export and an import are one format.

**One key can only go where it was registered.** The catalog's `key_slot` is
not just configuration: `boggart_auth_header_for(url, wire, slot, style)` reads
the `providers` table and **refuses** a (host, slot) pair nothing registers,
returning no credential rather than the wrong one. Lua may route anywhere; it
cannot take a key along. Stated honestly, this stops a routing mistake and a
single confused request, and makes the mapping auditable — it is not a wall
against an agent that first INSERTs a provider row, which is what tool
permissions are for. `auth.slot_allowed(url, slot)` exposes the predicate (never
the key) so the property is testable, and `tests/catalog.lua` asserts it.

Two defects fell out of building it, both pre-existing and both now fixed:
`provider_of()` derives a credential slot from the host's second-to-last label,
giving `api.x.ai → "x"` and `api.z.ai → "z"`; and **`auth.has_key()` ignored its
argument**, always answering for the current provider — so "is the xai key set?"
was really "is the anthropic key set?".

**Roles are the UX.** An agent declares intent (`role = "critic"` in
`lua/agents/critic.lua`); a user binds roles to models
(`boggart models role critic grok-4.6,glm-5.3`). The same agent definition then
works for someone with five providers and someone on one local model, which is
what makes a shared spec worth having. A binding may be an ordered fallback
chain. Precedence, most specific first: **this call** (`spawn{model=}`,
`opts.model`) → **this agent** (spec's explicit model) → **its role** → **the
default** the user bound, or the session's model. An explicit model id works at every level, so roles are sugar, never
a cage.

**One behaviour change worth knowing:** naming a *catalogued* model
redirects to that model's provider while no endpoint is configured. `/model
grok-4.6` goes to xAI, and `/model` prints the provider and endpoint the next
turn will use. With an endpoint configured (`ANTHROPIC_BASE_URL` or `/auth
url`) every model id goes there; a preset keeps its own url either way.
`tests/route.lua` and `tests/route_override.lua` pin both halves. An id that no
provider or preset here has is still set, with a note and the closest known ids.

### 3.10 Forked children — Lua (`lua/fork.lua`)

A fresh child starts with its task text and nothing else, so it re-reads files
the parent already read, and none of its requests share a prefix with the
parent's. `spawn{ fork = true }` starts the child from a copy of the parent's
conversation instead:

```lua
spawn{ task = "check the error paths in the parser you just read", fork = true }
```

- **Same head, by construction.** The fork takes the parent's prompt fields
  (so `agent_system` returns the same blocks), its tool allow-set, its route,
  effort and limits (`max_tokens`, `compact_at`, the learned context window).
  Its first request is the parent's last request with the fork's turn appended,
  so a provider that caches by exact prefix (OpenAI-compatible servers,
  llama.cpp slots, Anthropic breakpoints) serves the whole parent prefix from
  cache. `tests/forkspawn.lua` compares the two request bodies, and their
  OpenAI-wire encodings, byte for byte.
- **The in-flight call.** At spawn time the parent's transcript ends with the
  assistant message holding the `spawn` call, which has no result yet. The fork
  keeps that message (it holds the parent's reasoning up to the spawn) and
  answers every unfinished call in it: the fork's own spawn with a constant
  `[forked]` result, any other unfinished call with `[not run]`, and calls that
  already finished keep their real results. The fork's task follows as a text
  block in that same user turn, after a short directive saying it is a forked
  sub-agent doing one slice of the work. The results are constants rather than
  per-child text so sibling forks spawned from one message share that prefix too.
- **A copy, not a view.** The transcript is deep-copied at the spawn call; the
  parent's own messages are never modified, and later turns of either side do
  not reach the other.
- **Narrowing only.** `model`, `effort` and `budget` may still be given. A
  `budget` can only tighten the parent's ceiling; a parent with none (the
  interactive root) gives its fork the per-worker default. A different `model`
  works but forfeits the cache. `agent` and `skills` are refused with `fork`,
  since either would replace the prompt the fork exists to share. A fork runs
  under its parent's permission profile (a read-only reviewer cannot fork a
  copy that writes); `perms` on the spawn narrows the fork of an unprofiled
  parent and is refused when the parent already has one, because one agent
  carries one profile. `schema`, `deliverables` and `verify` work exactly as
  for a fresh child: the exit contract, the retry and the `await` verdict are
  the same code path.
- **No fork bombs.** The agent cap applies to a fork like any spawn, and a
  forked child cannot fork again (it may still spawn fresh children if the cap
  allows). Each fork holds a full transcript copy, so depth is held at one.
  A fork keeps the parent's swarm preamble even at the cap, because changing
  it would change the prefix; the spawn tool still refuses at the cap.

Fresh spawn is unchanged and stays the default: fork when the child needs what
the parent has read, spawn fresh when it does not: a fork carries the whole
copied history on every request it makes, which the cache makes cheap only
while the fork stays on the parent's model and endpoint.

---

## 4. Gates

Everything above is guarded, because a control surface that regresses silently
is worse than one that was never built.

| Gate | What it holds |
|---|---|
| `ctest` (51 suites) | `perm` (72 assertions), `control` (29, real HTTP round trips), `triggers` (36), `structured` (27) among them |
| `ninja core-parity` | the CLI and the studio expose one core — `serve` is registered in both |
| `ninja ui-discover` | every feature reachable from a menu; no dead rows |
| `ninja ui-overlay` | overlays survive partial-damage frames |
| `ninja ui-check` / `ui-bench` | the studio renders and stays fast |

---

## 5. Still missing, with the line drawn in advance

| Gap | Where it would land | Why |
|---|---|---|
| **Subprocess jail** (Landlock / seccomp / Seatbelt) | **C** | rule 1 and 2: syscall filters, and an unjailed shell-out is the one hole left in the capability boundary. The single most important remaining item |
| **ACP endpoint** (JSON-RPC over stdio) | **Lua**, on C stdio | the protocol is data; 25+ agents and JetBrains/Zed/Neovim for one endpoint |
| **MCP serve** (expose boggart's tools) | **C** transport (`lmcp.c` has it) + **Lua** surface | the registry is Lua; the framing is not |
| **Durable waitpoints + idempotency keys** | **Lua** on the C journal | the journal is already the one lawful channel to interpose on |
| **Network policy per session** | **C** | rule 2: a policy the agent can edit is not a policy |
| Multi-hunk patch, web search/fetch, session export, cheap-model compaction | **Lua** | ordinary tools; see [`feature-gaps.md`](./feature-gaps.md) |

The pattern in that table is the point. Almost everything left is Lua, and the
short C list is short for a reason: it is the syscalls and the refusals.
