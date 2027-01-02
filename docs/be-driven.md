# Driving boggart from another program

Three ways another agent, a CI job or a script can use boggart as a sub-agent.
All three keep stdout for the protocol (everything else goes to stderr), never
prompt anybody, and report every refused tool call.

## 1. `boggart -p ... --output-format json|stream-json` (BTEAM-56)

```sh
boggart -p "fix the failing test" --output-format json
echo "task" | boggart --headless --output-format stream-json
```

Give the prompt with `-p`, or after `--` (`boggart --model M -- review the auth
code`; the words are joined with spaces). Both always mean a prompt. A bare
first word does not: `boggart review the auth code` runs the `review` command,
and only says on stderr how to send the words as a prompt. These words are
reserved, and no extension can register a mode under one: `acp`, `auth`,
`bmux`, `build`, `config`, `connect`, `ctl`, `doctor`, `export`,
`exec-limits`, `extension-host`, `init`, `jail`, `keys`, `mcp`, `models`, `review`, `role`,
`serve`, `service`, `sessions`, `ssh`, `store`, `story`, `swarm`, `team`,
`test`, `thread`, `threads`, `tracker`, `uninstall`, `update`. Extensions add
commands of their own (`boggart --help` lists them), so a program should use
`-p` or `--` even when today's list does not have its first word.

`--output-format` (or `BOGGART_OUTPUT_FORMAT`; the flag wins) is `text` (the
default, for people), `json` or `stream-json`. Anything else exits 2.

A structured run has a wall-clock deadline: `--deadline S` (or
`BOGGART_DEADLINE`; the flag wins), 3600 seconds by default, `0` (or `none`)
for none. A caller waiting on the result is never parked behind a model that
stops answering: past the deadline the turn and every agent it started are
stopped, and the result has `ok` false, `verdict` `error`, `error` "timed out
after Ns" and exit code 1. A value that is not a number of seconds exits 2.

`json` prints one line, the result object:

| field | meaning |
|---|---|
| `type` | `"result"` |
| `ok` | the turn ran to its end without an error |
| `answer` | the assistant's text for the turn |
| `verdict` | `done`, `refused` (a gated call was refused), `error` or `cancelled` |
| `stop` | the model's last stop reason, or null |
| `usage` | `{input, output, cached}` tokens for this turn |
| `session_id` | the stored session; `boggart -p <next> --resume <id> --output-format json` continues it in a new run (an unknown id exits 2) |
| `thread_id` | the `/threads` thread, or null |
| `role` | the role bundle the run used (`--role`), or null |
| `cwd` | where the turn ran |
| `diff.files` | paths the turn wrote or edited, plus paths whose `git status` changed during the turn (a file already dirty before the turn and left in the same state is not listed; one the turn made clean is) |
| `diff.truncated` | true when more than 500 paths were dirty: `git status` is then not compared, and `diff.files` holds only what the write and edit tools touched |
| `refused` | `[{tool, reason}]`, every gated call refused for want of an approver |
| `tool_calls` | how many tool calls the turn made |
| `error` | the error, or null |
| `duration_ms` | wall time |
| `exit_code` | what the process exits with |

Fields are added over time, never renamed or removed.

`stream-json` prints NDJSON as the turn runs: `system` (subtype `init`:
session, cwd, model, version, tools, role) first, then `text_delta`, `tool_call`,
`tool_result` (bounded preview) and `approval_refused` lines, and the
`result` object last.

Exit codes: 0 ok, 1 failed, 2 bad flags, 3 a gated call was refused (by
the permission gate, the headless policy or the sandbox). A text `-p` or
`--headless` run exits the same way and prints each refusal to stderr as
`refused: <tool> (<why>)` when it happens.

`--role ROLE` runs the turn as a role bundle (see [roles](roles.md)): only
the role's tools are offered, a call to any other is refused and listed in
`refused[]`, and an unknown role exits 2 before any request.

Gated tools (write, edit, bash, commit, push, integrate) follow
`BOGGART_PERM_MODE` and `BOGGART_HEADLESS_POLICY` exactly as a text run does.
With neither set they are refused; the model is told, and the refusal is in
`refused[]`.

## 2. `boggart mcp`: a stdio MCP server (BTEAM-57, BTEAM-58)

```sh
claude mcp add boggart -- boggart mcp
claude mcp add boggart-agent -- boggart mcp --allow boggart_run
```

