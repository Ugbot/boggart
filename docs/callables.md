# Callables: skills and tools as a little language

Status: core shipped (2026-09-10). `lua/callable.lua`, `tests/callable.lua`.

## The idea in one line

A skill or a tool is a value you can call, compose, and grow with code, and the
model call is just one primitive among them.

## Three lenses on the same thing

The design reads three ways at once; each names a real property.

**Try / verify / finally.** An invocation has deterministic setup that can
answer without the model (`before`), a body, a verification phase, and cleanup
that always runs (`finally`). Verification can fail the invocation. Cleanup is
separate, runs even after body or verification failure, and cannot turn either
failure back into success.

**Unity GameObjects.** A Callable is an entity; behaviors attach as components;
boggart is the engine calling their lifecycle hooks. You extend a skill by
attaching a component that owns one deterministic slice, not by rewriting the
skill. `get` is GetComponent, `send` is SendMessage.

**Scheme.** It is a small combinator language. Callables are values;
`chain`, `first`, `cond`, `loop`, `then_`, `catch`, `verify`, `retry` are the
special forms. The model call is `eval` — the interpreter of last resort. Prose
is quoted intent; a Callable is compiled; every combinator you write is one
more thing that never reaches the interpreter.

The three agree on the point: **move work from the model into code, one slice
at a time, and the skill keeps working the whole way.**

## The gradient

Today a skill is prose the model reads and executes turn by turn — prose with
tool-call holes. Even a rigid five-step procedure spends a model round-trip per
step. The Callable model inverts it to code with model-call holes: `before`
does the deterministic setup, `cond` routes, `loop` iterates on a code
stop-evaluation, `verify` checks the result, and the model is called only where
judgment is actually required.

A skill migrates monotonically. Prose moves into components one step at a time;
each move deletes a model round-trip. A half-converted skill is prose-heavy and
correct; a fully-converted one calls the model zero times and is a Lua tool
wearing a skill's clothes. The `tools` table already records calls/failures/ms,
so you can see which skills have paid down their model cost.

## The primitives

    callable.new{ name=, before=, run=, verify=, finally= } -- an entity
    node:attach(component)                            -- AddComponent
    node:get(name)  node:send(msg, ...)               -- GetComponent / SendMessage
    node:result(args)                                  -- structured outcome
    node:invoke(args)  node(args)                      -- compatibility invocation

Lifecycle per invocation: every component's `before` (attach order) → the first
`run` → each verifier (attach order, stopping at the first failure) → every
`finally` (reverse order, always). A `before` returning `{ done = value }`
short-circuits the body but still proceeds through verification and cleanup;
`{ set = {...} }` threads facts into the ctx.

A component (or skill) marked `prefer = true` has a soft `before`: it is the
code path tried first, and when it declines (no `done`), raises, or its `done`
value fails the node's verifiers, the invocation carries on to the body (the
model) instead of failing. Each fallback is in `outcome.fallbacks` as
`{ component, reason = "declined"|"error"|"unverified", error }`. A preferred
answer that passes is not verified a second time. Without `prefer`, a `before`
that raises fails the call, as before.

`result` (also exposed as `invoke_result`) returns
`{ status, value, error, verification, cleanup_error, fallbacks }`, with status `success`
or `failed` and `verification.ok` when a verifier ran. On success, `invoke`
and call syntax keep the existing API and return `value`. On failure they raise;
when cleanup also failed, the raised message includes both the primary and
cleanup errors. Use `result` when a caller must inspect failure without catching
an exception.

## The special forms

    chain(a, b, c)          -- sequence; thread each result into the next (begin)
    first(a, b, c)          -- fallback; first real value wins (or / register_fallback)
    cond{ {test, body}, … }  -- code-decided branch; only the chosen body evaluates
    loop{ body=, until_=, max= }   -- iterate; until_ is a CODE stop-evaluation
    node:then_(next)  node:catch(fn)   -- compose; handle a raise
    verify(node, check)     -- run node, assert check(result) with code
    retry{ node=, check=, max=, repair= }   -- re-drive until it verifies
    model{ prompt=, tools= }   -- the eval primitive: a scoped model turn

### Stop-evaluations

