# `boggart thread`: the thread loop from a shell

`boggart thread` drives the thread loop from a terminal or a script. You open a
thread on its own worktree and branch, run turns in it, answer its approval
asks, read its diff, commit, push, archive and remove it. It is a client of the
`/threads` contract (`threads/1`, [serve-threads-api.md](serve-threads-api.md)),
the same contract bmux, Fleet, Studio and the web console use. A thread opened
here shows up in those clients, and the reverse is also true.

Implementation: `lua/threadcli.lua`. Tests: `tests/thread_cli.lua` (ctest
`thread_cli`).

## Where it runs

The CLI never calls the thread modules directly. It sends HTTP requests to a
serve, and picks the serve in this order:

1. `--socket PATH`, or `BOGGART_SERVE_SOCKET`: a serve on a private unix
   socket (`boggart serve --socket PATH`).
2. `--url http://HOST:PORT`, or `BOGGART_SERVE_URL`: a serve on TCP. The token
   comes from `--token`, then `BOGGART_SERVE_TOKEN`, then the token file that
   serve writes for a generated token (`$BOGGART_HOME/serve/<port>.token`).
   The serve records the host it is bound to beside the token file
   (`<port>.host`), and the token is sent only to the listener that wrote it: a loopback `HOST` (`127.x.x.x`,
   `::1`, `localhost`) that is the same host (or the matching loopback of a
   `0.0.0.0` / `::` bind) on the same port. It is never sent to a
   non-loopback host, and not to `[::1]:PORT` for a serve bound to
   `127.0.0.1` (another process may hold that port). For any other host give
   the token explicitly with `--token` or `BOGGART_SERVE_TOKEN`; without one
   the request goes out unauthenticated and a guarded serve answers `401`.
3. A running serve found by its token file. A serve that generated its own
   token keeps it in `$BOGGART_HOME/serve/<port>.token` while it runs. The CLI
   tries each one, newest first, on the loopback host recorded in `<port>.host`,
   and uses the first that answers `GET /health`. A serve bound to a
   non-loopback address is not found this way, nor is one on a unix socket:
   name it with `--socket` or `BOGGART_SERVE_SOCKET`.
4. Otherwise, **in-process**. The CLI starts the serve core in its own process:
   the same routes (`lua/threadapi.lua`), the same job loop
   (`lua/serveloop.lua`, which `boggart serve` also runs) and the same parked-ask
   limits. It listens on a private unix socket in a fresh 0700 directory
   (under `$BOGGART_HOME/run/`, or the temp directory when that path is too long
   for a socket). The CLI then talks to that socket like any other client, and
   removes the socket and directory when it exits.

