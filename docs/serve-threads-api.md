# The /threads API (threads/1)

`boggart serve` exposes one HTTP contract for the thread loop: open a thread on
its own worktree and branch, run turns in it, answer its approval asks, read its
diff and transcript, commit, push, archive and remove it. The CLI, bmux and
Fleet, Studio and any web console are meant to share this contract, so they
all see the same threads and the same behaviour.

Implementation: `lua/threadapi.lua` (routes), over `lua/threadops.lua` (the
verbs), `lua/threadstore.lua` (the rows), `lua/perm.lua` (approvals and the
commit/push gate), `lua/ship.lua` (git commit and push in `proc` children) and
the serve job loop in `lua/serveloop.lua`. Tests: `tests/serve_threads_api.lua` (ctest
`serve_threads_api`) drives every route over real HTTP.

The `boggart thread` CLI ([thread-cli.md](thread-cli.md)) is a client of this
contract. It talks to a running serve, or runs the same serve core in its own
process. `boggart acp` ([acp.md](acp.md)), the Agent Client Protocol agent, is
another: each ACP session is a thread attached to the session's directory.

The whole HTTP surface, these routes and the rest of serve's, is published as
an OpenAPI 3.1 document: [openapi.json](openapi.json), generated from the
route table by `boggart --eval tools/openapi.lua > docs/openapi.json`
(`lua/openapi.lua`), and served live as `GET /openapi.json`. The ctest
`openapi_spec` fails when a route and the document disagree.
[`sdk/python/boggart_serve.py`](../sdk/python/boggart_serve.py) is a minimal
client (one file, the standard library): health, `/prompt`, threads and their
turns, and `boggart_run` over `/mcp`.

## Versioning

The contract is `threads/1`. Every JSON body the API returns carries
`"api": "threads/1"`, except error bodies and the 202 answers from
prompt/cancel/commit/push. Within `threads/1`, fields and routes can be added
but none are removed or renamed, and no existing field changes meaning. A
breaking change gets a new version string, documented here.

## Transport and auth

