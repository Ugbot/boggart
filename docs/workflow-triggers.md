# Named workflows and durable occasions

A trusted host reconstructs bindings before accepting work. Persisted names,
schedules and restrictions alone cannot authorize an execution. All named,
button, hook and timer work enters the same current registry `start` path,
which pins its version and applies its live admission checks.

```lua
local triggers = require('triggers')
triggers.configure_workflows { db = bog.db }
triggers.bind {
  id = 'followups', workflow = 'followup', project = 'my-project',
  registry = qualified_registry,
  authority = function() return current_host_context end,
  context_provider = { participants = current_participants_provider },
  schedule = { at = '09:00' }, timezone = 'Europe/London',
  misfire = 'once', overlap = 1,
  -- lease = 300,      -- optional: seconds a claim may wait undispatched
  -- deadline_s = 3600, -- optional: wall-clock bound on each run
  -- on = 'hook:followup', -- optional additional event source
  -- policy_scope = an_additional_restrictive_policy_scope,
}
local handle, why = triggers.run('followups', 'named')
```

## Declaring a binding without writing Lua

`lua/workflow_bindings.lua` is the user-facing way in. A declaration carries names
and timing only: `id`, `workflow`, `project`, a `schedule` and/or an `on` hook,
`timezone`, `misfire`, `overlap`, `lease`, `deadline_s` and plain `context` values
(the workflow's inputs, never a provider). The host binds it against the learning
registry open for `project` and the declaring client's own live authority, so a
narrow token can only declare a binding that runs as narrowly as the token.

```
POST   /workflows          {"workflow":"followup","project":"my-project",
                            "schedule":{"at":"09:00"},"timezone":"Europe/London",
                            "context":{"args":{"recipient":"ops"}}}
DELETE /workflows/<id>     forget it: paused now, not rebound at the next start
GET    /workflows          live bindings plus the stored declarations
```

A declaration is stored only once it binds, so a malformed schedule or a project
with no open registry is refused (`learning_registry_unavailable`,
`schedule_*`, `binding_*`) and leaves nothing behind. `boggart serve` rebinds every
stored declaration at start; one whose registry or authority binding is missing
stays unavailable and is named on stdout, never bound with something broader.
Fields a client adds beyond these (a registry, an authority, a provider) are
dropped. Tests: `tests/workflow_bindings.lua`.

`context_provider` is a map of ordinary concrete values, provider functions or
provider tables; each value retains the context runtime's provenance/cache
contract. Preview never invokes these providers. Reconnecting a binding keeps
its persisted original restriction floor. Changing workflow, project, schedule,
timezone, hook, overlap, missed-run policy, lease or deadline requires a new
identity.

A schedule is exactly one of:

- `{every = seconds}`: a fixed interval that keeps its original phase.
- `{at = 'HH:MM'}`: daily at a civil time; add `weekdays = {'mon', 'fri'}` to
  fire only on those days.
- `{cron = 'm h dom mon dow'}`: five-field cron with lists, ranges, `*/step`,
  month and weekday names (`0` or `7` is Sunday) and the `@hourly`, `@daily`,
  `@weekly`, `@monthly` and `@yearly` macros. When both day-of-month and
  day-of-week are restricted, either matches, as in cron.
- `{rrule = 'FREQ=...;...'}`: the RFC 5545 subset that needs no `DTSTART`.
  `FREQ` is `HOURLY`, `DAILY`, `WEEKLY`, `MONTHLY` or `YEARLY`; `BYMONTH`,
  `BYMONTHDAY` (negative counts from the month's end), `BYDAY` (with ordinals
  such as `1MO` or `-1FR` under `MONTHLY`/`YEARLY`), `BYHOUR` and `BYMINUTE`
  (default 0) select times. Fields `DTSTART` would otherwise supply are
  required: `BYHOUR` (except `HOURLY`, which needs `BYMINUTE`), `BYDAY` for
  `WEEKLY`, a day for `MONTHLY`, and `BYMONTH` plus a day for `YEARLY`.
  `COUNT`, `UNTIL`, `INTERVAL` other than 1, `BYSETPOS`, `BYWEEKNO`,
  `BYYEARDAY` and seconds are refused as `schedule_rrule_unsupported`, never
  silently ignored.

Calendar schedules (`at`, `cron`, `rrule`) need an explicit `timezone` and are
matched in its civil time with the same gap and fold rules as `at`. Binding
computes the first fire time, so a malformed rule (`schedule_cron_invalid`,
`schedule_rrule_invalid`, `schedule_weekdays_invalid`) or one that never fires
within nine years, such as 30 February (`schedule_next_unavailable`), is refused
before anything is stored.

The coordinator returned by `configure_workflows` supports `bind`, `run`,
`enqueue`, `execute`, `claim`, `renew`, `takeover`, `tick`, `status`, `preview`,
`pause`, `cancel` and `recover`. `run(id, origin, occurrence)` is synchronous; origins are `named`,
`button`, `timer`, `hook`. `enqueue` only claims and queues. Timer and HTTP
callbacks enqueue; the serve actor executes. The Studio Run button executes on
a Studio thread, through the same coordinator. Hosts may supply `enqueue(job)`
to `workflow_triggers.open` and then call `execute(job)` from their own actor.
The queue token's identity is private; editing event fields cannot retarget it.

SQLite primary keys deduplicate `(binding ID, occurrence ID)` across processes.
A schedule's occurrence ID is its due UTC second. Claiming does not mean effects
occurred: rows distinguish claimed, dispatching, suspended, uncertain and terminal
workflow statuses. `overlap=N` (1 to 64, default 1) lets up to N occurrences
of a binding hold slots at once; a further occurrence is skipped with
`trigger_overlap`, never queued, and the slot count is checked in the same
write transaction as the claim, so two schedulers share one limit. Uncertain and
recovering work retains the slot.

With `lease = seconds` a claim must be dispatched (or renewed with
`renew(job)`) within its lease. Once it lapses, the next `tick` or
`takeover(now)` on any scheduler moves the claim to a new owner by
compare-and-swap on the old owner, queues it, records
`{from, to, at, lease_until}` in the occurrence's `takeovers` list and emits
`workflow:takeover`. The old executor's queue token is fenced: its `execute`
answers `occurrence_superseded`. Takeover applies only to claims that never
dispatched, because nothing has run yet; dispatched work is not repeated on
elapsed time. Bound it with `deadline_s`, forwarded to the workflow's
wall-clock deadline, and recover it with the quiescence proof below. Without a
lease nothing is taken over.

Cancellation of another executor records a request and denies its next
admission; it does not assert that an already dispatched effect disappeared.

Intervals preserve their original phase. Daily `HH:MM` matching uses explicit
TZif transitions with gap skipping and first-instant-only folds. `misfire='skip'`
skips occasions more than 59 seconds late; `once` coalesces missed occasions into
one queued occurrence. Overlapping due work is skipped. Pausing prevents new
claims and subsequent workflow admissions. Resume applies the same missed-run
policy. Status includes binding availability, last/next UTC time and occurrence
outcomes. Missing current host bindings remain unavailable after restart.

The TZif reader follows [RFC 8536 sections 3.1–3.3](https://www.rfc-editor.org/rfc/rfc8536.html#section-3).
It looks for the zone under `$TZDIR`, `/usr/share/zoneinfo`, `/usr/lib/zoneinfo`,
`/usr/share/lib/zoneinfo` and `/etc/zoneinfo`; a trusted host can name one
directory instead with `require('trigger_timezone').configure(directory)`
(`configure(nil)` restores the search). UTC needs no database. After a file's
last explicit transition its POSIX footer rule governs, DST included
(`GMT0BST,M3.5.0/1,M10.5.0`: `Mm.w.d`, `Jn` and `n` dates, negative and
extended transition times), so slim databases and dates past 2037 resolve. A
footer that names DST without a rule is refused (`timezone_rule_unsupported`)
rather than given an implementation's default, and instants past the last
transition of such a file fail closed as `timezone_horizon_exceeded`.
Leap-second tables are refused. There is no ambient process timezone mutation.

Where no database holds the zone (Windows, slim containers), the bundled table
`lua/trigger_timezone_rules.lua` gives each IANA zone in `zone.tab` (plus a few
common aliases) its current POSIX rule. That rule describes the zone from now
on, which is all a trigger asks; it does not reproduce historical offsets.
Regenerate the table with `tools/gen_tz_rules.py` when tzdata changes. A name
known to neither is refused as `timezone_unknown: <name>`; Windows zone names
(`GMT Standard Time`) are not mapped. OS database updates are an external
dependency and should be monitored by the deploying host.

`recover(id, occurrence, quiescent)` can reconstruct a replay-v1 run with the
original context/dependency pins and current registry/policy. The supervisor's
`quiescent(id, occurrence, run_id, ticket)` must return the exact-owner proof
described below only after establishing that the old executor stopped. Timeout is not proof. Recovery
claims one owner transactionally; runstore reconciles pending effects and never
blindly repeats them. A crash between dispatch admission and saving the run ID
stays explicitly uncertain. Non-replay-v1 workflows cannot be reconstructed.
An undispatched claim can be recovered without quiescence because the transition
to dispatch is serialized. Repeated recovery never creates a fresh logical run.

`invoke.live_context(resolve, initial)` is a trusted-host-only authority binding.
It retains the initial floor, resolves fresh opaque authority for every effect,
and rechecks after authorization callbacks. Replacement resource restrictions,
capability policy and quota ledgers therefore apply to queued work and subsequent
provider calls. A resolver must be synchronous and pure with respect to effects:
mediated calls are refused, yielding fails closed and Lua work has a 50,000
instruction bound. Raw host I/O is a host responsibility. Missing, cyclic or
invalid authority fails closed. No client payload can create this binding.

Scoped control clients may queue `/prompt`, post `/hooks/<name>`, and manage
legacy prompt triggers subject to their route capability grants. The boot actor
executes attached private authority; hook forwarding intersects both originating
client and trigger restrictions. Persisted trigger restrictions are not grants:
the named control binding must exist now. A client stop/revocation narrows pending
work. Scoped clients still cannot mutate `/permissions`.

`GET /workflows` shows configured bindings. `POST /workflows/<id>/run` queues a
named run, `GET /workflows/<id>/preview` has no effects or claims, and
`POST /workflows/<id>/pause` accepts `{paused=true|false}`. Studio's
`agent:workflows` command (Ctrl+Shift+W) opens actual Run, Pause/Resume, Cancel and Preview
buttons in both shell and legacy compositions. Only host-configured bindings
appear; creating or promoting code is a separate operation.

For reconstructible learned schedules, set `execution_profile='replay-v1'` on
the binding. The registry requires an additional explicit host qualifier:
`qualification.profiles['replay-v1'](candidate, report, phase, ctx)` must return
`true, evidence_reference`; the ordinary qualification check also runs and
`ctx.options.execution_profile` identifies the requested profile. Durable starts
use a distinct runtime identity, preserve candidate source/version/capability
pins, require deployment capability revisions and concrete snapshot-able context,
and never silently fall back to nondurable execution. Provider closures remain
available on ordinary bindings.

Recovery's quiescence callback receives `(id, occurrence, run_id, ticket)` and
returns `true, {owner=ticket.owner, monitor_owner=ticket.monitor.owner, ref=proof}`.
It must establish that precisely those executors have stopped. Occurrence and
monitor ownership both compare-and-swap the exact observed owner and rotate it;
a stale proof cannot take over a successor. `ticket.monitor.owner` is absent
for an unmonitored registry. Registry `resume` reconstructs current guards and
terminal observation using persisted original learning identity, not persisted
callbacks. The resumed terminal resolves the same pending monitor receipt and
retains independent verification semantics.
