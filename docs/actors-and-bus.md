# Actors, the bus, and control — a threaded runtime for boggart

Status: **Phases 1, 2, 3, 4 and 5 are built (Phase 4: every agent turn and
coordinator runs on a worker actor, and `api.agent_free_main`, on by
default, refuses one on the main thread except the exemptions listed under
Phase 4); one Phase 1 fold is still design** (plan agreed in interview 2026-08-25). Built: the bus and its
work queues, REQ/REP and the cross-thread drain (`src/lbus.c`,
`tests/fabric.lua`), the `events.lua` mirror and `/trace` (`lua/trace.lua`),
the worker pool with safepoint kill and pause (`src/lworker.c`) driven by the
supervisor (`lua/supervisor.lua`), `bog.worker.map`/`agents` on the pool, and
the liveness bench (`tests/liveness_bench.lua`), and the swarm mailboxes
folded onto the bus (BSWARM-54), and Phase 4, the coordinator and agent
turns off the main thread (BSWARM-83). Still design: folding `jwriter` with
per-worker obs rings onto the bus.
"Phased build" below marks each step **Shipped** or deferred.
This is the plan of record for making the agent runtime always-observable,
always-controllable, and unable to hang the whole process.

## The problem, named

This section describes boggart as it was in August 2026, before the phases
below. Agent turns now run on worker threads.

boggart was **one `lua_State` on one uv loop**, fully cooperative. Every
turn, sub-agent, loop iteration, parallel worker, and approval shared that loop.
Its own worker code stated the failure precisely:

> `src/lworker.c`: *"pure Lua compute that never calls recv()/stopped() cannot be
> preempted."*

So:

- **It can hang with no signal.** A `"block"`-parked actor whose wake never comes,
  an `"io"` wait a wedged server never answers, a loop/worker that stalls — all
  freeze the turn, and the *control plane is on the same loop*, so you can't even
  observe or kill it. `watchdog.lua` first caught exactly one class (the 151:1
  think:output stall). It now also reports a parked wait (latch, worker batch,
  io, proc) with no progress past its kind's threshold (`agent:stalled`, naming
  the agent and the wait kind), and a Lua spin on the loop: the scheduler's
  count-hook probe reports it from inside the spin (`agent:spin`) and, if
  `spin_kill_ms` is set, unwinds the agent with a cancellation error.
- **It's hard to observe.** Observability is real but siloed and incomplete: the
  studio's `SwarmView` tails the bus, the TUI has an activity strip, the CLI has
  the dash — three windows, no single structured stream. Worse, the new
  constructs (`loop`, inline sub-turns, parallel workers) run *under the
  coordinator's actor*, so they emit no distinct records — invisible until they
  return.

The honest floor: a CPU-spin in *C* (a stuck syscall) can't be caught in-process
at all — that's the nuclear-teardown / eventual-daemon case. But every class we
actually hit either streams or parks, so it's catchable with the design below.

## The shape (agreed)

- **Agent-free main thread.** The main thread does UI/UX/comms + the message
  broker + supervision only — *no agent work*. It leans on libuv's own thread
  pool (`uv_queue_work`) for its async I/O.
