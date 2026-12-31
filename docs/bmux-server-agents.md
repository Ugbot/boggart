# Server-owned agent sessions and Fleet

The control server can own actual Boggart TUIs and foreign programs in its native
terminal registry. They use `fleet.default`, the existing Boggart `agentcontrol`
channel and worker mirror. Disconnecting every observer leaves the same native
PID and Boggart session alive. Stop and server shutdown explicitly release the
execution owner. Closing an attached view remains reference-only.

The server/API and [joined Studio Fleet controls and agent views](bmux-studio-agents.md)
and [terminal-mode Fleet controls](bmux-ctui.md) are implemented. Existing
Studio local agent launching remains available.

## Routes and authorization

Each route passes the existing native authentication/peer/Origin rules and Lua
control capability dispatcher. Ordinary Fleet read, stream observation, launch
and runtime control are separate grants:

| Route | Capability | Result |
| --- | --- | --- |
| `GET /fleet` | `control:GET:/fleet` | Copied bounded metadata snapshot |
| `GET /fleet/stream` | `control:GET:/fleet/stream` | Initial and changed snapshots on a dedicated native channel |
| `GET /fleet/agents/:id/request` | `control:GET:/fleet/agents/([^/]+)/request` | The approval the agent waits on, with its whole hunk |
| `POST /fleet/launch` | `control:POST:/fleet/launch` | One native process registration/launch receipt |
| `POST /fleet/commands` | `control:POST:/fleet/commands` | Generation-checked action receipt |
| `POST /fleet/ops` | `control:POST:/fleet/ops` | 202 `{accepted, op}`: diff, commit, push or pr (a pull request) in the agent's cwd |
| `GET /fleet/ops/:id` | `control:GET:/fleet/ops/([%w_]+)` | The operation's state and result |