`loop`'s `until_` is the sharpest case. Agentic loops (react-until-goal, ralph,
swarm rounds) ask the model "are we done?" every pass. A code stop-evaluation
answers for free when it can, and only a body that itself needs the model
spends a turn. `until_` receives `{ i = pass, last = the last result }` and
returns truthy to stop; `max` is the runaway backstop.

### Verifiers

A verifier is code that checks a result is real, not a model opinion. `verify`
runs a node and asserts a code check over its output, raising with a reason on
failure so an enclosing `retry`/`catch`/`loop` can react. A skill carrying a
`verify` FUNCTION gets a verifier component automatically: it runs after the
body and before finalizers. Returning anything other than `true`, or throwing,
produces a failed outcome. A `verify` STRING remains a model-run tool for skills
that have not moved that check into code yet. `retry` is the contract: run,
verify with code, repair, again — the retry decision is code, so a flaky tool is
re-driven without a model turn deciding to.

### The interpreter seam

`model{}` is `eval` made explicit: a Callable whose run does a scoped model
turn. `callable.evaluator` is the default, wired by the runtime to a real turn;
a test injects its own so the pure combinators stay testable without a model.
Everything else in the file is a special form or a compiled primitive.

## Call from anywhere

    bog.C(name)              -- a Callable for a skill or a tool, by name
    bog.tools.get(name)      -- a Callable over the tool registry
    bog.skills.as_callable(name)   -- a Callable GameObject for a skill
    bog.skills.invoke(name, ctx)   -- run a skill's code path directly

