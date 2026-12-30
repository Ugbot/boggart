# Skills — a described library of capabilities (that can be code)

A **skill** is the extension substrate — all-in on Lua, where other harnesses have the
model write Python/Node. It's a Lua table, stored as a file under `lua/skills/<name>.lua`
(baked in), `~/.boggart/lua/skills/<name>.lua` (overlay), **or in the database**:

```lua
return {
  description  = "one line, for listings",
  instructions = "spliced into the agent's system prompt under # Skills",
  tools        = { "read", "bash", "mcp__github__*" },  -- allow-list of tool names
  provides     = { … },                                 -- its OWN tools, keyed by name
}
```

`description`/`instructions`/`tools` are prose + permissions. **`provides` is the code
half** — a described table of the tools the skill carries.

Optional **`invocation`**: `"model"` (default — `find_skill` / auto-dispatch may
surface it) or `"user"` (only when explicitly granted; hidden from default
`find_skill`). Markdown imports map `disable-model-invocation: true` → `"user"`.

Optional **`keywords`**: a list of extra routing words (`{ "story", "chapter",
"scene" }`), indexed with the tool names so a request phrased one way meets a skill
described another.

## Auto-routing the session's own agent (`/autoskills`)

Off by default; `/autoskills on` (persisted as `config.skills.auto`) or
`BOGGART_SKILL_ROUTE=1` turns it on. While on, each new user turn of a session with
**no skills set** picks its skills by BM25 over that turn's text (the same FTS5 index
as `find_skill`, `lua/skillrouter.lua`), so a story request loads the writing skills
and offers only their tools and instructions instead of the whole registry. No model
call is involved.

- Picked: hits with a positive score, at least 80% of the best, at most 3; `core` and
  `comms` are never picked (core is always added).
- The agent also always gets `core` (read, write, edit, bash, list) and the meta tools
  `find_skill`, `skills`, `remember`, `recall`, `forget`, so it can still reach a
  skill the router missed.
- Function words ("the", "next", "where", "please", ...) are dropped before the
  search, so "draft the next chapter" is not matched to a skill that says "what to
  do next".
- A turn under three content words ("yes", "keep going") or with no match keeps the
  current set. While the best hit is already loaded the set is kept as is, so the
  tool list at the head of the prompt cache does not change turn to turn.
- Skills set on the session (or an agent spec) always win: routing never replaces a
  choice someone made.
- Each change is recorded on `sess.routed` (`/autoskills` shows it), logged, and
  emitted as `skills:routed { session, skills, why }`.

The REPL, the cTUI and Studio all build the session's agent through
`thread.session_agent(sess, skills, text)`, which is where routing happens.

## `provides` — a table keyed by tool name

`provides` maps a tool name to its described definition. Each value has an optional
`description` + `input_schema` (its model-facing doc/schema) and **exactly one of**:

- **`run = function(args) … end`** — a real Lua function, **full authority**. Only honoured
  from a **built-in, in-repo** skill file (reviewed code). Structural: the serializer can't
  write a function, so a `run` entry can only exist in a hand-written baked file.
