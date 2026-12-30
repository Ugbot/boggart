# Composable execution policy

`policy.compile(scopes)` returns an opaque snapshot or `nil, error`.
`policy.decide(compiled, descriptor, args, usage)` returns a verdict (`allow`,
`ask`, `deny`), reasons, policy revision and obligations. This is admission
policy; the invocation gate and quota ledger enforce its obligations. Calling
`decide` alone does not reserve quota or execute a capability.

```lua
local policy = require "policy"
local compiled = assert(policy.compile {
  { id = "user", revision = 1,
    capabilities = { allow = { "*" }, deny = { "system.destroy" } },
    limits = { tokens = 4000 },
    quotas = {{ id="requests", metric="calls", limit=20, window_seconds=60 }},
  },
  { id = "project", revision = 2,
    capabilities = { allow = { "files.read", "files.write" } },
    resources = { path = { evaluator="prefix", allow={"/workspace/project/"} } },
    approval = true,
  },
})
local decision = policy.decide(compiled, {
  id="files.read", version="1", effect="read",
  resources=function(args) return {path=args.canonical_path} end,
}, {canonical_path="/workspace/project/chapter.txt"}, {tokens=200})
assert(decision.verdict == "ask")
```

Scope IDs must be unique nonempty strings. Revisions are nonempty strings or
nonnegative integers; publishers must change the revision when changing a
scope. The canonical revision sorts scopes by ID, so scope ordering does not
change the decision. Policy values are plain acyclic data, not executable
predicates. Unknown fields, malformed lists/limits and unsupported evaluators
are rejected. Limits are finite nonnegative numbers; quota windows are positive
integer seconds. Quota `subject`, when supplied, names a host-bound subject
dimension (for example `principal`), never an authority selected by the caller.

All capability allow lists intersect. Any deny wins. Omitting an allow list
adds no restriction; an empty allow list denies everything. At least one scope
must grant capability access explicitly. Capability entries are exact IDs or
`*`; there is no implicit wildcard syntax such as `files.*`.

Resource constraints also intersect by field. `exact` (default) compares the
whole string; `prefix` compares a literal prefix. For directory containment,
include the trailing slash and have the host normalize and validate the actual
path, including symlinks, before extracting it. Resource matching is not an OS
sandbox. A missing, throwing or invalid host resource evaluator denies access;
arguments supplied by generated Lua are not themselves a trusted resource
label. This module does not canonicalize filesystems or establish tool identity.

Approval requirements accumulate; `approval=false` never removes an ancestor's
requirement. The minimum limit wins and all quotas are retained with their
originating scope identity/revision. Unknown effects require approval even with
an explicit capability grant. Descriptors require an ID, string version and an
effect of `pure`, `read`, `write` or `unknown`; missing/invalid descriptors deny.
Usage must contain finite nonnegative values. The caller supplies prospective
usage and enforces returned quotas/ceilings; absent usage starts at zero and
is not evidence of unlimited budget.

Compiled state is private and deep-copied. `policy.describe(handle)` and
decision obligations return copies. Mutating input scopes, introspection
results or a handle using `rawset` cannot alter authority. Trusted native code
and Lua debug introspection are outside this application-level boundary.

The legacy `perm.decide` adapter retains existing modes and named rules and
can additionally accept `state.policy` or `state.policy_scopes`, plus a trusted
`state.capabilities` descriptor map and `state.policy_usage`. Generic policy
can only narrow the legacy decision. Explicit per-tool grants no longer
override chat mode, agent restrictions, deny rules or credential guards.
Existing within-scope specific-rule precedence and advisory guard behavior
remain unchanged. Invocation mediation and unattended resolution are described
below.

Regressions: `tests/policy.lua`, `tests/perm.lua`; run the registered `policy`
and `perm` CTest suites after rebuilding.

## Local control and unattended profiles

