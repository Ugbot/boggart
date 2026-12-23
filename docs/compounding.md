# The compounding runtime: what we are actually building

Status: thesis (2026-09-11). The frame the callable, memory, and team work
all serve.

## The one sentence

An agent runtime whose cost per task falls and whose ability rises with use,
because it compiles its own experience into deterministic code it prefers over
model calls, verifies that code against the model, falls back to the model when
the code does not fit, and shares the compiled capability across a team.

## The bet

Every other agent framework keeps the model as the executor. Each run of the
same task costs the same: the model reasons through it again, at the same
latency, the same tokens, the same nondeterminism, forever. LangChain graphs do
not learn; aider re-derives each session; a prompt is a prompt.

boggart's bet is different: **the model's role shifts from executor to compiler
and judge.** The first time a task-shape appears, the model does the work. The
deterministic parts of that work — pin a ref, gather files, check a result,
decide a loop is done — are a program the model was hand-interpreting. Once
written as Lua, they are free next time. The model is left only the novel
judgment, and the judgment surface per task-shape shrinks with exposure.

Stated as economics: today an agent task is O(model calls). The aim is that a
repeated task-shape becomes O(1) code plus O(model) on only the novel delta.
The model becomes the thing that writes and checks the code, and the safety net
when the code does not fit — not the thing that runs every step.

## Why this is possible here and not elsewhere

Three properties, all already true, make the compilation a first-class move
rather than a research aspiration:

