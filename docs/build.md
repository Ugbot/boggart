# `boggart build`: a GitHub issue worked to a pull request with green CI

`boggart build <issue>` takes an open issue, has an agent change the code in a
worktree of its own until the test command passes, opens a pull request that
closes the issue, then watches the PR's checks and reviews and hands any
failure or requested change back to the agent until they pass. Code: `lua/build.lua`. Tests: `tests/build_cmd.lua`
and `tests/build_workers.lua` (ctest `build_cmd`, `build_workers`).

```sh
boggart build 42 --verify "make test"              # the whole loop
boggart build <issue-url> --verify "make test" --no-watch   # stop once the PR is open
boggart build 42 --verify "make test" --dry-run    # stop after the commit: no push, no PR
boggart build 42 --verify "make test" --json       # print the result as JSON
boggart build 42 --verify "make test" --await-review 7200   # wait for a reviewer once green
boggart build 42 --verify "make test" --workers 3  # up to three agents at once, on parts of the issue
```

It needs `gh` signed in (or `GH_TOKEN` set) and a clone of the repository as
the current directory. `BOGGART_GH` names another gh binary. `--verify` is
required: nothing is pushed that was not tested.

## The loop

1. **issue**: `gh issue view`. A closed issue is refused.
2. **plan**: one model call turns the issue into a short plan. It goes to the
   agent and into the PR body. `--no-plan` skips it.
3. **worktree**: `<remote>/<base>` is fetched and a managed thread is made on a
   new branch `build/issue-<N>-<slug>` (`-2`, `-3`, ... when taken). The
   caller's checkout is never written to. `--base` defaults to the remote's
   HEAD.
