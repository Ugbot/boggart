# boggart — direction, planning & competitive analysis (map)

One place that ties together the strategy, the competitive/borrow studies, the
planning work, and what is **built vs specced**. The detailed material lives in
the docs referenced here; this is the map so it can be reviewed and merged as a
whole.

## Competitive analysis & borrows

- **`peers.md`** — product-surface snapshot (TUI / studio / permissions)
  against **Codex**, **Goose**, and **Claude Code**. Kernel is a peer; the
  remaining gaps are chrome, policy, and distribution. Next honest step on all
  three: TUI permission bar (`perm.lua` already matches Goose modes in studio).
- **`comparisons.md`** — the studies, framed "could you rebuild X on boggart,
  what are the gaps":
  - §1 **OpenClaw** — boggart is the kernel, not the shell.
  - §2 **OpenAI Codex** — boggart's closest peer; wins on self-modification and
    multi-agent, loses on OS sandboxing. Product surface: `peers.md` §1.
  - §3 **pi** — the minimal harness boggart forks from; pi's aesthetic inverted
    into a self-modifying kernel. The capability boundary is the through-line.
  - §5 **Trigger.dev** — the durable-execution substrate §4 implies; borrow
    replay + waitpoints + idempotency, don't chase CRIU.
  - §7 **CodeRabbit** — an AI PR-review *platform*; the brain is boggart's
    strength, the platform is a separate build. Compete as a local-first,
    CI-integrated, swarm reviewer, not a SaaS clone.
  - §8 **t3code** — an agent control surface. Boggart runs the same thread loop
    itself, with the bmux server as its home surface
    ([adr/t3-loop-home-surface.md](adr/t3-loop-home-surface.md)), and stays
    controllable from outside ([driving.md](driving.md)).
  - **Appendix** — why Lua, not a Lisp or a Scheme (the runtime vs the surface;
    Fennel dissolves the question).
- **`rendering.md`** — lite-xl visual/perf borrows for the studio (HiDPI and
  rencache already present; borrow the GPU renderer, gamma/subpixel fonts, a
  libuv-unified loop, subsyntax highlighting, multi-cursor).

## The forward direction (`comparisons.md` §4–§6)

- **§4 One kernel, two domains** — coding *and* business-process work over one
  loop with two tool-packs; the primitives are process primitives, not coding
  primitives.
- **§5 Durability** — replay + journal, not snapshot; lift waitpoints,
  idempotency, and a trigger source.
- **§6 Lua steps as workflow nodes** — the capability boundary *is* the
  effect-replay boundary, so safe + replayable + agent-authored steps are one
  thing.

## Planning — the HTN / GOAP work (`planner.md`)

- **HTN execution** — `lua/plan.lua`: a named task decomposes into ordered steps
  that fire with **no model turn between them** ("a skill minus the per-step tool
  call"). **Built, tested (23/23).**
- **GOAP search + per-agent blackboard** — `lua/goap.lua` + `lua/blackboard.lua`:
  an **opt-in** planner; state a goal world-state, A* over declared actions finds
  the tool ordering from the blackboard. **Built, tested (20/20).**
- **HTN methods, backtracking, replan, work items** — `lua/htn.lua` +
  `lua/workitems.lua`: alternative methods with preconditions, backtracking
  decomposition, replan from the current state on a failed step, and unordered
  subtasks posted as work items that parallel workers claim. **Built, tested
  (`tests/htn.lua`).**
- **The C planner** — `planner.md`: the from-scratch HTN+GOAP core.
  **First slice built** (`src/lplanner.c`, BSWARM-103): GOAP A* and HTN
  backtracking decomposition in C behind the unchanged `goap.search` /
  `htn.plan`, held to the Lua planner on random domains and benched faster
  (`tests/planner_c.lua`). The persistent planner object is built too:
  `planner_c.new()` with a declared vocabulary, owned names, domains compiled
  once, `p:plan` / `p:describe` (`src/lplanner_obj.c`, `planner.md` §4). Still
  design: arenas in place of the growable buffers, and moving execution's
  state checks onto the core.

## Workspace & git (`workspace.md`)

- **git as a C capability** — `src/lgit.c` (via `uv_spawn`): checkpoint / restore
  / diff / worktrees, policy locked in C (hidden `refs/boggart/` refs,
  untracked-safe checkpoints) because git is the *safety net*. The Lua layer
  chooses what to do; the calls are locked in C. **Built, compiles clean.**
- **Model tools + skill** — `lua/gittools.lua` + `lua/skills/git_worktree.lua`.
  **Built, tools tested (15/15).**
- **Shared edit blackboard** — `lua/claims.lua`: agents claim files so they
  coordinate instead of colliding. **Built, tested (14/14).** The
  `write`/`edit`/`multi_edit`/`apply_patch` tools take the write claim
  themselves (`claim_note` in `lua/tools.lua`). **Built.**
- **Per-turn checkpoint** — a plain session checkpoints the tree at every
  top-level `turn:end` (`lua/gittools.lua`, `BOGGART_AUTO_CHECKPOINT=0` turns
  it off). **Built.**
- **git for coders, the same safety without it** — the four capabilities
  (isolation, checkpoint/undo, review, collision-avoidance) with a git backend
  *and* a git-free snapshot backend, so non-coders get versioned, undoable,
  collision-safe editing of an ordinary folder. **Snapshot backend built
  (`lua/snapshot.lua`), picked by capability detection.**

## Other coding-agent work

- **Project-instructions file** — `BOGGART.md` / `AGENTS.md` / `CLAUDE.md` in the
  system prompt (the per-repo steering file boggart lacked vs Codex/Cursor),
  all of them, with your own user-wide files and `@path` imports
  ([instruction files](use-what-you-have.md#instruction-files)). **Built.**

## Built vs specced

| Built + verified | Specced (needs a build/runtime) |
|---|---|
| `plan.lua` (23), `goap.lua`+`blackboard.lua` (20), `claims.lua` (14), `lgit.c` + `gittools.lua` (15), project-instructions (9); the git-free snapshot backend (`lua/snapshot.lua`); auto-checkpoint on `turn:end` and auto-claim on `edit`/`write`; the serve control server (`src/lserve.c`, `lua/control.lua`); triggers (`lua/triggers.lua`) | the C planner; the studio renderer borrows; a `review` mode |

`tests/docs_truth.lua` holds this table, `workspace.md` and the gap tables in
`feature-gaps.md` and `comparisons.md` to the code: it fails when a row calls
something missing that the tree ships.

## The blocker that used to recur (historical)

Business-process work (§4), CodeRabbit-style review (§7) and t3code-style
remote control (§8) were all gated on an always-on process with an inbound
transport. That has shipped: `boggart serve` is the control server (HTTP + SSE
on the libuv loop, `src/lserve.c` + `lua/control.lua`), triggers fire
interval, clock, event and webhook runs through it (`lua/triggers.lua`,
`lua/serveloop.lua`), and `boggart acp` and `boggart mcp` expose the same
sessions to editors and other agents. What is still open on that front is in
`feature-gaps.md` §3 (chat channels, a generated SDK).