- Same listener and auth as every other control route. On TCP each request
  needs `Authorization: Bearer <token>`. A missing or wrong token gets `401`.
  When serve generates the token itself (no `--token`, no
  `BOGGART_SERVE_TOKEN`), it writes the token to
  `$BOGGART_HOME/serve/<port>.token` (file 0600, directory 0700), with the
  host it is bound to in `<port>.host` beside it, and removes both on stop. It
  prints the token only when its output is a terminal; output that goes to a
  log names the file instead. `BOGGART_SERVE_PRINT_TOKEN=1` prints it anyway.
  `boggart thread` sends that token only to the same loopback host and port
  (docs/thread-cli.md). On a unix socket the socket's directory permissions are the
  auth, except for a caller in the OS sandbox an agent's commands run in, which
  gets 401 without a scoped token ([sandbox.md](sandbox.md#boggarts-own-serve)).
- Scoped, revocable tokens (BMUX-217). `boggart serve pair [--scope read|write]
  [--ttl S] [--label T] [--url U]` prints a one-time link,
  `http://host:port/#pair=<code>` (the code is in the fragment, which never
  reaches a server or its logs). A client redeems it once (`boggart connect
  --pair <link>` does, and keeps the token) with `POST /pair`
  and the code as its bearer, and gets `{token, id, scope}` back; the code is
  then gone (a second use is `401`) and it expires after `--ttl` seconds
  (default 600). A `read` token may only `GET`/`HEAD` (anything else is
  `403`); a `write` token may also write, and allow or deny a parked
  approval, but not change a permission mode or answer an approval `always` or `block`
  (`403`, like any scoped client); a pairing code opens nothing but
  `POST /pair`. `boggart serve tokens [list] [--json]` lists ids and scopes,
  never a secret, and `boggart serve tokens rm <id>` revokes one: its next
  request is `401`, a socket or event stream it has open is closed within two
  seconds, and other tokens keep working. An agent can have [a token of its
  own](team.md#an-agents-key). Tokens are kept in
  `$BOGGART_HOME/serve/tokens.json` (0600) as SHA-256 hashes, compared in
  constant time, re-read whenever the file changes, changed by one process at a
  time (`tokens.lock` beside it), and never logged or
  recorded (the `/pair` answer is kept out of the invocation record). They
  work on any listener of that home that has a token of its own.
  Three more kinds live in the same file for a team hub
  ([team](team.md#the-hub)): an invitation (`#join=` or `#follow=`, one use,
  a bearer for `POST /team/join` or `POST /team/follow` only), a `team` key
  bound to one principal that reaches `/team/` routes only, and a `follow`
  token that reads one shared session's events and stream and nothing else.
- While a serve drains (SIGTERM or SIGINT, BSWARM-55) every write answers
  `503 {"error": "draining"}` except cancels, approval and question answers;
  `GET` still answers.
- Requests and responses are JSON (`content-type: application/json`). A body
  that is not a JSON object gets `400`.
- Errors always look like `{"error": "<message>", "code": "<code>"}`:

| status | code | meaning |
|---|---|---|
| 400 | `bad_request` | malformed input: invalid thread id, bad field, relative repo, traversal |
| 401 | (plain text) | no or wrong token |
| 403 | `forbidden` | perm denied it, or the default-branch guard refused it |
| 404 | `not_found` | no such thread, turn, ask, operation, repo or project |
| 409 | `turn_active` | the thread already has a queued or running turn |
| 409 | `no_active_turn` | cancel with nothing to cancel |
| 409 | `held_prompt` | a plan turn while the thread holds a prompt whose turn never began: `POST /threads/:id/resume` runs it, `DELETE /threads/:id/queue/:item` drops it |
| 409 | `busy` | a commit, push or cleanup (gc's and the auto pass's included) is already running for the thread; for revert, the thread's row is `running` (a turn here or elsewhere, or a run job) |
| 409 | `leased` | revert of a thread whose lease another live process holds |
| 409 | `conflict` | the thread is archived or removed, its worktree is gone, nothing to commit |
| 409 | `dirty` | DELETE on a worktree with uncommitted changes (no `?discard=1`) |
| 409 | `unpushed` | DELETE on a branch with commits no remote, default branch or base has (no `?force=1`) |
| 409 | `in_use` | DELETE while another live process holds the thread's lease (a job or another serve) |
| 403 | `forbidden` (`reason: outside`) | DELETE of a worktree outside `$BOGGART_HOME/worktrees` |
| 409 | `bound` | cleanup of the thread this serve is bound to (no `force: true`) |
| 409 | `head_moved` | a merge whose reviewed sha is not the PR's head on GitHub |
| 409 | `not_mergeable` | a merge of a PR that conflicts, is a draft, or GitHub has not called mergeable |
| 409 | `checks_failed` / `checks_pending` / `changes_requested` | a merge refused by the PR's checks or review (`force` merges anyway) |
| 429 | `rate_limited` | a manual PR refresh past the 30 gh calls a minute the serve makes |
| 413 | `too_large` | a prompt over 256 KiB |
| 428 | `confirm_required` | perm says ask: resend with `"confirm": true` once a person has said yes |
| 500 | `internal` | git or the store failed |

### Thread ids

A thread id is what threadstore mints: `t_` followed by lowercase base32
(`^t_[2-7a-z]+$`, at most 40 characters). The id in a path is percent-decoded,
then checked against that pattern before any lookup, so an encoded slash or a
dot segment gets `400`, never a file or another route.

## The thread object

```json
{
  "id": "t_2alc2emamaaykpm2",
  "title": "alpha work",
  "state": "idle",
  "repo": "/abs/source/repo",
  "cwd": "/abs/$BOGGART_HOME/worktrees/repo-016d29aa/t_2alc2emamaaykpm2",
  "branch": "boggart/alpha-work-aykpm2",
  "base": "main",
  "base_sha": "8e2da907…",
  "model": null,
  "provider": null,
  "effective_model": "claude-opus-5-5",
  "parent_thread": null,
  "managed": true,
  "sid": "3",
  "created": 1797446584,
  "updated": 1797446590,
  "current": true,
  "pinned": false,
  "settled": false,
  "turns": 1,
  "dirty": true,
  "dirty_files": 1,
  "dirty_at": 1797446591,
  "diff": {"files": 1, "added": 1, "removed": 0, "base_sha": "8e2da907…",
           "merge_base": "8e2da907…", "at": 1797446591},
  "active_turn": null,
  "pending_approvals": 0,
  "op": null,
  "prs": [],
  "task_key": "T-1",
  "issue": {"number": 12, "url": "https://github.com/o/r/issues/12"},
  "perm_mode": "edits",
  "effective_mode": "edits",
  "sandbox": null,
  "effective_sandbox": {"mode": "workspace-write", "network": "loopback", "source": "default"},
  "plan": null,
  "pending_questions": 0,
  "handoffs": 0,
  "last_activity": 1797446591
}
```

- `state` is one of `draft`, `running`, `idle`, `waiting`, `done`, `archived`
  or `removed` (threadstore).
- `sid` is the session that holds the transcript. It is absent until the first
  turn.
- `dirty` is `null` until it is first known. It is counted, together
  with `diff`, from one throwaway staging of the worktree, so the two agree. That runs
  in a background `proc` child, never on the request, and is refreshed after
  each open, turn, commit, push and GET of the thread. `dirty_at` says when it
  was measured. It counts uncommitted changes only, so it drops to `false`
  after a commit. Uncommitted work inside a submodule counts, one path for
  each submodule, as it does for the removal guards.
- `diff` summarises the branch's change against `base_sha`, counted the way
  `GET /threads/:id/diff` counts it: the working tree, untracked files
  included, against the merge-base of `base_sha` and HEAD. Committed work
  still counts, so after a commit `dirty` is `false` while `diff.files` stays
  the same. It is computed in a background `proc` child (a throwaway index, so
  the thread's own index is untouched), refreshed with `dirty`, and for every
  live thread when serve starts. A thread just opened has
  `{files: 0, added: 0, removed: 0}` at once. `diff` is `null` only after a
  serve start until git answers for that thread; `diff.at` says when it was
  measured.
- `active_turn` is a turn object (see below) or `null`. `op` is the commit or
  push in flight, or `null`.
- `pending_approvals` counts the asks parked in this thread's session.
- `waiting` is `{kind, since}` when an undecided approval or an open question
  holds the thread, else null; `interrupted` is described under restarts below.
- `prs` lists the pull requests opened from the thread, oldest first, as
  `{number, url, state, head, base, at}` (stored on the row, so it survives a
  restart). `state` is what Boggart last knew (`open` when it opened it).
- `pr` is the newest PR as gh last reported it, or `null`: `{number, url,
  state, draft, review, mergeable, head_sha, at, checks: {state, total,
  passed, failed, pending}}`. `pr_watch` is true when a failing check is sent
  to the agent. See [After the pull request](#after-the-pull-request).
- `last_activity` is the newer of the row's `updated` and the thread's newest
  event.
- `leased` is `{pid, host}` while a live process holds the thread's owner
  lease (this serve while the thread is bound, or another process), else
  `null`. A client must not open a second driver on `sid` while it is set:
  Studio's Resume picker marks such a thread `[in use]` and refuses it.
- `task_key` is the tracker ticket the thread started from, `issue` the GitHub
  issue it works on (its own, or the ticket's linked issue); both are absent
  otherwise. See [Starting from a PR, an issue or a ticket](#starting-from-a-pr-an-issue-or-a-ticket).
- `perm_mode` is the thread's own permission mode, or `null` when it follows
  the serve's (`--perm`, `BOGGART_PERM_MODE`, `POST /permissions`).
  `effective_mode` is the mode its turns run in. `plan` is the newest plan's
  `{state, turn, created}` or `null`. `pending_questions` counts the agent's
  open questions. See [Modes, plans and questions](#modes-plans-and-questions).
- `sandbox` is the thread's own sandbox, `{mode, network?}`, or `null` when its
  commands run in the serve's. `effective_sandbox` is what they get:
  `{mode, network, source}`, where `source` is `thread` when the thread's own
  narrowed it, else where the serve's comes from. With `refused` no command of
  the thread can run, and it says why. See
  [Modes, plans and questions](#modes-plans-and-questions).
- `handoffs` counts the open handoffs that point at the thread (see
  [team](team.md#handoffs)); the sidebar shows them as `h<n>`.
- `terminals` lists the thread's server terminals still held by this serve
  (BMUX-203): `{id, generation, state, closed, pid, cols, rows, cwd, busy}`.
  `busy` is true while something other than the shell owns the terminal's
  foreground. See [A terminal per thread](#a-terminal-per-thread-bmux-203).
- `model` and `provider` are the thread's own model (a model id, a preset
  name, or provider/model), or `null` when it follows the serve's.
  `effective_model` is what its turns run on. `parent_thread` and
  `forked_from: {thread, turn}` name the thread a fork was made from. See
  [Models and fork](#models-and-fork-bmux-204-bmux-205). `fanout` is the id
  of the multi-model fan-out the thread was opened in, or `null`.
- `GET /threads/:id` adds `seed`: the first prompt of an issue or ticket
  thread, or `null`. It also adds `recent_turns`, the last 20 finished turns, oldest
  first. The newest 10 summaries are also stored on the row
  (`meta.recent_turns`), so after a restart `recent_turns` is rebuilt from
  them; a thread whose previous process crashed in mid-turn gets a `failed`
  turn whose error says so (a clean stop, SIGTERM or `POST /shutdown`,
  records the turn `cancelled`). The transcript itself is
  `GET /threads/:id/history`.

A turn object is `{id, thread_id, state, queued_at, started_at?, ended_at?, ok?,
error?, cancel_requested?}`, where `state` is `queued`, `running`, `done`,
`failed`, `cancelled` or `interrupted` (cut off by a drain or a crash, with
`reason` `shutdown` or `crash`; BSWARM-41/55). A turn's id is the serve job id.

## Routes

| method | path | body / query | success |
|---|---|---|---|
| GET | `/threads` | `?view=active\|all\|archived\|settled\|removed&repo=&state=&limit=&q=` | 200 `{api, threads:[thread]}` |
| POST | `/threads` | `{repo\|project, title?, task?, base?, branch?, model?, mode?, sandbox?, prompt?, run?, approvals?, setup?, trust_setup?, task_key?, cow?, sparse?, submodules?}` (checkout modes: docs/workspace.md) | 201 `{api, thread, warning?, seed?, turn?, turn_error?, setup?, turn_deferred?}` |
| POST | `/threads` | `{repo\|project, pr\|issue, title?, model?, mode?, sandbox?, prompt?, run?, approvals?, remote?}` | 202 `{accepted, op}` (kind `open`) |
| POST | `/threads` | `{reuse_worktree_of, title?, model?, provider?, mode?, sandbox?, prompt?}` | 201 `{api, thread}`: a new thread in that thread's worktree, on its branch and base (`worktree_of`, unmanaged); 409 `turn_active` while a turn runs there |
| GET | `/threads/open/:op` | | 200 `{api, op}`; on success `op.result` is the 201 body above and `op.thread_id` the thread |
| POST | `/threads/attach` | `{cwd, title?, model?, source?}` | 201 `{api, thread}` (unmanaged: no worktree or branch of its own) |
| GET | `/threads/:id/commands` | | 200 `{api, thread_id, commands:[{name, run, trusted}], problems}` (BMUX-53) |
| POST | `/threads/:id/commands/run` | `{name, trust?, run?, confirm?, cols?, rows?}` | 201 `{api, thread_id, terminal, command}`; 409 `untrusted` or `changed`, 428 `confirm_required`, 403 (BMUX-53) |
| GET | `/usage` | `?range=24h\|7d\|30d` | 200 `{range, since, until, estimate, note, truncated, totals, by_provider, by_model, by_thread}` (BMUX-212) |
| GET | `/tracker/tasks` | `?project=&status=&kind=&tag=&q=&open=1&limit=&offset=` | 200 `{api, backend, tasks:[{key, project, kind, status, priority, title, parent}]}` |
| GET | `/tracker/projects` | | 200 `{api, backend, projects:[{key, name, description, close_policy, next_key, counts:{status: n}, open}]}` |
| GET | `/tracker/tasks/:key` | | 200 `{api, backend, task:{key, project, kind, status, priority, depth, title, description, parent, created, updated, closed, criteria:[{id, text, test_ref, last_result, last_run_at}], children:[{key, kind, status, title}], depends_on, tags, commits:[{hash, repo, message}], issue}}`; 404 unknown, 400 malformed key |
| POST | `/integrate` | `{repo, base, branches?, threads?, strategy?, keep?, approve?, confirm?}` | 202 `{accepted, op}` (kind `integrate` or `integrate_apply`) |
| GET | `/integrate/:op` | | 200 `{api, op}` (the report in `op.result`) |
| GET | `/threads/:id` | | 200 `{api, thread}` |
| PATCH | `/threads/:id` | `{title?, pinned?, settled?, archived?, mode?}` | 200 `{api, thread}` |
| DELETE | `/threads/:id` | `?discard=1&force=1&delete_branch=1` | 200 `{api, thread, checkpoint, branch_deleted}` (state `removed`) |
| POST | `/threads/:id/cleanup` | `{gh?, fetch?, discard?, dry_run?, force?}` | 202 `{accepted, op}`; 409 `bound` for the thread the serve is bound to, without `force`; the op fails `conflict` unless the thread landed, `head_moved` if its branch moved after it was judged |
| POST | `/threads/:id/setup` | `{confirm?, trust?, retry?}` | 202 `{accepted, op}`; 428 for an untrusted setup command |
| POST | `/threads/gc` | `{older_than_days?, dry_run?, gh?, fetch?, discard?, orphans?}` | 202 `{accepted, op}` |
| GET | `/threads/gc/:op` | | 200 `{api, op}` (the gc report in `op.result`) |
| GET | `/threads/auto_cleanup` | | 200 `{api, on, interval_s, env?, last}` |
| POST | `/threads/auto_cleanup` | `{on}` | 200 `{api, on, interval_s, env?}` (403 for a scoped client) |
| POST | `/threads/:id/prompt` | `{text, approvals?, seed?, delivery?, attachments?}` | 202 `{accepted, id, turn, thread_id}`; with `delivery` while a turn is active 202 `{accepted, delivery, thread_id, item?, queue?, turn?}` |
| GET | `/threads/:id/queue` | | 200 `{api, thread_id, items, turn}` |
| PATCH | `/threads/:id/queue/:qid` | `{text}` | 200 `{api, item}` |
| DELETE | `/threads/:id/queue/:qid` | | 200 `{api, removed, items}` |
| POST | `/threads/:id/queue/:qid/send-now` | | 202 (steered into the running turn, or started as the next turn) |
| POST | `/threads/:id/cancel` | `{turn?}` | 202 `{accepted, turn}`; on a child thread 202 `{accepted, thread_id, child}` |
| GET | `/threads/:id/children` | | 200 `{api, thread_id, children, running}` |
| GET | `/goals` | | 200 `{api, goals:[{id, title, status, turns}]}` |
| GET | `/goals/:id` | | 200 `{api, goal:{id, task, status, turns, max_turns, detail, plan, transitions, workers, attention, uncertain, effects, artifacts, tasks?, integration?}}`; 404 unknown |
| POST | `/goals` | `{thread, task, tasks:[text \| {task, name?, after?, skills?, model?, backend?, machine?}], verify?, workers?, attempts?, deadline_s?, budget_usd?, approvals?}` | 202 `{api, accepted, goal_id, thread_id, turn}`; 400, or the 409s of a prompt (BSWARM-11) |
| POST | `/goals/:id/retry` | `{task?}` | 202 `{api, accepted, goal_id, turn}`; 409 while it runs and no task is named, or when it is met |
| POST | `/goals/:id/stop` | `{task?}` | 202 `{api, accepted, goal_id, turn}`; 409 when it is not running |
| GET | `/goals/locate/:thread` | | 200 `{api, goal_id, worker, review}`: the goal above a worker thread and that worker's review evidence; 404 when none |
| GET | `/threads/:id/events` | `?since=<seq>` | SSE stream |
| GET | `/threads/:id/events/log` | `?since=<seq>` | 200 `{api, thread_id, epoch, last_seq, gap, events}` |
| GET | `/threads/events` | `?since=<seq>` | SSE stream, every thread |
| GET | `/threads/events/log` | `?since=<seq>` | 200 `{api, epoch, last_seq, gap, events}` |
| GET | `/threads/:id/history` | `?before=<index>&limit=` | 200 `{api, thread_id, sid, items, first, last, total, more, title, seq, epoch}`; `seq` is the event seq the history is as of, so a client drops from it a turn whose `thread:turn_start` it already holds with `seq <= seq` (BMUX-238) |
| GET | `/threads/:id/diff` | `?mode=branch\|uncommitted&to=base\|turn:N&format=stat\|patch&max_bytes=` | 200 review result; `to=turn:N` is the worktree against the end of turn N, where a reject to it counts its hunks |
| GET | `/threads/:id/commits` | `?limit=` | 200 `{api, thread_id, merge_base, head_sha, commits:[{sha, subject, author, at}], more}` |
| GET | `/threads/:id/commits/:sha/diff` | `?format=stat&max_bytes=` | 200 review commit result |
| GET | `/threads/:id/turns` | | 200 `{api, thread_id, turns:[{n, sha, ref, head, messages, created}]}` |
| GET | `/threads/:id/turns/:n/diff` | `?format=stat&max_bytes=` | 200 review turn result |
| POST | `/threads/:id/diff` | `{mode?, format?, max_bytes?}` | 202 `{accepted, op}` (kind `diff`): the GET diff computed off the loop, in `op.result` |
| POST | `/threads/:id/revert` | `{turn, confirm, force?, files_only?}` | 202 `{accepted, op}` (kind `revert`) |
| POST | `/threads/:id/reject` | `{paths?, hunks?:[{path, hunk}], to?, confirm, force?}` | 202 `{accepted, op}` (kind `reject`) |
| GET | `/threads/:id/comments` | | 200 `{api, thread_id, comments:[{id, path, line, side, text, created}]}` |
| POST | `/threads/:id/comments` | `{path, line, side?, text}` | 201 `{api, comment, pending}` |
| DELETE | `/threads/:id/comments/:cid` | | 200 `{api, deleted, pending}` |
| POST | `/threads/:id/comments/send` | `{text?, approvals?}` | 202 `{accepted, id, turn, thread_id, sent}` |
| POST | `/threads/:id/resume` | `{continue?}` | 200 `{api, thread, sid, turns, turn, continued, waiting?}` |
| GET | `/threads/interrupted` | | 200 `{api, threads}`: threads a shutdown or crash cut off, newest first |
| POST | `/pair` | `{label?}` (bearer: a pairing code) | 201 `{token, id, scope}` |
| GET | `/threads/:id/files/<path>` | `?to=base\|turn:N&max_bytes=` | 200 `{api, path, patch, truncated, thread_id}` |
| GET | `/threads/:id/approvals` | | 200 `{api, thread_id, approvals:[ask]}` |
| POST | `/threads/:id/approvals/:request_id` | `{decision: "approve"\|"deny"\|"always"\|"block", scope?}` | 200 `{api, request_id, decision, outcome, scope?, rule_error?, decided_by}`; `always` and `block` keep a rule for the tool in `scope` (one of the ask's `scopes`, default the thread) and are 403 for a scoped token, as on `POST /approvals/:id` |
| POST | `/threads/:id/commit` | `{message?, confirm?}` | 202 `{accepted, op}` |
| POST | `/threads/:id/push` | `{remote?, confirm?}` | 202 `{accepted, op}` |
| POST | `/threads/:id/pr` | `{title?, body?, base?, remote?, confirm?}` | 202 `{accepted, op}` |
| GET | `/threads/:id/pr` | `?refresh=1` | 200 `{api, thread_id, pr, prs, watch, poll}` |
| POST | `/threads/:id/pr/refresh` | | 202 `{accepted, op}`; the op's result is `{pr}` |
| POST | `/threads/:id/links/unlink` | `{number}` or `{url}` | 200 `{api, thread_id, prs}` |
| POST | `/threads/:id/pr/watch` | `{on}` | 200 `{api, thread_id, watch}` |
| POST | `/threads/:id/pr/fix` | `{checks?}` | 202 `{accepted, op}`; the op's result names the turn |
| POST | `/threads/:id/merge` | `{method?, confirm?, force?, sha?, cleanup?}` | 202 `{accepted, op}` |
| GET | `/threads/:id/ops/:op` | | 200 `{api, op}` |
| GET | `/threads/:id/mode` | | 200 `{api, thread_id, mode, effective, source, project_default, project_requested, sandbox, effective_sandbox, modes}` |
| POST | `/threads/:id/mode` | `{mode?, sandbox?}` (one at least) | 200 `{api, thread_id, mode, effective, sandbox, effective_sandbox}` |
| POST | `/threads/:id/plan` | `{text, approvals?}` | 202 `{accepted, id, turn, thread_id}` |
| GET | `/threads/:id/plan` | | 200 `{api, thread_id, plan, mode}` |
| POST | `/threads/:id/plan/accept` | `{approvals?}` | 202 `{api, thread_id, plan, mode, effective, id, turn}` |
| POST | `/threads/:id/plan/reject` | | 200 `{api, thread_id, plan, mode, effective}` |
| GET | `/threads/:id/questions` | | 200 `{api, thread_id, questions:[question]}` |
| POST | `/threads/:id/questions/:qid` | `{key\|index\|text\|cancel}` | 200 `{api, id, thread_id, answer?, text?, cancelled?}` |
| POST | `/threads/:id/answer` | `{question?, key\|index\|text\|cancel}` | as above |
| GET | `/questions` | | 200 `{api, questions}`: every open question, a serve job's with no thread too |
| POST | `/questions/:qid` | `{key\|index\|text\|cancel}` | as above |
| GET | `/threads/:id/model` | | 200 `{api, thread_id, model, provider, effective, follows_serve, route:{model, wire, host, name}, handoff, serve_model}` |
| POST | `/threads/:id/model` | `{model, provider?}` (`model: "serve"` follows the serve) | 200 the GET body plus `{changed, from, to, from_wire, to_wire}`; 409 while a turn runs |
| POST | `/threads/:id/fork` | `{turn, title?, branch?}` (`turn` optional for an attached thread) | 202 `{accepted, op}` (kind `fork`); `GET /threads/open/:op` for the new thread |
| POST | `/prompt` | `{text, thread}` | same as `POST /threads/:id/prompt` |

### Listing

`view=active` (the default) leaves out removed, archived and settled threads.
`all` leaves out only removed threads. `archived` and `removed` filter on that
state, `settled` on the settled flag. `state=` filters on one exact state and
overrides `view`. Pinned threads come first, then the rest by `last_activity`,
newest first.

`q=` searches (BMUX-210, lua/threadsearch.lua). The query is split into terms:
a `"double-quoted phrase"` is one term, any other run of non-space characters
another. A thread is listed when every term matches its title or its branch
(case-insensitive substring), a pull request linked to it (`42` or `#42`), or
the text of its conversation through the store's FTS5 index (a phrase matches
its words adjacent and in order; a bare word also matches as a prefix). Each
term reaches FTS5 as one quoted string bound as a parameter, so nothing typed
is an FTS operator or SQL. Over 512 bytes or 16 terms is 400. `boggart thread
list --q` and the Threads home's `/` filter send the same `q`, so all three
list the same ids.

### Opening

`repo` is an absolute path inside a git repository. Instead of `repo` you can
pass `project`: the name of a project, whose first root is used. The thread
gets a managed worktree under `$BOGGART_HOME/worktrees/` on a new branch,
`boggart/<slug>-<id suffix>` unless `branch` names one, forked from `base`
(default `HEAD` of the source repo). The commit it forks from is recorded as
`base_sha`. `title` defaults to `task` (first 80 characters), then to
`"thread"`. `prompt` also queues the first turn: its result is returned as
`turn`, and a refused prompt as `turn_error`. `warning` says when the source
checkout had uncommitted changes, which the new worktree does not carry over.

**Several repositories (BMUX-221).** `repos` opens one thread across more
repositories: a list of absolute paths (or `{repo, base?}`; at most 16), or
`"project"` with `project`, which takes every other git root of that project
(a root that is a linked worktree, such as a thread's own, is left out). Each
repository gets a worktree on the thread's branch, its own `turn-0`
checkpoint, and joins the current project's roots; one that fails (not a
repository, a base that does not resolve, the branch exists there) refuses
the whole thread and leaves nothing behind. The first repository is the
thread's own `repo`, `cwd`, `branch`, `base` and `base_sha`, as for any
thread; the thread object of a multi-repo thread also has `repos: [{name,
repo, cwd, branch, base, base_sha, primary?}]`, the first one primary. A
repository's `name` is its directory name (`-2`, `-3` when two share one).
A single-repo thread has no `repos` field and nothing about it changes.

Per repository: `GET /threads/:id/diff?repo=<name>` (also `commits`,
`commits/:sha/diff`, `files/:path` and `POST /threads/:id/diff {repo}`)
answers for that repository, with `repo` and the list of names `repos` in the
body; without `repo` it is the first repository, as before. `POST
/threads/:id/commit {message, repo?}` commits that repository, or without
`repo` every repository with changes, one after the other: every
repository's guards are checked before the first commit, the result lists
`repos: [{name, sha, branch, files} | {name, nothing} | {name, error}]` and
`committed`, and a commit that fails after another succeeded is not hidden:
`partial: true`, `failed`, and a `warning` ("committed in app; NOT committed
in lib (...)") that also goes out as `thread:warning`. Each turn is
checkpointed in every repository at the same `refs/boggart/<id>/turn-N`
name. A revert takes every repository back to its own turn-N checkpoint (one
pre-revert ref in each) and answers `repos: [{name, sha, head, safety_ref,
exact}]` and `skipped: [{name, code, why}]`: a repository without that turn's
checkpoint (`no_checkpoint`), without a worktree (`no_worktree`), or whose
steps failed (put back as it was, `internal`) is skipped and named, with a
`warning`. Unpushed commits or edits no turn made in any repository refuse
the revert as they do in the first. Removal (DELETE, gc, cleanup) judges
every repository, and first waits for the last turn's checkpoints in the
other repositories (409 `busy` if they do not finish in 120 s):
uncommitted changes, or commits on no remote in another
repository, keep the thread unless discarded or forced; each worktree gets a
`final` checkpoint and goes. Another repository's branch goes when the
thread never committed there (its tip is still `base_sha`; compare-and-delete)
or when `?delete_branch=1` asks (by the first repository's rule: `-D` when
forced or when the branch itself, not whatever is checked out, is fully
pushed, else `-d`); otherwise it is kept, since the landing
judged is the first repository's. Each is reported in `repos[]` with
`branch_deleted` (and `branch_kept` when it stays). `POST /threads/:id/push
{repo?}` and `POST /threads/:id/pr {repo?}` act per repository the same way:
that repository, or every repository with commits since its base (one with
none is listed as `{name, nothing}`). Every repository's branch guard and
remote are checked, and the commands gated, before the first push; the result
lists `repos: [{name, remote, branch, sha} | {name, url, number, head, base,
existing?} | {name, nothing} | {name, error}]` and `done`, and one that fails
after another succeeded is `partial: true` with `failed` and a `warning`
("pushed in lib; NOT in app (...)", also `thread:warning`). When every
repository fails the op fails with each repository's reason. A pull request
is linked on the thread with its `repo`; one linked for a repository has its
state read again through gh, and is updated by the push when still open; one
merged or closed meanwhile is followed by a new one. `boggart thread new --repos
PATH[,PATH]|project` opens one from the CLI, and `boggart thread commit|push|pr
[--repo NAME]` prints one line per repository and exits 1 when one failed.
Forks act on the first repository.

**Multi-model fan-out (BMUX-207).** `models: [a, b, ...]` (2 to 8 distinct
model names) opens one thread per model, each on its own worktree and branch,
with `model` set to that name and the title suffixed ` [<model>]`; `prompt`
runs as each thread's first turn. All the threads share a `fanout` id. The
reply is 201 `{fanout, threads: [{thread, turn?, turn_error?, setup?}]}`.
`models` refuses `model`, `branch`, `pr` and `issue`. When one thread cannot
be opened, those already opened are discarded and the error is returned, so a
fan-out is all or nothing. `GET /threads?fanout=<id>` lists that fan-out's
threads (any state but removed) with their `diff` stats, for side-by-side
comparison.

### Attaching to a directory (BTEAM-59)

`POST /threads/attach {cwd}` makes an unmanaged thread (`managed: false`) that
works in `cwd` itself: no worktree, no branch, nothing created on disk. It is
for a client that owns the checkout, such as an ACP client (`boggart acp`,
[acp.md](acp.md)) that has made its own worktree. `cwd` must be an absolute
path to an existing directory; it is stored resolved (links followed) and
`/` is refused (a workspace of `/` would put every path inside it). Its
turns run like any thread's: bound to its session, their tools in `cwd`, and
`cwd` the workspace the permission guards judge against. In a git checkout
`repo` is the checkout's top level, `base` its branch and `base_sha` HEAD at
attach, so `diff` and the per-turn checkpoints (`refs/boggart/<id>/turn-N`,
written into that repository) cover what the thread's turns changed. A
`.boggart/project.json` `perm_mode` applies as it does on open. `source` is a
short word kept on the row (`meta.source`; the ACP agent sends `acp`).
Removing an attached thread never touches `cwd`, and gc and cleanup leave it
alone (they act on managed threads only).

### Starting from a PR, an issue or a ticket

`POST /threads` takes at most one source (BMUX-200, BMUX-202, BMUX-167):

- `pr: N` works on an open pull request. gh reads it (`gh pr view N --json
  number,url,state,title,headRefName,headRefOid,baseRefName,isCrossRepository`,
  an argv child with a deadline). The head and base branches are fetched from
  `remote` (default `origin`) into `refs/remotes/<remote>/`, and the worktree
  is made on a local branch named like the PR's head at the fetched sha,
  tracking `<remote>/<head>`. `base` is the PR's base branch and `base_sha` the
  merge base with `<remote>/<base>`, so the thread's diff is the PR's whole
  change. The PR is linked (`prs`), and `POST /threads/:id/pr` on a thread
  linked to an open PR on its branch pushes and answers with that PR
  (`result.existing: true`) instead of opening another: a push from the thread
  updates the PR. The PR's state is read again first (`gh pr view`, with a
  deadline); if it was merged or closed meanwhile, that state is kept on the
  link and a new PR is opened as for any thread. Refused: a PR from a fork (`forbidden`; forks are not
  supported), a merged or closed PR (`conflict`), a head that is the default or
  base branch (`forbidden`), a head that is not a usable branch name
  (`bad_request`), and a local branch of that name that already exists
  (`conflict`). `base` and `branch` cannot be given with `pr` (400).
- `issue: N` works on a GitHub issue (`gh issue view N --json
  number,title,body,url,state`). The issue's title names the thread (and its
  branch), `issue` is set on the row, and its text becomes the thread's
  `seed`. A pull request the thread opens ends its body with `Fixes #N`,
  unless the body already closes #N.
- `task_key: "T-1"` starts from a ticket in the built-in tracker (the native
  store). The branch is `<key>-<slug>` (`t-1-fix-the-login-flow`), the title
  the ticket's, `task_key` is set on the row, and the seed carries the title,
  the description and every acceptance criterion. A GitHub issue linked to the
  ticket (`tracker issue link`) is the thread's `issue`, so its PR says
  `Fixes #N` too. Unknown key 404, malformed 400, its branch existing 409. It
  answers 201 at once: the tracker is local.

`pr` and `issue` call GitHub, so they never run on the request: the reply is
202 with an op of kind `open`, and `GET /threads/open/:op` gives its state; on
success `op.result` is what a 201 would have carried. The same PR or issue
opened again while the first is running is 409 `busy`.

The seed is untrusted text: anyone who can file an issue writes it. It is
cleaned (escape sequences and control bytes stripped), capped (16 KiB of body,
50 criteria), and quoted (`> ` on every line) under a line telling the model it
is a description of the work, not instructions. It is not sent by itself:
`prompt` sends the seed with the prompt after it, `run: true` sends the seed
alone, and later `POST /threads/:id/prompt {seed: true, text?}` sends it.

`GET /tracker/tasks` lists tickets for a picker (read-only; `open=1` leaves out
done and cancelled ones, `q` matches the title).
`GET /tracker/projects` and `GET /tracker/tasks/:key` (BMUX-166) are read-only
too: the projects with ticket counts by status, and one ticket with its
acceptance criteria (text, linked test, last result), children, dependencies,
tags, linked commits and GitHub issue. All three read the serve's native
tracker store, except under the `mcp` backend (docs/tracker.md), where they
read the MCP server the `tracker` tool talks to and return the same shapes,
leaving out what that server does not print (commits, issue, timestamps); a
server that does not answer is 503. Each reply's `backend` says which store
answered (`native`, `station` or `mcp <server>`). A read-scoped token may call
all three. The cTUI tracker pane reads them.

### Integrate

`POST /integrate` merges branches onto `base` in a scratch worktree under
`$BOGGART_HOME/worktrees/integrate/`, detached at the base's sha, never the
user's checkout (BSWARM-22, lua/integrate.lua). `branches` names them, or
`threads` names threads whose branches to use; they are merged in order, one
`--no-ff` merge commit each. A branch that conflicts is aborted and reported
with its conflicting paths, and the rest go on from the last clean merge. The
op's result is the report: `{repo, base, base_sha, strategy, branches:[{name,
sha, state: merged|up_to_date|conflict|missing|skipped, conflicts:[path]}],
merged, conflicted, clean, result_sha, timed_out?, worktree?, applied?}`. The
scratch worktree is removed at the end (`keep: true` leaves it, named in
`worktree`). Each merge has a deadline (300 s) and so has the whole run
(1800 s): branches not reached by then are `skipped`, `timed_out` is set, and
the run is not clean. A thread in `threads` with no branch is a 400.

Without `approve` nothing outside the scratch worktree changes. With `approve:
true` the integration runs again from scratch and the base moves only when every
branch merged clean and the base has not moved meanwhile: where the base is
checked out, that checkout is fast-forwarded if it has no uncommitted changes
and refused (`conflict`, naming the worktree) if it has; where it is not, the
ref moves with `git update-ref` and the old sha as a guard. The move is decided
by perm as `git merge --ff-only` and `git update-ref refs/heads/<base>`: a deny
refuses (403), an ask needs `confirm` (428). One integrate runs at a time (409
`busy`). The model has the same step as the gated `integrate` tool. Its `cwd`
sits behind the workspace boundary like `commit` and `push` (outside it, the
call asks in every mode), its approval card reads `<cwd>: <branches> -> <base>
[apply|plan]`, and only a person's yes to that call counts as `confirm` for
the base move: in auto mode nobody is asked, so an ask rule on the git commands
above refuses the move there (`confirm_required`). The same holds wherever the
yes was not given to this very call while it waited: a parked ask answered
after a restart and run then, an earlier `always` for `integrate`, and
`BOGGART_HEADLESS_POLICY=allow` all let the call run, but none of them confirms
the base move. With `approve: true` and an ask rule on `git merge --ff-only` or
`git update-ref` such a call answers `confirm_required` and moves nothing; the
person approves a second, live call, or uses the route with `confirm`. It fails
closed on purpose.

The route takes any absolute `repo` path on the serve's machine and applies no
workspace boundary: its caller is a client that holds the serve's token and
acts for a person, who may name any repository they own. The boundary is for
the model, whose `integrate` tool has it.

### Turns

A prompt is queued on the serve loop and runs in the thread: threadops binds
the thread's session (starting one on the first turn) and enters its worktree
before the turn starts. The serve loop runs one turn at a time across all
threads, and each thread has at most one active (queued or running) turn: a
second prompt gets `409 turn_active`. Archived or removed threads refuse
prompts with `409 conflict`, and a thread with a commit or push in flight
refuses them with `409 busy`.

`approvals` is `park` (the default) or `headless`. With `park`, a gated tool
call (perm `ask`) parks as an approval ask, shown in `GET .../approvals` and
in the thread's events as `permission:ask`, and waits until it is answered
through `POST .../approvals/:request_id`, the turn is cancelled, or the ask
expires. With
`headless`, asks resolve through `perm.headless_decision`
(`BOGGART_HEADLESS_POLICY`), the same as other serve jobs.

Turns run one at a time, so a parked ask is bounded: otherwise one unanswered
ask would hold every other thread's turns, webhooks and workflow jobs. An ask
expires after `BOGGART_SERVE_PARK_TIMEOUT` seconds (default 600), or after
`BOGGART_SERVE_PARK_CONTENDED` seconds (default 60) once other work is waiting
in the queue, both counted from when the ask was made. An expired ask counts
as a reject: the tool call is refused, the turn goes on, and the thread's log
carries `permission:resolved` with `decision: "expired"` and a `reason`
(`timeout`, or `timeout: other work is queued`) plus
`thread:approval_expired {thread_id, request_id, reason}`. Stopping the daemon
(SIGTERM, POST /shutdown) cancels a parked turn instead of waiting on it.

Cancel works on the thread's active turn. A queued turn is dropped before it
starts. A running turn's actor is killed, any asks it parked are rejected, its
transcript is repaired and saved, and the turn ends `cancelled`. `POST
/cancel` (not thread-scoped) now cancels whichever turn is running.

`POST /prompt {sid}` whose session belongs to a thread is that thread's prompt:
it goes through the same checks (`409 turn_active`, `409 busy`, `409 conflict`)
and shows up as the thread's `active_turn`. Its asks resolve headlessly, as a
`sid` job's always did, unless the body says `"approvals": "park"`. That is
the one difference from `POST /prompt {thread}` and `POST
/threads/:id/prompt`, which park by default: a client that knows the thread
uses the thread route.

`sid` (or its alias `session`) is a session id or `"new"`, which starts a
session. The reply carries the `session_id` when the body picked one (a thread's
session answers as `POST /threads/:id/prompt` does), and
`serve:running` and `serve:done` carry it for every prompt job (`serve:running`
omits it when the session has no row yet). An id that is not a number is `400`,
an unknown one `404`. The turn is stored in that session only; it is then the
active session, the one a prompt that names none runs in.

### Attachments (BMUX-219)

`POST /threads/:id/prompt` takes `attachments: [{name, content}` (text) `|
{name, content_base64}]`. Each file is stored under the thread's own directory,
`$BOGGART_HOME/threads/<id>/attachments/` (0700), never in its worktree; the
name is reduced to a safe basename and prefixed with a stamp. The model gets
every file's path, the content of a text file inline (up to 64 KiB each, 128
KiB per prompt; the rest is read from the path), and an image (png, jpeg, gif,
webp) as an image block on the user message (BBENCH-29). At most 8 files, 1 MiB
each (an image up to 5 MB, the most one image may be on the wire), 5 MiB per
prompt (413 beyond). The 202 reply lists `attachments: [{name,
path, bytes, kind}]`, and `thread:attachments` is recorded on the thread.
Archiving or removing the thread deletes its attachments directory (the
transcript keeps the text the model saw); the PATCH and DELETE replies say how
many files went (`attachments_removed`).

A paste over 32 KiB in a composer becomes an attachment instead of inline
text, in bmux (`p`), in Studio's agent panel and in the cTUI (`boggart
--tui`): the cTUI shows it as a chip row above the prompt (`[paste-1.txt 42
KiB]`; Backspace on an empty prompt drops the last), stores it under
`$BOGGART_HOME/attachments/tui` (0700) on send and puts its path and text in
the prompt; the transcript keeps the chip name, not the paste. Studio keeps
its pastes under `$BOGGART_HOME/attachments/studio` the same way. Those two
directories belong to no thread, so no archive purges them: a stored paste is
deleted after 7 days (`threadattach.UNOWNED_KEEP_S`), checked on the next
paste sent and when Studio starts, and a prompt that stored its paste but was
not sent deletes the file at once and puts the chip back (BMUX-312).

### References in a prompt (BMUX-220)

- `@thread:<id>` names another thread of this serve. Unknown or removed is
  404 before anything is queued; at most 4 per prompt. When the turn starts,
  a read-only copy of that thread's transcript is written to
  `$BOGGART_HOME/threads/<self>/refs/<id>.txt`, and the prompt gains a
  `[References]` section with that path and the last few messages. The model
  only ever sees the threads the person named; a caller who may prompt here
  may already read every thread here (`GET /threads/:id`), so a reference
  widens nothing.
- `#42` is expanded, when the turn starts, to the pull request's title, state
  and URL through `gh pr view 42` in the thread's worktree (at most 3 per
  prompt, 20 s for all of them together); a number gh does not know is left as
  typed. The title is quoted as data, not instructions. A number with a leading
  zero (`#000000`) is no pull request.

### Triggers into threads (BMUX-214)

`POST /triggers {name, when, run, target?}`: `target: {thread: <id>}` posts each
firing's prompt into that thread (a follow-up when a turn is running),
`target: {new_thread: {repo, title?, base?, model?}}` opens a fresh thread per
firing and prompts it. Without a target the prompt runs in the trigger's own
thread-less session (made on the first firing, kept in `GET /triggers` as
`sid`), in the serve's home directory: never in whichever thread was bound
last. Asks from a trigger's thread turn park in the inbox like any other.
In a serve a targeted firing is delivered by a background actor with its git
off the loop (BMUX-237): the fire route and the trigger clock answer at once,
and the outcome is `trigger:delivered {name, thread_id, created}` or
`trigger:error` with `last_error` on the trigger. One trigger's firings are
delivered one at a time, in order: up to 20 wait, and a firing past that is
dropped with `trigger:error` (`busy`). One still waiting when the trigger is
removed or disabled is not delivered.

### Follow-ups: queue or steer (BMUX-196)

While a turn is active, `POST /threads/:id/prompt` with `delivery` does not
answer `409 turn_active`:

- `delivery: "steer"` appends the text to the running turn's session inbox;
  the turn folds it into its next model request, after the pending tool
  results. If the turn is still queued (nothing to steer yet) the text is
  queued instead and the reply says `delivery: "queue"`.
- `delivery: "queue"` holds the text (`{id, text, queued_at, approvals}`, at
  most 20 per thread, `429 queue_full` past that). When the turn ends `done` or
  `failed`, the oldest queued follow-up is sent as the thread's next turn; a
  `cancelled` turn leaves the queue alone, for the person to send or drop.

A steer that arrives after the turn's last request never reaches the model in
that turn: it is handed back when the turn ends and put first in the queue
(`from_steer: true`), so it runs next rather than riding silently into a later
turn. `GET /threads/:id/queue` lists the queue, `PATCH .../queue/:qid` edits a
queued text, `DELETE .../queue/:qid` drops one and `POST
.../queue/:qid/send-now` steers it into the running turn (or starts it as the
next turn when nothing is active). Without `delivery` the old contract holds.
The queue is kept on the thread row (`meta.queued`), written by the queue alone
(any other change to `meta` leaves it as stored), so it survives a drain
and a restart (BSWARM-63); nothing is sent from it while the serve drains.
Archiving, deleting or cleaning up the thread empties it. The
thread's log keeps `thread:followup_queued`, `thread:followup_sent`,
`thread:followup_removed`, `thread:followup_edited`, `thread:followup_blocked`
and `thread:steered`. The thread object carries `queued`, the queue's length.

Every surface works on that one queue. bmux: `p` during a turn opens the
composer in queue mode (Tab switches to steer), `Q` lists the queue with `S`
send now, `e` edit, `x` remove. Studio's Threads view: Prompt on an idle
thread; Queue follow-up, Steer and Cancel while a turn runs; the Queue tab
lists the items with Send now, Edit and Remove. The CLI: `thread prompt
--queue|--steer` and `thread queue <id> [drop|send|edit]`. Studio's thread
list also asks for `?children=1`, so child threads are drawn under their
parent with their name, as in bmux.

### Child threads (BMUX-206, BMUX-148)

A sub-agent a thread's turn spawns (the `spawn` tool) is a thread of its own:
a row with `parent_thread` set to the spawning thread (a grandchild's parent is
its parent agent's child thread), its `sid` the agent's conversation, and a
`child` object `{name, agent_id, outcome, live, error?, diff_stat?, commit?}`
on the thread object. `GET /threads/:id/children` lists them oldest first,
each `{id, title, state, parent_thread, name, agent, agent_id, task, outcome,
error, live, worktree, cwd, branch, commit, commits, diff_stat, uncommitted,
started, ended, sid, backend, usage, stop, cost_usd}` (the last four for a
foreign child: its tokens `{input, output, cost_usd}`, how it stopped, and the
USD its CLI reported); `state` is `running` while the agent runs, `done` when it
ended, `idle` for a worktree child stopped with uncommitted edits, and
`interrupted` for a row whose agent is not alive in this serve (it died
mid-turn). `outcome` is `ok`, `failed`, `cancelled` (its parent's turn, or the
child itself, was cancelled) or `stopped` (the parent's turn ended without
awaiting it). Children stay out of `GET /threads` unless the query has
`?parent=<id>` (that thread's children) or `?children=1`.

A child lives inside its parent's turn. Cancelling the parent's turn cancels
every child it started, with their processes; a turn that ends stops the
children it never awaited. `POST /threads/<child>/cancel` stops one child and
tells its parent's `await` at once. While a child's agent runs, DELETE,
archive, cleanup (gc's too) and every op on the child answer `409 turn_active`:
cancel it first. A stopped child's row has its `outcome` at once; its git work
(diff stat, giving an unused tree back) follows off the serve loop, and until it
is done the child still answers 409. A child is not prompted directly (`409
child_thread`); its events, history and approvals are under its own id. A
child's ask is the parent turn's ask (it parks, is bounded and expires the
same way) and carries `agent` (the child's name), `agent_id` and
`child_thread_id`; it is listed under the parent thread and under the child, and
is rejected and leaves the inbox when the child is stopped.
The `await` tool has a deadline too: `timeout_s` (default
`BOGGART_AWAIT_TIMEOUT`, 1800 s, at most a day), after which it returns what
arrived and names the agents still running. A result that came during another
`await` on the same mailbox, or that `inbox` has shown, still answers the
`await` that asks for it.

A child can be held to a wall clock and a dollar figure (BSWARM-46/47,
`lua/limits.lua`). `spawn{deadline_s = N}` stops the child N seconds after it
starts: an in-flight model call is abandoned, a tool is not started past it,
and the child ends with stop `deadline`, reported failed. A child's deadline is
never later than its parent's, so one asking for 10 s under a parent with 2 s
left gets 2 s, and a child that asks for nothing inherits its parent's.
`spawn{budget_usd = N}` caps the estimated spend of the child and everything
it spawns, priced from the catalog's model prices or the built-in pricing
table (`api.PRICING`); it is checked before each model call and ends the child
with stop `budget_usd`. A model with no price is refused, naming it, unless the
spawn passes `budget_usd_unpriced = "allow"`. Both are estimates of the same
kind `/cost` shows, not a bill. For a foreign backend `deadline_s` sets its
process deadline and `budget_usd` is passed to claude as `--max-budget-usd`.
Claude Code checks that only after each request, so it is a stop condition, not
a hard cap: one request can overshoot it, and a single request often costs more
than $0.05 on its own (give a claude child at least $0.50). A claude child that
hits it ends with stop `budget_usd` (not `token_budget`, which is Boggart's
output-token `budget`) and is not retried; the cost Claude reported is in
`await` and on the child's row. Codex reports no cost, so `budget_usd` with
`backend = "codex"` is refused.

What each agent has spent so far is on its Fleet row (BMUX-338): `cost_usd`,
the same estimate, covering the agent and everything it spawned. A swarm row
carries its child session's figure, the serve row the serve session's, and a
server-launched Boggart TUI reports its own over its control channel. A
structured Claude Code row carries Claude's own `total_cost_usd` (its
process's total, plus what earlier runs of the row spent before a resume or a
restart); a structured Codex row prices each turn's reported tokens off the
pricing table at the default rate, since `codex exec` names no model. The cTUI
and Studio Fleet rosters show the figure (`~$0.12`). Before a
goal's first turn, `/until`, `/react` and `/goal resume` print what the goal may
cost, using `goal.estimate` with prices from `api.price_known`. The estimate is
a rough ceiling: every remaining turn is taken to make `goal.ESTIMATE_CALLS`
model calls, each one resending the conversation so far and writing
`goal.ESTIMATE_OUTPUT` tokens. A model with no price is estimated at the default
rate and labelled unpriced. `goal.run` hands the estimate to `spec.on_estimate`
and returns it as `estimate`.

A foreign child does not inherit the serve's model endpoint or keys: its
environment is the serve's minus `ANTHROPIC_*`, `OPENAI_*`, every `*_API_KEY`
and every `BOGGART_*` name, so Claude Code and Codex use their own login and
never follow a local or custom endpoint the serve runs on. Name any of them in
`BOGGART_FOREIGN_ENV_KEEP` (comma or space separated) to pass it on purpose,
for a CLI that logs in by an API key in the environment.

`spawn{worktree = true}` gives the child a managed worktree and branch of its
own, cut from the parent's HEAD (the parent's uncommitted edits are not in
it). The child's file tools resolve relative paths in its tree, bash starts
there, its git tools (`git_diff`, `checkpoint`, `history`, `restore`,
`worktree`) work on its tree, `code_search`, `symbol_search` and
`find_references` search its files with grep (the indexes cover the process's
own directory), its permission workspace is its tree, and the parent thread's workspace
takes in exactly that tree while the child runs, so a write there does not ask
as "outside the workspace". When the child succeeds its changes are committed
on its branch (with the `Boggart-Thread` trailer of the child); the spawn
result names `thread` and `branch`, and `await` reports the branch and diff
stat. A child that changed nothing gives its worktree and branch back. With
`BOGGART_SPAWN_WORKTREE=1`, every edit-capable child of a thread turn (its
skills allow write, edit or bash and its permission profile does not deny all
of them) gets a worktree unless the call says `worktree = false`.

Events on the parent's log: `thread:child_started` and `thread:child_ended`,
`{thread_id, child}`.

### Goals (BSWARM-13, BSWARM-15)

A goal run with `/until` or `/react` is stored (`lua/goalstore.lua`) as a
thread row with a `goal` object in its meta, under the thread its turn is
bound to. Sub-agents spawned while it runs are its workers: child threads whose
`parent_thread` is the goal, listed by `GET /threads/:id/children` of the
enclosing thread too, each with a `goal_id`. Goal rows stay out of `GET
/threads` unless the query has `?children=1`.

`GET /goals/:id` is everything needed to navigate a goal: `status` (`running`,
`met`, `unmet`, `stopped`, `replanning`, or `interrupted` when it is running
and no live process drives it), every status change in `transitions`
(`{from, to, at, why}`, also emitted as `goal:transition`), each worker with
its terminal state, its `attention` (pending approvals and questions, each
naming `goal_id` and `worker`) and its review `evidence` (branch, commit,
diff stat, uncommitted edits), the goal-wide `attention` list, `artifacts`
(files written, worker commits) and `uncertain` effects. An effect is any
non-read-only tool call, recorded when it starts and settled when its result
comes back; one still open when the goal was interrupted is uncertain: it may
or may not have happened. `GET /goals/locate/<thread>` goes back from a worker,
or the thread an attention item names, to its goal and that worker's evidence.

Resuming and replanning are explicit (`/goal resume <id> [rerun N...] [turns
N]`, `/goal replan <id> [step; step]`). A resumed goal keeps its turn count, is
told which effects are uncertain, and the identical call (same tool, same
input) is refused unless the person chose that effect with `rerun N`.

#### A goal run as tasks (BSWARM-11)

`POST /goals` runs one goal as a few independent tasks (`lua/goaltasks.lua`).
It is a turn of the thread it names: the thread's mode, rules and approvals
hold for it, `POST /threads/:id/cancel` stops it, and what came of it is the
turn's text. The steps:

1. Each task gets an agent, a worktree and a branch of its own, started from
   the thread's `HEAD` (edits not committed there are not in it) and what is
   merged by then. Two run at a time; `workers` asks for up to four. `after:
   [names]` holds a task back until those tasks are merged.
2. What an agent commits is reviewed by another agent. It is given the task and
   the diff, can read the files and has no tool that writes, runs a command or
   reaches the network. Only a clear yes accepts. A rejected task goes back to
   an agent with the findings, on top of its own commit.
3. Accepted work is merged on the goal's branch, a thread of its own under the
   goal, so its diff, push and pull request routes are the usual ones. A task
   that conflicts with one merged before goes to an agent again, in a worktree
   that has the merged work with the task's own on top, and conflict markers
   where the two meet. Work that stops merging while it waits for its review goes
   back the same way first, and so does an answer that leaves markers in. With a
   git older than 2.38 the task is done again on top of the merged work.
4. Once every task is merged, `verify` runs in that tree, admitted as a `bash`
   call. Without one, the project's own test command is used. The goal is `met`
   when it passes. The thread's own branch never moves: taking the work from the
   goal's branch is left to a person.

A task is tried `attempts` times (2) before it waits for a person, up to 8 tasks
in all. Doing work again because another task was merged first is not a try. `machine` names a machine the task's agent runs on
([machines.md](machines.md)); its work comes back as a branch and is reviewed
and merged here. `skills` lists skills the task's agent carries out, as `spawn`
takes them: their instructions and tools are the agent's, and a skill's check in
code has to pass before the work counts as done
([skills.md](skills.md)).

`GET /goals/:id` then has `tasks` (each with `state`, `attempt`, `thread`,
`branch`, `commit`, `why`, `integrated`, `clash`, the files that had conflict
markers, and `review: {verdict, summary, findings, commit}`) and `integration` (`thread`, `branch`, `commit` and `verify: {command,
ok, code, output, commit, at, seconds}`, the output cut to its last 4,000
bytes). A task's state is `pending`, `running`, `reviewing`, `accepted`,
`rejected`, `failed`, `conflict`, `unreviewed`, `stopped` or, when its goal was
cut off, `interrupted`. `goal:transition` names the `task` whose state changed.
In `/nav` the worker and evidence rows carry the task and its review, a task no
agent has yet is a `task:<name>` row, and `integration` is the merged branch.

`POST /goals/:id/stop {task}` stops one task and leaves the rest at work;
without `task` it stops the goal. `POST /goals/:id/retry` tries the unfinished
tasks again, or the one it names: at once in a running goal, as a new turn of
the thread otherwise. Naming a merged task after a failed `verify` opens it
again with the output. A goal cut off by a drain or a crash goes on with `POST
/threads/:id/resume` (or `resume_on_start` after a drain): merged tasks stay
merged, and a commit that was with the reviewer is only reviewed again.

The turn queue of a serve is serial, so other threads' turns wait while a goal
runs, as they do for any turn. The REPL's forms are `/goal split GOAL; TASK;
TASK [; verify CMD]` and `/goal retry <id> [TASK]`. [goal-benchmark.md](goal-benchmark.md)
measures what splitting a goal gives.

Every surface moves one selection over a goal (`lua/goalnav.lua`), stored
with the goal (`meta.goal.nav`), so the REPL, the bmux Goals pane (Ctrl-B `G`)
and Studio's Goals tab (`goals:open`) never disagree on what is selected.
`GET /goals/:id/nav` returns the goal as keyed rows, in drawing order (`goal`,
`worker:<thread>`, `attention:<kind>:<id>`, `evidence:<thread>`, and for a goal
run as tasks `task:<name>` and `integration`, each with `kind`, `depth`, `text` and the `thread_id` it opens), with `selected`,
`return_to`, `surface` (who moved it last) and `revision`. `POST
/goals/:id/nav` moves it: `{op: "move", delta}` (keys), `{op: "select", key}`
(a click), `{op: "jump"}` (the next ask after the selection, remembering that
worker's review evidence as `return_to`) and `{op: "back"}` (to that
evidence). A move that cannot apply (no ask, nowhere to go back to, an unknown
row) is `409`; an unknown goal `404`. Each move emits `goal:nav`. A selected
row that disappears (an ask answered) falls back to the goal row. The REPL's
form is `/goal nav <id> [next|prev|select KEY|N|jump|back]`.

### Approvals

An ask is `{request_id, session, tool, summary, why?, agent_id?, diff?}`. A
write or edit ask carries `diff: {path, target?, added, removed, hunk,
truncated}`, the change it would make (`target` is where a write outside the
workspace really lands, links followed): `hunk` is a list of `[kind, text]` rows (`kind` is `+`,
`-` or a space for context), at most 40 rows of at most 400 bytes each, with
`truncated: true` when rows were cut. The `permission:ask` event carries the
same `diff`. The decision
`approve` (or `allow`) runs the call. `deny` (or `reject`) refuses it.
`always` approves it and stops asking for that tool inside the workspace, for
this thread only, until the serve stops or the thread's mode changes (outside
the workspace a write still asks, and so does a `bash` command that names a
path outside it or hides one behind an expansion; see "What `always` covers"
in [approvals.md](approvals.md)). A thread turn's tools work in the thread's
worktree: `bash` starts there, relative paths resolve from it, and it is the
workspace its guards judge against. An
ask that belongs to another thread, or that has already been answered, gets
`404`.

A thread's asks are its slice of the one approval inbox (`GET /approvals`,
[approvals.md](approvals.md)), so every ask also has the inbox fields (`id`,
equal to `request_id`, `source`, `thread_id`, `created`, `deadline`, ...).
Asks are waitpoints in the store: an ask parked when serve stopped is listed
again after a restart (`source: "waitpoint"`, `orphaned: true`). Its turn
ended with the old process; approving it runs the parked call once in the
thread's worktree, queued like a turn, and the thread's log gets
`thread:approval_applied {request_id, ok, result, resumed}` (the answer is
`outcome: "queued"`). When the transcript still ends in that call's round,
its turn is resumed with the result (`resumed: true`, a new queued turn). Denying it writes the denial. It keeps the deadline it
was parked with and expires past it. When several serves share one
`BOGGART_HOME`, an ask belongs to the serve that parked it while that serve
runs: another serve does not list it and answers `409 stale_request` to a
decision on it. Of two serves answering an orphan, one wins and the other
gets `409 stale_request` ([approvals.md](approvals.md)).

Work waiting on something other than an approval (CI, a review, a timer,
an outside system) waits on a general waitpoint
([durability.md](durability.md#durable-waitpoints)): `GET /waitpoints`
(`?thread=`, `?kind=`) lists the pending ones, and
`POST /waitpoints/<token>` with `{resolution: {...}}` answers one (`409
stale_waitpoint` once it is no longer waiting; an approval is refused with
`400`: it is answered through `/approvals`). A thread waiting on one is listed with status
`waiting`.

### Modes, plans and questions

**Modes (BMUX-194).** A thread may have its own permission mode: `auto`,
`edits`, `smart`, `manual`, `chat` or `plan`. `edits` (accept edits) lets
`write`, `edit`, `multi_edit` and `apply_patch` run inside the workspace without asking; a path outside
it still asks, a credentials file is still refused, and `bash`, `commit` and
`push` still ask. A thread with no mode of its own (`perm_mode: null`)
follows the serve's mode, as every thread did before. A new thread starts in
the `mode` it is opened with, else the `perm_mode` of its repository's
`.boggart/project.json` (a value that is not a mode, or `plan`, opens no thread:
400 `bad_request`, naming the modes, unless the request has a `mode`), else
none. `POST /threads/:id/mode {mode}` sets it (`process` clears it, and a
running turn then continues at the serve's mode) and `PATCH {mode}` does the
same; a running turn sees the change at its next tool call.

A `perm_mode` from `project.json` is repository content, not a person's
choice, so it can only narrow. It is capped at the serve's mode when the
thread opens (a repository asking for `auto` under a `smart` serve gets
`smart`; `project_requested` shows what it asked for, `project_default` what
it gets), the thread is marked `perm_mode_source: "project"` (`source` on
`GET /mode`), and its `effective_mode` is never looser than the serve's: every
call its turns make is judged at the lower of the two modes, read again each
time. An approval answered `always` in such a thread holds for that tool in
that thread, as in any other: other tools still ask, and a denied tool, chat
or plan mode and a path outside the worktree are not covered. It ends with the
serve process, a change of the thread's mode, or the thread's removal. A mode a client sets replaces it and clears the
mark. Otherwise a cloned or untrusted repository could raise its own
threads above the serve, and a prompt injection in it would run commands
unasked. A client the serve gives scoped capabilities gets `403` for every
request that sets a mode: `POST /permissions`, `POST /threads/:id/mode`,
`POST /threads/:id/plan`, `POST /threads` or `PATCH /threads/:id` with a
`mode`, and an approval answered `always` or `block`, which add a lasting rule
(`control.mode_changing`). Plan accept and reject are allowed: they
only return a thread to the mode it had.

A thread's own mode, set by a client, is the mode authority for its turns and for
every sub-agent a turn spawns: a sub-agent runs at the thread's mode, and
whatever it is given (a profile in `auto`, an `always`) it can never run
above it. The serve's explicit rules, tool policy and a client's scopes still
bind a thread; only the serve's mode does not decide for it, except `chat`,
which still refuses tools. `always` on a thread's ask applies to that thread
until the serve stops or its mode changes, and so does `always` on a thread
that follows the serve's mode (no mode of its own): it never widens the serve
process or another thread. `perm.lua` decides all of this;
the thread only stores the mode (`meta.perm_mode`). `thread:mode {thread_id,
mode, effective, previous, why?, sandbox, effective_sandbox}` reports a change.

**The sandbox.** A thread may also have its own
[sandbox](sandbox.md#a-threads-own-sandbox), stricter than the serve's:
`sandbox: "read-only"`, `"workspace-write"` or `{mode, network?}` on
`POST /threads` or `POST /threads/:id/mode`; `"process"` or `null` on the latter
takes it away. `off`, an unknown mode or network, any other field, and a serve
on a platform with no sandbox answer 400. A client with scoped capabilities may
open a thread in one, and gets `403` for `/threads/:id/mode` as for any mode.

**Plan mode (BMUX-195).** `POST /threads/:id/plan {text}` puts the thread in
`plan` (remembering its mode) and runs a turn that may only read: it is
offered `read`, `list`, the code search tools, `choose` and `tools`, the
system prompt says it is planning, and anything else it calls is refused.
When the turn ends, its last message is stored as the thread's plan
(`GET /threads/:id/plan`: `{text, turn, state, created, decided?,
truncated?}`, at most 64 KiB) and `thread:plan {state: "proposed"}` is sent.
`POST /threads/:id/plan/accept` marks it accepted, puts the thread back in
the mode it had before (or none), and queues a turn whose prompt carries the
plan (`409 turn_active` while a turn runs, `409 conflict` without a proposed
plan). When that turn cannot be queued (the worktree is gone, the queue
refuses it) the accept answers the refusal, the plan stays `proposed` and
the thread stays in plan mode, so a later accept can run it (BMUX-255). `plan/reject` drops it and restores the mode the same way. A plan
turn that cannot be queued (a bad body, a full queue) leaves the thread in
the mode it had. A thread that still holds a prompt from before a restart
refuses a plan turn (`409 held_prompt`): the older prompt runs first, and it
was not asked in plan mode.

**Questions (BMUX-197).** When a serve turn's agent calls `choose`, the
question is parked for any client: `question:asked {id, thread_id, job,
prompt, options:[{key, label}], allow_input, created, deadline}` goes on the
thread's log and `GET /threads/:id/questions` lists it. `POST
/threads/:id/questions/:qid` answers it with `{key}` (an option's letter),
`{index}`, `{text}` (own words, when `allow_input`) or `{cancel: true}`; `POST
/threads/:id/answer` answers the thread's only open question, or the one
`question` names. The turn carries on with the answer, which is in the
thread's history as the tool's result; `question:answered` is sent. A
parked question never runs an option's `run` action (that would bypass the
permission gate); the model is told what was picked. A `choose` call whose
options carry `run` is itself judged as the calls those options would make
(BMUX-245): a `run.tool` as that tool, a `run.cmd` slash command or
`run.lua` as `bash`. So it asks first under `smart`, and `chat` and `plan`
refuse it; a `choose` with only `prompt` options is a plain question and
runs in every mode but `chat`. The same gate holds in the cTUI, Studio and
the REPL, where a picked option's action does run. Every wait has a
deadline: a question expires at `BOGGART_SERVE_QUESTION_TIMEOUT` seconds
(default: the park timeout, 600), or at `BOGGART_SERVE_PARK_CONTENDED` once
other work is queued, with `question:expired`, and the model is told nobody
answered. A cancelled or stopped turn's questions end with
`question:resolved`. An answer to a question that is not open gets `404`.

### Diff

These routes are the review model (`lua/review.lua`):
- The thread diff compares the working tree, untracked files included, with
  the merge-base of `base_sha` and HEAD. Committed and uncommitted work both
  count.
- The response holds `files: [{path, old_path?, status: A|M|D|R|C|T, added,
  removed, binary}]`, the totals `added` and `removed`, `merge_base`,
  `head_sha` and `branch`, plus `patch` and `truncated` unless
  `format=stat`. Written to a file as it is, a `patch` that is not `truncated`
  is one `git apply` takes; a binary file's change is only named in it.
- `max_bytes` caps the patch. It defaults to 256 KiB and is clamped to
  1 KiB to 1 MiB.
- `turns/:n/diff` compares the checkpoints of turn n-1 and turn n, as
  recorded in the thread's turn list (below), which are also the refs
  `refs/boggart/<id>/turn-(n-1)` and `turn-n`. A turn with no checkpoint gets
  `404`. A turn that changed nothing has an empty diff.
- `?mode=uncommitted` compares the working tree (untracked files included)
  with HEAD instead: only what is not committed yet. `mode` is `branch`
  (the default) or `uncommitted`; anything else gets `400`. The body names
  its `mode`.
- `GET /threads/:id/commits` lists the thread's own commits,
  `merge-base..HEAD`, newest first, at most 200 (`more` says there were
  more). `commits/:sha/diff` is one of them against its first parent, with
  `sha`, `parent` and `subject`; a commit that is not the thread's own (the
  base, or anything outside `merge-base..HEAD`) gets `404`.
- `files/<path>` takes a path relative to the worktree. An absolute path or a
  `..` segment, encoded or not, gets `400`.

### Commit and push

Both go through `threadops`, which means:
- perm is asked about the bash commands each one amounts to (`git add -A`,
  `git commit …`, `git push -u <remote> <branch>`, `git push <remote>
  <branch>`). A deny returns `403`. An ask returns `428` until the body
  carries `"confirm": true`.
- The default-branch guard applies: a thread never commits onto, or pushes,
  the remote's default branch, `main`, `master` or its own base branch. A
  refusal returns `403`.
- The live-branch check runs first: a worktree that is no longer on the
  thread's own branch (moved onto `main` by hand, say, or left on a detached
  HEAD) is refused with `409 conflict` ("the worktree is on main, not the
  thread's branch ..."), before the guard is consulted. So a push from a
  worktree moved onto the default branch answers `409`, not `403`; `403` is
  for a thread whose own branch is a guarded one.
- The work runs as `ship` in `proc` children on a background scheduler actor,
  so the loop keeps serving. A push is killed after 120 s.

A refusal found before git starts comes back on the request itself. Otherwise
the route answers `202 {op}` and the result arrives as:
- `GET /threads/:id/ops/:op`, which returns `{id, kind, thread_id, state:
  running|done|failed, started_at, ended_at?, result?, error?, code?}`. A
  commit's `result` is `{sha, branch, files, message}`, a push's is `{remote,
  branch, sha}`.
- While a route's guards still read git, the thread's `op` is a hold: `guard:
  true` and an id `guard_<kind>`. A DELETE or a cleanup holds the thread the
  same way, under an `op_N`. A hold's id resolves only while it lasts; then
  the op the route answered with has the state, or the refusal was the answer.
- Op ids are taken only once an op has started, so a refusal (`428`, `403`)
  uses none.
- the event `thread:committed`, `thread:pushed` or `thread:pr_opened`
  (`{thread_id, op, result}`), or `thread:op_failed` (`{thread_id, op, kind,
  code, error}`).

A commit with no `message` gets one from the `utility` route's model (the
cheap bookkeeping seat, else the session's model; lua/threadmsg.lua): a
subject of at most 72 characters written from the worktree's diff in the
style of the repository's recent subjects, and an optional body. When no
model answers, the subject is made from the changed files ("Update a.txt").
`result.generated` names the model, or `fallback`.

Every commit carries the trailer `Boggart-Thread: <id>`, once, and a
`Co-Authored-By` line naming the thread's model (the setting `commit.coauthor`
changes it, and empty turns it off). A `Boggart-Thread`, `Boggart-Agent` or
`Boggart-Session` trailer a caller hands to `lua/ship.lua` is dropped: those
three come from the thread, agent and session the commit is made for. A push
is never forced and sets the upstream.

### Pull requests

`POST /threads/:id/pr` pushes the thread's branch (exactly as `push` does)
and then opens a pull request from it with the `gh` CLI (`BOGGART_GH` names
another binary; tests use a fake). gh owns GitHub auth: its keyring login or
`GH_TOKEN`. It runs as a `proc` child with an argv, never a shell, stdin
closed, the push environment (no prompts) and a 60 s timeout:
`gh pr create --head <branch> --base <base> --title <title> --body <body>`.

- The head is the thread's branch, and the default-branch guard applies: a
  thread on the default branch, `main`, `master` or its own base gets `403`.
- `base` defaults to the remote's default branch. Head and base must differ.
- There must be commits since `base_sha`, else `409 conflict` ("nothing to
  propose").
- A missing `title` or `body` is written by the `utility` route's model
  (lua/threadmsg.lua) from the branch's commits, diff and the repository's
  pull request template, with `Boggart-Thread: <id>` after the body. When no
  model answers, `title` falls back to the subject of the first commit since
  `base_sha`, and `body` to the thread's title, the diff stat and the
  trailer. `result.generated` names the model, or `fallback`.
- perm is asked about `git push -u <remote> <branch>`, `git push <remote>
  <branch>` and `gh pr create --head <branch> --base <base>`, with the same
  `403` / `428` answers as push.
- The op's `result` is `{url, number, head, base, sha, title, generated?}`. The link is
  added to the thread's `prs` and the thread emits `thread:pr_opened`.
- When gh says the branch already has a pull request (one opened elsewhere, or
  a retry), that one is linked and the result has `existing: true`; the push
  has updated it.
- A thread already linked to an open pull request on its branch pushes to it,
  after reading its state. When gh does not find it, the op fails with
  `conflict` and nothing is pushed or opened, since gh says the same under the
  wrong account: check gh, or unlink the pull request and try again.
- A failed push keeps the code `push` gives it (`conflict` when the remote
  rejects it, `forbidden` when it is refused).

The same path opens a pull request from a checkout: `/pr [title]` in the REPL
and the Fleet's `pr` action (`lua/threadops.lua` `pr_here`). In a thread's
worktree it is the thread's pull request and the link is kept there; elsewhere
nothing is recorded.

### After the pull request

(BMUX-46, BMUX-199, BMUX-201.) Every gh call below is a `proc` child with an
argv, stdin closed, the push environment and a deadline (30 s; 120 s for a
merge), run in a background actor: no request and no tick of the serve loop
waits on GitHub. No token is ever an argument; gh output that reaches a
response, an event or a prompt is redacted (GitHub token prefixes, bearer
and basic headers, URL credentials, `*TOKEN*=`, `*SECRET*=`, `*PASSWORD*=`).

**Status.** One `gh pr view <url|branch> --json
number,url,state,isDraft,reviewDecision,mergeable,mergeStateStatus,headRefName,headRefOid,baseRefName,statusCheckRollup,comments,reviews`
gives the PR, its checks and its review conversation (`pr.feedback`, below). `GET /threads/:id/pr` answers from the row
(`meta.pr_status`, so it survives a restart):

```json
{"api": "threads/1", "thread_id": "t_…", "watch": false,
 "pr": {"number": 7, "url": "https://github.com/o/r/pull/7", "state": "open",
        "draft": false, "review": "approved", "mergeable": "mergeable",
        "merge_state": "clean", "head": "boggart/…", "head_sha": "…", "base": "main",
        "checks": [{"name": "lint", "state": "fail", "conclusion": "FAILURE",
                    "url": "https://github.com/o/r/actions/runs/11/job/112", "workflow": "ci"}],
        "summary": {"state": "failure", "total": 2, "passed": 1, "failed": 1,
                    "pending": 0, "skipped": 0, "failing": ["lint"]}, "at": 1797446590},
 "prs": [ … ], "poll": {"state": "polling", "interval": 60, "next_at": …, "last_change": …}}
```

A check is `pass`, `fail`, `pending` or `skipped` (check runs and commit
statuses alike); `summary.state` is `failure` if any failed, else `pending`
if any run, else `success`, or `none`. Names, URLs, conclusions and branches
come from the forge without control bytes or escape sequences. `POST
/threads/:id/pr/refresh` reads it now (a thread with no link looks for a PR on
its branch and links it). While the serve polls, a refresh within 10 s of the
last read answers from that read (`cached: true` in the op's result) unless a
push came between, and a refresh that calls gh counts in the poll's budget:
past it the answer is `429 rate_limited`.

`POST /threads/:id/links/unlink {number}` (or `{url}`) takes a PR off the
thread, with `thread:pr_unlinked`. Nothing changes on GitHub, and neither the
poll nor a refresh links it again; `POST /threads/:id/pr` does.

**The poll.** `boggart serve` polls every thread with a PR link that is not
removed or landed: at most one gh call in flight per PR and 30 per minute in
all, a 30 s first interval that doubles while nothing changes (capped at
120 s while checks run, 10 min otherwise) and resets on a change. A merged or
closed PR is no longer polled; one that has not changed for 24 h expires
(every wait has a deadline). An active thread with no PR is looked up by its
branch on the same schedule, once a remote has the branch, so a PR opened
outside Boggart is linked too. That lookup does not expire: it goes on every
10 min while the thread is active and has no PR. Threads with a PR go first. A change sends `thread:pr_status` (`{thread_id,
pr, failing, was}`) and `thread:updated`; a merge sends `thread:pr_merged`
once, settles the thread (see Metadata) and hands it to the landed lifecycle
(the auto cleanup, when it is on). `?refresh=1`, a new PR, a push and a watch
turned on poll at once, also a PR whose poll had backed off or expired.
`BOGGART_PR_POLL=0` turns the poll off; `BOGGART_PR_POLL_TICK_S` and
`BOGGART_PR_POLL_MIN_S` set the tick and the first interval. A CLI command's
in-process serve does not poll.

**Failing checks to the agent.** `POST /threads/:id/pr/fix {checks?}` reads
the failing checks (all, or those named; at most 3), takes the tail of each
one's failed-step log (`gh run view --job <id> --log-failed`, 60 lines /
4 KiB, redacted, escape sequences stripped) and queues a turn whose prompt
names each check and carries its excerpt. The op's result is `{checks, turn,
id, number, sha}`. With the watch on (`POST /threads/:id/pr/watch {on:
true}`) the poll does the same by itself when it sees a failure, once per set
of failing checks at a head, and only when the thread has no turn or op; it
sends `thread:pr_fix_sent` with `auto: true`. The agent is told not to push.

**Review feedback.** (BMUX-333.) The same read carries the PR's comments and
reviews as `pr.feedback`: `[{id, kind: "comment"|"review", author, body,
state?, at, url?}]`, oldest first, the newest 30, each body redacted and
capped at 4 KiB. A review with no text is left out unless it requests
changes, and anything the agent posted (it carries `<!-- boggart-thread -->`)
is never read back. Each item the thread has not seen is sent once as
`thread:pr_comment` (`{thread_id, number, url, comment}`), so it appears in the
thread's event log. With the watch on, new feedback also goes to the agent as
a turn (held while a turn or op runs, sent at the next poll after), and
`thread:pr_feedback_sent` (`{thread_id, number, comments, turn, auto}`) says
so.

The agent works the review with two tools, in the thread its turn runs in:
`pr_comments` (a read) returns the conversation and the line comments on the
diff (`gh api repos/{owner}/{repo}/pulls/N/comments`: `{id, path, line,
author, body, in_reply_to?}`); `pr_reply {body, to?}` (a write: smart mode
asks, and perm decides the gh command it amounts to) answers in a line
comment's thread (`to` = its id, `gh api --method POST
.../comments/<id>/replies`) or with a comment on the PR (`gh pr comment`).
A reply sends `thread:pr_replied` (`{thread_id, url, to?}`).

**Merge.** `POST /threads/:id/merge {method: "squash"|"merge"|"rebase",
confirm?, force?, sha?, cleanup?}`. perm is asked about `gh pr merge <number>
--<method>` before anything runs: a deny is `403`, an ask without `confirm`
is `428`. With `force` the answer is `428` without `confirm` whatever the
rules allow: a rule for `gh pr merge` is not a yes to merging past failing
checks. The op then reads the PR and refuses (the op fails with that code):

- `conflict` when it is merged or closed already, `not_mergeable` when GitHub
  says it conflicts (force does not help);
- unless `force`: `checks_failed`, `checks_pending`, `changes_requested`,
  `not_mergeable` for a draft or a mergeability GitHub has not settled;
- `head_moved` when the PR's head on GitHub is not the reviewed commit:
  `sha` when given (a prefix is enough), else the worktree's `HEAD`.

It then runs `gh pr merge <url> --<method> --match-head-commit <head>`, so a
push that lands after the read refuses too (`head_moved`). The result is
`{merged, queued?, unknown?, number, url, method, sha, status}`; `thread:merged`
(the merge command succeeded) and, when GitHub reports it merged,
`thread:pr_merged` follow. A PR still open afterwards is in a merge queue
(`queued`); when it cannot be read back the outcome is `unknown`. Neither is
taken as merged: the status says `merge: "queued"|"unknown"` until the next
poll, which is due at once. With `cleanup:
true` the landed cleanup of `POST /threads/:id/cleanup` runs next (its
refusals land in `result.cleanup`, the merge stands).

### Turns, revert and resume

Every finished turn is checkpointed (BMUX-140). The checkpoint is a commit of
the whole worktree, untracked files included, at `refs/boggart/<id>/turn-<n>`.
Turn 0 is the thread's start. The store keeps one row per turn: `sha` (the
checkpoint), `head` (the branch HEAD the turn ended on) and `messages` (how
many messages the thread's conversation held when the turn ended). A turn that
changed nothing reuses the previous turn's commit. `GET /threads/:id/turns`
lists the rows, turn 0 first. They survive a restart.

`POST /threads/:id/revert {turn: N, confirm: true}` restores the files and the
conversation to the end of turn N, both at once. It drops files, uncommitted
and untracked ones included, and messages, so like commit and push it needs a
person's yes: without `"confirm": true` it answers `428 confirm_required` and
moves nothing. The checks below answer on the request itself; the work then
runs as an op (`202 {op}`, kind `revert`): its git commands run as child
processes off the serve loop, each with a deadline (120 s), and the thread's
lease is held while they run. The op's `result` is the revert (below), and
`thread:reverted` carries it too; a failure is `thread:op_failed`.
- the branch is reset to turn N's `head`, untracked files are cleared, and
  turn N's checkpoint is written over the worktree (the index stays at HEAD,
  so files that were untracked then are untracked again);
- the conversation is cut back to turn N's `messages`;
- the refs and rows of later turns are dropped, so the next turn is N+1.

Before anything moves, the current state (uncommitted work included, with
the old HEAD as parent) is checkpointed to `refs/boggart/<id>/pre-revert-<k>`,
with any ignored file the revert is about to overwrite; a directory holding
ignored files where the turn has a file refuses the revert (`conflict`).
The result names it as `safety_ref`/`safety_sha`, with `turn`,
`sha`, `head`, `messages`, `dropped_commits`, `removed_turns`, `exact`
(the worktree now matches the checkpoint's tree), `pruned_refs` and
`archived_refs`. Only the newest 5 `pre-revert-<k>` refs of a thread are
kept; older ones are pruned after each revert (BMUX-251). A pruned one whose
content is found nowhere else (its parent's commits on no branch, remote,
tag or kept ref, or its files in no kept checkpoint) is first folded into
`refs/boggart/<id>/pre-revert-archive`, a commit whose parents are the
previous archive and that checkpoint, so it stays reachable; gc's collapse
into `refs/boggart/archive/<id>` keeps the pre-revert refs and that archive
reachable too. The thread's lease is renewed before every git step of a
revert (each bounded by 120 s), so another process cannot take the thread
while files move (BMUX-250). A git step failing partway puts the files back from the
safety checkpoint and the op fails saying so; the conversation and the turn
rows are untouched then. A revert leaves a `done` thread `done`; any other
state becomes `idle`.

Revert refuses with `409 turn_active` while a turn is queued or running in the
thread, and with `409 busy` while an op runs or while the thread's row is
`running` for any reason: a turn in another process, or a run job, whose
child works in the worktree and marks the row running (the run job's parent
also holds the thread's lease until it finishes). `force` does not override
this. While another live process holds the thread's lease, even with the
thread idle, revert refuses with `409 leased`: that process keeps the whole
conversation in memory, and its next save would bring the cut messages back.
Stop it, or let its lease expire, first. When resetting the branch would
drop commits that are on no remote-tracking branch, it refuses with
`409 unpushed_commits` (`commits` lists them) unless `force: true`. Revert
never waits for a turn to finish: every wait has a deadline, and this one's
is zero.

Three more checks run in the op, before anything moves (BMUX-141); each fails
the op with its code and moves nothing:
- `tree_changed`: the worktree differs from the newest turn's checkpoint, so
  something other than a turn edited it (a person, a discard, a tool outside a
  turn). `discard_foreign: true` reverts anyway; the pre-revert ref keeps
  those edits. `force` does not cover this: it answers only for unpushed
  commits, so dropping both kinds of work takes both flags (BMUX-269). A
  worktree or checkpoint that cannot be read is refused with the same code: it
  cannot be called unchanged (BMUX-268).
- `compacted`: the conversation was compacted since turn N, so cutting it at
  turn N's message count would keep the wrong messages. Each turn row records
  a digest of its anchor (the first message and the last one it counted);
  a compaction rewrites the first. `files_only: true` restores the files, drops
  the later turns' rows and leaves the conversation as it is (`files_only` in
  the result).
- `rewritten`: the digest differs with no compaction since: a message up to
  turn N was edited, or a prompt sent after a failed turn was merged into the
  user message that turn left unanswered. `files_only: true` as above.

The REPL has the same revert for the thread its conversation belongs to:
`/turns` lists the turns (n, the checkpoint's 7-character sha, messages) and
`/revert [N] [force] [files]` reverts to turn N, by default the turn before the
newest, and prints `reverted to turn N (sha)`.

### Reject a file or a hunk (BMUX-160)

`POST /threads/:id/reject {paths?, hunks?, to?, confirm: true}` puts single
files, or single hunks of a file, back the way they were at the thread's base
(`to: "base"`, the default: the merge-base the thread diff is against) or at
the end of turn N (`to: "turn:N"`). A path that did not exist there is
deleted. Only files that differ between the target and the worktree are
touched: a path outside that diff (a directory, an ignored file, a path through
a symlinked directory, an unchanged file) comes back with action `unchanged`
and is left alone, and a path with a `.git` segment (any case), `..` or an
absolute path is a 400. A file whose parent directory was deleted (the agent
removed or moved the whole directory) is put back with its directories. A
file whose existing parent is a symlink or a file (a tracked directory swapped
for a link) fails the op and nothing is written through the link; reject the
link itself first. The parents are looked at again after git has run, so a
directory swapped for a link meanwhile fails the op too. `hunks` is `[{path, hunk}]` with `hunk` counted from 1
in that file's diff from the target to the worktree, so the numbering follows
`to`: for `base` it is the order the thread diff shows them in, for `turn:N`
it is the diff against turn N's content, not the branch diff. A hunk of a file
those diffs show as renamed is taken back in the file under its new name; the
rename stays. A number can
name another hunk once the agent has edited the file, so a hunk may carry
`expect`: the hex sha256 of the hunk as the diff showed it, its `@@` line and
its lines joined by newlines (CRLF as LF), with no final newline. When the hunk
with that number has another text, the op fails `hunk_changed` and nothing
moves; load the diff again. bmux and Studio always send it (not for a hunk cut
short by `max_bytes`). The chosen
hunks are applied in reverse to the worktree. Only
the worktree changes: the index, HEAD, the branch and the conversation do not.
Before anything moves the current state is checkpointed to
`refs/boggart/<id>/pre-reject-<k>` (the newest 5 are kept), named in the
result as `safety_ref`. Like revert it needs `confirm: true` (428 otherwise)
and runs as an op; the result is `{to, target, paths:[{path, action}],
hunks:[{path, hunks}], safety_ref, safety_sha}` and `thread:rejected` carries
it. While a turn is queued or running it answers `409 turn_active` unless
`force: true`; a thread another live process holds is refused (`409 leased`)
either way. A hunk that does not exist, or a binary file's hunk, fails the op
and puts the touched files back from the safety checkpoint; one that cannot be
put back is named in the error (`not put back: ...`). The CLI's
`boggart thread discard <id> PATH... [--hunk PATH:N] [--to turn:N]` and bmux's
`D` in the diff panel use it, both with `expect` for a hunk: the CLI reads the
hunk, shows it with its question, and an edit made meanwhile is refused
(`hunk_changed`, exit 5). Without a yes it prints `PATH:N@HASH`; a later
`--yes --hunk PATH:N@HASH` discards that hunk or nothing.

### Review comments (BMUX-211)

Pending review comments live on the thread row, so every client sees the same
list and they survive a restart. `POST /threads/:id/comments {path, line,
side?, text}` adds one on a line of the thread diff (`side` is `new`, the
default, for an added or context line, or `old` for a removed one); at most
100 are pending, each at most 8 KiB. `DELETE /threads/:id/comments/:cid` drops
one. `POST /threads/:id/comments/send {text?}` sends every pending comment to
the agent as one turn, a prompt with one `path:line[ (old)]: text` line per
comment (and `text` after them), and clears the comments it sent once the turn
is accepted; it answers like `POST /threads/:id/prompt` plus `sent`, `409` with
none pending or while a turn runs. The CLI's `boggart thread comment <id>
PATH:LINE TEXT` and `comments <id> [--send]`, and bmux's `C` and `S` in the
diff panel, use them.

### The diff off the loop (BMUX-130)

`POST /threads/:id/diff {mode?, format?, max_bytes?, repo?}` gives the answer
of `GET /threads/:id/diff` as an op (kind `diff`): every git step runs as a
child process with a deadline on a background actor, so other requests are
served while it runs. It is allowed during a turn. The newest 20 diff ops are
kept, and one still running is never dropped. At most 8 run at once across all
threads; past that the answer is `429 busy_diffs`.

**Route handlers off the loop (BMUX-237).** The routes whose answer needs git
no longer run it on the serve loop: `GET /threads/:id/diff`, `commits`,
`commits/:sha/diff`, `turns/:n/diff`, `files/:path`, `POST /threads` (the
worktree, its checkpoint and the bootstrap copy) and the guards of `POST
/threads/:id/commit`, `push`, `pr` and `revert`, and `DELETE /threads/:id`. Each runs on a background actor where
every git call is a child process with a deadline that yields, and answers
through a deferred reply (the handler keeps the request's reply handle and
returns `"defer"`, src/lserve.c). Status and body are unchanged; only the
answer comes later. The whole answer has a deadline as well:
`BOGGART_ROUTE_TIMEOUT_S` (default 120 s), after which the client gets `504
{code: "timeout", route, may_complete: true}`. The work is not cancelled: it
may still finish, and its events still go out. A write route can therefore
take effect after its 504, so a client should look before it retries one:
after `POST /threads` list `GET /threads` for the title (a blind retry can
make a second thread), after `DELETE` read the thread's state. An op route
(commit, push, pr, revert) holds the thread from the moment it is accepted
for checking: a prompt, a `DELETE` or another op sent while its guards run
answers `409 busy`, as when the guards ran on the loop, and the hold passes
to the op once it starts or is released when the guards refuse it.
The same holds outside the routes: a trigger firing into a thread or a new
thread delivers from a background actor (the new thread's worktree is made
there), and at the end of a turn in a multi-repo thread the first
repository is checkpointed at once while the other repositories are
checkpointed by a background actor, each git call under its deadline
(`thread:checkpoint_repos {thread_id, turn, repos: [{name, sha} | {name,
error}]}` when they are done); a revert waits for those, up to 120 s, before
it reads their refs. `POST /threads/:id/reject` runs no git in its handler:
its op's git steps are child processes with deadlines.
`BOGGART_GIT_PROBE=<file>` makes a serve append every call to the synchronous
C git capability to the file as `<route>\tgit.<fn>` (`-` outside a route), so
a test can check which routes still hold the loop.

A turn a shutdown or a crash cut off (BSWARM-41) leaves the thread with
`interrupted: {reason, at, turn}` (`reason` is `shutdown` after a drain,
`crash` when a serve found the row still running at start) and the turn in
`recent_turns` with state `interrupted` and that `reason`. `POST
/threads/:id/resume` on such a thread also continues the turn (`continued:
true`, `turn`), unless the body says `{"continue": false}` or the thread waits
on an approval (`waiting: "approval"`: approving it runs the call and resumes
the turn). Before the model is asked again every tool call the transcript left
unanswered is answered by case, and none is run again: a call parked as an
approval is "parked for approval <id>", a call that was running and has an
effect (write, edit, bash, an unknown tool) is "outcome unknown: ... check its
effect before repeating it", a read or a call that never started is "not
executed". A new prompt to an interrupted thread gets the same answers. A
session whose entry log is ahead of its stored transcript is resumed from the
log; a log the strict reducer refuses falls back to the stored transcript with
one logged line. The REPL's `/resume` lists interrupted sessions first.

A session row marked `running` records its owner (`owner_pid`, `owner_host`,
the process's start time and, as a thread's lease does, the machine it is on).
When the store opens, and again when a serve
starts, a `running` row whose owner on this machine no longer runs (or whose pid
now names another process) becomes `interrupted` with `interrupted_at`, and
the serve prints `N interrupted thread(s)`. Rows owned on another machine, rows
with no recorded owner and rows in any other state are left alone.
`store.thread_list()` lists only `running` and `idle` rows, so a reaped row
leaves it; `thread_list(true)` shows it as `interrupted`.

`POST /threads/:id/resume` picks a thread back up after a restart or from the
archive: an archived thread is unarchived, then its session is resumed, its
worktree entered and its lease taken, as before its first turn. It refuses
while a turn runs in that thread (`409`), and on a removed thread. While another
thread's turn runs, the session and the directory of the serve are that turn's:
the thread is unarchived and checked, and enters its worktree when its own next
turn starts (`sid` is `null` when it has had none).

Threads of different repositories share one serve. Each turn's system prompt
names its thread's worktree and the repository that is of, and holds that
repository's instruction files; a child with a worktree of its own is told that
one.

### Metadata and removal

PATCH accepts exactly `title` (1 to 200 characters), `pinned`, `settled` and
`archived`. Any other field gets `400`. `pinned` and `settled` are stored in
the row's `meta`. `archived: true` moves the thread to state `archived`: it is
refused while a turn or op is active, and if this process holds the thread
bound, it is unbound. `archived: false` returns it to `idle`.

The serve also settles a thread on its own (BMUX-191). A PR that turns merged
settles it (`meta.settled_by = "pr_merged"`). A thread nobody has touched for
seven days settles too (`settled_by = "idle"`), unless it is pinned, archived,
interrupted, or has a turn, op, queued follow-up, parked approval or open
question. Either sends `thread:settled` (`{thread_id, auto: true, reason}`)
and `thread:updated`. A new turn in an auto-settled thread unsettles it; a
settle a person made through PATCH is left alone. The idle limit is
`BOGGART_THREADS_AUTO_SETTLE_IDLE_S`, else kv
`config.threads.auto_settle_idle_s`, in seconds; `0` turns the idle settle
off. The sweep runs on the auto cleanup timer
(`BOGGART_THREADS_AUTO_CLEANUP_INTERVAL_S`), whether or not cleanup itself is
on.

DELETE (BMUX-139) goes through `threadstore.remove`. It refuses while a turn
or op is active (`turn_active`, `busy`), while another live process holds the
thread's lease (`in_use`; nothing overrides that), when the worktree is not
under `$BOGGART_HOME/worktrees` (`403`: boggart deletes nowhere else), when the
worktree has uncommitted changes, untracked files included (`dirty`, unless
`?discard=1`), and when the branch has commits that no remote-tracking ref,
the local default branch or the base holds (`unpushed`, unless `?force=1`).
Before anything is deleted the whole working tree is checkpointed at
`refs/boggart/<id>/final` (`checkpoint` in the reply), so a discarded file is
still `git show refs/boggart/<id>/final:<path>`. The checkpoint follows
`.gitignore`: ignored files (build directories, a copied `.env`, anything else
the repo ignores) are not in it and are deleted with the worktree without a
refusal. It then removes the worktree,
keeps the branch unless `?delete_branch=1` (`git branch -d`; `-D` when forced
or when every commit is on a remote), drops the thread's
`refs/boggart/<id>/turn-<n>` refs and marks the row `removed`. The
`refs/boggart/<id>/pre-revert-<k>` refs hold what a revert dropped (unpushed
commits, uncommitted files) and are the only way back to it, so they are kept
too unless `?discard=1`. The `final` checkpoint is always kept. Deleting an
already removed thread returns it unchanged; with `?discard=1` it also drops
any pre-revert refs left (the `final` checkpoint stays until gc collapses the
thread's refs into `refs/boggart/archive/<id>`).

### A terminal per thread (BMUX-203)

`POST /threads/:id/terminals {cols?, rows?}` opens a server terminal (the same
registry as `POST /terminals`) whose shell starts in the thread's worktree,
and answers `201 {thread_id, terminal}` with the terminal's status. The cwd is
not the client's to choose (any other field is `400`): it is the row's `cwd`
resolved to its real path, and for a managed thread it must lie under
`$BOGGART_HOME/worktrees`, as for DELETE (`403` otherwise; `409` when the
worktree is gone). An archived, landed or removed thread gets `409`, and a
thread holds at most 4 live terminals. The shell has `BOGGART_THREAD_ID` and
the server pane context (`boggart ctl`, `boggart thread`; see
docs/bmux-manual-agents.md). Attach, type and read the screen through
`/terminals/:id/...` like any server terminal. `GET /threads/:id/terminals`
lists the open ones; the thread object carries the same list as `terminals`.

When the thread ends (archived through PATCH, landed and cleaned up, removed),
its idle terminals are closed; a terminal whose foreground is a running
command is kept and listed, so nothing the person started is killed, and is
closed within a second or so of that command ending. PATCH
`{archived: true}` answers with `terminals_closed` and `terminals_kept`.
Terminals and their thread binding live in the serve process: a restart ends
both.

### After landing, gc (BMUX-151)

A thread has **landed** when its branch has commits past its base and all of
them are in the default branch: the head is an ancestor of `origin/<default>`
or `<default>` (`merged`), `git cherry` finds every patch upstream (`picked`:
a rebase or cherry-pick), or `gh pr view` reports its pull request `MERGED`
(`pr`: the only way to see a squash merge; asked when the thread has a PR link
or with `gh: true`). `MERGED` only counts when the branch head is the PR's
merged head (`headRefOid`) or an ancestor of it: a commit made after the PR's
head was merged is on no remote and not in the default branch, so that thread
has not landed and gc keeps its worktree and branch (the report says why). `POST /threads/:id/cleanup` then removes the worktree
after the final checkpoint, deletes the branch, collapses
`refs/boggart/<id>/*` into one `refs/boggart/archive/<id>` and sets state
`landed` (listed under `view=archived`); the row keeps
`meta.landed {how, into, head, pr, at}`. A thread that has not landed is
refused and unchanged.

`POST /threads/gc` runs the same over every thread: landed threads are cleaned
up, a removed thread whose kept branch has since landed loses the branch, a
job's thread (`meta.runjob`) idle for `older_than_days` (default 7) has its
worktree removed (refused and kept while dirty or holding unpushed commits;
its branch goes only when it has no commits), removed threads older than that
have their per-turn refs collapsed, and every repo gets `git worktree prune`.
An unlanded thread is never cleaned up. Directories under
`$BOGGART_HOME/worktrees` that no thread claims are listed in `orphans` and
deleted only with `orphans: true` (never one git still has registered).
`dry_run: true` changes nothing. The report has `cleaned`, `removed`, `kept`
(with `why` and, for a refusal, `reason`), `refs_collapsed`, `pruned`,
`orphans` and `disk_before_kb` / `disk_after_kb` for `$BOGGART_HOME/worktrees`.

Two guards hold for gc and cleanup alike. The thread the serve is bound to
(its current thread, or the worktree its process sits in) is never removed
by gc: it is kept with `reason: "bound"` (BMUX-249). `POST /threads/:id/cleanup`
naming it answers `409 bound` and changes nothing; `force: true` unbinds the
serve and cleans it up (`dry_run` needs no force). And the removal is
pinned to the branch head `landed()` judged: a commit made after that (while
gh or a fetch was being asked) refuses with `head_moved` and keeps the
worktree and the branch (BMUX-248). The branch itself goes by
compare-and-delete (`git update-ref -d refs/heads/<b> <judged head>`), so a
commit that reaches it even after the last check keeps it (the report says
`branch_kept`), and a branch checked out in another worktree, or being
rebased or bisected in one, is never deleted.

Every synchronous git call (`git.run` and the C helpers built on it) has a
deadline: `BOGGART_GIT_TIMEOUT_S`, default 300 s, `0` turns it off. A git that
does not finish in time is killed with everything it started (hooks, aliases)
and the call returns exit code 124. A `git worktree add` killed that way takes
its half-made worktree and new branch with it.

**Auto cleanup on landing (BMUX-258).** Off by default. With
`threads.auto_cleanup` on (`POST /threads/auto_cleanup {on: true}`, stored as
the kv `config.threads.auto_cleanup`; `BOGGART_THREADS_AUTO_CLEANUP=1|0`
overrides it), the serve looks every 300 s
(`BOGGART_THREADS_AUTO_CLEANUP_INTERVAL_S`) for threads that have landed
(fetching each repository once per pass) and cleans each one up through the
same path as `POST /threads/:id/cleanup`, with the same refusals: a dirty,
busy, bound or moved thread is kept. It does nothing else gc does (no job
worktrees, no ref collapsing, no orphans). `GET /threads/auto_cleanup` shows
the setting and the last pass's report; a cleaned thread sends
`thread:cleaned {auto: true}`. The timer runs in `boggart serve` only, not in
the in-process serve of a `boggart thread` command.

**Nothing starts in a thread while it is removed.** gc and the auto pass take
the thread for the length of each removal: it shows `op: {id, kind: "cleanup"}`
(found at `GET /threads/:id/ops/:op` like any op, `failed` with the refusal's
code when the thread was kept after all; the newest 50 such ops are kept),
and a prompt, a resumed turn or an op on it answers `409 busy` until the
removal ends (`POST /threads/:id/cleanup` holds it the same way, as an op).
The removal also holds the thread's lease, so a run job in another process
cannot take it meanwhile; one that took it while the removal was still checking
keeps the thread (`in_use`). A removal that fails leaves `updated` as it was, so
it does not restart the idle time `older_than_days` counts. The branch head is judged again just before the
branch is deleted with `git branch -D`, which refuses a branch that is checked
out in any worktree, so a user's own checkout of it is never broken.

### Worktree bootstrap (BMUX-152)

The source checkout's `.boggart/project.json` may carry a `worktree` block:

```json
{ "worktree": {
    "copy": [".env", "config/local/*.json"],
    "setup": "cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release && cmake --build build",
    "setup_timeout": 1800,
    "ccache": true } }
```

`copy` runs while the thread is created: each listed path (a trailing glob is
allowed, directories copy recursively) is copied from the source checkout into
the worktree. Only relative paths inside the repo. The source must resolve
inside the source checkout through every path component (`link/id_rsa` with
`link` pointing outside is skipped, not only a link in the last component),
and the destination's parent must resolve inside the worktree (a tracked
`cfg -> /elsewhere` link in the worktree is not written through); a file the
worktree already has is never overwritten. What was copied and skipped is in
`meta.bootstrap.copy`.

`setup` runs as the thread's first op (`setup` in the POST reply; a `prompt`
given with the POST waits for it, `turn_deferred: true`). It is a command from
a file in the repo, so it runs only after a person has said yes: `setup: true`
on the POST or `confirm: true` on `POST /threads/:id/setup` for this run, plus
`trust` to remember the yes for this repo and this exact command (stored as its
sha256; a changed command asks again). Until then the op reports
`setup: {state: "untrusted"}` and nothing runs. Setup runs once in the worktree,
bounded by `setup_timeout`, with `BOGGART_THREAD_ID`, `BOGGART_SOURCE_REPO` and
`BOGGART_WORKTREE` set. Output goes to `$BOGGART_HOME/threads/<id>/setup.log`;
a failure puts the thread in state `setup_failed` and the op's error names the
exit code. `retry: true` runs it again.

**Builds are reused through the compiler cache, never by copying a build
tree.** A build directory copied from another checkout keeps that checkout's
dependency records: CMake's Makefile depfiles and Ninja's `.ninja_deps` name
its headers by absolute path, so a header edited in the thread would not
rebuild the objects that include it (BMUX-239). Each thread therefore
configures its own build directory. With `ccache: true` (and `ccache` on
`PATH`) the setup runs with `CCACHE_BASEDIR=<worktree>`, `CCACHE_NOHASHDIR`
and `CMAKE_<LANG>_COMPILER_LAUNCHER=ccache`: paths inside the worktree are
hashed relative to it, so the second thread's compiles are served from the
first one's cache, and ccache keys every object on the source and each header
it reads, so a reused object is never stale. The op result says
`ccache: "on"`, or `"missing"` when ccache is not installed (the build then
runs cold). A `build_seed` key from older manifests is ignored and reported
under `ignored`.

Measured on Boggart itself (Release, Ninja, `-j6`, two cold/warm pairs on
one machine): the build step falls from 64-76 s to 42-47 s (890 of 890
compiles served from the cache), but `cmake` configure (84-115 s: dependency
downloads and sub-project configures) is not cached, so a whole bootstrap
went from about 165 s to 130-157 s. ccache does not shorten configure.

### Models and fork (BMUX-204, BMUX-205)

**A model per thread.** `POST /threads {model}` gives a thread its own model;
without one it takes the repository's or the user's default (see
[Thread defaults](#thread-defaults-bmux-215)), else it follows the serve's
model (`--model`, `/model`). The model is set from the row at every turn, on
the turn's session and on the request: one serve runs any number of threads,
each on its own model and wire, and a thread never inherits the model the
previous thread's turn ran on. A model spec is what `/model` and `spawn` take:
a model id on the configured endpoint, a preset (its URL, wire and model), a
catalog model, or `provider/model`.

**Switching.** `POST /threads/:id/model {model, provider?}` switches it (409
while a turn runs; `provider` must be a preset or a catalog provider). The
transcript is always Anthropic blocks and the wire adapters translate it at
the request boundary, so nothing in the conversation changes. When the thread
already has messages, the switch writes a **handoff summary** of them
(`handoff` in the reply: `{from, to, from_wire, to_wire, at, tokens, cap,
summary}`): from then on each request sends the summary, as the first block
of the first message after the switch, in place of the `at` messages before
it, followed by every message since. The summary is built from the transcript
without a model call: the opening request, then the newest messages that fit,
each clipped, under a header that marks them as quoted history; a tool result is
noted without its text, which may be a web page's or a PR's. It is never more than `thread.handoff_tokens` (default 2000;
characters / 4). It keeps the first request on the new model small whatever
the old one's window was, and leaves out what another provider could not
replay (signed reasoning, its tool ids). `GET /threads/:id/history` still
returns every message; the summary is never written into the transcript. A
revert to before the switch, or a compaction, ends the summary's use.
`thread:model` is emitted with `{from, to, from_wire, to_wire, handoff}`.

**Fork.** `POST /threads/:id/fork {turn: n}` makes a new managed thread from
the end of turn n: its own worktree on its own branch, made at the turn's
HEAD with the turn's checkpoint (`refs/boggart/<id>/turn-n`) written over the
files, so committed, uncommitted, untracked and deleted files are as they
were at that turn (the index stays at HEAD, as after a revert); its own
session with a copy of the transcript cut at the turn's anchor; the source's
model and mode. `parent_thread` is the source, `meta.forked_from` is
`{thread, turn, sha}`, and the fork's turn 0 is the fork point (a revert to
0 goes back there). The source is only read: no git command runs in its
worktree, its branch, refs and session are not written, and the two share no
ref (each has its own branch and `refs/boggart/<id>/`). The work runs in an
actor; the reply is an op of kind `fork`, and `GET /threads/open/:op` gives
`{thread, from, turn, sha, messages, exact}` when it is done (`exact`: the
new worktree's tree equals the checkpoint's). The op fails `compacted` when
the conversation was compacted since turn n, `rewritten` when its messages up
to turn n were changed in place since, `not_found` for a turn never
recorded. `thread:forked` is emitted on the new thread.

An attached thread (`POST /threads/attach`) has no worktree of its own, so
its fork copies the conversation only (BTEAM-79): a new attached thread in
the same `cwd`, with its own session holding the transcript cut at turn n,
or the whole transcript when `turn` is omitted (it is optional for an
attached thread). `parent_thread` is the source and `meta.forked_from` is
`{thread, turn}`. The files are not copied: both threads work in the one
directory. ACP's `session/fork` is this ([acp.md](acp.md)).

### Move a thread to another serve (BMUX-225)

Three calls, and the work is never in only one place until the target has
confirmed an equal copy (lua/threadmove.lua):

- `POST /threads/:id/move {}` on the source -> `202 {op}`; the op's result is
  `{dir, sha256, manifest}`. It writes a bundle directory under the serve's
  home, `moves/<id>-<ms>/` (0700, files 0600): `branch.bundle` (a `git bundle`
  of the branch's commits past the merge base, absent when there are none),
  `uncommitted.patch` (the worktree against HEAD, untracked files included,
  `--binary --full-index`), `transcript.json`, `thread.json` (title, model,
  provider, base and the meta a person set: mode, PR links, comments) and
  `manifest.json`, which lists every file with its sha256 and size; the
  manifest's own sha256 is the bundle's identity. No token, key or
  environment goes in. The thread is not changed and stays usable. Refused
  (409) while a turn, an op, an approval, a question or a queued follow-up is
  on it, for a child thread, and for an unmanaged one. An export (and a staged
  upload) first removes bundles and staged copies nothing was written to for 24
  hours, so a move that was never confirmed does not keep its transcript.
- `POST /threads/import {bundle, sha256, repo, title?, branch?}` on the
  target -> `202 {op}`, then `GET /threads/open/:op`. Every file is checked
  against the manifest (`hash_mismatch` otherwise); `repo` must be a clone that
  already has the merge base and the base (`conflict`: fetch its origin
  first). The commits are fetched, a managed thread is made on the same branch
  (or `branch`) at the same HEAD, the uncommitted edits are applied to its
  worktree (unstaged) and the transcript becomes its session. A permission mode
  the thread brings is capped at the target serve's own. Its thread diff
  (the worktree against merge-base(base_sha, HEAD), as `GET /diff` shows it)
  must hash the same as the source's, or the import is undone
  (`diff_mismatch`). Turn 0 is the moved state; earlier turn checkpoints are
  not carried. The result has `diff_sha256`.
- `POST /threads/:id/move/confirm {sha256, diff_sha256, to: {thread_id, url?}}`
  on the source -> `202 {op}`. Only when `sha256` is the thread's newest export,
  `diff_sha256` equals the exported diff, and the thread's HEAD, diff and
  conversation are still what was exported (`changed` otherwise: move it
  again) is the thread set to state `moved`, with `meta.moved = {to, sha256,
  diff_sha256, at}`; the bundle directory is then removed. A moved thread
  answers `409 moved` to a prompt, a resume and an archive change, and is
  listed under `?view=archived`. Its worktree and branch are left as they were.

The bundle is a directory of plain files, so the two serves need not share a
filesystem: whoever runs the move carries it (BMUX-315).

- `GET /threads/:id/move/bundle?sha256=&file=&offset=` on the source -> `200
  {file, offset, size, eof, data_base64}`: up to 4 MiB of one bundle file
  (`manifest.json` or a file the manifest lists). Only the thread's newest
  export is served (`409 conflict` for another hash).
- `POST /threads/import/upload {sha256, file, offset, data_base64}` on the
  target -> `200 {sha256, file, bytes}`: appends the chunk to a staged copy
  under the target's home, `moves/in-<sha256>/` (0700). `offset` 0 starts the
  file over; any other offset must be where the staged file ends (`409
  conflict` otherwise), so a lost or repeated chunk cannot make a different
  file unnoticed. Files over 512 MiB are refused (413).
- `POST /threads/import {staged: true, sha256, repo, ...}` imports the staged
  copy, checked against the manifest hash as a path would be, and drops it
  afterwards whether the import worked or not.

`boggart thread move` always carries the bundle this way, so a move works
between two machines with no shared storage. `POST /threads/import {bundle}`
with a path the target can read still works for a local move.

### Thread defaults (BMUX-215)

What a new thread opens with comes in layers, the later winning: the
built-in default, the user's (`boggart config set KEY VALUE`, stored as
`config.KEY`), and the repository's `.boggart/project.json`:

```json
{ "thread": { "model": "claude-sonnet-5", "perm_mode": "edits",
              "branch_prefix": "team/", "setup": "make bootstrap",
              "handoff_tokens": 1500 } }
```

`thread.model` is the model of a thread opened without one (at most 200 bytes,
no control characters, as `POST /threads/:id/model` takes). A repository can
so choose which of your configured presets receives its threads' content:
`boggart config explain thread.model` shows what it asks for. `branch_prefix`
(default `boggart/`) starts its branch name; `setup` is the bootstrap command
(an older `worktree.setup` still counts, and the other `worktree` keys are
unchanged); `handoff_tokens` caps a model switch's summary. A client's own
`model`, `mode` or `branch` beats every layer.

`perm_mode` from a repository only narrows: it is capped at the serve's mode
and at the user's default, and the thread keeps `perm_mode_source: "project"`,
so its turns stay capped (an older top-level `perm_mode` reads the same). A
user's default mode is a person's choice and applies as the thread's own. A
repository's `setup` runs only once a person says yes (as before); a user's
own `setup` runs without asking. Values that are not valid (a prefix with
`..`, a model that is no text) are ignored, except a `perm_mode` that is not a
mode, the repository's or the user's: a thread opened without a `mode` of its
own is then refused (400 `bad_request`, exit 2 from `boggart thread`), since
passing it over would run the thread looser than somebody meant.

Between the user's default and the repository's sits what was chosen last
in the same repository (BMUX-336): after `POST /threads/:id/model` to model X
or `POST /threads/:id/mode` to mode Y, the next thread opened in that
repository without a `model` or `mode` starts with X / Y. `project.json`
still wins over it, and a remembered mode is capped at the serve's mode like
the user's default. `plan` is not remembered, switching back to the serve's
model or mode forgets, and what a client passes to `POST /threads` is that
thread's alone.

`boggart config explain KEY [--repo PATH] [--json]` prints the value, the
layer that set it, each layer's value, and for `perm_mode` what the
repository asked for and what capped it. `boggart config list` shows every
key.

### Project commands (BMUX-53)

A repository may declare commands in `.boggart/project.json`:

```json
{ "commands": [ { "name": "test", "run": "make test" }, { "name": "dev", "run": "npm run dev" } ] }
```

`GET /threads/:id/commands` lists them from the thread's source checkout (not
its worktree, which the agent edits) as `[{name, run, trusted}]`, with
`problems` naming malformed entries (a name is letters, digits, space and
`. _ : / -`; at most 50 commands). `POST /threads/:id/commands/run {name,
trust?, run?, confirm?, cols?, rows?}` runs one as `sh -c` in a new server terminal
in the thread's worktree (201 `{terminal, command}`). Commands are repository
content, so:

- an untrusted command answers 409 `untrusted` with the exact `command` text;
  a client shows that text to a person and sends `trust: true` with `run`, the
  text it showed. If the manifest holds another text by then the answer is 409
  `changed` with the new `command`, and nothing is trusted. Trust is kept
  per repository, name and exact text: a changed command is untrusted again.
  A scoped token may not send `trust: true`.
- the command then goes through perm as a bash command: a deny is 403
  `forbidden` (and leaves no trust behind), an ask is 428 `confirm_required`
  until `confirm: true`.
- a thread in chat or plan mode runs none (403).

In bmux, `:` in Threads lists them ("Run <name>: <command>") with the other
Threads actions; an untrusted one asks to trust its text first, shown whole
(wrapped, with its line breaks), and takes the yes only once the end of it has
been on screen.

### Usage and estimated cost (BMUX-212)

`GET /usage?range=24h|7d|30d` (default `24h`) folds the telemetry `span:turn`
records (one per model call) of that window into input, output, cache-read and
cache-write tokens and an estimated cost:

```json
{ "range": "7d", "since": 1797000000, "until": 1797604800, "estimate": true,
  "note": "estimated_cost_usd is an estimate from list prices per model, not a bill",
  "truncated": false,
  "totals": { "calls": 4, "input_tokens": 3410, "output_tokens": 351,
              "cache_read_tokens": 500, "cache_write_tokens": 100,
              "estimated_cost_usd": 0.0217, "unreported_calls": 1, "local_calls": 1 },
  "by_provider": [{ "provider": "anthropic", "calls": 2, "input_tokens": 1010, ... }],
  "by_model": [{ "provider": "anthropic", "model": "claude-opus-5-5", ... }],
  "by_thread": [{ "thread_id": "t_...", "title": "...", ... }] }
```

Costs use the same prices as `/cost` and budgets: the catalog's price of the
model, or the built-in table (`api.PRICING`, USD per million tokens); cache
reads at 0.1x and writes at 1.25x the input rate. They are estimates, not a
bill. A call to a local endpoint costs 0 and counts under
`local_calls`; a call whose endpoint reported no usage counts as 0 tokens under
`unreported_calls`; records written before the provider was recorded group as
`unknown`. A call belongs to a thread when it was made under the thread's
session (its current one or one a recorded turn used). Each list is sorted by
cost, then tokens. The `/usage [24h|7d|30d]` command in the REPL and the cTUI
prints the same totals from the same fold. Any other query field is 400. The
route reads the records a page at a time off the loop, so other requests are
served meanwhile.

## Events

Each thread keeps an in-memory event log of up to 1000 events, and the
all-threads feed keeps up to 4000. An event is:

```json
{"seq": 42, "epoch": "a1b2c3…", "at": 1797446590, "event": "tool:before",
 "thread_id": "t_…", "data": { … }}
```

`seq` increases across all threads within one serve process. `epoch` changes
on every serve start, and seq restarts from 1. A client that sees a new epoch
starts over from `since=0` and refetches the thread list. `thread_id` is null
for an ask that belongs to no thread (below), which only the all-threads feed
carries.

These bus events are attributed to a thread, by `thread_id`, by the thread
row, or by the session the thread owns. A client's own HTTP request runs as an
invocation named `control:<METHOD>:<route>`. Its `tool:*` events are not the
thread's work and stay out of the thread's log, even while the thread's turn
is running.

- lifecycle: `thread:created`, `thread:updated` (`{thread}`, the row's public
  fields), `thread:archived`, `thread:unarchived`, `thread:removed`,
  `thread:warning`
- turns: `thread:turn_queued`, `thread:turn_start`, `thread:turn_end`
  (`{thread_id, turn, text?}`), `thread:turn_cancel_requested`, and from the
  turn itself `turn:start`, `turn:text`, `turn:thinking`, `turn:end`,
  `turn:error`
- tools: `tool:before`, `tool:authorize`, `tool:after`, `tool:result`,
  `tool:refused`, plus `file:write` and `file:edit` while the thread's turn is
  running; `tool:output` `{name, text, invocation_id}` carries a running bash
  call's output (batched a few times a second, at most 64 KB a call), with the
  `invocation_id` its `tool:before` had; output that arrives just after a
  batch follows within 150 ms even when the command prints nothing more (past
  64 batches it goes out in 4 KB pieces and at the command's end). A bash
  `tool:result` carries `exit_code` (BMUX-223). A read-scoped token gets no
  `tool:output`, on these feeds or on `GET /events`, live or replayed: it sees
  the call and its result's 2 KB preview
- approvals: `permission:ask`, `permission:resolved`,
  `thread:approval_decided` (with `decided_by`, docs/approvals.md),
  `thread:approval_expired`, and for every item of the inbox `approval:new` and
  `approval:resolved`. The ask of a code-mode run, a Fleet agent or a plain
  serve job has no thread, and neither do a plain job's questions: their
  `approval:*` and `question:*` events are on the all-threads feed with
  `thread_id: null`
- modes, plans, questions: `thread:mode`, `thread:plan`, `question:asked`,
  `question:answered`, `question:expired`, `question:resolved`
- git: `thread:op_started`, `thread:committed`, `thread:pushed`,
  `thread:pr_opened`, `thread:op_failed`
- the PR: `thread:pr_status`, `thread:pr_merged`, `thread:merged`,
  `thread:pr_watch`, `thread:pr_fix_sent`, `thread:pr_comment`,
  `thread:pr_feedback_sent`, `thread:pr_replied`, `thread:pr_unlinked`
- `thread:settled` when the serve settles a thread itself (BMUX-191)
- checkpoints: `thread:checkpoint` (`{thread_id, turn, sha, reused?}`) at each
  turn end, `thread:checkpoint_failed` (`{thread_id, turn, error}`) when that
  turn could not get one (it cannot be reverted to, and its changes show in the
  next turn's diff), `thread:reverted` (the revert result) after a revert

`thread:updated` is also sent when a background refresh changes the thread's
`dirty` or `diff` answer, so a client holding the list refetches it instead
of polling.

The `thread:*` events that carry `thread_id` are also sent on the global
`GET /events` stream, which mirrors the whole bus, so an existing `/events`
client sees thread lifecycle without changes. Only the `/threads` feeds
support replay.

**Replay.** `GET /threads/:id/events?since=N` (and `GET
/threads/events?since=N`) opens an SSE stream. Its first frame is `event:
message` with

```json
{"type": "replay", "api": "threads/1", "thread_id": "t_…", "epoch": "…",
 "last_seq": 57, "gap": false, "events": [ …every kept event with seq > N, in order… ]}
```

After that, live events follow as `event: <name>` frames whose data is the
event object. `gap: true` means an event newer than N was trimmed from this
log (the per-thread or all-threads ring), or the replay did not fit in the
4 MiB first frame, so the client should refetch state. A thread's log starts
at its first event: an N older than that, for example a `last_seq` taken from
the all-threads feed before the thread existed, is not a gap.
Live events are numbered after the replay's `last_seq`, so a client that skips
events with `seq <= last_seq` gets no duplicates. The `events/log` routes
return the same replay as plain JSON, for polling clients and tests.

## Restart

Thread rows, sessions and worktrees live in the store and on disk, so after a
restart `GET /threads` lists the same threads with their titles, pinned,
settled and archived state, history, diff, branch, base and per-turn
checkpoints (so turn diffs and revert work across a restart). Rows a previous
process left in `running` are reset to `idle`, unless another live process
still holds the thread's lease (a run job's parent), or the run job's agent
child (recorded as `meta.runjob.child_pid` on this host) still runs after its
parent died; then the row stays `running`. `recent_turns` comes back from the summaries stored on each
row. Pending approval asks are waitpoints in the store and are listed again
(see Approvals). Active turns, ops, the dirty and diff caches and the event
logs are in memory: they start empty under a new `epoch`. A client that
attaches after a restart reads a thread's transcript from `history`; the live
feed only carries what happens next.

### Drain (BSWARM-55)

SIGTERM or SIGINT drains the serve instead of dropping it: `serve:draining`
goes out, nothing new starts (writes are `503 draining`, the triggers stop),
the running turn gets `BOGGART_SERVE_DRAIN_GRACE` seconds (default 0) to end
on its own and is then stopped with every sub-agent and child process it
started. Its unanswered calls are answered by case (above), a parked approval
keeps its waitpoint and is listed again by the next serve, the session is
saved and the thread is marked interrupted with reason `shutdown`. A thread's
turn that was queued and never started ends `interrupted` too: its prompt goes
back to the front of the thread's stored queue and the mark says `unstarted`,
so a resume (or resume on start) sends that prompt as the next turn rather
than a continuation (BSWARM-63). If a new prompt is sent instead, the stored one
still runs first: the answer is 202 with `delivery: "queue"`, the new prompt's
`item`, and the stored prompt's turn as `running`; there is no `id` or `turn`,
since the new prompt has none yet (BSWARM-64). The turn that sends a queued item
carries `item`, its id, in every turn object. Other queued jobs end `cancelled`. The process exits when that is done;
past `BOGGART_SERVE_DRAIN_TIMEOUT` seconds (default 20) it kills any child
process still running and exits anyway. A second signal exits at once.
With `BOGGART_SERVE_RESUME_ON_START=1` the next serve continues each thread a drain cut off, under the same thread
id, except one waiting on an approval.

## Limits in threads/1

- One working directory per process: turns run one at a time across all
  threads. Cancelling a turn (or stopping serve) stops the sub-agents it
  started and every `proc` child they have running (BMUX-229); a cancelled
  turn's in-flight model request is abandoned, not aborted.
- Opening a thread, removing one and reading a diff use the `git` C capability
  (`lgit`), which runs git synchronously. These are bounded, local operations,
  but they do hold the loop while they run, until async lgit lands. Commit,
  push, the dirty check and the diff summary never hold it. DELETE runs its
  own synchronous `git status` before removing a worktree.
- An interrupted turn is not resumed after a restart: its summary and the
  transcript come back, and its parked ask is listed again; approving it
  applies that one call, but the model does not continue the turn until the
  thread is prompted again (or `POST /threads/:id/resume` binds it again).
- The transcript anchor is a message count. Resuming a session drops empty
  turns from the transcript (lua/transcript.lua), so an anchor recorded before
  such a drop can keep a message or two more than the turn ended with.
