# ADR: Boggart runs the thread loop itself, and its home surface is the bmux server

## Status

Proposed, 2026-12-28. The code below is on main; the decision waits for the
owner's sign-off.

## Context

[comparisons.md](../comparisons.md) §8 looked at t3code, a control surface that
drives other agents, and advised Boggart to be driven by such a surface and
never to become one. Since then Boggart has grown the loop t3code is known
for: a thread on its own worktree and branch, turns with a checkpoint each,
approvals answered from any client, a diff, a commit, a push and a pull
request. It also runs other agents (Claude Code, Codex) as Fleet rows and as
spawned children. The advice and the code disagree, and nothing said which one
is meant.

## Decision

1. **Boggart runs the whole loop.** Opening a thread, running turns in it,
   answering asks, reviewing, reverting, committing, pushing and following the
   pull request all work with Boggart alone ([threads.md](../threads.md)).
   Driving other agents is part of this, not a departure from it.
2. **The home surface is the bmux server.** `boggart serve` holds the
   workspace, the threads and the Fleet. The terminal UI, Studio, the
   `boggart thread` command and an ACP client are clients of the same HTTP
   contract ([serve-threads-api.md](../serve-threads-api.md)), and none of them
   has a route of its own that the others lack.
3. **The kernel is in this repository.** A hosted or remote web client, and
   anything that ties Boggart to one organisation's systems, is built outside
   it through the public contract and the extension points
   ([extending.md](../extending.md)). Core does not depend on any of them.

Being driven by another program stays a supported use
([driving.md](../driving.md)). The two are not alternatives: both go through
the same routes.

## Alternatives considered

- **Stay an engine and leave the surface to others.** This was §8's advice. It
  keeps the code small, but the thread, its approvals and its checkpoints need
  state that only the process running the turn has, so a surface outside would
  rebuild it by scraping.
- **A client suite of our own for each platform.** Four clients to keep in
  step. One server with a public contract lets a client be written by whoever
  needs it.

## Consequences

- A feature of the loop is a route first, then a client. A client-only feature
  is a gap.
- §8 of the comparison keeps what it learned about t3code and points here for
  the direction.
- What would change this: a thread loop that people run mostly from someone
  else's surface through ACP or HTTP. Then clients of our own would be the part
  to cut, not the server.

## Evidence

`tests/t3_loop_e2e.lua` (ctest `t3_loop_e2e`) drives the loop end to end;
`tests/serve_threads_api.lua` drives every thread route over HTTP;
`tests/turn_checkpoint.lua` covers the per-turn checkpoints and revert.