A skill from a pack or a team is called at the version the calling run is
pinned to ([extensions.md](extensions.md#pins-runs-keep-the-version-they-started-on)),
as its tools are: an upgrade while the run goes on changes later runs only.

The model invokes a skill or tool by name; any Lua invokes it identically;
both go through one path. So a skill can call another skill as code, a tool can
be a step in a chain, and a stop-evaluation can invoke a tool to check state —
all without a model turn, all crossing the permission gate the same way a
model-issued call does.

## Converting a skill: what moves to code, what stays prose

Not every step should move. The rule that keeps a conversion safe:

- **`before` is safe, idempotent setup only** — reads and checks (pin a ref,
  read a fixed file, gather state), never a side-effecting action. A build, a
  deploy, a test run is the skill's *action*, and the model decides to take it;
  a `before` runs on every adoption, including when the skill was adopted to
  answer a question. Putting an action in `before` is the one real footgun.
- **`before` short-circuits with `{ done }` only when the answer is complete
  and free** — an empty diff, no merge in progress, a CLEAR report. Otherwise
  it `{ set }`s facts and lets the model do the judgment.
- **A `verify` check over a runtime-chosen file needs the file threaded.** A
  check over the whole tree (conflict markers, leftover worktrees) runs as code
  cleanly. A check over "the file the model just wrote" needs the path the model
  chose: declare `saves = "<arg>"` on the provided tool that writes it, and the
  unit invocation records the path as `ctx.saved_path` for a verify FUNCTION
  (docs/skills-and-tools.md). Files written with the built-in `write` and `edit`
  are recorded too, so a skill with neither a save tool nor a verify FUNCTION can
  use `verify = { tool = "<checker>", code = true }`.
- **Pure judgment, craft, and knowledge skills stay prose.** They are already
  Callables: an entity with a single model run. Guidance (grilling, research),
  craft (prose, tension), and knowledge packs (the luadox skills) have no
  deterministic slice to extract; converting them adds nothing.

The wins cluster where there is real plumbing: the git / build / diagnosis
skills for `before` and arg-free `verify`, and the state-reading skills
(supervisor) for `before`. The base set converted this way: code_review
(before), supervisor (before + short-circuit), resolving_merge_conflicts
(before + verify), git_worktree (finally teardown). The rest stay prose because
prose is already the right shape for them.

## When the lifecycle runs: a skill as a unit, not an ambient grant

A skill's `before`/`finally`/`verify`-function run when the skill is invoked
**as a unit** — `bog.skills.invoke(name)`, `bog.C(name)(args)`, the combinators,
an automation, or a slash command. They do NOT run when a skill is merely
*resolved into an agent's ambient tool grant*.

This boundary is deliberate. A skill adopted into a long conversation is a set
of granted tools plus prose; the model reaches for them across many turns.
Running `code_review`'s `before` (which shells `git_diff`) on every message —
including "hi" — and short-circuiting on an empty diff would break normal chat.
`before` is per-invocation, not per-turn.

So `resolve()` (the ambient path, `lua/thread.lua`) reads a skill's
`instructions` and `tools`, and its `instructions` function degrades correctly
when called without a ctx: it renders the prose the model then follows
("see `git status` for the conflicting files"). A `verify` STRING becomes the
model-run nudge; a `verify` FUNCTION becomes a note that the output is checked
in code (the function itself runs on the unit path, not here).

`spawn` honours the lifecycle: a sub-agent whose job IS a skill
(`spawn{ skills = {"code_review"} }`) is a unit invocation (`skills.unit`,
run by `thread._run`). Each named skill's `before` runs at the child's start,
in the order named; a `{ done }` answers for the child with no model call, and
`{ set }` facts are rendered into its instructions (a function `instructions`
is re-run with the ctx) before its first turn. The turn and its exit contract
run as the body; then each verify FUNCTION gates the child's result (a failure
fails the child, with the reason in its result), and every `finally` runs,
always. ctx.args carries `task`, `dir` (the child's worktree, when it has one),
`deliverables` and `path` (the first deliverable). A skill's code `run` is not
used there: the child's body is its turn.

Only the spawn tool's `skills` are a unit. Skills an agent spec lists, a routed
delegate's skills (lua/dispatch.lua) and a session's adopted skills remain an
ambient grant and run no lifecycle.

## Trust

Code that runs instead of the model runs with authority and no human mid-step,
so the capability sandbox matters (docs/skills-and-tools.md): a builtin skill's
`before`/`run`/`finally` are trusted like `provides.run` today; an imported or
crew skill's code runs in the capability sandbox until blessed. Front-end calls
use permission gates, but the audit found nested raw-dispatch paths that do not
yet share one enforcement boundary. BRAIN-13 tracks that repair; a trusted
component's direct call is not proof of a sandboxed effect.

Generated tool bodies and model-authored skill bodies in sandboxed trust mode
have instruction and memory limits. Nested bounded calls compose their count
hooks with the enclosing hook and restore it on every exit; sandbox-created
coroutines inherit the active hook. A tripped limit cannot be caught: the
sandbox's `pcall`/`xpcall`/coroutine functions re-raise it. A running-time
deadline (`tools.LIMITS.wall_ms`, on by default; callers may only shorten it)
bounds wall-clock execution between instructions, excluding time yielded on host
work. A single blocking native call still executes outside both counters and
must use the host operation's own timeout (for example, `proc.run`/`bash`). Built-in functions and user overlay event files are trusted
host code. `/trust full` also gives model-authored skill code full host authority
and no generated-body budget.

Context providers and a general workflow runtime are still future integration
work. The shipped surface here is Callable lifecycle/composition plus direct
skill and tool invocation; do not treat those planned runtimes as available.

## Worked example: code_review's setup as code

STEP 1 of `code_review` pins a git ref and fails on an empty diff — pure
plumbing that costs a model turn today. As a component:

    before = function(ctx)
      local ref = ctx.args.ref or bog.C("bash")({ command = "git rev-parse main" })
      local diff = bog.C("git_diff")({ base = ref })
      if diff == "" then return { done = "nothing to review (empty diff)" } end
      return { set = { ref = ref, diff = diff } }
    end,

An empty diff now answers in zero model turns; a real diff hands the model a
turn that already knows `ref` and `diff`, with the prose one step shorter. Do
this for STEP 2 and STEP 3 and the model is left only with the judgment: the two
review axes.

## Build order

1. `finally` — smallest, highest safety payoff, the guaranteed teardown.
2. `before` with `{ done }` — the zero-turn win.
3. the combinators — `loop`/`cond`/`verify`/`retry`, the language.
4. `model` wired to the real turn — close the interpreter seam so a skill can be
   an arbitrary mix of code and scoped model steps.

Steps 1–3 and the structured verifier/finalizer lifecycle are shipped in
`lua/callable.lua`; step 4 is the wiring into the agent turn.