A launch of `claude` or `codex` with no `args` and no `sandbox` starts with this
server's code mode registered for that session
([code-mode-clients.md](code-mode-clients.md#in-a-pane-of-boggart-serve)).
`args`, an empty list included, is passed as it is.

Query parameters are rejected. The existing scheduler `/agents` route remains
compatible. Snapshots carry `v=1`, the layout host's `host_id`, a monotonic
revision and ordered `agents`. Each row includes identity/generation,
provider/name/state/activity, actual supported control capabilities and bounded
available metadata: cwd/model, PID/outcome/byte count, native session ID,
input revision/draft byte count, current approval, worker parent/incarnation and
latest control result. Server-owned rows and their workers include
`terminal_id`/`terminal_generation` for attached views. Local window focus is a
client presentation action, so the server advertises no Focus capability.

A waiting row's `request` carries what is asked, not only its summary: `diff`
(`{path, target?, added, removed, hunk: [[kind, text], ...], truncated}`) for a
write, edit or patch, `input_preview` (2 KiB) for a shell command. In the
snapshot and stream `diff` is a preview of at most 4 KiB, and at most 1 MiB of
previews go into one snapshot; `GET /fleet/agents/:id/request` answers
`{agent_id, generation, request}` with up to 16 KiB, the cap an agent publishes
under. `truncated` says rows are missing, while `added` and `removed` always
count the whole change. Control bytes in the text are replaced with `?`.

Draft contents, transcripts, argv/env, execution objects, IPC and attachment
secrets are excluded, except a worker's bounded transcript `tail` (its last
few display-safe lines, for its team pane; see [the cTUI](bmux-ctui.md)). Labels are bounded valid UTF-8 with display controls
removed. A snapshot exceeding 1024 rows or the 4 MiB encoding budget is refused;
existing native connection/backpressure limits still apply. Changes coalesce
through an unreferenced async handle; there is no Fleet polling timer.

## One roster (BMUX-161)

`GET /fleet` lists every local agent, not only the processes the server
launched. `lua/roster.lua` adds registry sources beside the Fleet records:

- `serve`: one row for the serve session (`serve:<host_id>`), `running` while a
  serve job runs, with that job's thread as its `thread_id`;
- `swarm`: the scheduler's actors (sub-agents spawned in a turn, `swarm:<actor
  id>`), skipping background work (git, cleanup) and the serve's own loop and
  turn actors. A child of a serve turn has the serve row as `parent`;
- any source registered with `roster.register{name, list, subscribe?,
  command?}`, the hook a fabric uses for rows from other hosts.

Every row carries `source` (`fleet`, `serve`, `swarm` or the registered name),
`thread_id` (the threadstore thread the agent works in, from its session; a
session that is not a thread is `session:<id>`, so a journal-restored relaunch
of the same session keeps it; an agent launched in a thread carries that
thread) and, for a child,
`parent_id`: the parent's thread id (a child thread's `parent_thread`). The
server's own records come first, then the sources' rows.

A source row advertises no capabilities unless its source can carry commands
out. `roster.register{..., command = fn(row, action, payload)}`, or
`registry:set_source(name, rows, owner)` with an owner holding per-action
functions and/or `command`, lets `POST /fleet/commands` reach its rows: a row
then offers the actions its own `capabilities` table names (`stop`, `prompt`,
`interrupt`, `approve`, `resume`) and the owner can run, and is marked
`structured` (controlled through the command route, no terminal). The route
checks the row's generation, a prompt's `input_revision` (when the row has
one) and an approval's request id, then calls the owner; the owner returns
true (optionally with a command id) to accept or nil and a reason, which is
answered as 409. A row whose source has no owner answers 403, and a remote
host's rows (`fleet_remote`) are never commanded through this server.
`tests/fleet_source_commands.lua` covers it (BBONE-205). `GET /agents` lists the swarm rows under the same ids
(`fleet_id`), with `thread_id` and `parent_id`.

A live agent of the server's own whose `cwd` is in a git repository carries
`git`: `branch` (the short commit id when `detached`), `dirty`, `files` (changed, untracked
included), `added`, `removed`, `ahead`, `behind` (BMUX-44). One watch per
repository keeps it current (`lua/gitwatch.lua`), and a change is a new Fleet
revision. The first answer may come before the first read, without it. The
watches close a minute after the last request when no stream is open, so an
idle server runs no git. Source rows have none: their `cwd` may be on another
host.

## Diff, commit and push (BMUX-158)

`POST /fleet/ops {agent_id, generation, action, ...}` runs a git verb in the
agent's own `cwd` (`lua/fleetops.lua`), so it works for Boggart panes and for
claude/codex rows alike. Only the server's own Fleet records qualify; roster
source rows have no cwd here. The server never chooses a checkout: a person's
checkout is touched only when it is where the agent works.

| action | fields | result |
| --- | --- | --- |
| `diff` | `mode?` = `uncommitted` (default) \| `branch`, `format?` | files (path, status, added, removed), patch |
| `commit` | `message`, `confirm?` | sha, branch, files, trailers |
| `push` | `remote?` = origin, `confirm?` | remote, branch, sha |

Every git call is a proc child with a deadline on a background actor; the
route answers 202 and the result is read from `GET /fleet/ops/:id` (ids are
unique to the serve process; the newest 50 are kept). Commit and
push are refused with 409 "agent busy" while the agent is starting, running or
waiting on an approval or an answer, and while another commit or push for it
runs. A wrapped terminal that reports only `alive` cannot be told busy from
idle, so it is not refused: the bmux confirm says the agent may be working
(BMUX-309). They pass the same perm gate as a thread's commit and push: a deny
refuses, an ask fails the op with code `confirm_required` until the person
confirms (`confirm: true`); no approval is parked and no model is called. A
commit stages everything in the cwd and carries `Boggart-Agent: <agent id>`
(and `Boggart-Session` when the row has a session). A push never goes to
main, master or the remote's default branch. A scoped serve token (BMUX-217)
may diff but gets 403 for commit and push.

## Launch and control

All mutations require `host_id`, an opaque `client_id` of 1–64 ASCII word/dash
characters and a positive safe-integer `command_seq`.

A launch adds `provider`, optional `name`, literal `cmd`/`args`/`cwd` and optional
`cols`/`rows`/`history` using the terminal registry's existing bounds. Foreign
providers require an executable. Boggart defaults to the host CLI and `--tui`;
a Studio-hosted control server can configure its actual CLI with the trusted
`control.start{agent_executable=...}` option. Explicit argv supports configured
profiles. No command string is expanded by the launcher.

Boggart's optional `resume_id` uses its existing `--resume` path and is exclusive
with explicit argv. If that Boggart session is already owned and live, launch
returns its existing agent/terminal identities with `reused=true`. Acceptance is
separate from successful process startup: failed native launches retain their
failed Fleet/terminal records for inspection.

**Threads (BMUX-142).** A launch can work in a thread instead of a `cwd`:
`worktree: {base?, branch?, repo?}` opens a new managed thread (as `POST
/threads` does; `repo` an absolute path, default the server's directory;
`title` names it), `thread_id` names an existing one. Either one with `cwd`, or
both together, is 400. The agent runs in the thread's worktree and its row
carries `thread_id`, `branch` and `model` (the one asked for, else the
thread's effective model, until the agent reports its own). The launch receipt
adds `thread_id`, `branch` and `cwd`. `model` and `effort` reach a Boggart
default profile as `--model` and `--effort`; they are refused with literal
`args` or a foreign provider. A Boggart default profile on a thread that has a
session resumes it (`--resume`). The agent holds the thread's lease for its
pid while it runs (renewed every 10 s, 30 s time to live) and drops it when it
ends; a thread leased by another live process is 409. The first session the
agent reports becomes the thread's `session_id`. A second launch on a thread
whose agent is live here returns that agent with `reused=true`. A launch that
made its worktree discards it again when the process cannot be started.

`teams: true`, for a `claude` launch with no `sandbox`, gives its teammates
panes ([a Claude Code team in panes](bmux-manual-agents.md#a-claude-code-team-in-panes-bmux-57)).
Each is a row whose `parent` is the lead and whose only control is `stop`.

Controls add `agent_id`, `generation`, `action` and these action fields.
`agent_id` may also be `thread:<thread id>`: that thread's newest agent on
this server (BMUX-143), the same agent across relaunches and restarts.

| Action | Required fields | Meaning |
| --- | --- | --- |
| `prompt` | `text`, observed `input_revision` | Literal prompt/steering through the existing TUI session |
| `interrupt` | none | Existing turn cancellation, preserving the process |
| `approve` | exact `request_id`, `decision` (`approve` or `reject`) | Existing live permission decision |
| `stop` | none | Release the owned process, or route exact worker cancellation |
| `resume` | none | Start a saved agent again under its id (below) |

The owner must advertise the action. Prompt revisions and live request identity
are checked at the host and again by the receiving TUI after human input drains.
An empty human draft remains an owner-side guard; input revisions also expire
when the coordinator session object or ID changes. A queued prompt can still be
rejected there. The immediate receipt includes the owner's `command_id` when an
asynchronous command was queued. Later Fleet `control_result` reports acceptance
or rejection of the last command; when there were more, `control_results` lists
the last eight, oldest first, so each of several clients finds its own by
`command_id`. This does not mean the model turn or tool completed. Foreign
programs initially expose native liveness/Stop with semantic activity unknown.
A structured Claude Code row (`structured: true`) advertises `approve` while
it has a live permission ask (its `request`), answered with `approve` here or
from the approval inbox ([approvals.md](approvals.md)). A structured Codex row
on `codex exec --json` (the default) answers `approve` with 409 `unsupported by
provider`. With `BOGGART_CODEX_PROTOCOL=app-server` set on the serve, a Codex
row is one `codex app-server` process (JSON-RPC on stdio): the row's thread is
its provider session (resumed with `thread/resume`), a prompt is `turn/start`,
interrupt is `turn/interrupt` rather than a signal, and Codex's command and
file-change approval requests become the row's `request`, answered like
Claude's.

## Retry contract

The first command sequence is 1. Each subsequent accepted sequence is exactly
the previous one plus one, across both mutation routes. An exact retry of the
latest request returns a copied cached outcome. Changed payloads, older requests
and sequence gaps return 409 without execution. Internal uncertain outcomes are
cached too; inspect Fleet rather than issuing a fresh launch blindly.

Successful responses and cached operation errors include
`receipt={client_id=...,command_seq=...}`. This marks consumption of that sequence,
even when the action was refused. Authentication, malformed-envelope/shape,
changed-host and stale/gapped-sequence refusals have no consumed receipt. Clients
must retain error response bodies to distinguish these cases. No automatic
command replay is supplied by the generic terminal request client.

At most 128 command clients are retained per host (trusted construction can
configure the bound). Their high-water marks are never evicted into a state
where an old launch could execute again. New clients receive 503 at capacity.
Connections can reuse their existing client identity/sequence after reconnect.
Receipts and native runtimes are not persisted across server restart; the new
host ID invalidates old requests. The [SQLite journal](bmux-journal.md) can reopen
ordinary Boggart profiles on their saved session IDs with fresh runtime owners.

**Stable agent ids (BMUX-143).** Agent ids are `external:<prefix>:<serial>`.
For a saved session, a socket or a fixed TCP port, the prefix and the serial
high-water mark are kept in the store (`bmux.fleet.identity.v1:<session|socket|
tcp:host:port>`), so a restarted server mints new ids past every id it gave
out before; a server on an ephemeral port keeps a random prefix. An agent the
journal restores keeps its id at `generation + 1` (a request naming the old
generation is 409 `stale agent runtime`), and so does a later launch on the
same thread once its agent here has ended. The saved checkpoint records each
agent's `thread_id`.

**Resuming after a restart (BMUX-335).** Every server agent comes back in
Fleet under its id after a restart of a saved session, at the next generation.
A Boggart agent that was running restarts on its own with `--resume`, and so
does a structured Claude or Codex agent that was live: its provider CLI
resumes its session in its directory and mode, with no click. One that cannot
restart on its own (it had been stopped or had ended, or its restart failed)
comes back `stopped`. If it has a resume recipe, its row carries the `resume`
capability, and `resume` starts it again under the same id at the next
generation. The recipe is one of:

- a Boggart agent with a saved session id (one that had ended before the
  restart, or whose restart failed). It reopens in a new terminal with
  `--resume`, on its thread if the thread is still open.
- a structured Claude or Codex agent (BMUX-182). The checkpoint keeps its
  provider session id, its mode and its directory. Claude starts again with
  `--resume <session>`; Codex's next prompt is an `exec resume` (on app-server,
the thread is resumed with `thread/resume` at once). A structured
  agent has this recipe from launch, so one that stops or ends can be resumed
  without a restart too.

A recipe is data only. Resume runs the provider's own CLI (`BOGGART_CLAUDE_BIN`
/ `BOGGART_CODEX_BIN`, else `claude` / `codex` on PATH), never a saved command,
so agents launched with literal `cmd`/`args` have no recipe and `resume` is 409
`saved agent has no resume recipe`. A running agent is 409 `agent is running`,
and a stale generation is 409 as for any action.

**Removing ended agents.** An ended agent stays in Fleet, and in the saved
session, until someone removes it. `POST /fleet/remove {agent_ids: [...]}` takes
those out, `{stopped: true}` every one that has ended (`exited`, `failed` or
`stopped`). The answer is `{removed: [ids], kept: [{agent_id, error}]}`. A
running agent is always kept, and so is one that was told to stop and whose
process has not gone yet (`agent is still stopping`). With the row go the panes
that showed it, the terminal it ran in and its finished workers; its
conversation and its thread stay. The session is saved before the answer, so a
restart does not bring the row back; if it cannot be saved the answer says why
in `unsaved`. The request can be repeated and has no command sequence. A row
that can be removed carries the `remove` capability. In the cTUI's Fleet the
keys are `x` and `X`, in a script `boggart ctl remove AGENT|--stopped`.

Only a saved session persists: a serve started with `--bmux-session <name>`
(or a named bmux session) writes the checkpoint a restart reads. A TCP serve
without a session name, and agents started through an ephemeral control,
are not saved and do not come back.

See [server-agent plan](superpowers/plans/2026-10-16-bmux-server-agents.md) and
[verification](benchmarks/2026-10-16-server-agents-verification.md). Rich foreign
provider adapters, manual-shell wrapper migration and client import/recovery
controls remain separate work.