`boggart mcp [--protocol auto|legacy|modern] [--allow name[,name]] [--timeout S] [--profile default|code] [--code-mode] [--pane]`
serves newline-delimited JSON-RPC on stdin/stdout until stdin closes. Before
this, `boggart mcp` was a one-shot prompt with the text "mcp".

- **Both protocol generations.** `auto` answers `server/discover` (the
  stateless 2026-07-28 revision: `_meta` on every request, `resultType` on
  every result) and `initialize` (2025-11-25 and earlier). `legacy` refuses
  `server/discover` so a client falls back to the handshake; `modern` refuses
  `initialize` and names the versions it speaks.
- **An allow-list, never more.** By default: `read`, `list`, `code_search`,
  `code_index`, `symbol_search`, `find_references` (when present) and the
  read-only agent tools `boggart_sessions`, `boggart_transcript`,
  `boggart_diff`. `--allow` (repeatable, `*` wildcards) or the kv key
  `config.mcp_serve.allow` (a comma list) adds names. Each tool carries
  `readOnlyHint` / `destructiveHint`.
- **The headless permission rules still apply.** A listed tool runs through
  the gate with nobody to ask, so `--allow bash` lists bash and, with no
  `BOGGART_HEADLESS_POLICY`, every call is refused with an `isError` result
  that says so.
- **Typed results.** Every `tools/call` result keeps the text a model reads
  in `content` and adds `structuredContent` (lua/toolresult.lua): the tool's
  JSON object on success (a JSON array under `result`, plain text under
  `text`). A failure is `isError: true`, its text still starts
  `Tool error: [kind]`, and `structuredContent` is
  `{kind, message, status, data}`: `kind` as the model sees it
  (`validation_error`, `permission_error`, `not_found`, `timeout`, ...),
  `status` an HTTP-style number (4xx: fix the call; 5xx: the host or the
  tool failed), `data.tool` the tool's name.
- **Deadlines.** Each `tools/call` has `--timeout` seconds (default 300);
  `boggart_run` takes `timeout_s`.
- Your `mcp_servers.lua` servers are not connected or re-exported.

Agent tools:

| tool | default | what |
|---|---|---|
| `boggart_run` | opt-in | run a turn; `structuredContent` is the result object above; `notifications/progress` (when the call carries a `progressToken`) as it starts, calls tools and meets refusals |
| `boggart_sessions` | listed | recent sessions |
| `boggart_transcript` | listed | a session's messages, flattened and bounded |
| `boggart_diff` | listed | `git status` and the patch of the working tree, or of a thread's worktree |
| `boggart_approve` | opt-in | answer a pending approval (serve only) |

### Code mode (`--profile code`, BBONE-108)

```sh
claude mcp add boggart-code -- boggart mcp --profile code
```

The Claude Code plugin, the Codex snippet and other clients' config are in
[code-mode-clients.md](code-mode-clients.md).

A profile names what the server offers in one word: `default` is the
allow-list above, `code` is code mode (`--code-mode` is the same thing).
`code` replaces the whole list with five tools, and the allow-list does
not apply. The client sends a Lua program instead of picking tools one call at a
time. The program runs in the same sandbox and under the same budgets as the
`lua` tool, with `tools.call`, `tools.search`, `tools.describe` and `json` in
scope. `exec`'s description names the tools a program can call, so a client
need not look them up first: the ones that read a project and any that an
extension, an MCP server or a model added come with their arguments, the rest
by name, in 2,000 bytes (clients cut a description at 2 KB). `tools.search()`
lists them all. A printed table shows its data as JSON. Gated tools inside it follow the headless permission rules, except on a
serve: with `BOGGART_HEADLESS_POLICY` unset or `inbox`, a gated call in a
program sent to `POST /mcp/code` parks in the [approval inbox](approvals.md)
(BBONE-173). The held reply comes back when it parks: `status` stays `running`
and `approvals` lists `{id, tool, summary, deadline}`. Once a person answers,
the program goes on, and `wait` follows it as usual; a deny is a
`permission_error` in the program. Time spent waiting for the answer does not
count against `run_timeout_ms`. An ask nobody answers expires after
`BOGGART_SERVE_PARK_TIMEOUT` seconds (default 600), a deny. Cancelling the run
or ending its task takes its asks out of the inbox. At most 32 such calls wait
at once; one more is a `permission_error`. The asks do not outlive the
serve. `boggart mcp` over stdio has no inbox and refuses as before.

