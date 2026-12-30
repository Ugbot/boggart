# Threads

A thread is a piece of work with a place of its own: a conversation, a git
worktree and branch, a checkpoint after every turn, the approvals its turns
wait on, and in the end a pull request. Bmux, Studio, `boggart thread`, ACP
clients and scripts all see the same threads, because they all use the routes
of `boggart serve`.

This page is the overview. The contract, with every field and refusal, is
[serve-threads-api.md](serve-threads-api.md); the command is
[thread-cli.md](thread-cli.md). What "thread" does and does not mean is in
[adr/approvals-and-threads.md](adr/approvals-and-threads.md).

## The object

| field | meaning |
|---|---|
| `id` | `t_` and 16 characters; the only id a thread has |
| `state` | `draft`, `running`, `idle`, `waiting`, `done`, `archived` or `removed` |
| `repo`, `cwd` | the source checkout, and the directory the thread works in |
| `branch`, `base`, `base_sha` | its branch, and what the branch started from |
| `managed` | true when Boggart made the worktree; an attached thread works in a directory you chose, which Boggart never removes |
| `sid` | the session that holds the transcript, once the first turn has run |
| `active_turn`, `pending_approvals`, `op` | what it is doing now |
| `dirty`, `diff`, `prs` | uncommitted changes, the change against the base, its pull requests |

A managed thread's worktree is
`$BOGGART_HOME/worktrees/<repo>-<hash>/<id>`, and its branch is
`boggart/<title>-<end of the id>` unless you name one. Your own checkout is not
touched.

## Turns, checkpoints and revert

Every finished turn is checkpointed: a commit of the whole worktree, untracked
files included, at `refs/boggart/<id>/turn-<n>`. Turn 0 is the start. The refs
do not show in `git branch`, and HEAD, the branch and the index are not moved.
The ctest `turn_checkpoint` covers this.

`POST /threads/:id/revert` puts the files and the conversation back to the end
of a turn, both at once. The state it replaces is kept first, at
`refs/boggart/<id>/pre-revert-<k>`. Nothing moves when it refuses:

| refusal | why | what gets past it |
|---|---|---|
| `confirm_required` | it drops work, so a person has to say yes | `confirm: true`, `--yes` |
| `turn_active`, `busy` | a turn, an op or a run job is using the worktree | wait, or cancel it |
| `leased` | another live process holds the conversation in memory | stop that process |
| `unpushed_commits` | commits that are on no remote would go | `force: true`, `--force` |
| `tree_changed` | somebody other than a turn edited the files | `discard_foreign: true`, `--discard-foreign` |
| `compacted` | the conversation was compacted since that turn, so it cannot be cut there | `files_only: true` restores the files alone |

## Routes

The ones a client starts with. All are in the contract.

| route | what it does |
|---|---|
| `GET /threads` | list |
| `POST /threads` | open one, from a repo, a pull request, an issue or a ticket |
| `POST /threads/attach` | open one on a directory you already have |
| `GET /threads/:id` | the object |
| `PATCH /threads/:id` | rename, pin, settle, archive |
| `POST /threads/:id/prompt` | run a turn |
| `POST /threads/:id/cancel` | stop it |
| `GET /threads/:id/events` | follow it (server-sent events) |
| `GET /threads/:id/history` | the transcript |
| `GET /threads/:id/approvals` | what it is waiting for you to allow |
| `POST /threads/:id/approvals/:rid` | answer one |
| `GET /threads/:id/diff` | the change |
| `GET /threads/:id/turns` | the checkpoints |
| `GET /threads/:id/turns/:n/diff` | what one turn changed |
| `POST /threads/:id/revert` | go back to a turn |
| `POST /threads/:id/fork` | a new thread from the end of a turn |
| `POST /threads/:id/commit` | commit |
| `POST /threads/:id/push` | push the branch |
| `POST /threads/:id/pr` | open the pull request |
| `POST /threads/:id/merge` | merge it |
| `POST /threads/:id/cleanup` | tidy up once it has landed |
| `DELETE /threads/:id` | remove it |

## Removal

`DELETE /threads/:id` checkpoints the worktree to `refs/boggart/<id>/final`,
then removes it. Uncommitted changes and commits that are on no remote each
refuse it until you say to discard them. The branch stays unless you ask for it
to go. `POST /threads/:id/cleanup` is for a branch that has landed: the
worktree, the branch and the turn refs go, and one archive ref stays.

## Claude Code asks once per repository, not per worktree

Claude Code asks "Is this a project you created or one you trust?" the first
time it is started by hand in a folder it does not know. A thread's worktree is
a new folder every time, but it is not asked about every time: the answer is
kept for the repository the worktree belongs to. Tried with Claude Code 2.1.282,
a new `HOME` and `CLAUDE_CONFIG_DIR` with only
the first-run setup marked as done, and a stand-in API:

| Started | What happened |
|---|---|
| `claude` in a worktree of a new repository | it asks; "No, exit" is selected, so a bare Enter does not accept it |
| the same with a prompt, or with `--permission-mode acceptEdits` | it asks all the same, before the prompt is sent |
| in that worktree, a second worktree and the main checkout, once one was answered "Yes" | it does not ask |
| `claude` in another repository | it asks |
| `claude -p` in a worktree of a new repository | it does not ask; it answers and exits 0 |

When the question appears no hook has run, not even `SessionStart`, so
Fleet cannot tell it from a program that is still starting: the agent stays
alive with nothing marked as waiting for you. If the first Claude Code agent in
a repository does nothing, open its terminal and answer. To have it out of the
way, run `claude` once in the main checkout. Boggart does not answer it, or
write the answer into Claude Code's settings, for you.

## A walk through it

```sh
id=$(boggart thread new --title "fix the parser")   # a worktree and a branch
boggart thread prompt "$id" "reject a NUL byte, with a test"
boggart thread approvals "$id"                      # what it is waiting on
boggart thread approve "$id"
boggart thread turns "$id"                          # the checkpoints
boggart thread diff "$id" --turn 1                  # what turn 1 changed
boggart thread revert "$id" --turn 0 --yes          # back to the start
boggart thread prompt "$id" "reject it in the lexer instead"
boggart thread commit "$id" -m "lexer: reject NUL" --yes
boggart thread push "$id" --yes
boggart thread pr "$id" --yes
boggart thread cleanup "$id"                        # after it is merged
```
