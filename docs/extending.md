# Extending boggart: tools, skills, MCP, A2A

How boggart grows new capability, and why it grows it this way. The authoring
templates live in docs/skills-and-tools.md; the execution model in
docs/callables.md; this is the map over all of it, and the philosophy that
picks between the routes.

## The philosophy

**One substrate.** Every capability is Lua the agent can read, edit, and
reload. Not a plugin format, not a config schema, not a second language for
extensions. When something arrives from outside — a markdown skill, an MCP
server, a peer's tool — it is converted to Lua once and from then on is an
ordinary skill or tool the agent can change. Two extension substrates with
different rules would mean the second one is inert: not editable, not
hot-reloadable, not able to compute. So there is one.

**Code over prose, earned.** A capability starts as the cheapest thing that
works — often prose the model executes. As it proves out, the deterministic
parts move into code (docs/callables.md), and the model is left only the
judgment. The runtime measurably converts model calls into Lua over time. This
is the north star: it rewrites itself.

**The gate is at the boundary, not the author.** Any capability, however it
was written, calls tools through the permission engine. Trust tiers decide
whether authored code runs full or sandboxed (docs/skills-and-tools.md); the gate
decides whether a call is allowed. More code never means fewer checks.

**Convert, don't adopt.** boggart consumes foreign protocols at the boundary
and speaks Lua inside. An MCP server's tools become boggart tools; a peer agent
becomes a callable; a markdown skill becomes a skill file. The wire format is a
detail at the seam, never the internal model.

## Four routes, and when to use each