`control.start{}` authenticates every route by default, including loopback.
It generates a cryptographically random bearer token unless the operator supplies
`token` or `BOGGART_SERVE_TOKEN`. Configure CLI clients with an operator-supplied
`BOGGART_SERVE_TOKEN` and `Authorization: Bearer …`. A trusted in-process caller
can explicitly retrieve a generated token with `control.client_token()`;
there is no HTTP token-discovery endpoint. Startup events and invocation evidence
omit the credential. Do not put tokens in URLs or event payloads.

`control.start{profile="trusted_local"}` explicitly permits unauthenticated
loopback access. Native `serve.listen` requires a token unless this profile is
selected on loopback. Both profiles validate the actual parsed Host and optional
Origin headers. Host must match the configured bind host and actual port
(`localhost` and `127.0.0.1` are interchangeable on IPv4 loopback); Origin must
be exactly `http://<Host>`. Bind a concrete address for remote clients. Duplicate
Host, Origin, Authorization or Content-Length headers, malformed header fields
and transfer encoding are refused. Invalid authentication returns 401; invalid
Host/Origin and denied route authority return 403; malformed framing returns
400. Handler/store errors remain HTTP 500.

One listener has one token and one capability scope. For example:

```lua
control.start{
  token=operator_secret,
  capabilities={"control:GET:/health", "control:GET:/sessions"},
}
```

Capability IDs use `control:<METHOD>:<registered route pattern>` (without pattern
anchors). Omitted capabilities mean `{"*"}` for the operator's full-scope
client. Requests enter `invoke` with host-constructed scoped authority and still
intersect current global policy. Authentication does not bypass explicit denies,
mandatory policy approval, or legacy ask guards; an operator who needs repeated
unattended polling must explicitly configure those approval decisions.

A narrow token may enqueue prompts, deliver hooks and create, fire or delete
triggers when its scope names those routes. The work they defer carries the
token's narrowed authority (`lua/trigger_authority.lua`). The queued prompt, the
hook event and the trigger each keep the client binding and the restriction floor
captured at enqueue. When the work runs later it executes under that floor,
intersected with the binding's current state. A write the token could not make
directly is refused at execution, and revoking the client after enqueue narrows
work that is already queued. A narrow token still cannot change a permission mode
or add a lasting grant (`control.mode_changing`): those routes answer 403 even when
named in the scope. `tests/control.lua` covers prompts, hooks, triggers and the
refusal.