- **A worker-actor pool.** Every agent, loop, and risky tool runs on a worker: an
  OS thread with its **own uv loop** and its **own `lua_State`** (generalize
  `lworker`; borrow venus's actor discipline). A spin in one actor can't freeze
  the others or the control plane.
- **A real messaging fabric, pub/sub everywhere.** MPMC + IPC. Patterns:
  **PUB/SUB** (observe), **PUSH/PULL** (work queue / load-balanced dispatch),
  **REQ/REP** (control/RPC). Transports `inproc://` (rings) and `ipc://` (unix
  sockets → MCP servers, a daemon, llm-station later). Everything — turns, tools,
  loops, the supervisor — is publish/subscribe. Bytes only across the boundary.
  - **`ipc://` shipped (BSWARM-102):** `bus.connect("ipc:///path", {topics=,
    queues=})` joins boggart processes on one host (`src/lbus_ipc.c`). One
    process is broker (decided by an `flock` on `<path>.lock`, so a dead
    broker's lock frees itself and exactly one survivor takes over); the rest
    are peers. Shared topics fan out to every process; shared queues live on
    the broker, and a peer's empty `bus.pull` asks for the next item (it
    arrives for a later pull). Same drop policy as in-process: publications
    are shed and counted when a connection backs up, work items never are.
    Limits, each a decision rather than a missing piece: shared queue items
    are at-most-once (a peer that dies loses the item it was handed); a queue
    item's tag does not cross the socket; the connection is unref'd, so it
    never keeps a finished process alive and the host must drive its own loop
    for delivery; POSIX only (no Windows named-pipe transport). Test:
    `tests/bus_ipc.lua`.
- **Out-of-band control.** The supervisor sends pause/kill/steer/inspect over the
  fabric, delivered two ways: the **message** rides the ring (steer/inbox,
  consumed at safepoints) *and* an atomic **control flag** is polled by each
  worker's **`lua_sethook`** (count hook), so pause/kill land even mid-spin
  (kill = a clean unwinding error). Last resort: tear down the worker thread +
  state on a C-level hang.
- **The bus is observability.** Every unit publishes lifecycle / progress /
  wait-state / errors, with lineage + timestamps; anything subscribes (SwarmView,
  a TUI pane, `boggart trace`, the host); the journal persists the stream.
- **State.** Isolated actors share via the fabric, the store (SQLite
  `THREADSAFE=2`, one connection per thread — `lworker` already documents this),
  the blackboard (via messages), and deliverable files. Results return as bytes.

## Don't build it — port your own

This exact architecture already exists across venus, chukonu, and bolt. We port
and adapt, we do not reinvent (and we do not adopt ZeroMQ — "ok until it wasn't"
— *as our own fabric*. Speaking ZMQ at a process boundary because a peer speaks
it natively is interop, not adoption: `src/lstation.c` talks to LLM Station's
ROUTER the same way `lhttp.c` "adopts" HTTP. See docs/station-zmq.md).

| Need | Source (exact) | Notes |
|---|---|---|
| **SPSC ring primitive** | `bolt::SPSCChannel<T,N>`; boggart `src/lworker.c` `wk_ring` | boggart's is semaphore-guarded, no atomics, no memory-ordering reasoning (the safe design `jwriter.c` argues for). Keep it; generalize to MPMC where a queue has many producers. |
| **Worker = thread + own uv loop** | venus `src/core/venus_actor.{h,c}` | `venus_actor_create/wait_ready/shutdown/destroy`, `venus_actor_wakeup` (= `uv_async_send`), `venus_actor_register_handle`, `venus_actor_loop`. Struct: `uv_loop_t loop; uv_thread_t thread; uv_async_t wakeup; uv_timer_t tick_timer;` + atomic `ready/shutdown_requested/shutdown_complete` (acquire/release). This is the mature version of `lworker`'s worker; **boggart's actor = `venus_actor` + `lworker`'s `lua_State` + rings.** |
| **Pub/sub bus** | venus `src/core/event_bus.{h,c}` | `event_bus_subscribe(type, cb, ud) -> id`, `event_bus_publish(event) -> bool`, `event_bus_process_events()`, `event_bus_has_subscribers(type)` (= our cheap `events.any()` guard), `event_bus_get_stats()`. Event: `{ type; uint64 timestamp_ns; uint32 source_system; union payload }`. **Generalize the fixed `EventType` enum → string topics + `*` patterns** (as `events.lua` already does). |
| **Thread pool / parallel fan-out** | venus `src/core/jobs.{h,c}` ; chukonu `exec/shared_scheduler.h` | `job_submit(fn,arg)` (fire-and-forget), `job_wait_all()` (barrier), `job_submit_range({fn,user_data,total_count,grain_size})` (parallel-for). Drives the `loop`'s `parallel:true` pool. |
| **PUSH/PULL work channels** | chukonu `exec/morsel_channel.h` | Load-balanced work distribution to the pool (a morsel = a unit of work). |
| **Always-observe rings** | chukonu `obs/thread_local_rings.h` | Per-worker `log` / `metric` / `span` SPSC rings, arena-allocated at startup, `try_push` PODs, a drain task is the sole consumer, **drop-on-full** (tally drops as a metric). The scalable version of `jwriter`'s single journal thread. |
| **Transport addressing (IPC/remote)** | chukonu `transport/channel_uri.h` | Aeron-style `aeron://<addr>:<port>?stream_id=N` → POD `{ipv4, port, is_multicast, stream_id}`. Tiger-Style: no alloc, bounded, ≥2 asserts/fn, never reads past `len`. This is the nng-like transport layer, already done. Adopt the scheme for our `ipc://`/`tcp://` naming when we go cross-process. |
| **Journal (persist the stream)** | boggart `src/jwriter.c` | Already its own thread (`g_thread`), `uv_sem` happens-before, no atomics. Becomes the drain-and-persist consumer of the obs rings. |

Language note: **venus is C on uv → ports directly** into `src/`. **chukonu is
C++ →** we borrow the *designs* (`channel_uri`, `thread_local_rings`,
`morsel_channel`) and re-expose them in C, or wrap a thin C ABI. **bolt's
`SPSCChannel`** is the reference for the ring; boggart already has an equivalent.

## APIs we'll expose

**C (in `src/`):**

```c
/* actor.c -- venus_actor + lworker's lua_State */
Actor *actor_spawn(const char *name, const char *source_or_role);
void   actor_post(Actor *a, const void *bytes, size_t n);   /* -> in-ring, wakes it */
void   actor_control(Actor *a, ActorCtl ctl);                /* PAUSE|KILL|RESUME, sets the sethook flag */
void   actor_join(Actor *a);                                 /* + last-resort teardown */

/* bus.c -- event_bus with string topics */
void   bus_publish(const char *topic, const void *bytes, size_t n);
int    bus_subscribe(const char *pattern, BusFn cb, void *ud);
bool   bus_has_subscribers(const char *pattern);
```

**Lua (each `lua_State`, main and workers):**

```lua
bus.publish(topic, data)              -- pub/sub, fans out via the C broker
bus.subscribe(pattern, fn)            -- "tool:*", "agent/42/*", "*"
bus.respond(pattern, fn)              -- REQ/REP responder: fn(topic, msg, reply_to)
bus.request(topic, msg[, timeout_ms]) -- REQ/REP: first reply, or nil + "no responder"/"timeout"
bus.reply(reply_to, data)             -- answer later, from any thread
work.push(queue, item) / work.pull(queue)   -- PUSH/PULL

supervisor.pause(id) / .kill(id) / .steer(id, msg) / .inspect(id)  -- main-only
```

`events.lua`, the swarm bus, and `jwriter` all fold onto this — one substrate.

## Per-thread constraints (inherited from `lworker.c`)

These are load-bearing; the pool must respect them:

- **Nothing Lua crosses a thread.** Only bytes (strings/numbers; tables
  serialized). A `lua_State` is single-threaded, full stop.
- **luv binds a state to ONE loop.** A worker opens luv *first* so `require("uv")`
  is its own loop, never the main's. The main loop is touched from a worker by
  `uv_async_send` only (the one thread-safe libuv call).
- **Process globals stay on the main thread.** MCP stdio servers (`lmcp.c`), the
  swarm bus, `bog.db` as a Lua value — a worker touching them is a data race;
  worker states get erroring stubs (as `lworker` already does).
- **SQLite `THREADSAFE=2`, one connection per thread.** curl-on-uv: each worker
  owns a private `curl_multi` on its own loop — N threads, N loops, N multis —
  which is what lets a worker run a model turn.

## Phased build (each phase ships standalone; nothing regresses)

1. **Bus + obs.** Port `event_bus` (string topics) and `thread_local_rings` into
   `src/`; expose `bus.publish/subscribe`; fold `events.lua` / swarm-bus /
   `jwriter` onto it. **Delivers: observe-everywhere. No threads moved.** Prove
   with a `boggart trace` that tails the bus.
   - **Shipped (2026-08-25):** `src/lbus.c` = the pub/sub bus (string topics + `*`
     patterns, `has`/`stats`) **and** named work queues (`push`/`pull`/`qlen`),
     one `uv_mutex`, MPMC-ready; global `bus`; `tests/fabric.lua`. `events.lua`
     folded on (`events.emit` mirrors onto the bus when `bus.has(name)`;
     `events.any` counts a bus subscriber). `lua/trace.lua` + `/trace` +
     `BOGGART_TRACE` tail it live. 40 suites green, core-parity green.
   - **Swarm bus folded on (BSWARM-54):** `lswarm.c` no longer has mailbox or
     topic lists of its own. An agent's mailbox is the bus work queue
     `agent.<id>.inbox` (the journal row id rides in the queue item's tag), a
     swarm topic `T` is a set of bus queue bindings `swarm.T` -> inbox
     (`bus.bind`/`bus.unbind`/`bus.route`, C API in `src/lbus.h`), and every
     message that lands in an inbox is also published on `agent.<id>.inbox`, so
     `/trace agent.*` shows agent traffic. The journal stays in `lswarm.c`.
     Mailboxes stay unbounded (the journal holds every message; dropping one
     loses work, not telemetry). Test: `tests/bus.lua`. `tests/swarmbench.lua`
     output is identical before and after the fold (3/14 delivered, 3 done,
     11 error, against 73c07377).
   - **Shipped (BSWARM-94): per-thread obs rings.** `src/obsring.c`: every
     thread (main and each `lworker` thread, labelled `main` / `worker-N`) gets
     its own bounded ring through a thread-local pointer; `obs.emit(kind, name
     [, value] [, text])` copies a fixed-size record in under that ring's own
     short mutex and never waits on a consumer. A full ring **drops the oldest**
     record and counts it (`obs.stats().dropped`). The `jwriter` thread drains
     every ring into the `obs` table on each batch, flush and stop, copying
     records out before it writes, so `swarm.flush()` also flushes observations;
     `obs.drain()` pulls them on the calling thread when there is no store. A
     mutex rather than a lock-free SPSC because drop-oldest has the producer move
     the consumer's tail. Test: `tests/obsring.lua`.
2. **Actor pool + safepoint control.** Port `venus_actor` + `jobs`; give each
   actor a `lua_State` (from `lworker`); add the `lua_sethook` control flag and
   the supervisor's pause/kill/steer/inspect over the bus.
   - **Shipped (2026-08-25):** the pool already exists as `src/lworker.c` (OS
     thread + own uv loop + own `lua_State` + SPSC rings). Added:
     - **Safepoint kill** — a `LUA_MASKCOUNT` hook on the worker's own thread
       trywaits `kill_sem` every 100k VM instructions and unwinds a runaway
       pure-Lua source (`ok=0`). The main thread only `uv_sem_post`s, never
       touches the worker's state — sidestepping the `lua_close` race the v1
       comment named. `worker.kill()`; status/list report `killed`. Closes the
       "cannot be preempted" gap. Test: a `while true do end` worker is killed
       and joins.
     - **Cross-thread bus** — a worker `bus.publish` enqueues bytes and the main
       loop's drain async dispatches them on the main state (the MPMC/IPC path).
       `bus.attach_main()` from `activate_agents`. subscribe/attach denied in
       workers.
     - **REQ/REP** (`src/lbus.c`) — `bus.respond(pattern, fn)` registers a
       responder (kept apart from subscribers, so a `*` trace never counts as
       one); `bus.request(topic, msg, timeout_ms)` fails at once with no
       responder, else offers the request on the main thread until one replies
       (a returned string, or `bus.reply(addr, data)` later from any thread).
       The wait yields `"io"` in a scheduler coroutine, drives the loop on the
       bare main thread, and polls from a worker; one shared timer bounds it.
       `respond` is denied in workers.
     - **Pool observability** — `lworker` emits `worker:spawned/killed/exited`
       via C `bus_emit`; `BOGGART_TRACE='worker:*'` shows the pool live.
     - **Supervisor control plane** (`lua/supervisor.lua`) — control is now ON
       the bus, using both primitives: the work queue `supervisor.cmd` is the
       ordered MPMC command channel (any thread enqueues; only main executes),
       and pub/sub is the cross-thread wake (`supervisor.wake`) plus the
       observable `ctl:*` stream. `pause/resume/kill/pause_fleet/kill_all/
       kill_worker`; installed from `activate_agents` (and the studio's
       `setup_swarm`). `steer(id, text)` rides the same queue and lands on the
       agent's session inbox, which `api.run_on` folds into its next model
       request; `inspect(id)` is a direct main-thread read (status, queue depth
       = mailbox + pending steers, current step = turn/tool-round counters and
       the tool running now) and returns `nil, "no agent N"` for an unknown id.
       The cTUI and swarm dashboard drive `bog.supervisor.*`
       (direct-sched fallback) instead of poking `sched` — one observable path.
       The studio's SwarmView (stop-all + targeted kill) and AgentView
       (cancel-turn) now route through `bog.supervisor.kill` too (existence guard
       via `sched.alive`; operator kill so a coordinator's `await()` unblocks).
     - **Worker pause/resume** — the same hook parks the worker on `resume_sem`;
       both stop() and kill() also post it, so no teardown path deadlocks on a
       pause. `worker.pause/resume`, status `paused`, `worker:paused/resumed` on
       the bus, `supervisor.pause_worker/resume_worker`. The control set is now
       complete: **stop / kill / pause / resume**.
   - **Shipped (BSWARM-95): actor lifecycle + jobs.** On the worker side,
     `worker.tick(ms, fn)` arms a repeating timer on the worker's own loop and
     keeps the worker alive until stop/kill; `worker.onstop(fn)` runs once on
     the worker thread after the loop ends, before teardown, and the tick timer
     is closed there. A raising tick ends the actor with the error as its
     result. `bog.worker.actor(def_source, {rate_ms, arg, on_message})` builds
     venus_actor's shape on that: the source returns `{init, tick, message,
     stop}`; `actor:post/recv/stop/kill/status`. `bog.worker.jobs{slots}` is a
     persistent pool (venus `job_submit`/`job_wait_all`): `pool:submit(fn_source,
     arg)` returns a job (`done()`/`result()`, so `work.await(job)` yields "io"
     on an actor), `pool:wait(job)`, `pool:wait_all()`, `pool:stats()`,
     `pool:close()`. Jobs share one fabric queue; each submit wakes a worker
     and completions come back through the on_message async, which also wakes a
     sleeping scheduler. Test: `tests/worker_actor.lua`.
3. **Move a workload onto the pool.**
   - **Shipped (2026-08-25):** `bog.worker.map(fn_source, items, opts)` — a real
     parallel-for (N threads, N cores) built entirely on the fabric's work queues
     (items in, workers pull-compute-push, this side drains). Scheduler-aware: it
     parks on a latch + uv timer inside a turn, blocks-with-poll off it. This is
     the pool running real, controllable, observable work — the payoff that makes
     the safepoint kill / lifecycle / cross-thread bus real, not test-only.
   - **Sub-agents on the pool — SHIPPED.** `bog.worker.agents(prompts, opts)`:
     each prompt runs a full model turn on its own worker thread and the
     assistant text comes back. A worker stands up its own scheduler
     (`sched.drive`) and drives `run_on` over its per-loop `curl_multi`. The
     blocker this hit — a worker that did http couldn't cleanly exit, because the
     loop-owned `curl_multi` keeps a completed connection's keep-alive socket poll
     *referenced* (which is what lets the main scheduler sleep on the socket at
     zero CPU) so the worker's teardown `uv_run()` pinned open — is fixed
     properly: `src/lhttp.c` now tracks live socket polls in a list and
     `boggart_http_shutdown` closes them (and flushes the deferred closes), wired
     into `lworker`'s teardown (before the run-out for a plain worker, before
     `lua_close` otherwise). Exposed as `http.shutdown()`. The main scheduler is
     untouched — shutdown runs only at teardown, never during operation, so
     sleep-on-socket keeps working (verified: main streaming unchanged). Verified
     live: 3 sub-agents on 3 threads return distinct answers and the pool drains.
     - Trade-off, recorded: the one-loop scheduler already multiplexes many turns'
       HTTP concurrently, so this mainly wins when sub-agents also do CPU-bound
       work; for pure model calls the cooperative swarm fan-out is as parallel.
   - **Not pursued:** rewiring the `loop`'s `parallel:true` mode onto threads —
     same low value (its items are IO-bound; `map`/`agents` cover the rest).
4. **Agent-free main.** Move the coordinator onto an actor; main becomes pure
   supervisor/UI/comms.
   - **First slice shipped (BSWARM-83):** `bog.worker.coordinator(prompt,
     opts)` runs one agent turn -- every model round trip and every tool it
     calls -- on its own lworker actor. The main thread gets events only
     (`text`, `tool`, `steered`, `done` with the transcript, `error`) through
     the worker's out ring; `handle:steer(text)` lands in the actor's
     `sess.inbox`, drained after every tool and before every request so it
     rides the very next request; `kill/pause/resume` are the worker's
     safepoint controls, so a tool spinning in Lua is preemptible. `opts.setup`
     (Lua source, run on the actor) registers tools and may return run_on
     options. Getting there fixed hook save/restore on workers: Lua that does
     `local h, m, c = debug.gethook() ... debug.sethook(h, m, c)` (tool
     budgets, evidence, invoke) saw the C safepoint as the uncallable string
     "external hook", so every tool call on a worker failed and a restore
     could drop the safepoint; a worker's `debug.gethook`/`sethook` now
     present it as a callable C function and reinstall the raw hook.
     Measured by `tests/coordinator_actor.lua`: a 600 ms CPU-bound tool on
     the actor costs the main loop under 100 ms of lag (a few ms in practice;
     the same spin on the main loop costs its full length).
   - **Second slice shipped (BSWARM-83):** the control plane reaches actor
     coordinators by agent id. `workers.coordinator` registers each handle
     under `opts.id` (default `coordinator-N`) in `workers.coordinators` until
     it is closed or killed; `supervisor.steer`, `inspect`, `kill`, `pause`,
     `resume`, `pause_fleet` and `kill_all` fall back to that registry when an
     id is not a swarm agent. `inspect` answers from the handle in the same
     shape as for a swarm agent (`actor = true`; `step.tool` is the tool in
     flight, `queue.steer` the steers posted but not yet folded into the
     actor's inbox), since the actor's session lives on its own thread.
     Tested in `tests/coordinator_actor.lua`.
   - **Third slice shipped (BSWARM-83):** an actor coordinator can fan out.
     A worker state has no `swarm` or `mcp`, so `workers.coordinator` takes
     `opts.main_tools` (default: every tool the main thread has registered that
     a worker does not run itself, `workers.runs_here`) and gives the actor a stub for each that posts a
     `call` event and blocks, in a short-recv Lua loop that kill and pause
     still reach, for the reply. The actor's own gate decides each call
     first; the main thread runs only names on the list, as one scheduler
     actor whose id is the coordinator's mailbox (a thread row made on the
     first call). So `spawn` parents its children on that mailbox and `await`
     receives their results there. `handle:wait` resumes those scheduler
     actors while it pumps; a caller already on the scheduler drives them as
     it drives any actor. Tested in `tests/coordinator_swarm.lua` (spawn and
     await a real swarm child, an `mcp__*` stand-in offered and run on main,
     a name off the list refused). The children still run on the main loop.
   - **Fourth slice shipped (BSWARM-83):** spawned children on actors, and
     the guard. With `thread.child_actors` on (`BOGGART_CHILD_ACTORS=1`, or
     implied by the guard), a spawned child's turn runs through
     `workers.coordinator` on its own thread; its scheduler actor on main only
     parks until the actor reports. What the child needs crosses as plain
     data: its system prompt text, the names of the tools it is offered (the
     actor offers and runs only those; swarm and MCP tools run back on main,
     see the fifth slice), its session limits (token budget, deadline, effort), and
     its whole permission chain as plain states (`invoke.portable`), rebuilt
     on the actor as one chain of contexts so the strictest verdict still wins.
     Steers queued on the child's session are forwarded to the actor; a
     scheduler kill of the child kills its actor. A child whose chain holds
     something that cannot cross (live authority, a follow hook, a quota
     ledger, a code-mode floor) and a foreign-agent child stay on main (a
     worktree child moved off main in the sixth slice, a child with an
     interactive approver or policy scopes in the seventh, and a main-gated
     chain in the eighth; a foreign agent still runs on main). The guard: `api.agent_free_main` (`BOGGART_AGENT_FREE_MAIN=1`)
     makes `api.run_on` refuse to start a turn on the main thread, and
     `api.main_turns` counts the turns that did. Tested in
     `tests/coordinator_children.lua`: an actor coordinator spawns and awaits a
     child that runs on its own actor with the guard on and zero turns on main;
     a narrowed child is offered and runs only its allowed tool; a steer
     reaches the child's actor; a child kept on main is refused by the guard.
     Two fixes this needed: a live coordinator holds a referenced keep-alive
     timer, because the out-ring delivery async is unref'd and a driver with
     nothing else referenced (`sched.run` with only parked actors) saw a dead
     loop and never delivered an event; and `lworker.c` runs `on_message`
     callbacks on the main thread rather than on the state that called spawn,
     which may be a suspended or finished coroutine (`tests/worker.lua`
     spawns from a coroutine, finishes and collects it, then delivers; the
     old code crashed there).
   - **Fifth slice shipped (BSWARM-83):** grandchildren and pause. A child on
     an actor is offered the swarm tools too. Its calls to them (and to MCP
     tools) come back to main and run *inside the child's own parked
     scheduler actor* (`workers.coordinator` `inline`, drained by
     `handle:serve_pending()`), through the child's main-side `run_tool`, so
     its pack pin and MCP project filters apply as on main. A `spawn` there
     parents the grandchild under the child's id and `await` receives on the
     child's mailbox, exactly as on main. `sched.on_pause` hooks let a pause
     of the child's scheduler actor (`supervisor.pause`, `pause_fleet`) park
     the worker running its turn at its next safepoint, and resume it with
     the actor. Tested in `tests/coordinator_grandchildren.lua`.
   - **Sixth slice shipped (BSWARM-83):** worktree children and pack tools.
     A child with a worktree of its own now runs on an actor:
     `workers.coordinator` `workdir` rewrites each tool's paths into the
     worktree on the actor (`perm.in_workdir`, moved out of `thread.lua` so a
     worker can use it) before the gate judges them, starts bash there, and
     carries the worktrees main has registered (`perm.child_roots`) so the
     workspace guard on the actor judges the child's tree as main's would.
     Every actor coordinator now also takes main's process permission state
     (mode, rules, tool policy, guards) as its floor; before, the worker's
     own fresh non-interactive `smart` floor refused writes that main
     allowed. Code tools (a pack's or a model-authored tool's body, and
     `lua`) need the restricted allocator, which a worker state lacks, so a
     child's actor sends them back to main with the swarm and MCP tools,
     through the child's own `run_tool`: a pack tool runs at the revision the
     child started on (its skill pin), still under its memory and time
     limits. Tested in `tests/coordinator_worktree.lua`.
   - **Seventh slice shipped (BSWARM-83):** approvals cross as messages. In
     the TUI every spawned child's chain holds an interactive approver (the
     approval bar, `bog.approve`), so until now every such child stayed on
     main. `invoke.portable(ctx, { approver = true })` lets that link cross:
     every link is marked `ask`, and the actor's gate sends each ask back to
     main as an `approve` message. There the child's own approver
     (`invoke.approver(ctx)`, passed as `workers.coordinator` `approve`)
     answers it from the child's parked scheduler actor, so it can park on
     the approval bar as it would on main; the yes or no (with its reason)
     goes back and decides the call on the actor. An ask with no approver,
     or an approver that raises, is a refusal. Compiled policy scopes cross
     as their plain scopes (`state.policy_scopes`) and are compiled again on
     the actor; a policy with a quota ledger or a usage estimator still
     keeps the child on main. The chain is now rebuilt on the actor as one
     chain of contexts decided in a single admission, as `invoke.call` does
     on main; the old gate-per-link nesting would re-decide the outer states
     in the inner call and ask twice. Tested in
     `tests/coordinator_approvals.lua`.
   - **Eighth slice shipped (BSWARM-83):** swarm mode, main-gated chains,
     approval providers. `swarmmode.run_turn` runs the swarm coordinator's
     turn through `thread.actor_turn` (so `workers.coordinator`) whenever
     children go on actors (`thread.child_actors`, `api.agent_free_main`);
     its spawn and await come back to its scheduler actor on main, so the
     fleet is still parented under the coordinator and counted. A chain
     with no plain form (a follow hook, live authority, a code-mode floor, a
     quota ledger or usage estimator: `invoke.main_gated`) no longer keeps a
     child on main: its model loop runs on an actor with `main_gate`, which
     runs no gate there and sends every tool call back to the child's own
     `run_tool`, so main admits and runs it under the full context (the
     ledger reserves and settles, the follow hook is re-read per call, the
     floor refuses). Those tools run on main by necessity; only the model
     loop moves. An ask on an actor with no approver now reaches main's
     approval providers (`perm.add_provider`) as a `provider` message, then
     the actor's headless policy if no provider takes it, the order
     `invoke.call` keeps on main. Tested in `tests/coordinator_offmain.lua`.
   - **Ninth slice shipped (BSWARM-83):** providers per ask, serve turns.
     Main's approval providers are looked up when each ask is made, not when
     the coordinator starts: a reviewer registered mid-turn takes the next
     ask, one removed is no longer asked, and with none main answers at once
     (`tests/coordinator_offmain.lua`). `workers.session_turn` runs one turn
     of a main-thread session (the serve loop's) with its model loop on an
     actor, main-gated: every tool call comes back through the gated
     `run_tool` `perm.turn_opts` built, in the turn's own scheduler actor, so
     parked asks, thread modes and trigger authority apply as before. The
     offered tools and system prompt are built on main and cross as data;
     `turn:start`/`turn:end`/`model:usage`/`context:compacted`/`tool:refused`
     are relayed and re-emitted under the session id, `turn:text` rebuilt from
     the stream; each checkpoint posts the transcript's changed tail back, so
     the session follows the turn and a failed turn keeps the user message. A
     cancel kills the actor. `serveloop.run_turn` uses it when
     `serveloop.actor_turns`, `BOGGART_SERVE_ACTOR_TURNS=1` or
     `api.agent_free_main` is set; a turn with a model handoff view still runs
     on main. Tested in `tests/serve_actor_turns.lua`.
   - **Tenth slice shipped (BSWARM-83):** serve turns on actors by default.
     A cancel or drain that stops the actor while a call waits on main used
     to come back as a raise the turn recorded as the call's outcome
     (`tool_effects` said "coordinator stopped", so a resume never said
     "outcome unknown"), handed to the model, which was asked again, and the
     kill's join delivered that tail into the session. Now the stop is an
     `effects.cut_off` raise: `effects` leaves the intent standing, `run_on`
     re-raises it instead of making it a tool result, and a closed or killed
     coordinator's late messages are dropped. Images put on main (an
     attachment, a `read` of a png) are claimed there for the session and
     granted to the actor's copy (`images.claim`/`images.grant`), so the
     model gets the image block. `serve_drain`, `serve_inbox_security`,
     `serve_perm_holes` and `threads_breadth` pass with serve turns on
     actors; `serveloop.actor_turns` is now on by default and
     `BOGGART_SERVE_ACTOR_TURNS=0` keeps serve turns on main. Tested in
     `tests/serve_actor_turns.lua`.
   - **Eleventh slice shipped (BSWARM-83):** front-end turns on actors.
     `api.run_on`, asked for a turn on the main thread from a scheduler actor,
     crosses it to an actor through `workers.session_turn` itself, so the
     REPL (`boot.lua`), the cTUI, the studio (its engine wraps `run_on`, and
     `turnevents`), `loop`, `costledger` and swarm mode's coordinator need no
     change of their own. The caller's hooks cross: `on_text`, `on_tool` (with
     the call's input), `on_think` (and `turn:thinking`) and `on_compact` are
     posted back and run in the caller's own coroutine, in the order the
     model produced them, so `sched.current()` attributes them as before and
     a tool's marker lands before its call. The system prompt and tool list
     are built on main for every request (a tool loaded mid-turn reaches the
     next request; a tool's `defer` is decided on main), the actor's
     allow-set is gone (main gates every call), and what `run_on` keeps on
     the session besides the transcript (usage, turn and tool counts, a
     learned context window, tool_search's selection, which a fork inherits)
     comes back. An actor that dies before it reports ends the turn with its
     error instead of leaving the caller waiting. On by default;
     `BOGGART_ACTOR_TURNS=0` (`api.actor_turns = false`) keeps turns on main,
     and `opts.on_main` keeps one there (the serve loop's opt-out and a
     child `thread` keeps on main use it). Still on main: a turn with an
     in-process transport (`opts.stream`, or an `http.begin` stub), a model
     handoff's request view, learned routing, specialist dispatch, and a
     caller outside the scheduler. The kill raise now repeats at every
     instruction until the actor's outermost call has unwound
     (`src/lworker.c`), so a `pcall` around a pure-Lua loop no longer
     swallows a kill. Tested in `tests/actor_front_turns.lua` and
     `tests/worker.lua`.
   - **Twelfth slice shipped (BSWARM-83): no agent turn on main by
     default.** `api.agent_free_main` is on (`BOGGART_AGENT_FREE_MAIN=0` turns
     it off): a turn that would run its model loop on the main thread is
     refused, and the error says why it could not cross. What used to stay
     on main now crosses: a model handoff's request view goes as its data
     (`threadmodel.spec_of`) and the actor builds the same view; specialist
     dispatch is decided on main before the turn crosses (a delegated turn is
     answered by its specialist, which is a child on an actor of its own);
     an inline route table crosses as data; a caller outside the scheduler
     gets a one-shot scheduler actor (`sched.drive`) and crosses from there;
     and a spawned child with a real model goes on an actor without
     `BOGGART_CHILD_ACTORS`. Every actor coordinator now asks main for what
     only main holds: its `model:request` hooks (a budget cap, a policy;
     fail-closed), its `tool:authorize` handlers (asked for each call the
     actor admits, fail-closed) and its credential providers (`auth.add_credential_provider`,
     `auth.exclusive`) decide each request the actor makes; a profile's
     `base` link and a thread turn's `owns_mode` link cross with the chain
     (`invoke.portable`), so the process floor binds on the actor as it does
     on main; a child's tool marker (`on_tool`) and its inherited tool
     selection (`_tool_select`, a fork's frozen one) cross; and the processes
     the actor's tools start are reported to main, so killing the actor or
     stopping the process (`proc.kill_all`) takes them down.
     **Exempt by design** (`api.main_exempt`, counted in
     `api.main_exempt_turns`): a turn whose model is code on the main thread
     (`opts.stream`, an `http.begin` stub, a stubbed `api.run_on`: test and
     bench seams; there is no remote round trip to move, and an actor would
     bypass the code with its own transport), and learned routing (the turn
     is a learned workflow run, `learning.route`, with no model call, and its
     binding holds live Lua providers that have no plain form). A child whose
     model is in-process stays on main with its turn. A foreign-agent child
     is a subprocess (`foreignagent.run`), not a model loop: main only reads
     its IO, so it never reaches the guard. Tested in
     `tests/agent_free_main.lua`, `tests/model_hooks.lua` (a veto and a
     credential broker on main decide a crossed turn), `tests/runjob.lua`
     (a profile child writes, reports its tool calls, and a cancel stops its
     bash) and `tests/fork_repl.lua`.
   - **Thirteenth slice shipped: the same agent on either side.** A child on an
     actor used to be offered the worker state's own registry plus a list of
     names, so a tool the main thread registers late (`tracker`, `judge`,
     `story`) was missing there. Now main builds the list for each request, as
     it does for a front-end turn, and decides who runs what: the worker runs
     only the built-ins in `workers.HERE` (files, git, processes, the web and
     the store: nothing they do is kept in a Lua state), each only while main's
     registry still holds the definition it started with (`tools.builtin`), and
     the file tools only while nothing on main stands in for the disk. Every
     other tool, a new one included, is a stub that runs on main through the
     child's own `run_tool`. Main admits those calls and the worker does not,
     so an approver is asked once for a call and not twice. To let a worker run
     a new tool, add it to `workers.HERE`; leaving it out costs main-loop time,
     never the tool.
     The child also keeps its name there (`opts.agent`): its turn, tool and
     permission records, its file claims and what it remembers are filed under
     its id, its run and its project; no empty session row is made for the
     turn; and `tool:before`, `tool:result`, `tool:redacted` and the `file:*`
     events of a call made there are heard on main, under the child's session.
     Tested in `tests/coordinator_tools.lua` (the two lists compared whole, for
     the same child on either side) and `tests/coordinator_identity.lua`.
5. **Prove it.** A deterministic bench (mock wire) that reproduces a Lua spin, a
   never-answered wait, and a stalled worker, and **asserts the safepoint kill
   fires** and the bus shows exactly where it stalled.
   - **Shipped:** `tests/liveness_bench.lua` (ctest `liveness_bench`). Spin: the
     scheduler's spin probe reports `agent:spin` from inside the spin and
     unwinds the agent at `spin_kill_ms`; a bystander agent then finishes.
     Never-answered wait: a capability call parked on io forever is reported
     as `agent:stalled` (wait `io`), killed, and its cancel callback runs once.
     Stalled worker: one item of `workers.map` spins on its thread; the waiting
     agent is reported stalled on a `worker` wait, and the map's timeout now
     kills outstanding workers before joining (it used to hang in join), so the
     map returns the finished items and `worker:killed` is on the bus.
   - **Loop-lag budgets** (worst lateness of a 10 ms probe timer): spin
     `spin_kill_ms` + 150 ms (the spin holds the loop until it is unwound);
     never-answered wait and stalled worker 100 ms. The bench fails past them.
     They are wall-clock, so a loaded machine can miss one by being descheduled;
     a timing miss reruns the three scenarios (up to three attempts) and the
     budgets pass if one whole attempt is inside all of them. A real hold
     misses every attempt. Detection and recovery must hold on every attempt.

## Risks / open

- MPMC + IPC is real concurrency work — the exact ARM memory-ordering trap
  `jwriter` and `lworker` deliberately dodge with semaphores. Prefer the
  semaphore-guarded design over lock-free where a queue's producer/consumer count
  allows; reach for atomics (acquire/release, as `venus_actor` does) only where
  measured.
- `lua_sethook` overhead: a count hook every N instructions has a cost; N is
  tunable, and only worker states need it (the main state carries no agent).
- Cross-process: `ipc://` between processes on one host is built (above); the
  Aeron URIs across hosts are not.
- Deciding what a supervisor "kill" does to in-flight work (checkpoint vs discard)
  — reuse the exit-contract / checkpoint machinery already in `thread.lua`.

## Why this is the right bet

Every hard part is already solved in your own code, on the same libuv model, and
argued for in the very comments (`jwriter`'s "no atomics, here's why";
`lworker`'s "can't be preempted"; `channel_uri`'s Tiger-Style bounds). We are
assembling a proven runtime from proven parts, not researching a new one.
