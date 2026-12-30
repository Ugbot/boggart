# Lua-thread stalls under N agents: should spawn use worker threads?

Spike for BSWARM-52, 2026-12-22. Status: **measured; decision below.**

## Question

Every spawned agent is a coroutine on the main thread's one `lua_State` and
one uv loop (`lua/sched.lua`). `worker.spawn` (`src/lworker.c`) gives real OS
threads with their own state and loop, but spawn does not use it. How much does
the shared thread actually stall at 1, 8 and 32 children, with and without a
CPU-heavy tool, and is moving spawn onto workers the fix?

## Method

`tools/looplag_bench.lua` (run: `boggart --eval tools/looplag_bench.lua`).
It drives mock children through the real scheduler and measures loop lag with
a 5 ms probe timer (lag = how late the loop was to fire it). A child runs 4
mock turns; a turn is a 20 ms "model" wait (a uv timer, yielded as `"io"` just
like a streaming request) plus a JSON encode/decode of its growing transcript.
On turn 2 it calls a tool:

- `none`: no tool;
- `inline`: a 200 ms pure-Lua CPU tool on the main thread, which is where
  every tool runs today;
- `worker`: the same tool on a `worker.spawn` thread, polled from the child
  every 5 ms. This is the best case for "spawn on workers": only the CPU work
  moves.

The machine was an Apple M5 Max (18 cores), on the default RelWithDebInfo build. Each row below
is one run; the two runs were back to back.

## Results

| children | tool   | p99 lag, run 1 | p99 lag, run 2 | max lag, run 2 | wall, run 2 |
|---------:|--------|---------------:|---------------:|---------------:|------------:|
| 1        | none   | 1.4 ms         | 1.5 ms         | 1.5 ms         | 69 ms       |
| 1        | inline | 196.5 ms       | 195.1 ms       | 195.1 ms       | 262 ms      |
| 1        | worker | 15.7 ms        | 3.2 ms         | 3.2 ms         | 364 ms      |
| 8        | none   | 3.3 ms         | 1.7 ms         | 1.7 ms         | 84 ms       |
| 8        | inline | 1701.2 ms      | 1595.8 ms      | 1595.8 ms      | 1662 ms     |
| 8        | worker | 97.3 ms        | 4.4 ms         | 4.4 ms         | 545 ms      |
| 32       | none   | 3.8 ms         | 1.5 ms         | 1.5 ms         | 84 ms       |
| 32       | inline | 6670.8 ms      | 6405.9 ms      | 6405.9 ms      | 6473 ms     |
| 32       | worker | 161.8 ms       | 33.0 ms        | 357.5 ms       | 1322 ms     |

Worker boot, measured separately: `worker.spawn` itself costs 0.2 to 2 ms on
the main thread. A full interpreter boot then takes 60 to 90 ms on the worker
thread before the source runs.

## What the numbers say

1. **Plain agents do not stall the loop.** With no CPU tool, 32 children stay
   under 4 ms p99. Model waits are already async (`"io"` yields on curl-on-uv),
   and the per-turn JSON work is small. Moving whole agents onto threads would
   not buy anything here.
2. **A CPU tool on the loop stalls everyone, and the stalls add up.** One
   200 ms tool is a 200 ms freeze for the TUI, every stream and the watchdog.
   With N children the freezes run back to back: a scheduler sweep resumes
   every runnable child in turn, so 8 children that reach their tool in the
   same sweep freeze the loop for 8 × 200 ms ≈ 1.6 s, and 32 children for 6.4 s.
   The watchdog's spin probe can report or kill such a child, but it cannot
   make the work any shorter.
3. **Moving only the CPU tool to a worker fixes it.** p99 drops from 1.6 s to
   4 ms at 8 children. Wall time also falls (1662 to 545 ms) because the tools
   run in parallel. The cost is about 80 ms of interpreter boot per call, which
   a pool of pre-booted workers would remove.
4. **Unbounded workers oversubscribe the machine.** At 32 children, 32
   CPU-bound threads on 18 cores start to starve the main thread: max lag was
   357 ms, and run 1 showed a 97 ms p99 even at 8. A pool has to be bounded
   below the core count, leaving the main thread a core.

## Decision

**Do not move spawned agents onto worker threads now.** It is not safe as a
small change, and the measurement says it is not where the stalls come from:

- A worker state is denied `swarm` (the journal and its SQLite handle belong
  to the main thread), `mcp`, nested `worker.spawn` and `auth.set`
  (`deny_in_worker` in `src/lworker.c`). An agent uses all four: mailbox
  traffic, MCP tools, sub-agents and credential refresh. Moving it would mean
  making each of them thread-owned or bus-mediated first.
- Approvals, the blackboard, claims and the supervisor all reach agents as
  Lua values on the main state. None of those can cross a thread.
- Plain agents already cost under 4 ms p99 at 32 children (point 1).

**Do instead:** run CPU-heavy tools on a **bounded pool of pre-booted
workers**. The pool size is min(configured, cores − 1). Tools opt in by
declaring themselves CPU-bound. The calling agent yields `"io"` while the
worker runs, as the `worker` rows above do. That gives the measured 1.6 s to
4 ms improvement without moving any agent state, and pre-booting removes the
80 ms boot per call. The fabric bus already crosses threads (`bus.publish`
from a worker is queued for the main loop), so progress can be published
from the worker.

Revisit whole-agent threads when the mailbox, MCP and approval paths are bus
messages rather than main-state Lua values. BSWARM-54 moved the mailboxes onto
the bus, which is one step of that.

## Follow-up: built (BSWARM-104, 2026-12-30)

A tool kept as source can say `cpu = true`
([the contract](../skills-and-tools.md#cpu--true-a-tool-that-computes-for-long)).
Its body then runs in the pool of `boggart exec-worker` processes that code mode
already had (`lua/execpool.lua`), at most min(`BOGGART_CPU_WORKERS`, cores − 1)
at once, 4 unless set. The calling agent is parked on the worker. The test is
`tests/cpu_tools.lua`.

Processes, not `lworker` threads as proposed above: a sandboxed body needs the
restricted allocator, which a thread's state does not have. The process pool
also had the rest: calls the body makes are admitted by the parent, a stopped
agent's worker is killed, a dead one is replaced. A process costs under 1 ms of
the main thread to start and about 150 ms to boot, paid by the first call.

The same benchmark with a `cpu` row, on a 12-core Intel Mac Pro (24 threads)
with other work running (load average 7), two runs:

| children | tool   | p99 lag, run 1 | p99 lag, run 2 | max lag, run 2 | wall, run 2 |
|---------:|--------|---------------:|---------------:|---------------:|------------:|
| 8        | none   | 1.4 ms         | 0.5 ms         | 0.5 ms         | 81 ms       |
| 8        | inline | 1598.5 ms      | 1595.7 ms      | 1595.7 ms      | 1661 ms     |
| 8        | cpu    | 1.3 ms         | 1.4 ms         | 13.0 ms        | 575 ms      |
| 32       | inline | 6401.1 ms      | 6397.9 ms      | 6397.9 ms      | 6457 ms     |
| 32       | cpu    | 1.5 ms         | 1.6 ms         | 70.9 ms        | 1713 ms     |

The largest lag at 32 is not the pool. It is 32 tool calls admitted in one
scheduler sweep: 32 calls of an unflagged tool that only returns a string take
about 100 ms, some 3 ms each in the invocation gate.