`--local` forces in-process mode even when a serve is running. A configured
serve (1 or 2) that does not answer is an error (exit 6). The CLI does not fall
back to in-process mode, because it would then work on a different process's
state from the one you named. Neither does it in an agent's
[sandbox](sandbox.md#boggarts-own-serve), which keeps the token files from it: it
says so and exits 2.

In-process mode lasts only as long as the command. A turn runs to its end
before the command returns, so `--detach` needs a running serve. A first read
waits up to five seconds for git to fill the dirty and diff caches, so `show`
and `list` do not print `?`.

## Commands

| command | route(s) | notes |
|---|---|---|
| `list` | `GET /threads` | `--view active\|all\|archived\|settled\|removed` (`all` is every thread but removed ones), `--repo`, `--state`, `--limit`. `*` marks an active turn, `?` a pending ask |
| `new` / `open [title]` | `POST /threads` | `--repo PATH` (default `.`), `--project NAME`, `--title`, `--base`, `--branch`, `--model`. Prints the id. `--prompt TEXT` also runs the first turn. When the repo has a `worktree.setup` it runs first: `--setup` says yes for this run, `--trust-setup` also remembers it. `--in ID` opens the new thread in thread ID's worktree and branch instead (a second conversation on the same checkout; refused while ID runs a turn) |
| `start` (same as `new`) `--pr N` | `POST /threads {pr}` + `GET /threads/open/:op` | a thread on open PR N's head branch, fetched at its head and linked: a later `pr` (or `push`) updates that PR. Refused for a fork (exit 4), a merged or closed PR, or an existing local branch of that name (exit 5) |
| `start --issue N` | `POST /threads {issue}` + `GET /threads/open/:op` | a thread named after GitHub issue N; the issue (quoted, as data) is its seed prompt and its PR says `Fixes #N`. `--run` sends the seed as the first turn, streamed; `--prompt TEXT` sends it with TEXT after it |
| `start --task KEY` | `POST /threads {task_key}` | a thread from tracker ticket KEY on branch `<key>-<slug>`; the seed is the title, description and criteria. `--run` and `--prompt` as for `--issue` |
| `show <id>` | `GET /threads/:id` | with recent turns |
| `prompt <id> [text\|-]` | `POST /threads/:id/prompt` + `GET /threads/:id/events` | streams the turn until it ends. The text comes from the arguments, or from stdin with `-` or a pipe. `--seed` sends the thread's issue or ticket seed, with any text after it |
| `cancel <id>` | `POST /threads/:id/cancel` | |
| `diff <id>` | `GET /threads/:id/diff` | `--stat`, `--file PATH` (`/files/<path>`), `--turn N` (`/turns/:n/diff`), `--max-bytes N`; a patch cut at that size exits 1 when it goes to a file or a pipe |
| `mode <id> [MODE]` | `GET`/`POST /threads/:id/mode` | shows the thread's mode (`serve (smart)` when it follows the serve), or sets it: `auto`, `edits`, `smart`, `manual`, `chat`, `plan`, or `process` to follow the serve. `new --mode MODE` opens a thread in one. `--sandbox read-only\|workspace-write` (`--sandbox-network deny\|loopback\|allow` with it) gives the thread a [sandbox of its own](sandbox.md#a-threads-own-sandbox), stricter than the serve's, on `mode` and on `new`; `mode <id> --sandbox process` takes it away. Refused (exit 4) in a shell an agent drives |
| `model <id> [MODEL]` | `GET`/`POST /threads/:id/model` | shows the thread's model and its wire (`serve (...)` when it follows the serve), or switches it: a model id, a preset, `provider/model`, `--provider P`, or `serve` to follow the serve. With earlier messages the next turn sends a handoff summary of them (capped by `thread.handoff_tokens`); `history` still shows them all (BMUX-204) |
| `fork <id> --turn N` | `POST /threads/:id/fork`, then `GET /threads/open/:op` | a new thread from the end of turn N: its own worktree with that turn's files, its own branch (`--branch NAME`), the transcript up to there, the source's model, mode and sandbox (`--title T`). Prints the new id; the source is not touched (BMUX-205) |
| `move <id> --to-url URL --to-repo PATH` | `POST /threads/:id/move`, source `GET /threads/:id/move/bundle` and target `POST /threads/import/upload` per chunk, target `POST /threads/import {staged}` + `GET /threads/open/:op`, then `POST /threads/:id/move/confirm` | moves the thread to another serve (another home or another machine; the bundle travels through the CLI over HTTP, `GET /threads/:id/move/bundle` then target `POST /threads/import/upload`, so no shared filesystem is needed): its unpushed commits, uncommitted edits (untracked files too, not ignored ones) and transcript. The target's token comes from `--to-token`, `--to-token-file` or `BOGGART_MOVE_TO_TOKEN`; `--to-socket PATH` instead of `--to-url`. `--to-repo` is the target's clone of the same origin. `--branch`, `--title` rename it there. Prints the new id. The source is marked `moved` (and refuses prompts) only after the target's diff equals the exported one; any failure leaves it usable. Its worktree and branch stay as a copy until you remove them (BMUX-225) |
| `plan <id> [text\|-]` | `POST /threads/:id/plan` + events, then `GET /threads/:id/plan` | runs a read-only plan turn, streams it, and prints the plan (stdout) and how to accept it (stderr). With no text, prints the newest plan |
| `accept <id>` | `POST /threads/:id/plan/accept` + events | accepts the proposed plan, says the mode it went back to, and streams the turn that carries it out |
| `reject <id>` | `POST /threads/:id/plan/reject` | drops the proposed plan; exit 5 when there is none |
| `questions <id>` | `GET /threads/:id/questions` | the agent's open questions with their options |
| `answer <id> KEY\|TEXT` | `POST /threads/:id/answer` | a lone letter picks that option, anything longer answers in your own words. `--question ID` names the question when there are several. Exit 3 when none is open |
| `approvals <id>` | `GET /threads/:id/approvals` | |
| `approve <id> [request]`, `deny <id> [request]` | `POST /threads/:id/approvals/:rid` | without a request id, acts on the only pending ask |
| `commit <id> [-m MESSAGE]` | `POST /threads/:id/commit` + `GET .../ops/:op` | waits for the op (at most `BOGGART_THREAD_OP_WAIT` seconds, default 900). `--yes` sends `confirm: true`. Without `-m` the utility model writes the message from the diff |
| `push <id> [--remote R]` | `POST /threads/:id/push` + `GET .../ops/:op` | waits for the op. `--yes` as for commit |
| `turns <id>` | `GET /threads/:id/turns` | the per-turn checkpoints: turn, checkpoint sha, message anchor. Turn 0 is the thread's start |
| `revert <id> --turn N` | `POST /threads/:id/revert` | files and conversation back to the end of turn N together. Asks first on a terminal unless `--yes`; with no terminal (a pipe, a script, `--json`) it needs `--yes` and is refused (exit 4) without it. Unpushed commits in the way refuse it (exit 5) unless `--force`; edits no turn made refuse it unless `--discard-foreign` (a separate yes: `--force` does not cover them). A thread that is running (a turn or a run job) or leased by another live process refuses it (exit 5) whatever `--force` says. The state before the revert is kept at the `pre-revert` ref it prints |
| `resume <id>` | `POST /threads/:id/resume` | unarchive if archived, resume the session, enter the worktree |
| `history <id>` | `GET /threads/:id/history` | `--limit`, `--before` |
| `events <id>` | `GET /threads/:id/events/log` | `--since SEQ` |
| `archive <id>`, `unarchive <id>` | `PATCH /threads/:id` | |
| `remove <id>` (`rm`) | `DELETE /threads/:id` | Final checkpoint at `refs/boggart/<id>/final` first. `--discard` throws away uncommitted changes, `--force` also commits no remote has, `--delete-branch` drops the branch (kept by default). Refused while another process drives the thread |
| `cleanup <id>` | `POST /threads/:id/cleanup` | Once the branch landed (merged, cherry-picked, or PR merged per gh): worktree, branch and per-turn refs go, one archive ref stays. `--dry-run`, `--fetch`, `--discard`. The thread the serve is bound to (its current thread, or the worktree it runs in) is refused (exit 5) without `--force` |
| `gc` | `POST /threads/gc` | Landed threads cleaned up, job worktrees idle `--older-than DAYS` (default 7) removed, `git worktree prune`; prints disk use before and after. `--dry-run`, `--fetch`, `--orphans` |
| `setup <id>` | `POST /threads/:id/setup` | Run the repo's setup command once (`.boggart/project.json` `worktree`). `--yes` runs an untrusted command, `--trust` remembers the yes, `--retry` after a failure |
| `integrate BRANCH...` | `POST /integrate` + `GET /integrate/:op` | merges the branches (thread ids name their branches) onto `--base B` in a scratch worktree and prints each one's state, conflicting paths included; `--repo PATH` (default `.`), `--keep` leaves the scratch worktree. `--apply` moves the base when everything merged clean (fast-forward where it is checked out and clean, a guarded ref update elsewhere); `--yes` as for commit. Exit 5 when a branch conflicts |
| `pr [open] <id>` | `POST /threads/:id/pr` + `GET .../ops/:op` | pushes the branch and runs `gh pr create` in the serve (`BOGGART_GH` names another binary). `pr open <id>` is the same command spelled out. `--title T`, `--body B` (`--body -` reads it from stdin), `--base REF`, `--remote R`; otherwise the serve's model writes the title and body from the commits. Waits for the op and prints the URL. `--yes` as for commit |

`boggart threads` is an alias for `boggart thread`. Every word after the verb
belongs to it. `boggart thread --help` prints the verb's help, not the global
help.

### A turn

`prompt` reads the thread's event log position first and opens the thread's
event stream from that position before it queues the turn, so it misses no
events. Turn text goes to stdout. Tool calls, refusals, approval asks and
expiries go to stderr. If the stream drops, the CLI polls the thread until the
turn ends.

Approvals: `--approvals park|headless`. Against a running serve the default is
`park`. In-process, the default is `park` when stdin and stderr are both a
terminal, and `headless` otherwise (`perm.headless_decision`,
`BOGGART_HEADLESS_POLICY`), because in that case nobody else could answer the
ask. When a turn parks an ask:
- on a terminal, the CLI shows the ask and reads `y`/`N`. Anything else denies.
- off a terminal, it prints the request id and keeps waiting. Another client,
  for example `boggart thread approve <id>` from a second shell, answers it, or
  the ask expires (`BOGGART_SERVE_PARK_TIMEOUT` and
  `BOGGART_SERVE_PARK_CONTENDED`, see the API doc). An expired ask counts as a
  reject.

A question the agent asks (`choose`) is shown the same way: on a terminal the
CLI lists the options and reads a letter or your own words (empty dismisses
it); off a terminal it prints `boggart thread answer <id> <key|text>` and
keeps waiting until another client answers or the question expires.

Ctrl-C during a turn sends `POST /threads/:id/cancel`, waits for the turn to
end as `cancelled`, and exits 130.

### Commit, push and pr

perm asks about the git commands a commit, push or pr amounts to (for `pr`:
the push plus `gh pr create --head <branch> --base <base>`). When it answers
`ask`, the route returns `428 confirm_required`. On a terminal the CLI shows
the command and asks `confirm? [y/N]`, then resends with `confirm: true`.
Otherwise it exits 4 and tells you to run the command again with `--yes`.
`--yes` means a person has already said yes. The default-branch guard can still
refuse (403, exit 4). A worktree that was moved off the thread's branch (onto
`main` by hand, say) is refused first by the live-branch check as `409
conflict` (exit 5), not by the guard. `pr` on a branch with no commits since
its base is `409 conflict` too ("nothing to propose").

