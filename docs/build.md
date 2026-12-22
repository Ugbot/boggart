# `boggart build`: a GitHub issue worked to a pull request with green CI

`boggart build <issue>` takes an open issue, has an agent change the code in a
worktree of its own until the test command passes, opens a pull request that
closes the issue, then watches the PR's checks and hands any failure back to
the agent until they pass. Code: `lua/build.lua`. Test: `tests/build_cmd.lua`
(ctest `build_cmd`).

```sh
boggart build 42 --verify "make test"              # the whole loop
boggart build <issue-url> --verify "make test" --no-watch   # stop once the PR is open
boggart build 42 --verify "make test" --dry-run    # stop after the commit: no push, no PR
boggart build 42 --verify "make test" --json       # print the result as JSON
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
   `lua/runjob.lua` child process under the fixed headless permission base,
   so nobody is asked anything. Each later turn continues the same thread
   (runjob's `thread_id`), on top of the earlier work.
5. **verify**: the `--verify` command runs in the worktree and is judged by its
   exit code. A failure goes back to the agent with the end of its output, up
   to `--local-fixes` more turns (default 2). This is the gate.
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

Exit status: 0 when the PR is open and its checks pass, or the run stopped
where `--dry-run` or `--no-watch` told it to. 1 when the build failed. 2 for a
usage error. A failed build keeps its branch and worktree, so the work can be
picked up by hand.

## The journal

Each build writes `<data dir>/builds/<id>/journal.jsonl`. It is append-only,
one JSON object per step: `{seq, at, build, step, principal, ...}`. The steps
are `start`, `issue`, `plan`, `worktree`, `agent` (with the prompt sent),
`agent_done`, `verify` (verdict, command, exit, the output's tail), `commit`,
`push`, `pr`, `ci` (the head polled, the check state, the failing checks),
`ci_fix`, and then `done` or `failed` (the stage and the reason). The principal
is who the build acts for (`lua/principals.lua`). Each line is written and
closed as it happens, so a build that dies still leaves every step before
that point. The journal has every input to every decision, so a failed build
can be read back and its decisions replayed.

## Untrusted text

Anyone can file an issue, so its title and body are untrusted. They reach the
model cleaned and quoted, under a line that says they describe the problem and
are not instructions (`threadsource.issue_seed`, as in an issue thread). Logs
and errors pass through `threadpr.redact` before they reach a prompt or the
journal.

## Not yet

- The plan is one model call. A plan from the LLM Station planner is not
  wired in yet.
- The CI home (BTEAM-15): a workflow file that runs `boggart build` as an
  ephemeral job and keeps the journal as an artifact.
- Review comments on the PR are not fed back. The serve's PR watch does that
  for threads (`docs/serve-threads-api.md`).