4. **agent**: the agent works the issue in the worktree. It runs as a
   `lua/runjob.lua` child process that asks nobody anything: it may read,
   and write and edit files in its worktree, and what would ask (a command, a
   commit, a path outside) is refused. Rules and tool settings of your own
   still apply. Each later turn continues the same thread
   (runjob's `thread_id`), on top of the earlier work.
5. **verify**: the `--verify` command runs in the worktree, sandboxed (below),
   and is judged by its exit code. A failure goes back to the agent with the
   end of its output, up to `--local-fixes` more turns (default 2). This is the
   gate.
6. **commit**: on a pass, with `Fixes #N` and the `Boggart-Thread` and
   `Boggart-Task` trailers. An agent that changed nothing fails the build. The
   repository's git hooks do not run ([below](#git-hooks)).
7. **push**: the branch. `lua/ship.lua` refuses to push to a default branch.
   No hooks here either.
8. **pr**: `gh pr create` with a body that closes the issue, the plan, the
   verify command and the build id.
9. **ci**: the PR's checks are polled every `--poll` seconds (default 30), and
   only checks for the pushed head count. A failing check's log (`gh run view
   --log-failed`) goes to the agent as a fix turn. Verify, commit and push
   follow as above, up to `--ci-fixes` rounds (default 3). The build ends when
   the checks pass. If the PR still shows no checks after a few polls, the repo
   has no CI and the build ends there too. `--watch-timeout` (default 3600 s)
   bounds the wait.
10. **review**: a new review on the PR that asks for changes (or comments) is
   a fix round too. The review's text and the line comments under it
   (`gh api .../pulls/N/comments`) go to the agent, quoted as data, then
   verify, commit and push follow and the build posts a marked reply on the
   PR. CI is then watched again for the new head. Up to `--review-fixes`
   rounds (default 2; 0 leaves reviews to a person). Conversation comments do
   not start a round: bots post there. Once CI is green the build ends unless
   `--await-review S` is given, which keeps it polling up to S seconds for a
   review; an approval ends it at once.

Exit status: 0 when the PR is open and its checks pass, or the run stopped
where `--dry-run` or `--no-watch` told it to. 1 when the build failed. 2 for a
usage error. A failed build keeps its branch and worktree, so the work can be
picked up by hand.

## Several agents at once

`--workers N` (2 to 4) lets up to N agents work parts of the issue at the same
time. Without it, or with 1, one agent does everything, as above. It changes
steps 2 and 4 to 6, up to the first commit. The push, the pull request, the CI
rounds and the review rounds are the same, and are the work of one agent.

1. **plan**: the model answers with a list of tasks, each with a name, what to
   do, and the tasks that must be merged before it can start. Only those three
   things are read: the plan cannot choose a machine, a model or a skill. When
   it is one task, or the list does not check (a circle, a name used twice, more
   than eight tasks), one agent does the work as if `--workers` had not been
   given. The journal's `fallback` record and the build's last lines say why.
   `--workers` cannot be combined with `--no-plan`.
2. **the tasks** are run as a [goal in tasks](serve-threads-api.md#a-goal-run-as-tasks-bswarm-11)
   on the build's own thread (`lua/goaltasks.lua`). Each has an agent, a
   worktree and a branch of its own. Its work is reviewed by another agent that
   can only read; rejected work is sent back once with the findings. Accepted
   work is merged on a branch that belongs to the goal, and work that does not
   merge is done again on top of what did.
3. **verify** runs once all of it is merged, on the merged tree.
4. **commit**: when it passes, the tree that passed becomes one commit on the
   build's branch, like the commit of one agent. The build checks that the two
   are the same tree and stops if they are not. The workers' worktrees and
   branches are then removed.

When the merged tree fails the verify command, or a task was not accepted, the
build's own agent goes on: what was merged is put in its worktree, and it is
told what is there, what is missing and what the command said. It has
`--local-fixes` turns, each followed by a verify. With `--local-fixes 0` the
build fails there. A failed build pushes nothing and keeps every worktree and
branch.

`--workers-timeout S` and `--workers-budget USD` stop the build when the workers
and reviewers are not done in S seconds, or have spent that much together. The
one agent does not go on then. Both count the workers' round only: the plan
before it and the turns after it are not held to them. The spend is an estimate
from the pricing table, looked at between model calls, so it can go over by the
calls under way. A model the table does not know is refused, and one at a local
address costs nothing there, so only the time limit holds it.

`--json` adds `agents` (how many agents worked on the change, the build's own
included, reviewers not) and `workers` (`asked`, then `goal_id`, `tasks`, `merged`,
`reviews` and `met`, or `fallback` with the reason).

A worker may do what the one agent may (step 4 of the loop), and less: it cannot start
agents of its own. Its workspace is its own worktree. Commands, commits, pushes
and files outside that worktree are refused, and its file changes are committed
for it. While the workers' round runs, git starts none
of the repository's hooks, since a hook kept in the repository is a file a worker
can change, and the tests declared in `boggart.tests.lua` are not run on each
worker's part. `--verify` on the merged tree is what decides.

More agents cost more: each reads the code for itself, and each part is
reviewed. Whether that is worth it has not been measured with a real model yet;
[goal-benchmark.md](goal-benchmark.md) says how to measure it. The worktrees take
disk space too, one for each task and one for the merged work.

## The sandbox

The work comes from an issue anybody can file, and nobody watches it, so the
agent's commands and the verify command run in the [sandbox](sandbox.md) by
default wherever the OS has one. The verify command may write in the worktree,
in the temp dirs and in the private `HOME` it is given, and it reaches this
machine only (on Linux: nothing). Tests that need more are allowed it by whoever
starts the build:

```sh
boggart build 42 --verify "npm ci && npm test" --sandbox-network allow
BOGGART_SANDBOX_WRITE=$HOME/.cache/cargo \
  boggart build 42 --verify "CARGO_HOME=$HOME/.cache/cargo cargo test"
boggart build 42 --verify "make test" --sandbox off      # as it was before there was one
```

`BOGGART_SANDBOX` and `BOGGART_SANDBOX_NETWORK` say the same from the
environment; the options win. When the sandbox refused the command something,
the output, the journal's `verify` record (`reason`) and the build's last line
say so. A sandbox asked for on a machine that has none stops the build before it
starts.

### Git hooks

A hook runs outside the sandbox, with your credentials in reach. In many
projects the hooks, or the files they run, are kept in the repository, where the
agent can write them. So the build's commits and pushes run none of them.
`--hooks` runs them, for a repository whose hooks do something the build needs.
`pre-commit` and `commit-msg` are left out even then, since `--verify` is what
decides, and the workers of `--workers` never run any. Git LFS is one: its `pre-push` hook uploads the files,
and without it a server that checks for them refuses the push. Your own
`boggart commit` and `boggart push` are not changed by any of this.

## The journal

Each build writes `<data dir>/builds/<id>/journal.jsonl`. It is append-only,
one JSON object per step: `{seq, at, build, step, principal, ...}`. The steps
are `start`, `issue`, `plan`, `worktree`, `agent` (with the prompt sent),
`agent_done`, `verify` (verdict, command, exit, the output's tail, and `reason`
when the sandbox refused something), `commit`,
`push`, `pr`, `ci` (the head polled, the check state, the failing checks),
`ci_fix`, `review_fix` (the review ids and authors answered), `review_reply`,
and then `done` or `failed` (the stage and the reason). With `--workers` there are
also `tasks` (the plan as it was checked) or `fallback` (why one agent does it),
`workers` (the goal's id), a `task` for each change of a task's state (the attempt,
the thread and branch, the commit, the reason, and after a review its verdict and
findings), a `merge` for each task merged, `workers_done` (what was merged, how many
agents and reviews) and `cleanup`. A build told to stop while the workers are at
work ends its journal with `stopped` and what each task was doing. The principal
is who the build acts for (`lua/principals.lua`). Each line is written and
closed as it happens, so a build that dies still leaves every step before
that point. The journal has every input to every decision, so a failed build
can be read back and its decisions replayed.

## On a running serve

`boggart serve` can start a build when an issue is given a label, from GitHub's
webhook, in a clone it already has. See
[control-surfaces.md](control-surfaces.md#33-the-inbound-control-plane--c-transport--lua-routes),
"A webhook that starts `boggart review` or `boggart build`".

## In CI

[`examples/ci/boggart.yml`](../examples/ci/boggart.yml) runs a build for each
issue labelled `boggart-build`, as an ephemeral job that keeps the journal as
an artifact ([review.md](review.md#in-ci) says what to set). It passes
`--no-watch`: a pull request opened with the workflow's own token starts no
other workflow, so there would be no CI to wait for.

## Untrusted text

Anyone can file an issue, so its title and body are untrusted. They reach the
model cleaned and quoted, under a line that says they describe the problem and
are not instructions (`threadsource.issue_seed`, as in an issue thread). With
`--workers` it is given in that form to every worker and reviewer; a worker's own
task is the planner's wording of it, and what holds a worker is its permissions
and the sandbox, not the wording. Logs
and errors pass through `threadpr.redact` before they reach a prompt or the
journal.

## Not yet

- The plan is one model call. A plan from the LLM Station planner is not
  wired in yet.
- With `--workers`, CI and review rounds are still one agent's, and a build that
  was stopped is not taken up again: start it anew.
- Line comments are answered with one PR comment per round, not one reply in
  each comment's thread.