## At a terminal

An ask or a question of the turn being streamed is answered at the prompt.
When it is settled first (another client answers, it expires, the turn ends or
is cancelled) the prompt goes away and the stream goes on. `approvals <id>`
lists each pending ask with `why:` it was raised. Text a model, a repository or
a forge wrote is printed without control bytes or escape sequences; `--json`
carries it escaped, and `diff` cleans its patch only for a terminal, so one
sent to a file or a pipe still applies.

`thread` and `threads` are reserved as the first word of `boggart`: they are
this command, never the start of a prompt. Put a prompt that begins with one of
them in quotes.

## `boggart config`: thread defaults

`boggart config` reads and sets the defaults a new thread opens with
(`thread.model`, `thread.perm_mode`, `thread.branch_prefix`, `thread.setup`,
`thread.handoff_tokens`), layered default < user < project
(`.boggart/project.json` `"thread": {...}`). Both the user's and a project's
`perm_mode` only narrow: each is capped at the mode of the process that opens
the thread, so a stored `auto` never widens a serve's threads (`config explain`
shows `capped_by`). It works on the store directly; no serve is needed.

```
boggart config list [--repo PATH]
boggart config explain thread.model [--repo PATH] [--json]
boggart config set thread.model claude-sonnet-5
boggart config unset thread.model
```

