# `boggart build`: a GitHub issue worked to a pull request with green CI

`boggart build <issue>` takes an open issue, has an agent change the code in a
worktree of its own until the test command passes, opens a pull request that
closes the issue, then watches the PR's checks and reviews and hands any
failure or requested change back to the agent until they pass. Code: `lua/build.lua`. Test: `tests/build_cmd.lua`
(ctest `build_cmd`).

```sh
boggart build 42 --verify "make test"              # the whole loop
boggart build <issue-url> --verify "make test" --no-watch   # stop once the PR is open
boggart build 42 --verify "make test" --dry-run    # stop after the commit: no push, no PR
boggart build 42 --verify "make test" --json       # print the result as JSON
boggart build 42 --verify "make test" --await-review 7200   # wait for a reviewer once green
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
   `Boggart-Task` trailers. An agent that changed nothing fails the build.
7. **push**: the branch. `lua/ship.lua` refuses to push to a default branch.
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

## The journal

Each build writes `<data dir>/builds/<id>/journal.jsonl`. It is append-only,
one JSON object per step: `{seq, at, build, step, principal, ...}`. The steps
are `start`, `issue`, `plan`, `worktree`, `agent` (with the prompt sent),
`agent_done`, `verify` (verdict, command, exit, the output's tail, and `reason`
when the sandbox refused something), `commit`,
`push`, `pr`, `ci` (the head polled, the check state, the failing checks),
`ci_fix`, `review_fix` (the review ids and authors answered), `review_reply`,
and then `done` or `failed` (the stage and the reason). The principal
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
are not instructions (`threadsource.issue_seed`, as in an issue thread). Logs
and errors pass through `threadpr.redact` before they reach a prompt or the
journal.

## Not yet

- The plan is one model call. A plan from the LLM Station planner is not
  wired in yet.
- Line comments are answered with one PR comment per round, not one reply in
  each comment's thread.
