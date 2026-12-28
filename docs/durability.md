# Durability: effect keys and waitpoints

What survives a crash or a restart, besides the transcript and the swarm
journal. Durable Lua workflow runs have their own replay contract, in
[runstore.md](runstore.md).

## Idempotency keys for effectful tool calls

`lua/effects.lua`. A model's tool call that may change something (any tool
whose registered effect is not `read` or `pure`, an unknown tool included) runs
under a key:

    sha256(thread id, round, tool_use id, tool name, canonical input)

`round` is the assistant message's index in the transcript. Some servers send
no tool_use id and the wire adapter numbers them per message (`call_1`, ...),
so the id alone would make the same command in a later round look like a
repeat of the first.

The `tool_effects` table holds one row per key:

| state  | written                     | a call with this key again                       |
|--------|-----------------------------|--------------------------------------------------|
| intent | before the tool runs        | refused: `Tool error: [outcome_unknown] ...`     |
| done   | after, with the result text | gets the recorded result; the tool does not run  |

So a turn resumed after a crash never runs a write twice. If the crash came
after the tool finished and before the transcript was saved, the resumed turn
gets the recorded result. If it came while the tool was running, the model is
told the outcome is unknown and has to look before trying again. A tool that
raised is recorded too, as its error: the call returned.

Reads and pure tools write no rows. A turn that finishes normally drops its
thread's rows, since every result is then in the saved transcript; a turn that
crashed never gets there, which is what keeps its keys for the resume. Rows
older than 30 days are pruned when the table opens.

While a keyed call runs, `effects.current()` names its key. An MCP tool passes
it on as `_meta.idempotency_key` on `tools/call`, on both protocol generations
(on the modern one, beside the reserved `_meta` keys), so a server that
deduplicates can do so too. Read-only MCP tools send no key.

What this does not do: it does not reconcile. An `outcome_unknown` call is not
checked against the outside world; deciding whether it happened is left to the
model or a human. Calls made outside a model turn (a Lua tool calling
`tools.run`, the loop tool's per-item calls) are not keyed.

## Durable waitpoints

`lua/waitpoint.lua`. Work that has to wait for something outside the process
(CI, a review, a timer, an outside system) suspends on a waitpoint: a row in
the store, named by a random token, that outlives the process.

```lua
local wp = require("waitpoint")
-- in a coroutine (an agent's turn, a scheduler actor):
local resolution, row = wp.suspend{ kind = "ci", thread_id = id,
  payload = { job = 7 }, expires_in = 3600,
  on_token = function(token) --[[ hand the token to whoever answers ]] end }
-- after a restart, whoever re-enters the work calls wait() with the token:
local resolution, row = wp.wait(token)
-- whoever answers:
wp.resolve(token, { ok = true }, "ci-bot")
```

- **Kinds**: `ci`, `review`, `timer`, `external`, and `approval` for work that
  waits on a decision made elsewhere. Approval asks themselves stay in
  [approvals.md](approvals.md)'s waitpoints and are answered through
  `/approvals`.
- **States**: `waiting` -> `resolved` | `expired` -> `consumed`. Every change
  from `waiting` is one guarded UPDATE, so of two answers exactly one lands and
  the other gets `stale waitpoint`. The `wait()` that receives a settled answer
  consumes it; a consumed or unknown token is stale.
- **Parking**: `wait()` returns at once if the answer is in. Otherwise it
  yields `"waitpoint"` to the scheduler, which resumes it on its next pass,
  until the row is answered or expires. Outside a coroutine it returns
  `nil, "waiting"`.
- **Expiry**: `expires_in` seconds. A waiter past it gets `{expired = true}`.
  A deadline that passed while no process ran is applied the moment the
  table is first touched after the store opens, before anyone can answer it,
  and serve sweeps deadlines every second.
- **Threads**: a waitpoint with a `thread_id` (a session id or a `/threads`
  id) lists its thread as `waiting`, which `thread_list` counts as live, and
  puts back the status it had when the answer is consumed.
- **HTTP** (behind the control server's authentication like every route):
  `GET /waitpoints` (`?thread=`, `?kind=`) lists the pending non-approval
  waitpoints; `POST /waitpoints/<token>` with `{resolution: {...}}` answers one
  (`409 stale_waitpoint` when it is no longer waiting, `400` for an
  approval; [why](adr/approvals-and-threads.md)). The token is a correlation id, not a credential; the answering
  actor (`token:<id>` for a scoped token, `serve:<scope>` otherwise) is
  recorded as `resolved_by`. Events: `waitpoint:new`, `waitpoint:resolved`,
  `waitpoint:expired`, `waitpoint:reentered`.

### A model turn that waits: `wait_for`

A turn suspends its own thread with the `wait_for` tool
(`{kind, reason, expires_in?, payload?}`). It creates a waitpoint with
`reenter = true` and returns the token; the turn ends, and the thread is left
`waiting` instead of idle. No coroutine parks: the row is all there is to
resume, so a restart in between loses nothing.

When the token is answered or expires, `waitpoint.reenter()` consumes it and
gives the thread a new turn (queued behind a running one) whose prompt carries
the answer, who gave it, and the `reason` the turn waited for. Serve runs it
on every `waitpoint:resolved` and `waitpoint:expired` event and once when it
starts, so an answer given while no serve was up, or a deadline that passed
meanwhile, still reaches its thread. A delivery that fails (no serve, the
thread gone) puts the row back for the next attempt. `wait_for` outside a
thread is a tool error. Tested end to end in `tests/waitpoint_reenter.lua`.