| Route | It is | Reach for it when |
|---|---|---|
| **Tool** | one capability: name, schema, Lua body | a single action the model invokes: read a thing, run a check, transform data |
| **Skill** | a way of working: instructions + tool grants + optional own tools + lifecycle code | a procedure, a role, a bundle of tools that belong together |
| **MCP** | a bridge to an external tool server | a capability already exists as an MCP server (LLM Station, a vendor's) |
| **A2A** | another agent as a callable | the work belongs to a different agent, local or remote |

They are the same shape underneath: all four resolve to a Callable
(docs/callables.md), invoked by name, composable, gated. The differences are
where the capability's code lives and who runs it.

## Tools

A tool is a name, a JSON schema, and a Lua body (sandboxed) or `run` function
(trusted, builtin only). Template and the full sandbox contract:
docs/skills-and-tools.md.

- The agent writes one at runtime with `define_tool`; it registers live and is
  callable that turn.
- `bog.tools.get(name)` returns it as a Callable, so any Lua invokes it the way
  the model does, and it composes into `chain`/`first`/`loop`.
- The `tools` table records calls, failures, and cumulative time, so a tool's
  worth is answerable, not rhetorical.
- Failure is a string: `Tool error: [kind] message`. The `first`/fallback
  combinator reads that prefix to move on.

Build a tool when the unit is a single action. If you find a tool growing a
procedure inside it — steps, retries, model calls — that procedure wants to be
a skill with components.

## Skills

A skill is `{ description, instructions, tools, provides, before, run, finally,
verify, components }`. Instructions are the prose the model follows; `tools` is
its grant; `provides` are callable tools it carries; the lifecycle fields are
the code path (docs/callables.md).

- `define_skill` writes one; `import_skill` compiles a markdown SKILL.md (YAML
  frontmatter) into a skill file — once — after which it is an ordinary skill.
- A skill resolves to a Callable GameObject: `bog.skills.as_callable(name)`.
  Its `before` can answer without the model (`{ done = ... }`); its `finally`
  cleanup runs guaranteed. A function-valued `verify` runs after the body and
  before cleanup, and can fail the invocation; its `components` attach
  deterministic slices.
- The three trust patterns: **verify** (name or code the checkable outcome),
  **single source** (rules in one place both prose and checker read), **compose**
  (instructions may be a function pulling in only what it needs).
- `find_skill` and the router surface a skill to the model when the task fits;
  `invocation = "user"` restricts one to explicit grants.

Build a skill when the unit is a way of working. Migrate its steps into code as
they prove deterministic; the skill keeps working through every stage.

## MCP

MCP is how boggart borrows a capability that already runs as an external tool
server. boggart is an MCP *client* (`src/lmcp.c`, `lua/mcphost.lua`): stdio or
Streamable-HTTP, both protocol generations.

- `bog.mcphost.add{ name, command, args }` spawns/connects a server; its tools
  register as `mcp__<server>__<tool>` — ordinary boggart tools from that point,
  granted and gated like any other.
- The fallback chain treats an MCP tool as one tier: a logical name
  (`code_search`) prefers the rich MCP implementation and degrades to a native
  one when the server is down (`register_fallback`). This is `first` at the tool
  layer.
- LLM Station is the reference consumer, and its native ZMQ transport
  (docs/station-zmq.md) is the case where boggart went past MCP to a peer's
  own wire — the same convert-don't-adopt move at a faster boundary.

Reach for MCP when the capability exists as a server and you want it without
reimplementing it. It stays a bridge: the tools are boggart's, the
implementation is the server's.

## A2A (agent to agent)

A2A is another agent as a callable — the work belongs to a different agent, and
you invoke it rather than doing it. Two ranges:

**In-process (shipped).** The swarm: `spawn` a sub-agent with its own skills,
tools, budget, and permission profile; `await` its result; `send`/`publish` to
message it. A spawned reviewer with a schema returns a validated verdict over
the bus. A sub-agent is already a Callable-shaped thing: you invoke it, it
returns, you compose the result.

**Cross-process integration.** The control plane (`boggart serve`) accepts
prompts and exposes events; see docs/control-surfaces.md for the public API.
Remote and team support is coming. Client connection code and its usage
documentation remain part of this repository.

The unifying claim: a peer agent, once reachable, is `bog.C`-resolvable like a
skill or a tool. You `chain` a local skill into a remote agent's review; you
`first` a fast local check ahead of an expensive remote one; you `verify` a
peer's output with local code. A2A is not a separate mechanism, it is a Callable
whose run happens to cross a process or a machine.

## How they compose

Because all four are Callables, they mix without adapters:

    -- a review pipeline: local setup (code), a remote reviewer (A2A),
    -- verified with local code, retried if it fails, no model turn for control
    retry{
      node  = chain(
        bog.C("git_diff"),                 -- tool
        pin_and_collect,                    -- skill component (code)
        bog.C("peer:reviewer")             -- A2A: another agent
      ),
      check = function(ctx) return has_findings(ctx.result) end,   -- verifier (code)
      max   = 2,
    }

Every box is the same kind of value; the model is called only inside the boxes
that need it. That is the whole design: capabilities are values in one small
language, the model is `eval`, and boggart gets better as more of the language
is compiled.

## Extensions: code loaded at boot

Tools and skills are found when they are needed. Some code has to be there
from the first turn instead: it registers tools, a subcommand, a memory
backend, an event listener. That is an extension: an ordinary Lua module that
boggart requires once at boot, after the harness is wired and before the mode
is dispatched (`lua/ext.lua`). Nothing has to patch `lua/boot.lua`.

### Where extensions are named

Four sources, loaded in this order; a name loads once, from the first source
that names it:

| Source | Where | Shown as |
|---|---|---|
| build default | `cmake -DBOGGART_DEFAULT_EXTENSIONS="a,b"` (baked into the binary and the app) | `default` |
| user config | `"extensions": ["a", "/path/b.lua"]` in `<BOGGART_HOME>/config.json` | `config` |
| environment | `BOGGART_EXTENSIONS=a,b,/path/c.lua` (`,` or `;` between names) | `env` |
| extension dir | every `<BOGGART_HOME>/lua/ext/<name>.lua`, sorted, required as `ext.<name>` | `dir` |

An entry is a module name (found on the overlay path `<BOGGART_HOME>/lua`,
`LUA_PATH`, or embedded) or a path to a `.lua` file.

- `BOGGART_NO_EXTENSIONS=1` loads none of them.
- Safe mode (`boggart --safe`, or `BOGGART_SAFE=1`) loads none of them either,
  and also leaves the overlay `<BOGGART_HOME>/lua` off the module path and
  skips `<BOGGART_HOME>/lua/events/*.lua`: no Lua from the data directory runs.
  Use it when an extension or overlay stops boggart from starting; `doctor`
  says when it is on. It goes before a command or after it: `boggart --safe
  serve` and `boggart serve --safe` are the same.
- `boggart --eval` (the test runner) loads only what `BOGGART_EXTENSIONS`
  names, so a developer's own extensions never change a suite's result.
- A worker thread's interpreter loads none.
- `config.json` is read, never written. A file that does not parse is reported
  and treated as empty.

### The contract

The module returns a function, called as `fn(bog, ctx)`, or a table with
`init(bog, ctx)` (an optional `version` field is shown by doctor). In it, use the
public surfaces: `bog.tools`, `bog.events`, `bog.modes`, `bog.flags`.

    -- <BOGGART_HOME>/lua/ext/hello.lua
    return {
      version = "1.0",
      init = function(bog)
        bog.modes.register("hello", {
          help  = "say hello",
          usage = "[name]",
          flags = { ["node-id"] = { value = true, help = "which node" },
                    loud      = { help = "shout" } },
          run   = function(ctx)            -- ctx.args, ctx.flags, ctx.argv, ctx.bog
            local s = "hello " .. (ctx.args[1] or "world")
            print(ctx.flags.loud and s:upper() or s)
            return 0                       -- the exit code
          end,
        })
      end,
    }

A failure (the module does not load, or its init raises) is one line on
stderr, `boggart: extension <name> (<source>) failed: <message>`, and boot
carries on without it. Every run records what it loaded in `bog.extensions`
(`name`, `source`, `path`, `version`, `ok`, `error`), and `boggart doctor`
prints the same list under "extensions", with the modes they registered.

### Lifecycle: what an extension owns

Every tool (`bog.tools.register`), event handler (`bog.events.on`), control
route (`control.route`), mode and global flag that an init adds is recorded
against the extension. Nothing special is needed for this: boggart compares
those registries before and after init. The init is called as
`init(bog, ctx)`:

- `ctx.name`, `ctx.generation`: which extension this is, and how many times it
  has been loaded in this process.
- `ctx.own(fn [, what])`: run `fn` on unload. For anything registered after
  init returns (from a handler, a timer), which the before/after comparison
  cannot see.

A module may also export `dispose(bog)`, which runs first on unload.

`require("ext").unload(name)` runs `dispose`, then takes back everything the
extension owns, newest first. A registration that replaced an existing one
(a tool of the same name) puts the old one back, unless something else has
replaced it since. `require("ext").reload(name)` unloads and loads the module
again from disk; if the new copy fails, the previous version is activated
again, so a broken edit does not cost the extension. An init that raises half
way has what it registered so far taken back. In the REPL, `/ext` lists the
extensions with what each owns, and `/ext unload NAME` / `/ext reload NAME`
do the same. Doctor shows what each extension owns.

Modules an init requires for the first time are not unloaded with it, and
anything they register while loading counts as the extension's. An init with
external effects (a file written, a server started) has to clean them up in
`dispose` or `ctx.own`; no registry can undo them.

### Packs: a versioned directory of extension code

There is one kind of pack, described in [extensions.md](extensions.md): a
directory with a format-1 `pack.lua`. A pack with an `entry` is also an
extension:

    <dir>/pack.lua    return { format = 1, id = "demo", version = "1.2.0",
                               host = "^1.0",          -- host API range
                               core = "0.2.0",         -- oldest boggart it runs on
                               entry = "init",         -- <dir>/init.lua, an extension
                               files = { "helper.lua" }, -- modules the entry requires
                               description = "..." }
    <dir>/init.lua    an extension, as above

Name it wherever an extension is named, as `pack:<id>` or as the pack
directory's path. `pack:<id>` is looked for in each directory of
`BOGGART_PACK_PATH` (`:`-separated; `;` on Windows; source trees, for
development), then among the installed versions in
`<BOGGART_HOME>/packs/<id>/<version>/`: the active one, else the newest.
Packs are never loaded just for being there.

- `pack.lua` is data. It runs with no globals, before any of the pack's code,
  and its `id` must match its directory for `pack:<id>`.
- A pack whose `core` is newer than the running boggart is refused with both
  versions named (`pack demo 1.2.0 needs core 0.3.0 or newer; this is
  0.2.0`), and none of its code runs.
- What the pack declares (tools, skills, workflows, hooks) is installed and
  activated by the pack loader before the entry runs, exactly as
  `extensions.loader.activate` would, so those tools are pinned per run like
  any pack's. Unloading the extension puts back the version that was active
  before, or disables the pack. A changed source tree under the same version
  is refused (`version_exists`): bump the version.
- An installed pack, by whatever path, or a source tree that is or was signed
  must have full authority for its entry to run: signed by you, or blessed with `boggart pack bless`
  ([trust](extensions.md#trust-what-a-pack-may-do)). `ctx.pack.require` then
  loads only the modules the manifest's `files` names.
- The entry gets `ctx.pack`: `dir`, `manifest`, and `require(mod)` for the
  pack's own modules (`<dir>/<mod>.lua`), read again on every reload and
  separate from other packs' modules of the same name. List those modules in
  `files` so an installed copy has them.
- The record and doctor show the pack's version. A pack unloads and reloads
  like any extension.
- A directory in the old layout, `<BOGGART_HOME>/packs/<id>/pack.lua`, is
  refused with a message saying so; install it instead.

### Copies made by `boggart init`, and stale overlays

`boggart init` copies the built-in modules into `<BOGGART_HOME>/lua` and
records which core it copied each from, with its hash, in
`<BOGGART_HOME>/lua/.overlay-base.json`. A copy changes nothing until you edit
it: while its text is still what `init` wrote, the built-in is loaded, also
after an upgrade that changed the built-in.

After an upgrade, doctor names every edited copy whose built-in has changed
since ("stale overlay <path>"). Merge the edits into the current module, or
`boggart --reset <module>` to drop the copy. An overlay written by hand has no
recorded base and is listed as shadowing a built-in, not judged.

`boot`, `strict`, `ext` and `work` run before that directory is read, so a file
there cannot override them. `init` does not write them, and doctor says when
there is one.

### Subcommands and flags: bog.modes, bog.flags

`bog.modes.register(name, spec)` (or `bog.modes.name = spec`) adds
`boggart <name> ...`. `spec.run(ctx)` returns the exit code (a number;
`nil`/`true` is 0, `false` is 1). By the time it runs the store is open and the
agent layer is built; a mode that runs turns calls `bog.activate_agents()`.
Configured MCP servers are not connected unless the spec says `mcp = true`.
While it runs, `bog.mode` is `"extension"` and `bog.extension_mode` its name.
The commands a model asks for in it run in the [OS sandbox](sandbox.md), as
under `-p`. A mode with a person at it who sees each command can start with
`require("jail").set{ mode = "off" }`, and `--sandbox` works as everywhere.

A built-in subcommand (`boggart.builtin_subcommands`, listed in
[be-driven.md](be-driven.md)) cannot be registered: C dispatches those words
itself.

`bog.flags.declare{ name = "trace-id", value = true, help = "..." }` declares a
flag every mode accepts; its value is `bog.flags.get("trace-id")`. A mode's own
flags go in `spec.flags`. `value = true` takes the next word (or
`--name=value`); otherwise the flag is a boolean and the next word stays
positional.

How the words are parsed:

- C does not guess the arity of a flag it does not know. It hands Lua the raw
  words (`boggart.argv`), the first bare word (`boggart.subcommand`) and its own
  flags' arities (`boggart.core_flags`), and `lua/modes.lua` parses against
  what was declared. A core flag's value is never a positional.
- A flag nobody declared prints `boggart: unknown option --x (ignored)` and the
  run goes on; it is never a reason to exit. (In the one-shot, REPL,
  `--headless`, swarm, serve and doctor modes; a verb such as `tracker` or
  `thread` owns its own words.)
- When C took a declared flag's value for a one-shot prompt
  (`boggart --trace-id 7 "fix it"`), the prompt is taken back: "fix it".
- `--` ends the flags.

`boggart --help` prints the same text as before, then, only when extensions
registered something, an "extension commands" section (and "extension
options" for global flags). `boggart <mode> --help` prints the mode's usage,
help and flags. The core text never depends on Lua: it is printed from C, and
if the extension pass fails it is still printed. In that pass (`bog.mode ==
"help"`) nothing is wired and the store is not opened, so an init should
register its modes and flags before it touches anything else.

## Core hooks for extensions

Generic places an extension can attach without patching core files:

- **Control plane lifecycle**: `serve:starting` (add routes or static mounts
  before the first request), `serve:started`, `serve:stopping`,
  `serve:stopped`, `serve:revoked`. Payloads are in `events.EVENTS` and
  [control-surfaces.md](control-surfaces.md) 3.3.
- **Static files**: `require("control").static(prefix, dir, {public, index, page})`
  publishes a directory on the control plane. `page = "<name>"` marks one a
  person opens in a browser: `boggart serve` then prints its address. See
  control-surfaces.md 3.3.
- **TUI safe point**: `tui:idle` fires when the full-screen TUI is between
  turns and about to wait for input, never while a turn runs. Handlers must
  return quickly: the prompt waits on them.
- **Slash commands**: wrap `bog.handle_command(line)` in the extension's
  `init` to add a command or override one. The line REPL, the cTUI and a
  `choose` option's `cmd` all call it through `bog` at the time a line is
  entered, so one wrapper covers them. Answer your own lines with `io.write`
  and return the previous function's result for the rest. In the REPL
  and the cTUI the result matters: `true` leaves (as `/exit` does),
  `{run = "prompt"}` runs that prompt as a turn, anything else goes back to
  the prompt. A wrapper that raises is reported and the session goes on. Put
  the previous function back on unload (`ctx.own`, above).
  `tests/repl_commands.lua` holds this for the line REPL.
- **cTUI Fleet sections**: `require("bmux.tuifleet").add_section{name,
  rows, order, title, key, label, on_key}` adds a block of rows under the
  agent list in the bmux cTUI Fleet pane, without wrapping `tuifleet.new`.
  `rows(ctx)` runs on every draw and returns strings or `{text, color, run}`
  (a click on a row with `run` calls `run(ctx)`); keep it cheap and
  non-blocking, and call `tuifleet.invalidate()` when its data changes so
  open panes redraw. `ctx` is `{ui, app, client, row, note}`, `row` being the
  selected agent row or nil. An optional one-character `key` (not one Fleet
  already uses) is listed with the actions as `label` and calls
  `on_key(ctx)`. Sections draw by `order` (default 0), then name; the agents
  keep at least half the list area. The registry is the module's, so a
  section survives the modal being rebuilt on reconnect. A section that
  raises shows one failure line. `tuifleet.remove_section(name)` undoes it;
  `tuifleet.sections()` lists the names. `tests/bmux_fleet_sections.lua`
  holds this.
- **Session end**: `require("sessionend").register(name, fn)` runs
  `fn(session_id, reason)` once when a session is over: a headless, `-p` or
  json run finished (`headless`), the TUI or REPL exited (`tui`, `repl`), the
  studio quit (`studio`), `/new` or the studio's New chat started a fresh
  conversation (`new`), `/resume` or the studio's session picker opened
  another one (`switch`, the session left behind ends), or
  a serve thread was archived, removed or landed (`thread_archived`,
  `thread_removed`, `thread_landed`; run as a background actor, not in the
  request). Use it for work due at the end of a conversation, such as flushing
  pending promotions. A finisher may do I/O; one that raises is logged and
  the others still run. It must not write to stdout (json output is a
  contract). Resuming or unarchiving reopens the session, so its next end
  runs the finishers again. `session:end` (`{id, reason}`) is emitted after
  them for observers. A session that never ran a turn has no id and no end.
- **Spawn placement**: `swarm.add_placer(name, {accepts, spawn, description})`
  lets `spawn` run a child somewhere other than this process. When a spawn
  carries `placement`, placers are asked in registration order
  (`accepts(placement, args)`) and the first that accepts gets
  `spawn(ctx)`: `ctx.placement`, `ctx.task`, `ctx.args` (without placement),
  `ctx.id` (the child's agent id, a thread row already made), `ctx.parent_id`,
  `ctx.mailbox`, and `ctx.report(ok, text, extra)`, called once when the
  child ends. It returns true, or nil and a reason. The caller gets
  `{spawned=id, placer=name}` and awaits the id like a local child. No placer
  accepts: "no placer for this placement"; with `fork`: refused. The
  `placement` property is in spawn's schema only while a placer is
  registered, so without one the schema (and the prompt cache) is unchanged.
  `swarm.remove_placer(name)` undoes it.
- **Approval providers**: `perm.add_provider(name, {applies, on_ask, on_done,
  on_deny, priority, timeout, base})` answers permission asks for a turn that
  has no explicit approval hook (a serve job that is not parked, `-p`, an
  agent with no interactive approver). Explicit hooks win unless the provider
  claims the ask (next item); with no provider applying, the headless policy decides as before. Providers are
  asked highest `priority` first, then in registration order, and the first
  whose `applies(rec)` is true takes the ask. `on_ask(rec)` returns
  `{decision, reason, actor}` (decision approve|allow|reject|deny) or answers
  later through `perm.resolve(rec.request_id, ...)`: the ask is tracked and
  listed like any parked ask. Unanswered after `timeout` seconds (default
  `BOGGART_APPROVAL_TIMEOUT`, 900) it expires and is refused. A refusal's
  reason reaches the tool result; a provider that raises refuses. The record
  carries `rec.tool_use_id` and `rec.thread_id` when the ask was raised
  inside a model tool call (`effects.call()` is that call), so a provider
  can key its own record of the ask by the call. Profile
  agents (`perm_base`) are reached only by a provider with `base = true`.
  The approved tool sees the provider's name and `actor` through
  `invoke.approval()` (below).
  `perm.remove_provider(name)` undoes it. See [approvals.md](approvals.md).
- **Claimed approvals**: where only the provider may decide, whoever is at the
  keyboard (a second person, an approval service), add `claims(rec)` and
  `on_answer(rec, answer)` to that provider. An ask for which `claims` returns
  true is put to its `on_ask`, and the terminal, Studio or serve still shows it.
  An answer given there does not decide: `on_answer` gets `{decision, reason,
  by}` and returns true if it took it, or nil and why not. The provider decides
  when it is ready, with `perm.answer(rec, "approve"|"reject", {provider =
  name})`, and the call waits until then. "Always" and "block" are refused for
  such an ask, `GET /approvals` lists it with `decisions: ["allow", "deny"]`, and
  answering it there has the outcome `sent`. It fails closed: a `claims` or
  `on_ask` that raises refuses the call, and so does an approve that did not
  come from the provider, or a yes given before a restart. A front end of your
  own answers with `perm.answer(rec, decision, {always = ...})` and widens its
  state only when that returns true.
- **Full skill trust**: `/trust full` asks `skill:trust` `{trust}`
  (`events.ask`) first. Return `{deny = true, reason = ...}` to refuse it. A
  handler that throws refuses too. `BOGGART_SKILL_TRUST=full` is read before any
  extension loads, so check `bog.skill_trust` when yours starts.
- **Who approved a call**: inside a tool's `run`,
  `require("invoke").approval()` returns `{kind, asked, name, actor}` for the
  call being run: `kind` is `person` (an interactive approver said yes),
  `provider` (an approval provider did, `name` says which) or `policy` (the
  mode or a rule allowed it unasked, or, with `asked = true`, the headless
  policy answered the ask). It also holds when an agent runs on a worker and
  the ask was answered on the main thread. Use it to record an authority;
  `invoke.approved()` stays the yes/no for an effect that needs an explicit
  confirmation. An approval hook (`bog.approve`, or a context's `approve`)
  that answers without asking anyone returns `true, nil, {kind = "policy"}`;
  without that third value a yes counts as a person's. A capability runner
  gets the same table as `execution.approval`. Generated tools cannot reach
  it.
- **Gated tools**: `perm.gate(tool[, {when = function(input, st)}])` makes a
  tool ask before it runs under smart mode (with `when`, only for the inputs
  it returns true for); `perm.ungate(tool)` puts back exactly what was there
  before, so a tool core already gates stays gated. Do not write
  `perm.GATED` directly.
  A gate is a default, not an override. How a call is decided, in order:
  1. chat mode refuses every tool and plan mode every non-plan tool;
  2. an explicit rule for the call (`rules`) or a per-tool policy (the
     "always" a person gave, `tool_policy`) decides if there is one, the
     stricter of the two: a rule's `allow` runs a gated tool unasked, a
     `deny` refuses it, and the gate is not consulted;
  3. otherwise the mode decides: auto (and `approve_all`) allows, manual
     asks, and smart and accept-edits ask where the gate says so (its `when`,
     if any, returning true), else by the tool's declared effect;
  4. then the narrowing layers, which can only make the verdict stricter: an
     agent's own rules (`agent_rules`), policy scopes, and at the invocation
     layer the agent's allow-set of tools. None of them can allow what a gate
     asks about.
  The safety guards (credentials, the workspace boundary) apply as described
  in [approvals.md](approvals.md). To make a tool ask whatever the rules say,
  narrow it in a layer from step 4 (an `agent_rules` entry of `ask`) rather
  than with a gate. `tests/perm_providers.lua` holds this order.
- **Prompt frame**: `prompt.add_frame_contributor(name, fn[, {order}])` adds
  text to the per-turn project frame. `fn(ctx)` gets `{project, frame}` and
  returns text or nil. Contributors run by `order` (default 0, lower first),
  then registration order; one that raises is skipped with one stderr line
  and the frame builds without it. `prompt.remove_frame_contributor(name)`
  undoes it. Do not replace `prompt.project_frame`.
- **Model request gate**: `model:request` is asked (`events.ask`) before every
  model request any caller makes through `api.stream_async`, with `{session,
  model, provider, route, url, wire, est_input_tokens}`. Return `false,
  "reason"` or `{deny = true, reason = ...}` to stop it unsent; the call fails
  with an error of kind `vetoed` carrying the reason. It is fail-closed: a
  handler that throws or overruns its budget also stops the request. Asked
  once per call, not per retry.
- **Model usage**: `model:usage` is emitted once per response that came back,
  retries included, with `{session, model, provider, route, attempt, stop,
  input_tokens, output_tokens, cache_read_input_tokens,
  cache_creation_input_tokens}`. A field the endpoint did not report is nil.
- **Credential providers**: `auth.add_credential_provider(fn [, name])`
  returns a handle; `auth.remove_credential_provider(handle or name)` undoes
  it. Providers are asked in order before every model request attempt with
  `{provider, model, url, wire, key_slot, session}`, ahead of
  `<PROVIDER>_API_KEY` and the stored key. A provider answers nil (no opinion),
  a key string, `{key=}`, `{secret = "NAME"}` (a sealed secret from
  `auth.set_secret`, read in C so its value never enters Lua), `{env = "VAR"}`,
  `{command = "...", ttl = s}` (the last line of a command's output, cached
  for `ttl` seconds, default 300), or `{none = true}` (send no key). `nil, "reason"` or an error refuses: the
  request fails with that reason, unsent. With `auth.exclusive = true` the
  providers are the only source: no answer is a refusal, and neither the
  environment nor the store is read. When no provider answers, a [provider
  account](team.md#provider-accounts) may. `require("credentials")` has
  ready-made backends, each taking one value or a table keyed by provider
  name: `credentials.env(...)`, `credentials.store(...)`,
  `credentials.command(cmd, ttl)`. A key with a CR or LF in it is never sent.

## Out-of-tree C modules

Lua covers most extensions. When one needs C (a codec, a binding to a system
library), a build compiles it in without patching `src/boggart.c` and
`src/bogembed.c`:

```sh
cmake -S . -B build \
  -DBOGGART_EXTRA_SOURCES="/path/to/hello.c;/path/to/more.c" \
  -DBOGGART_EXTRA_MODULES="hello=luaopen_hello;acme.codec=luaopen_acme_codec"
```

- **`BOGGART_EXTRA_SOURCES`** (cache, `;`-separated, empty by default;
  relative paths resolve against the core source directory): C files
  compiled into `boggart` and `boggart-studio`. They see the Lua headers and
  `src/`, not boggart's warning flags. A missing file stops the configure.
- **`BOGGART_EXTRA_MODULES`** (cache, `;`-separated `name=luaopen_symbol`):
  each pair becomes `package.preload[name] = luaopen_symbol` in every
  interpreter boggart builds: the CLI's main state, worker states and the
  studio. A malformed pair or a name given twice stops the configure.

The table is generated into `<build>/bog_extra_modules.c`. Modules are
preloaded, not opened, so one costs nothing until `require(name)`; a default
build generates an empty function. This is a compile-time hook for trusted
code: the module runs in-process with everything boggart can do, and there is
no stable binary ABI between boggart versions. For a library built once and
loaded at run time, isolated by default, use the versioned native ABI
instead: [native-extensions.md](native-extensions.md).

The fixture `tests/fixtures/extra_c/hello.c` and the `extra_c_module` suite
check it end to end: CMake links `boggart-extra-test` from the same core
objects with a table for that fixture, and the suite requires the module from
the main state and a worker, then checks the default `boggart` has none.

## Test suites: core lists and extra directories

A core Lua suite is `tests/<name>.lua`, run by ctest as
`boggart --eval tests/<name>.lua` from the source directory with its own
`HOME` under `<build>/testhome/<name>`. CMakeLists.txt keeps the names in two
lists, one name per line, so branches that add suites append a line each and
do not conflict:

- `BOGGART_LUA_SUITES`: `list(APPEND BOGGART_LUA_SUITES <name>)`, run with
  `HOME=testhome/<name>` (plus `USERPROFILE`/`LOCALAPPDATA` on Windows).
- `BOGGART_BMUX_SUITES`: bmux and terminal-server suites, run with
  `BOGGART_HOME=testhome/<name>` and a 20 second default timeout.

Every Lua suite that is not labelled `live` also gets `HOME=testhome/<name>`
and an empty `CLAUDE_CONFIG_DIR` from `boggart_finish_lua_suites` (`HOMES`),
unless its command sets `HOME` itself. A suite that set only `BOGGART_HOME`
used to read the developer's `~/.claude.json`, connect their MCP servers, and
fail when one of them was slow; `tests/test_registration.lua` now checks that
no hermetic suite runs with the real home. A suite that starts its own
`boggart serve` should pass that child a scratch `HOME` too, so the suite
stays hermetic when run by hand.

Per-suite timeouts stay as `set_tests_properties` lines after the loops.

### Extra test directories

A build that layers its own code over the core (an overlay, a distribution, a
downstream fork) registers its suites without editing CMakeLists.txt:

```sh
cmake -S . -B build \
  -DBOGGART_EXTRA_TESTS="/path/to/suites;/path/to/more-suites" \
  -DBOGGART_EXTRA_LUA_PATH="/path/to/lua"
ctest --test-dir build -R my_suite
```

- **`BOGGART_EXTRA_TESTS`** (cache, `;`-separated directories, empty by
  default; relative paths resolve against the core source directory). Every
  `<dir>/*.lua` becomes a suite named after the file, run exactly like a core
  suite: `boggart --eval <absolute path>`, working directory = the core source
  directory, `HOME=<build>/testhome/<name>`. A name that clashes with an
  existing test, or a missing directory, stops the configure.
- **`<dir>/suites.cmake`** (optional) picks the suites when a directory also
  holds helpers that are not tests. It is included before registration and
  appends names (file name without `.lua`) to `BOGGART_EXTRA_SUITE_NAMES`;
  when it exists, only those names register:

  ```cmake
  list(APPEND BOGGART_EXTRA_SUITE_NAMES my_suite my_other_suite)
  ```

- **`<dir>/HELPERS.txt`** (optional) names the files that are not suites, one
  file name per line, `#` for comments. A `<dir>/*.lua` that is neither
  registered nor named here stops the configure, so a suite left out of
  `suites.cmake` cannot go unrun unnoticed; so does an entry with no file.
  A suite registered only on some hosts is declared with
  `boggart_declare_lua_suites(<name>)` in `suites.cmake`.

- **`<dir>/tests.cmake`** (optional) is included after the directory's suites
  are registered, for test properties:

  ```cmake
  set_tests_properties(my_suite PROPERTIES TIMEOUT 60 RUN_SERIAL TRUE)
  set_tests_properties(my_gpu_suite PROPERTIES SKIP_RETURN_CODE 77)
  ```

  A suite that cannot run on this machine exits 77 (`os.exit(77)`) and, with
  `SKIP_RETURN_CODE 77`, ctest reports it Skipped rather than failed.

  Both files see the directory as `BOGGART_EXTRA_TEST_DIR`.
- **`BOGGART_EXTRA_LUA_PATH`** (cache, `;`-separated directories). The extra
  suites (not the core ones) get `LUA_PATH` and `LUA_PATH_5_5` set to
  `<dir>/?.lua;<dir>/?/init.lua;...;;`, so `require` finds those modules ahead
  of the embedded ones; the trailing `;;` keeps Lua's default path. boggart
  honours the standard Lua variables: the core does not set `LUA_NOENV`, and
  `lua/boot.lua` only prepends the user overlay (`~/.boggart/lua`) to the path
  the interpreter built from them.

Fixtures for the hook live in `tests/fixtures/extra_tests` (a passing probe
plus a `lib/` module for the Lua path) and `tests/fixtures/extra_tests_skip`
(a suite that exits 77, with `suites.cmake`, `HELPERS.txt` and `tests.cmake`). They are not
registered by default; `python3 tests/extra_tests_hook_test.py --build-dir
build` reconfigures a built tree with them, checks registration, the skip and
the Lua path, and clears the hooks again.

## Build identity

`boggart --version` names the build, not just the release: `boggart
0.2.0+9a0304b` (or `+9a0304b-dirty` when tracked files differed from the
commit). `boggart --version --json` prints one object:

```json
{"version":"0.2.0+9a0304b","base":"0.2.0","core":"9a0304b...","dirty":false,"schema_version":2}
```

`core` is the full commit (null when the build does not know it) and
`schema_version` is the store schema the binary reads and writes
(`lua/store.lua`). `boggart-studio --version` prints exactly the same. Inside
the harness the same data is `boggart.build` (`version`, `base`, `suffix`,
`core`, `dirty`, `schema_version`); `GET /health` carries it as `build` and
`boggart doctor` prints it under "build".

The values are fixed when CMake configures (`cmake/BuildIdentity.cmake`
writes `boggart-build.h` in the build directory). By default they come from
git, and only when the source directory is the top of its own work tree; a
commit or checkout re-runs the configure, the dirty flag is as fresh as the last
configure. A build from an exported tree (a tarball, or a packager that
assembles the core with other parts) passes them in:

```sh
cmake -B build -G Ninja \
  -DBOGGART_BUILD_COMMIT=<core sha> -DBOGGART_BUILD_DIRTY=OFF \
  -DBOGGART_VERSION_SUFFIX=+<parts>
```

`BOGGART_VERSION_SUFFIX` replaces the default `+<commit7>[-dirty]` suffix;
`BOGGART_BUILD_COMMIT` still fills `core`. The `version_parity` suite checks
that every surface agrees.

## Where to go next

- Authoring templates and the sandbox contract: docs/skills-and-tools.md
- The execution model (lifecycle, combinators, verifiers): docs/callables.md
- Capability sandbox and permission boundaries: docs/skills-and-tools.md
- The station transport and going past MCP: docs/station-zmq.md
- The C/Lua boundary (why a route is C or Lua): docs/control-surfaces.md