- **`body = "…lua source…"`** — a Lua source string, compiled through the **same sandbox as
  `define_tool`** (`build_def` → `tool_env` + an instruction/memory budget). This is what the
  model writes, so **everything model-authored is sandboxed by construction.** With
  `cpu = true` beside it, the body
  [runs off the shared loop](skills-and-tools.md#cpu--true-a-tool-that-computes-for-long).

```lua
provides = {
  word_count = {
    description  = "Count the whitespace-separated words in args.text.",
    input_schema = { type = "object", properties = { text = { type = "string" } } },
    run = function(args)
      local n = 0; for _ in tostring(args.text or ""):gmatch("%S+") do n = n + 1 end
      return tostring(n)
    end,
  },
}
```

**Managed exactly like MCP tools.** A provided tool is registered into the shared registry as
**`skill__<skill>__<tool>`** (parallel to `mcp__<server>__<tool>`), and a skill grants its
whole namespace with **one wildcard** `skill__<skill>__*` (parallel to `mcp__<server>__*`).
Provided tools are excluded from the unrestricted default tool list — like an MCP server's
tools, they surface only for an agent the skill was granted to.

## Importing markdown — including code

`import_skill` compiles an ecosystem SKILL.md (YAML frontmatter + prose) into a Lua skill —
one substrate. A **`## Tools`** section becomes the skill's `provides`:

```markdown
---
name: text-kit
description: Text helpers
---
Use these for text.

## Tools

### shout
Uppercase args.text.

```lua
return tostring(args.text or ""):upper()
```
```

Each `### <name>` subsection → a provided tool: its prose is the `description`, its ```lua
fence is the `body` (sandboxed like any model-authored code). The rest of the markdown is the
skill's `instructions`.

## Storage — files or the database

Authored/imported skills persist as a **Lua file** by default (editable, hot-reloadable).
Pass **`store="db"`** to `define_skill`/`import_skill` to keep the same Lua source in the
SQLite kv store instead (portable, travels with the store, no stray files). Load precedence:
overlay file → embedded → database (a file/builtin of the same name shadows a DB skill).
`doctor` and the `skills` tool list all three; `list()` marks each skill's source.

## Trust: hybrid by default, switchable

- Built-in skills carry trusted `run` functions.
- Model-authored skill code (`body`) is **sandboxed** by default (no `io`, no destructive
  `os`, no `require`, plus a runtime budget).
- **`/trust full`** (or `BOGGART_SKILL_TRUST=full`) compiles model bodies against the full
  `_G` with no budget; `/trust sandboxed` restores it. The current mode shows in `doctor`.
  An explicit, loud opt-in — in `full`, model-written Lua has unrestricted io/os/network.
  An extension can refuse `/trust full` (`skill:trust`, [extending.md](extending.md)).

## Lifecycle

- **`resolve`** (per spawn) stays pure and cheap: it folds a skill's `skill__<skill>__*`
  wildcard into the allowlist. No compilation on the hot path.
- **materialize** (at `tools.lua` load, on `/reload`, and on `skills.save`) compiles bodies →
  registry, keyed by body so an edit re-registers, with authoritative pruning of dropped
  tools. A body that fails to compile is skipped + logged — it never breaks a spawn.
- **`define_skill`** authors skills (each `body` compile-checked before it persists);
  **`import_skill`** compiles markdown (including its `## Tools`).
- **unit invocation** (`skills.invoke`, `bog.C`, or Callable composition) runs
  `before`, the body, function-valued `verify`, then `finally`. Verification is
  a failure-producing phase; cleanup remains guaranteed and its error is retained
  separately. Ambient `resolve` does not execute lifecycle hooks.

## `provides` vs `define_tool`

Two authoring surfaces, one sandbox. Use **`define_tool`** for a standalone, scoped
(session/project/global), provenance-tracked helper stored under `~/.boggart/lua/tools/`. Use a
skill's **`provides`** for tools *inseparable from a way of working* — they travel with the
skill. Both compile through `build_def`/`run_bounded`, so there is exactly one sandbox and one
budget for all model-authored Lua. Nested generated calls preserve and advance
the enclosing instruction hook, and sandbox-created coroutines inherit it.
A tripped budget is sticky: the sandbox's `pcall`, `xpcall` (its handler is
skipped), `coroutine.resume`/`wrap`/`close` re-raise the abort instead of
returning it, so a program cannot catch its own termination and carry on.
Every body also runs under a running-time deadline (`tools.LIMITS.wall_ms`,
30 s by default): wall-clock time spent executing, not time spent yielded on
host work. It is checked between instructions, so it stops a chain of long
native calls but cannot interrupt one blocking native call mid-way; those rely
on the host operation's own timeout. The `lua` tool takes `timeout_ms`, which
can shorten the deadline but never lengthen or remove it. Trusted built-ins and
`/trust full` code remain outside this generated-body budget.

Each run also budgets its `tools.call` crossings. A program can fan out by
starting calls in coroutines that park mid-call, so at most
`tools.LIMITS.fanout` (32) may be in flight at once, and `tools.LIMITS.calls`
(1000) may be made in all. One result may carry at most
`tools.LIMITS.crossing_bytes` (1 MiB) back into the program, and all results
together `tools.LIMITS.total_bytes` (8 MiB). Over a cap the call is not made,
or its result is withheld, and the program gets a `Tool error:
[resource_limit]` or `[result_too_large]` to act on. The budget belongs to the
run, so nested coroutines share it and retrying does not reset it; a generated
tool called from another gets its own. `tests/sandbox_escape.lua` is the
escape suite both surfaces are held to (bytecode, loaders, metatables, `debug`,
coroutine hooks, allocator exhaustion); a newly found hole is added there.