`explain` prints the value, the layer that set it (`default`, `user` or
`project`) and every layer's value; exit 2 for an unknown key. See
[Thread defaults](serve-threads-api.md#thread-defaults-bmux-215).

## `--json`

Every command takes `--json`:
- A one-shot command writes exactly one JSON object: the serve's response body,
  byte for byte, so an empty array stays `[]`. On a refusal it writes
  `{"error", "code", "status"}`.
- `prompt` (and `new --prompt`) writes one JSON object per line. The first is
  `{"type": "accepted", "thread_id", "turn"}`. Each event envelope follows as
  the stream delivers it (`{seq, epoch, at, event, thread_id, data}`), byte for
  byte, replayed ones included. The last
  line is `{"type": "result", "turn"}`.
- `commit`, `push` and `pr` write `{"api", "op"}` with the finished op; for
  `pr`, `op.result` is `{url, number, head, base, sha, title}`.

Human-readable messages go to stderr, so stdout carries only the JSON.

## Exit codes

| code | meaning |
|---|---|
| 0 | done: the turn ended `done`, the op succeeded, the read worked |
| 1 | failed: the turn failed or was cancelled by someone else, the op failed (gh failed), the op did not end within `BOGGART_THREAD_OP_WAIT`, a 5xx, an internal error |
| 2 | usage: bad arguments, `400 bad_request`, `413 too_large` |
| 3 | not found: `404` (thread, ask, op) |
| 4 | refused: `401` (wrong token), `403 forbidden` (perm or the default-branch guard), `428 confirm_required` without `--yes` |
| 5 | conflict: `409` `turn_active`, `busy`, `conflict` (archived, removed, nothing to commit, not landed), `dirty`, `unpushed`, `in_use`, `no_active_turn` |
| 6 | unreachable: the configured serve did not answer |
| 130 | interrupted: Ctrl-C cancelled the turn |

A commit, push or pr that fails after it started (`thread:op_failed`) exits with
the code its op `code` maps to: `conflict` gives 5, `forbidden` gives 4, and
anything else gives 1.

## Examples

```sh
id=$(boggart thread new --title "fix the parser")
boggart thread prompt "$id" "make the tokenizer reject a NUL byte, with a test"
boggart thread diff "$id" --stat
boggart thread commit "$id" -m "tokenizer: reject NUL" --yes
boggart thread push "$id" --yes

# scripted, against a running serve
boggart thread --json list | jq -r '.threads[] | select(.pending_approvals > 0) | .id'
echo "summarise the change" | boggart thread --json prompt "$id" - | jq -c 'select(.type == "result")'
```