An unattended `ask` requires an explicit `state.headless="allow"` (or the
operator's `BOGGART_HEADLESS_POLICY=allow`). Missing, malformed and unknown
profiles deny. `"deny"` denies; `"queue"` refuses admission pending approval;
there is no durable approval queue in this contract. Both initial admission and
the post-callback effect check require explicit allow. Compiled mandatory
approvals still require an approver. A mode such as `auto` does not silently
resolve an ask raised by another guard. Synthetic context intersections are
neutral; the real inherited/global scopes enforce the restrictions.

### Non-interactive defaults

`serve`, `-p`, `--headless`, `mcp serve` and worker states have nobody at a
terminal. They do not use the mode the TUI saved: the mode is `--perm` or
`BOGGART_PERM_MODE`, else `smart`, and a saved mode that differs is mentioned
once on stderr. A name that is not a mode stops the run ([below](#a-mode-nobody-knows)). What happens to a call that asks is `BOGGART_HEADLESS_POLICY`:

| value | a call that asks |
|---|---|
| unset, `deny` or unknown | refused (`-p` and `--headless` exit 3); unset, a code-mode program on serve's `/mcp/code` parks as under `inbox` |
| `allow` | runs |
| `queue` | refused, reported as pending approval |
| `inbox` | parked in serve's approval inbox (docs/approvals.md); refused elsewhere |

Their commands also run in the OS jail by default (below). ctests: `perm`,
`headless`.

### A mode nobody knows

A mistyped `manual` must not run as `smart`, so a name that is not a mode is
never passed over (`perm.check_start`, ctest `perm_base`):

| where it is | what happens |
|---|---|
| `--perm`, `BOGGART_PERM_MODE` | the program stops with exit 2 and names the modes |
| `POST /permissions`, a thread's `mode` | 400 naming the modes; nothing of the request is taken |
| `perm_mode` in `.boggart/project.json`, `boggart config` `thread.perm_mode` | a thread opened without a mode of its own is refused (400, exit 2); `boggart config explain thread.perm_mode` says what is wrong |
| an agent's `perm_base.mode` | the agent is not made |
| the mode the TUI or Studio saved | an unattended run that was given no mode stops with exit 2; a session opens in `chat`, says so, and any mode you pick replaces the bad one; `boggart thread` works, and a turn it runs itself has `chat` |
| a mode stored on a thread | the thread is in `chat` |

`--perm` is for this run only, in an interactive session as well: it is not
saved. The REPL, the TUI, `-p`, `--headless`, `swarm` and `serve` take it;
`mcp`, `acp`, `thread`, `review` and `build` read the variable.

### Modes and decision order

The modes, most open first: `auto` (nothing asks), `edits` (writes inside the
workspace run, the rest as smart), `smart` (by effect, below), `manual` (every
tool asks) and `chat` (no tools). A thread can also be in `plan`: a fixed list
of read-only tools runs and everything else is denied. For one call
(`perm.decide`):

1. `chat` and `plan` deny what they do not permit, whatever else says.
2. The matching rule and the tool's own entry (the session's `tool_policy`,
   then the persisted table) are read; if both speak, the stricter wins.
3. The guards: a credentials file or a path that is not a regular file is
   denied, and so is a write to a file the project's test manifest protects
   (`docs/testrun.md`, "Protected paths"). A path outside the workspace, a `bash` `cwd` there, or a change to `config.*` asks unless a
   rule allows it, and the same call repeated asks if nothing in step 2 spoke.
4. Calls judged by what they would start (`choose` with a `run` option, a
   foreign `spawn`, `mcp_add` outside the jail, `publish_tool`) can only get
   stricter.
5. If nothing has decided yet, the mode does.
6. An agent's own rules and any compiled policy scopes can only narrow the
   answer.

An `ask` then goes to a person, or to the headless policy when there is none.
ctests: `perm`, `perm_holes`.

### Smart mode gates by declared effect

Smart mode (and `edits`, which adds writes and edits inside the workspace)
decides each call from the effect the tool declares when it is registered,
never from the call's arguments. `read`, `pure`, `mediated` (the tool acts only
through other tool calls, each admitted on its own) and `record` (it writes only
Boggart's own working records: memory, claims, plans, the blackboard, the
tracker, messages between agents; never files, config, code or permissions)
run. `write`, `exec`, `destructive` and `unknown` ask, and so does any word not
in that list. A tool that declares nothing is `unknown`, so it asks: a tool
added later is gated without anyone remembering to list it. A defined tool's
sandboxed body is `mediated`.

Reaching a gated tool from inside a `mediated` one changes nothing: with nobody
to ask, `tools.call("bash", ...)`, `tools.call("mcp_add", ...)` and `sys.exec`
in a `lua` body are refused as the direct call is (ctest `sandbox`).

A few tools ask in smart mode whatever they declare (`perm.GATED`): `write`,
`edit`, `multi_edit`, `apply_patch`, `bash`, `commit`, `push`, `integrate`, `mcp_add` (it spawns the command
it is given), `reload`, `reload_tools`, `import_skill`, `on_event` and `restore`.
Two ask only for some arguments (`perm.GATED_IF`): `define_tool` unless
`scope="session"` (a project or global tool is code every later session runs),
and `worktree` for `op=remove` and for `op=add` outside the workspace. Asked
about by name alone, with no arguments, both ask.

`publish_tool` asks in every mode below auto, whatever a rule says
(`perm.publish_review`): a published tool runs in other people's sessions, so
its owner reads the exact source first. The ask carries it as a diff. Auto mode,
approve-all and the person's own "always" for `publish_tool` skip the ask.

An MCP server's sampling request (a model turn it asks the client for) is
judged as a call named `mcp_sampling` with the effect `exec`, input
`{server=..., model=...}`: a rule or a `tool_policy` entry for that name decides it, auto
mode allows it, and otherwise it asks a person -- or, with nobody to ask, takes
the headless policy, which refuses unless it is `allow`.

### MCP annotations

An MCP tool's effect comes from the server's annotations: `readOnlyHint: true`
is `read`, `destructiveHint: false` is `write`, a tool that is not read-only is
otherwise `destructive` (the spec's default), and no annotations is `unknown`.
So in smart mode only a tool the server declares read-only runs without an ask.
The registry and the tool cache keep the annotations. They are hints from the
server: a person's `tool_policy` and rules are resolved before them, and a
`readOnlyHint` never softens either. ctest: `mcp`.

### Declaring an effect

A tool registers its effect with `tools.register(name, {effect=...})`.
`tools.declared_effect(name)` reports it; `perm.effect_of` reads it from the live
registry. The descriptor the invocation gate and `policy.decide` see keeps the
four classes above, mapping `exec`, `destructive`, `mediated` and `record` to
`write`. A capability a host registers directly with `capability.register`
(a workflow step, an adapter) is not one of the model's tools: smart mode does
not gate it, and its policy scopes admit it (an `unknown` effect there already
needs approval). A legacy tool adapted with `capability.adapt` stays a tool and
is gated by its effect.

The built-ins, as `tools.EFFECTS` and their own registrations declare them
(`tests/tool_effects.lua` keeps this table equal to the registry):

<!-- tool-effects:begin -->
| effect | smart | tools |
|---|---|---|
| read | allow | `await`, `bb_changes`, `bb_facts`, `bb_get`, `choose`, `claims`, `code_search`, `expand`, `find_references`, `find_skill`, `fleet_status`, `gestalt_lineage`, `gestalt_schema`, `git_diff`, `graph_recall`, `history`, `inbox`, `judge`, `list`, `mcp`, `mcp_resource`, `note`, `plan_audit`, `plan_report`, `plan_status`, `pr_comments`, `read`, `recall`, `skills`, `swarm_report`, `symbol_search`, `tasks`, `threads`, `tool_search`, `tools`, `web_fetch`, `web_search`, `work_items` |
| mediated | allow | `goap`, `htn`, `loop`, `lua`, `plan_wave`, `run_plan`, `spawn` |
| record | allow | `bb_put`, `blackboard`, `claim`, `define_action`, `define_htn`, `define_task`, `forget`, `handoff`, `load_tools`, `plan_assign`, `plan_finish`, `plan_new`, `plan_step`, `publish`, `release`, `remember`, `send`, `subscribe`, `take_work`, `tracker`, `wait_for`, `work_done`, `work_failed` |
| write | ask | `apply_patch`, `checkpoint`, `code_index`, `commit`, `define_skill`, `define_tool`, `edit`, `generate_image`, `gestalt_graph`, `gestalt_query`, `import_skill`, `integrate`, `kv`, `multi_edit`, `note_state`, `on_event`, `panel_refresh`, `pr_reply`, `publish_tool`, `push`, `sql`, `story`, `worktree`, `write` |
| exec | ask | `bash`, `browser`, `mcp_add`, `reload`, `reload_tools`, `test_run` |
| destructive | ask | `remove_tool`, `restore` |
<!-- tool-effects:end -->

`test_run` is `exec`, but smart mode runs it without an ask when the manifest
it would run is committed and unchanged inside the workspace: the model picks a
profile, never an argv (docs/testrun.md, "Permission class").

`spawn` is `mediated` because a Boggart child runs at most at its parent's
mode and its own calls are gated one by one; a foreign agent (`backend=claude`
or `codex`), which is not, is judged separately and asks. When that agent can
edit, the write, edit and bash rules are asked about the directory it would
start in: the calling agent's own (its worktree, or the thread's checkout), or
the new tree with `worktree = true`. An agent whose rules allow its worktree and
nothing else can start one there, and is refused one anywhere else. A place
outside the calling agent's workspace asks, in auto mode too, as a write there
does. What the agent then does is held by its own CLI, not by the
[OS jail](sandbox.md). `kv` and `sql` are
`write` because they can write any key, the stored permission mode among them.
A write to a `config.*` key (a `kv` set or del, or an `sql` statement that
mutates the `kv` table) asks in every mode, even after an "always" for `kv` or
`sql`: those keys hold the stored mode and the setup command a new thread's
worktree runs trusted. Only a rule naming the key (`kv = { ["config.*"] =
"allow" }`) lets one run unasked.

### The persisted per-tool table (Allow / Ask / Block)

A session's `tool_policy` ends with the process. Standing choices ("never run
this server's delete tools", "read-only GitHub tools run unasked in this
project") live in a persisted table (`lua/toolpolicy.lua`), stored as JSON in
the kv key `config.perm.tool_table`, which the model cannot write without a
yes. Each entry is keyed `(scope, provider, tool)`:

- `scope`: `global`, or a project name (applies only while that project is
  current).
- `provider`: `builtin`, `mcp:<server>`, `skill:<skill>`, `plugin` (a
  [ZeroMQ plugin](zmq-plugins.md)'s tools), or `*`.
- `tool`: the name within the provider (`create_issue` for
  `mcp__github__create_issue`; a plugin's tool has its whole name,
  `plugin__<plugin>__<tool>`), a glob over it, or `*`.
- `verdict`: `allow`, `ask` or `block` (perm's deny).

The current project's entries are read first, and only when none matches are
the global ones read. Within a scope a named provider beats `*`, an exact tool
beats a glob, a longer glob beats a shorter one, and equal matches give the
stricter verdict. The session's `tool_policy` beats the table, except that it
cannot reopen a persisted block. An `allow` here is like an "always": it does
not widen the workspace boundary or the config guard. Control-plane routes
(`control:*`) are not governed by the table.

A program (the `lua` tool, a saved tool, code mode) reads the table with
`policy.get()`, which returns `{entries, project, max_rules}`, and changes it with
`policy.update({ {scope=, provider=, tool=, verdict=}, ... })`: 1 to 100 rules, a
verdict of `default` removing its entry, applied all together or not at all. The
update is a write to `config.*`, so it asks in every mode, even after an "always"
for it; the ask lists every rule, and a run with nobody to ask refuses it unless
its headless policy allows it.

Editors: `/toolpolicy [project] allow|ask|block|clear <[provider/]tool>` and
`/toolpolicy check <tool>` in the TUI and REPL; the studio's
`agent:tool-permission` (scope: this session, this project, or everywhere);
and `GET`/`POST`/`PUT /permissions/tools` over the control API (writes count
as authority-changing for a scoped client). Several processes may edit one
table: setting or clearing an entry changes that entry in the table as stored,
so another process's edit is kept. `PUT {entries, was?}` replaces the whole
table; `was`, the entries the caller read, makes it `409` with nothing written
if the table has changed since.

### Tool-name globs

`tool_policy`, `rules` and `agent_rules` are keyed by tool name, and a key may
be a glob over the name: `["mcp__panel__*"] = "ask"` covers every tool one MCP
server exposes, `["*stop*"] = "deny"` every tool with `stop` in its name. An
exact key beats any glob; among globs the one with the most literal characters
wins (`mcp__panel__panel_list_*` over `mcp__panel__*`), and two equally
specific globs with different verdicts give the stricter. In a rule table the
matching glob tables are applied broadest first, then the tool's own table, so
the most specific one has the last word. The bare `"*"` is still the catch-all.

### Rules of your own

`$BOGGART_HOME/lua/permissions.lua` returns a rules table, loaded when Boggart
starts, in every mode (the TUI, `-p`, `--headless`, `serve` and its worker
states):

```lua
return {
  bash = {
    ["git push *"] = "deny",
    ["git status*"] = "allow", ["git diff *"] = "allow", ["make test"] = "allow",
  },
  edit = { ["src/**"] = "allow", ["~/.ssh/**"] = "deny" },
}
```

A `bash` pattern names a command, and one line can run several
(`a && b; c | d`, a subshell, a new line), so it is matched against each:

- An `allow` has to cover every command on the line. If one is left over, the
  catch-all (`["*"]`) or the mode decides the call. A redirection to a file is
  part of the command here: `["make test"]` does not cover
  `make test > ~/.zshrc`, though `["make *"]` does. `2>&1` and `/dev/null` are
  not files.
- A `deny` or an `ask` applies when any command matches it, or the line as a
  whole does, also inside `$(...)` and backticks. Extra spaces, quotes,
  redirections, `VAR=x`, `command`, `env`, `sudo`, `timeout` and the like, and
  git's options before the subcommand (`git -C dir push`) do not get around
  it, and `git push *` includes a plain `git push`.
- A line whose text does not say what runs never gets an `allow` from a
  pattern: an unclosed quote, `$'...'`, a `{a,b}` list, or a `$` or backtick
  that the shell will expand. `bash = "allow"`, or a `["*"]` allow with no
  `deny` or `ask` beside it, still covers everything.
- A `bash` rule says nothing about where. A `cwd` outside the workspace is
  judged as a `write` in that directory, links followed: it asks unless a
  `write` rule allows it (`write = { ["~/other/**"] = "allow" }`).

A broad allow is still broad. `["git *"]` also covers `git -c`, aliases and
hooks, which can run any program, and a rule reads the command and not what
the program goes on to do: `sh -c`, `xargs` or a script can run what a `deny`
names. The [jail](sandbox.md) is what holds those.

A thread's commit, push and pull request are judged as the `bash` commands they
stand for (`git push ...`, `gh pr create ...`), so a rule that denies one makes
`POST /threads/:id/push` answer 403 `forbidden`. The file is read only from the
data directory, never from the project. If it is there and does not load,
Boggart says so on stderr and every call asks until it is fixed. `--safe` does
not load it, like the rest of the overlay. Restart to apply a change:
`/reload`, the `reload` tool and a worker started later keep the rules the
process began with, so rewriting the file cannot take a `deny` out of a running
session. ctests: `perm_bash_rules`, `serve_overlay_rules`.

### Skill trust

Code a model wrote for a skill or with `define_tool` runs in a restricted Lua
environment: no `io`, no destructive `os`, no `require`, a runtime budget, and
its tool calls are gated one by one. `/trust full`, or `BOGGART_SKILL_TRUST=full`
for the process, gives it the whole Lua state instead, which can do anything
the user can without a further ask. `/trust sandboxed` goes back
(docs/skills.md). ctest: `sandbox`.

### The OS jail

Everything above judges a call before it runs. What a command does once it is
running is the jail's business: `BOGGART_SANDBOX` (`off`, `workspace-write` or
`read-only`) and `BOGGART_SANDBOX_NETWORK` (`allow`, `loopback` or `deny`), or
`--sandbox` and `--sandbox-network`. Unattended runs default to
`workspace-write` with `loopback` where the OS has a jail (Seatbelt on macOS,
Landlock and seccomp on Linux); interactive runs, and every run on a platform
with none, default to `off`. The profile's fields and what each platform
enforces are in docs/sandbox.md. ctests: `exec_jail`, and `jail_macos` on macOS.
A turn that runs on a worker thread is under the same settings: its owner sends
what it resolved, the agent's own `sandbox` included (ctest `coordinator_sandbox`).

### Per-agent base permission state

A host that creates an agent can give it a permission state of its own instead
of the shared global one, so it can run one agent unattended under a fixed
profile without changing what other agents and sessions run under:

```lua
bog.thread.new_agent{ task = "...", perm_base = {
  mode = "smart", headless = "deny",
  rules = { write = { ["/work/tree/**"] = "allow", ["*"] = "deny" } },
} }
```

`perm_base` takes `mode`, `rules`, `headless`, `tool_policy` and `guards`.
Missing keys take the permission defaults (`smart`, no rules, no tool policy,
`headless="deny"`), never the global state, and `approve_all` is always false.
The agent does not follow later global changes and is not routed to the
interactive approver: its own `headless` policy answers asks. The global state
remains a floor, but only its explicit restrictions bind (global rules and
`tool_policy`); its mode, "always allow" and guards do not apply to the agent,
so a global `auto` cannot widen it and a global `smart` or `chat` does not
decide for it. Every state in the chain is decided and the strictest verdict
wins. A sub-agent spawned by such an agent inherits its `perm_base`. A
`perm_base` given for that sub-agent as well is added as one more restriction,
so it can only narrow. The `spawn` tool does not accept `perm_base`: only the
host sets it. A session's own agent takes `sess.perm_base` the same way.

Filesystem admission resolves existing paths or the existing parent of a new
file using native realpath, including symlinks, and rechecks after authorization
callbacks. Shell capabilities report no path resource: a path allowlist cannot
authorize an arbitrary command, even if the caller supplies a plausible path.
These checks do not prevent filesystem races between realpath and a subsequent
operation. Race-free filesystem confinement requires OS support or an isolated
process, not pathname policy.

## Restricted source and native execution

Generated tools, the `lua` tool, source workflows, generated event handlers and
choice Lua outcomes use protected native coroutine resumes. The allocator
refuses growth before `realloc` when any enclosing ceiling would be exceeded.
Budgets retain a conservative absolute **per-state** ceiling across yields;
this is not per-run allocation attribution. The ceiling is active only within a
protected resume/close, and restored before host event-loop work. Unrelated host
allocations during suspension may cause a later restricted resume to refuse.
Nested contexts cannot enlarge ancestors, and failed allocations remain sticky
even when source catches the error or immediately attempts an effect.

The default Lua growth allowance is 256 MiB, configurable through the trusted
`tools.LIMITS.memory_kb`; source instruction hooks are separate. Scope nesting is
limited to 64. This caps Lua-allocator bytes, not arbitrary native `malloc`, OS
resources, or wall-clock time. Worker threads keep their independent allocator;
restricted source on a host without the supported allocator explicitly fails
with `restricted allocator unavailable`. A worker thread is not an OS sandbox.

Restricted native primitives have a finite admitted work contract:

- String inputs/rep output are capped at 16 MiB; plain literal find is supported.
  Pattern operations admit fixed-width forms only, with at most 64 KiB subject
  and 256-byte pattern. Repetition, balanced matching and backreferences are
  refused. Native POSIX regex (`sys.re_*`, `gold.re`) is not admitted.
- String dump/pack/unpack/packsize and pointer/object formatting are refused.
  Format strings are capped at 4096 bytes and 127 values. Direct library and
  shared string-method calls use the same restrictions. Method selection checks
  the actual lookup frame before tail-call elimination; stored source aliases
  retain the bounded method. Trusted host lookups use their original library.
- Table ranges are capped at 65536 elements. Default sort uses a Lua comparator
  safepoint and refuses strings longer than 4096 bytes per comparison.
- Generated metatables are refused, preventing escaped GC/close/metamethod
  callbacks. Source results and outgoing capability arguments must be plain
  acyclic data (64 levels, 100000 visited nodes, 1 MiB string data); generated
  closures cannot escape as results. Generated tool primitive-string results
  separately admit up to 16 MiB, retaining the existing saved-file spill and
  `result_too_large` response above 1 MiB; larger strings are refused before
  host serialization. Trusted injected context providers remain
  supported. JSON sentinels and standard-library tables are environment-local;
  shared random-state/reseed operations are refused.

Instruction hooks bound Lua execution and interruptible Lua callbacks. They are
**not native-call timeouts**. For unsupported or blocking computations, use an
explicitly trusted host capability or a separately qualified isolated process
with enforceable resource controls. Installed trusted Lua/native modules and
trusted host workflows retain ordinary host authority; their native/private
allocations and callbacks are not made safe by a `pure` effect label. Generated
event handlers additionally retain registration authority and intersect it with
the emitter's current authority; their existing yield/drop behavior remains.

Regression coverage: `control`, `perm`, `invoke`, `luatool`, `workflow`, `events`
and `choose`. All fixtures use synthetic data and local effects.