- **One substrate.** Capability is Lua the agent reads, writes, and reloads.
  There is no plugin format to author against, no second language. The model
  can write the code that replaces its own future calls, mid-task
  (`define_tool`, `define_skill`, a skill's `before`/`finally`).
- **A calculus to compile into.** The Callable model (docs/callables.md) gives
  the model an eval primitive and a set of special forms — `chain`, `cond`,
  `loop` with a code stop-evaluation, `verify`, `retry`, `first`. Control flow,
  branching, iteration, and checking are things code can express, so more of a
  procedure than "call the model again" has a home.
- **Measurement.** The tools table already records calls, failures, and
  cumulative time per capability. Whether a compiled slice paid for itself is an
  answerable question, not a belief.

## The three loops that must all turn

The flywheel is not one loop. It is three, and it compounds only when all three
turn.

1. **Compile (per instance).** A task runs; its deterministic slices are
   identified; they are written as code — a `before` that short-circuits, a
   tool, a verifier — and preferred over the model next time. Measured, so the
   payoff is visible.
2. **Know (per instance).** Experience becomes memory; recall surfaces it so the
   model does not re-derive what it already learned; the unused decays so the
   base stays sharp.
3. **Share.** Remote and team support is coming.

## Two axes: deepen and widen

"Increasing the ability base" is two motions, not one, and the compounding
runtime needs both.

- **Deepen** (cheaper at known work): compile the deterministic slices of a
  task-shape you already have skills for into code. The model-calls-per-task
  curve falls. This is everything above.
- **Widen** (capable at new work): when a genuinely new *domain* appears — a
  field the runtime has no skills for: a new codebase's conventions, hardware
  bring-up, legal review, a game's rules — model it. Produce the domain's
  vocabulary, its actions, its ways of working, and what "correct" means, so
  the compile and know loops have something to turn on in new territory.

Without widen, the runtime only ever compounds on shapes it was born knowing.
With it, the ability base grows into fields it has never seen, and then deepens
there. Deepen makes known work free; widen makes new work possible; both feed
the same three loops.

## Modeling a new domain

A **domain is the unit above a skill.** A skill is a way of working; a domain is
a whole field of work — its language, its actions, its procedures, its
standards. The project is already the unit of context (`lua/project.lua`): it
scopes memory, skills, tools, and search. So a domain lives in a project, and
modeling one means giving that project an *executable* model, not a document:

- **Vocabulary** — the domain's entities and relations, the ubiquitous language
  (DDD). Named once, in project memory, so every skill and prompt in the domain
  refers to the same things by the same names and cannot drift.
- **Actions** — the domain's verbs, as tools (Callables). `rollout_status` and
  `scale` for a kubernetes domain; `save_chapter` and `check_canon` for a novel.
  Drafted by the model via `define_tool`, scoped to the project.
- **Skills** — the domain's ways of working, as project-keyed skills over those
  actions, drafted via `define_skill`.
- **Verifiers** — what correct means in the domain, as code (docs/callables.md):
  a kubernetes deploy is verified by a healthy rollout, a chapter by its canon
  check. So domain work is checked in the domain's own terms, not the model's
  opinion.

Modeling a domain is therefore itself a compile: a bootstrap pass (the
`domain-modeling` skill, elevated to emit executable capability) that turns a
description plus some sources into vocabulary + actions + skills + verifiers,
registered scoped to the project. The output is a **domain-pack**: vocabulary,
actions, skills, and verifiers that the runtime can reuse for that domain.

Built (BCALL-4): `lua/domainpack.lua` and the `domain_modeling` skill. The
skill reads the sources and installs one JSON manifest through the tool it
provides, `skill__domain_modeling__domain_pack`. Install checks the whole
manifest, compiling every body, before it writes anything. It then puts:

- each vocabulary term into the project's memory, as `<term> (<pack>)`;
- the actions and verifiers into one carrier skill, `domain_<pack>`, as tools
  compiled in the `define_tool` sandbox. They are granted together as
  `skill__domain_<pack>__<tool>`, and the vocabulary is the carrier's
  instructions;
- each skill in as `<pack>_<skill>` over those tools. Its `verify` names one
  of the pack's verifiers, and its instructions end with the vocabulary. The
  verifier is a code check as well as a tool the model is told to run: the
  skill stores `verify = { tool, code = true }`, and a unit run of it
  (`spawn{skills=}`) calls the verifier with `{ output, task, path }` on the
  answer. It passes only by answering `ok`, `{ ok = true }` or a last
  line `VERDICT: PASS`; any other
  answer is the reason the run fails (`skills.tool_verdict`).

Every skill is keyed to the project, so other projects do not list it.
Installing again replaces the pack. `export` returns the manifest, and
installing that manifest in another project shares the skills: each project
keys them, and they are deleted only when the last project uninstalls the
pack. Still open: packs are not published through moot (docs/team.md). Moot
bodies are data only until signed skill-packs with trust tiers exist, and a
pack carries tool bodies; `export` and `install` of the manifest are the hook
that sharing will use.

Once a domain is modeled, the three loops turn inside it: its skills compile
their slices to code (deepen), its memory accrues and decays (know), its
domain-pack is shared (share). Widen bootstraps a field; deepen and the loops
compound it.

## The load-bearing rule: prefer, never replace

The failure mode that kills this vision is over-compilation. Code is
deterministic but brittle; the model is flexible. A slice compiled too eagerly
breaks on the case the model would have absorbed. So the compiled path is never
a replacement — it is a preference with the model as fallback:

    first(compiled_code, eval)

Try the code; if it does not fit — returns nothing, fails its verifier, errors —
fall through to the model. This is `register_fallback` and `first` already, and
it is the shape every conversion should take. "More code, fewer model calls" is
safe precisely because the model is always still there underneath. The goal is
to lower the *rate* the model is reached, not to remove it.

## What is built, and the gaps that keep the flywheel from turning on its own

Built: the substrate (callables, combinators, verifiers, fallback), the
authoring (self-written tools/skills, the `before`/`finally` lifecycle), the
gradient (a skill migrates prose to code slice by slice), the measurement data
(the tools table), and the designs for memory retention and team sharing.

Missing — and these are what make it a passive possibility rather than a
self-driving flywheel:

- **The compile trigger.** Built as `lua/costledger.lua` (BCALL-3). Every model
  call made for a task shape carries `task_shape` on its `span:turn` record,
  and every finished run of a shape appends a `shape:run` record (code or
  model answered). A shape is a child spawned to carry out skills
  (`spawn{skills=}` is `skills:a+b`) or an equivalence step. After each run
  the trigger checks the shape: run at least three times, still reaching the
  model, at least three recorded inputs, and no input the model answered two
  ways. A shape that qualifies is announced once (`compile:candidate` event,
  `/ledger`). If an extension has set `costledger.drafter`, the trigger asks it
  for code (a function, or Lua source run with no host access and a bounded
  instruction count) and promotes it through the equivalence check. The
  promoted code then answers the next unit run ahead of the model. A model
  drafter is built in (`costledger.model_drafter`): one model turn with no
  tools, the proposal as the task, the last ```` ```lua ```` block of the reply
  as the source. It runs on its own as shapes qualify only when
  `BOGGART_COMPILE_DRAFT=1`, since it spends model calls nobody asked for;
  `/ledger compile <shape>` runs it on demand. What drafting cost is kept on
  the shape's `shape:compile` record (`draft_calls` in the ledger). Code
  promoted from source is stored with the shape's samples, so a later process
  reloads it; it replays the recorded inputs first and drops code that no
  longer matches. Code promoted as a bare function lasts only for its process.
- **The equivalence check.** Replacing a model step with code should be verified
  — run both on real inputs, confirm the code matches the model's behaviour,
  then trust the code. Built as `lua/equivalence.lua`: a ledger records each
  model step's inputs and answers per task shape, and `promote(shape, code)`
  replays the recorded inputs through the candidate and replaces the model step
  only when every answer matches (at least three samples). A mismatch keeps the
  model and stores the failing inputs with expected and actual answers. The
  promoted step runs as `prefer` code over the model. A spawned skill unit
  records its passed model answers as samples (input `{task}`, output the
  answer), so the trigger above has something to check against.
- **Prefer-with-fallback as the default shape.** Conversions should land as
  `first(code, eval)`, so a compiled slice that does not fit degrades to the
  model instead of failing. Built: a `before` marked `prefer = true` is soft
  (code, else the model when it declines, raises or fails verify); see
  docs/callables.md. What remains is making it the default for new conversions.
- **The unit-invocation wiring** (BCALL-1) so the lifecycle actually runs where a
  skill is a unit — the swarm — and the zero-model-turn win lands.
- **Recall good enough to displace re-derivation.** Memory only cuts calls if the
  model trusts recall over re-checking. Retrieval quality is the gate.

## The metric that proves it is real

Not "fewer model calls" in the abstract — that is easy to fake by degrading
quality. The claim is specific and measurable: **model-calls-per-task-shape
trend down over repeated exposure, while the number of task-shapes handled trends
up.** Cost per repeated task falls; reach grows. If that curve is visible in the
telemetry, the flywheel is turning. If it is not measured, this is a nice
architecture and an unproven promise.

The instrumentation is the cost ledger (`lua/costledger.lua`, `/ledger
[24h|7d|30d|all]`). For each task shape it shows runs, how many code answered,
model calls and tokens, calls per run, the last run against the one before,
and the trend from the earlier half of the runs to the later half. A per-day
curve shows calls per run against shapes handled. The flywheel counts as
turning when more shapes are getting cheaper than dearer and the number of
shapes handled is not shrinking.

## How the pieces line up under this frame

- **docs/callables.md** — the calculus you compile into. The compile loop's
  substrate.
- **docs/team.md** — remote and team support status.
- **docs/extending.md** — the four routes capability arrives by, all resolving to
  the same Callable, all compilable.
- **docs/projects.md** + `lua/project.lua` — the project as the domain's scope;
  the widen axis lives here (a domain is a project with an executable model).
- **BCALL** — the compile loop's remaining wiring (lifecycle in the swarm,
  verified conversions).
- `lua/costledger.lua` — the compile *trigger* and the cost *ledger*: the
  piece that turns three loops that *can* turn into three loops that *do*.