Under those rules sits a floor that no rule opens (BBONE-119): a program
reaches no shell (`bash`, `sys.exec`, `sys.shell`, or any tool that declares
effect `exec`), starts no agent (`spawn`, `plan_wave`), and runs no skill body
compiled with full trust. Such a call fails with a `permission_error` naming
code mode, and `tools.search` does not list those tools. The floor holds inside
coroutines and nested `lua` runs too (`invoke.code_mode_context`,
`tools.code_mode_refusal`).

The program does not run in the server process (BBONE-120). It runs in a
pooled child, `boggart exec-worker` (lua/execpool.lua, lua/execworker.lua),
under the `lua` tool's own sandbox and budgets. The child holds no authority.
Each crossing the program makes (`tools.call`, `sys.*`, `tools.search`,
`tools.describe`) comes back to the server as a frame. The server admits it
there, under the floor, the headless rules and the run's budgets, so a
worker cannot spend past them. Waiting on such a call does not count against
the program's running time. A run stopped for any reason (its
`run_timeout_ms`, `cancel`, `end_task`, shutdown) has its worker killed, so a
program spinning in the child dies at its deadline, and the server stays free
to serve other runs while it spins. A worker that dies fails only its own run,
with a `host_capability_error`. The pool replaces it. A worker that finished
cleanly serves the next run. One that hit a budget is retired. Workers exit
when the server goes away, because their stdin closes. The pool keeps one
worker warm and holds at most 16 (`BOGGART_EXEC_POOL_MAX`).
`BOGGART_EXEC_POOL=0` runs programs in the server process, as they ran
before the pool, for a host that cannot start children. If the pool cannot
start a worker, the run fails; it does not fall back to the server process.
Still in the server process: the body of a saved (model-authored) tool that
a program calls, unless it is marked `cpu`
([tools](skills-and-tools.md#cpu--true-a-tool-that-computes-for-long)), and the
tools themselves. A pooled program's calls run one
at a time, because the worker waits for each answer.

| tool | what |
|---|---|
| `exec` | `program` (at most 64 KiB), `intent` (required), `goal`, `task_id`, `run_timeout_ms` (wall clock, at most 900000, default 300000), `wait_ms` (at most 30000, default 10000), `page_bytes` (at most 65536, default 16384). Answers with a run: `status` is `running`, `done`, `failed`, `cancelled` or `timeout`, plus `run_id`, `task_id`, `elapsed_ms` and one page of output |
| `wait` | `run_id`, `cursor`, `wait_ms`, `page_bytes`. Waits for the run, or returns the output page from `cursor` |
| `cancel` | `run_id`. Stops a running run |
| `end_task` | `task_id`, `outcome`, `feedback`. Stops the task's running runs and forgets all of its runs. The task's goal, its tool calls, `outcome` and `feedback` are kept in the invocation log ([invocation](invocation.md)), and the reply names that record (`log_run_id`) |
| `show_required_actions` | `task_id` (optional). Lists the calls waiting for an approval (`kind: "approval"`, with `approval_id`) and those the permission rules refused (`kind: "permission"`), with the run, the task and what to do about each |

- **Declared successes only.** Inside a run, `tools.call` returns a tool's
  answer only when the tool succeeded. A failure is raised into the program
  as its `Tool error: [kind] ...` text, so a program cannot carry a failure on
  as if it were data. Uncaught, it fails the run with the tool's own kind
  (`permission_error`, `not_found`, ...). A program that expects a failure
  catches it with `pcall`, and the run can still end `done`.
- **Result-shape hints.** A `failed` or `timeout` run's `error.data.result_shapes`
  holds the keys and types of what the program's tool calls returned, never
  the values. Example: `{tool: "_json", calls: 2, shape: "{ id: number; items: Array<{ name: string; extra?: boolean }> }"}`.
  An array shows the union of its elements, and a key that some elements lack
  is marked `?`. An object keyed by data (ids, paths) shows as
  `Record<string, V>`. Objects nest 6 levels deep, each shows at most 16 keys,
  and all of one failure's shapes fit in 4 KiB. `unsketched` counts the
  results that did not fit (lua/resultshape.lua).

- Output is paged by bytes and never cut inside a UTF-8 sequence. Each page
  has `has_more`, and `next_cursor` when there is more. A failed run's
  `error` (`{kind, status, message}`) comes with the last page.
- `exec` and `wait` carry `_meta["anthropic/alwaysLoad"]`. The server
  instructions are under 2 KB.
- A run is a scheduler actor, and it keeps going between calls. Over stdio
  the server reads stdin on the event loop and runs the scheduler while it
  waits for the next line, so a long run finishes by itself and `wait` only
  collects it. `run_timeout_ms` is wall clock from `exec`.
- `notifications/cancelled` naming an `exec` request cancels that run, even
  after its reply went or while the reply is still held. Naming a `wait`
  that is in flight, it ends that wait at once and the run goes on (over HTTP
  the wait is answered when the run or its `wait_ms` ends).
- **The caller.** Every run names who asked for it: `caller` in `GET /runs`, on
  its OTLP span, and as the `account` of every invocation log row the run
  writes. A reply and a `show_required_actions` entry say it too when the
  request came with a token; otherwise it is this machine's own account, and
  that name stays out of what the model reads. On serve it comes from the bearer,
  never from what the client says about itself: the principal a scoped token is
  bound to, else `token:<id>` (`boggart serve tokens list`), and
  `caller_token` names the token. This is who `decided_by` names when the same
  token answers an approval, and it is the same after the serve restarts. The
  serve's own token and a stdio server act for the local principal; start a
  stdio server with `BOGGART_PRINCIPAL=agent:<name>` to give that client an
  identity of its own. On serve, run ids are not used again after a restart,
  and a `notifications/cancelled` reaches only its own client's requests: the
  same caller, the same token and the same `Mcp-Session-Id`, the header
  `initialize` answers with, which a client sends back with every request.
  Clients that share a token and send no session may use the same request id at
  the same time. A cancel for such an id stops nothing; `cancel` with the
  `run_id` does. `DELETE` on the endpoint is 405: a session holds nothing else.
- serve offers code mode on `POST /mcp/code` (below).

## 3. `POST /mcp` on `boggart serve` (BTEAM-58)

The same dispatcher over Streamable HTTP: one JSON-RPC message per POST,
answered as `application/json` (202 for a notification). It sits behind the
serve's bearer token like every other route (401 without it). `GET /mcp` is
405: the server sends no stream of its own. The allow-list is the default plus
`BOGGART_MCP_ALLOW` and `config.mcp_serve.allow`. `BOGGART_MCP_PROFILE=code`
makes `POST /mcp` serve code mode instead.

A client in one of the serve's own panes reaches it with `boggart mcp
--code-mode --pane`, which has a token of its own for as long as the pane lives
([code-mode-clients.md](code-mode-clients.md#in-a-pane-of-boggart-serve)).

`POST /mcp/code` always serves the code profile, so one serve offers both
surfaces. A run is an actor on the serve's loop and goes on between requests.
When an `exec` or `wait` finds its run still going, the reply is held off the
loop until the run ends or `wait_ms` passes, so `wait_ms` means the same over
HTTP as it does over stdio.

### Watching runs: `/runs` (BBONE-175)

Anyone with a token of the serve can see its code-mode runs, whoever started
them:

| route | what |
|---|---|
| `GET /runs` | `{api: "runs/1", running, runs}`, newest first. `?status=` (`running`, `done`, `failed`, `cancelled`, `timeout`) and `?task_id=` narrow it |
| `GET /runs/<run_id>` | `{run}`: the row with a page of its output. `?cursor=` and `?page_bytes=` page it as `wait` does. Until the program answers, its output is what it has printed so far, and a run that failed or was stopped keeps that |
| `POST /runs/<run_id>/cancel` | `{cancelled, run}`. Stops a running run. `cancelled` is false when it had already ended |

A row has `run_id`, `task_id`, `log_run_id` (its task's calls in
[`GET /trace?run=`](invocation.md#reading-it-the-trace-bbone-181)), `caller`, `caller_token`, `intent`, `goal`,
`program_head`, `status`, `started_at`, `elapsed_ms`, `run_timeout_ms`,
`remaining_ms` while it runs, `calls`, `refused`, `output_bytes`, `error`
(`{kind, message}`) and, when it was stopped here, `cancelled_by`. The
intent, goal and program are shown to their first 200 bytes, with credentials
redacted. No event, evidence record or log row carries more of the program than
the approval inbox shows: its first 4000 bytes, credentials redacted. A
read-scoped token may look, gets the first 2 KB of an output and no
cursor, and cannot cancel. The runs are the ones `wait` still knows: `end_task`
forgets its task's runs here too, the oldest finished runs go past 64, and a
restart starts empty. A serve that stops (SIGTERM, `POST /shutdown`) stops its
runs with it: a held `exec` or `wait` is answered `cancelled`. The invocation log keeps what the runs did.

`GET /events?topics=run:*` follows them: `run:start`, `run:output` (what the
program printed, batched, the first 60 KB; not sent to a read-scoped token),
`run:tool_call` (the tool's name and whether it failed, never its arguments or
result) and `run:end`, all with `run_id`, `task_id` and `caller`. A run emits
at most 500 output and call events, then goes on without them to its `run:end`.
A program that prints and then computes without printing or calling a tool
shows its last lines when it next does either. With `BOGGART_EXEC_POOL=0` there
are only `run:start` and `run:end`.

The serve loop cannot run a whole turn inside a request, so there
`boggart_run` queues the turn (as `POST /prompt` does) and the reply waits
for it, off the loop, up to `wait_s` seconds (default 50,
`BOGGART_MCP_RUN_WAIT_S`): one call returns the remote answer
(`{ok, answer, job_id, session_id}`), so one boggart can delegate a turn to
another and see the result in its own turn (BTEAM-67). The default stays
under the 60 s a boggart MCP client gives one request. A turn that outlives
the wait answers `{accepted, job_id, still_running}` and says how to follow
it; `wait_s: 0` answers that at once. `session_id` must be an integer, and a
thread's session goes through that thread the same way (one turn at a time,
none during a commit or push; the reply carries `thread_id`). Follow a job
with `boggart_sessions` and `boggart_transcript`. `boggart_approve` answers the serve's approval inbox. A call over HTTP runs
inline on the serve's loop, which cannot wait for a child process from inside
one of its own callbacks, so a tool that needs a subprocess (`bash` under an
allow policy, `boggart_diff`, searches that shell out) is refused there with a
reason; use `boggart mcp` over stdio, or the `/threads` routes (a thread's diff
is `GET /threads/:id/diff`).

## 4. `boggart connect <url|socket|machine> <verb>` (BTEAM-21)

A client of a running serve, for scripts and for one boggart driving another:

```sh
boggart connect http://127.0.0.1:PORT health
boggart connect /path/to/serve.sock prompt "fix the test"
boggart connect http://127.0.0.1:PORT --output-format json prompt - < task.txt
```

Verbs: `health`, `sessions [--limit N]`, `transcript <session id>`,
`prompt <text|-> [--sid N] [--timeout S]` (queues the turn with POST
/prompt and waits on /events for its `serve:done`), `model [ID]` (GET or
POST /model; the serve's model, which the active session, new agents and
every thread without its own model take; a thread with its own model keeps
it), `events [--count N] [--timeout S]` (one JSON line per event; it follows
the stream until N events, S seconds or an interrupt),
`hook <name> [json]`.

A serve on another machine is paired once: `boggart serve pair` there prints a
one-use link, and

```sh
boggart connect --pair 'http://HOST:PORT/#pair=CODE'
```

here redeems it and keeps the token in
`$BOGGART_HOME/serve/remotes/HOST_PORT.token` (0600). Later `boggart connect`
and `boggart thread --url` calls to that host and port use it when no other
token is given. A link that was used or has expired exits 1 and leaves a token
kept earlier alone.

The token comes from `--token-file PATH`, `BOGGART_SERVE_TOKEN_FILE`,
`BOGGART_SERVE_TOKEN`, or, for a loopback URL, the token file the serve on
that port wrote under `$BOGGART_HOME/serve` (only when that listener wrote
it, as for `boggart thread`). A named token file that cannot be read is an
error, never a reason to try the next source. `--token T` still works but
warns: argv is visible to every local user in `ps`. A socket needs none. `--output-format json` prints one object per verb; `prompt` prints the
result-object shape of section 1 (fields the serve does not report, such as
usage and diff, are null or empty). Exit codes: 0 ok, 1 failed (including
`unauthorized` and an unreachable serve), 2 usage. Every request has a
deadline; `prompt` waits `--timeout` seconds (default 600).

A machine listed in `config.json` can be named instead of addressed.
`boggart connect machines` lists them, and `boggart connect machines recover`
fetches what child agents left there ([machines](machines.md)).
