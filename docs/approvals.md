# The approval inbox

One list of every gated tool call a person must answer, one shape, one door
(BMUX-163). `boggart serve` holds it; every surface (bmux Threads and its
inbox, `boggart thread`, the console, Studio, a script with curl) is a client.

## Routes

`GET /approvals` lists every pending ask, oldest first. `?thread=<id>` narrows
it to one thread. An idle serve answers `{"approvals":[]}`.

`POST /approvals/:id` with `{"decision": "allow" | "deny" | "always"}` answers
one (`approve` and `reject` are accepted too). The answer is
`{id, source, decision, outcome}`. An id that is no longer pending (answered,
expired, cancelled, or never seen) is `409 {"code":"stale_request"}`. `always`
is refused (`400 unsupported_decision`) where it means nothing: a Fleet agent
and an ask parked before a restart take allow or deny.

## Items

```
{ id, source, thread_id, agent_id, job, tool, summary, diff, why,
  created, deadline, state, orphaned?, decisions }
```

- `source: "serve"`: an ask parked by this serve process, from a thread turn,
  a plain serve job (`POST /prompt`), or anything else that parked through
  perm. `id` is its `request_id`. `always` also sets the tool to allow for the
  rest of this process (it is not persisted).
- `source: "fleet"`: a Fleet agent (`fleet.lua` roster, bmux-launched agents
  included) waiting for approval. The decision goes to the agent's own
  `approve` capability; `thread_id` is set when the agent's session belongs to
  a thread.
- `source: "waitpoint"`, `orphaned: true`: an ask an earlier serve process
  parked and did not live to hear answered (BSWARM-43, below).

`diff` is the write or edit hunk (`{path, added, removed, hunk, truncated}`),
the same shape as on `permission:ask`. `created` and `deadline` are unix
seconds. Times and ids are the server's.

## Events

On the bus, and so on `GET /events`: `approval:new {id, thread_id?, item}`
once per item, and `approval:resolved {id, decision, reason, outcome,
thread_id?}` once per item, whether it was answered, expired, cancelled or
answered elsewhere (an agent's own pane). Thread asks also appear on the
thread's own log (`permission:ask`, `thread:approval_decided`,
`thread:approval_expired`, `thread:approval_applied`).

## Headless policy

`BOGGART_HEADLESS_POLICY=inbox` (BMUX-165) makes serve park every job's
gated calls in the inbox, not only a thread turn's; without it, a job that is
not a `park` thread turn resolves asks through the headless policy (unset:
deny). The park deadlines apply: an ask expires after
`BOGGART_SERVE_PARK_TIMEOUT` seconds (default 600), or
`BOGGART_SERVE_PARK_CONTENDED` (default 60) once other work is queued, and an
expired ask counts as a deny. Outside serve there is no inbox: `-p` and
`--headless` refuse those calls and exit 3 with `refused` on stderr.

## Waitpoints: asks survive a restart

Every serve ask is written to the store (`kv` key `approval:<id>`) before it
is announced, and deleted when it settles. When serve stops (SIGTERM,
`POST /shutdown`) with asks parked, their rows stay; the next serve lists them
as orphans. The turn that parked one ended with the old process, so:

- approving it queues a replay job that runs that exact call once, in the
  thread's worktree, through the ordinary gate (a guard that denies still
  denies). The stored input is checked against its `input_hash` first; a row
  that does not match, or whose input was too large to keep (256 KiB), fails
  cleanly and nothing runs. The row is marked `applying` before the job is
  queued, so a crash mid-replay is reported as outcome unknown on the next
  start and never run twice. The thread's log gets `thread:approval_applied`.
- denying it deletes the row and writes the denial to the thread's log.
- a row marked `decided` (answered while no serve was up) is applied on the
  next start, once.
- it keeps the deadline it was parked with: past it, it expires (every wait
  has a deadline).

The replay is a queued job, so it runs after any turn ahead of it, including
one that is itself parked on an ask.

## Non-interactive permission mode

Runs with nobody at a terminal (serve, `-p`, `--headless`, workers, the
in-process thread CLI, a swarm without its dashboard) do not take the mode the
TUI or Studio saved (`config.perm.mode`, BSWARM-29). They use
`BOGGART_PERM_MODE` (default `smart`) and say once on stderr when the saved
mode differs. `POST /permissions` changes the serve process's mode only.
