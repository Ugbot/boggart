# Does splitting a goal help?

`tools/goal_bench.lua` runs the same goal in three ways and compares them:

| Arm | What runs |
|---|---|
| `whole` | One agent gets the whole goal as one task. This is the baseline |
| `serial` | The goal's tasks, one agent at a time |
| `parallel` | The same tasks, several agents at once (3 unless `GOAL_BENCH_WORKERS` says otherwise) |

All three go through the code behind `POST /goals` and `/goal split` (`lua/goaltasks.lua`), with the same review, the
same `verify` command and the same skill. `serial` against `parallel` shows what working at the same time gives. `whole`
against both shows what splitting costs.

There are two goals. `software` is a small Python library written to a specification: three modules that can be written
at the same time, and a fourth that uses them. The agents also share two files, so their work can meet in a merge.
`knowledge` has no code in it: three suppliers' offers have to be read out of mails, price sheets and call notes that
correct each other, and then compared. Both are in `tools/goal_bench/`.

## Running it

```sh
BOGGART_HOME=/some/scratch/home BOGGART_SANDBOX=workspace-write GOAL_BENCH_OUT=results \
  GOAL_BENCH_ROUNDS=2 GOAL_BENCH_USD=2 boggart --model PROVIDER/MODEL --eval tools/goal_bench.lua
```

Run it from the source root, with `python3` and `git` on the `PATH`. It calls the model you name, with real cost. It
starts no new run once `GOAL_BENCH_USD` (1.00) is spent, and holds each goal to what is left of it. The amount is an
estimate from list prices, so it is only as good as the price Boggart knows for the model. `GOAL_BENCH_GOALS` and
`GOAL_BENCH_ARMS` pick a part of it. The agents work in `auto` mode unless `BOGGART_PERM_MODE` says otherwise, which is
why the example gives them a sandbox. Give it a home of its own: it leaves its threads and worktrees there.

`results/report.md` is the table and `results/runs.json` has every run with its events.

## The numbers

- **Score.** Checks that no agent sees, 69 for `software` and 48 for `knowledge`. They are written after the goal has ended
  and run on the merged result, whether or not the goal was met. The project's own `check.py`, which the agents can run,
  has examples only and says so.
- **Useful agents at once.** The time agents worked or reviewed, without the time that was lost, over the time the goal
  took. 1.0 is one agent that never waits.
- **Agent s lost.** Time spent on work that was thrown away (an attempt that failed, a task that never got in), and time
  spent on settling work that did not merge, its second review included. Work that a review sent back is gone on with, so
  it is not counted here.
- **Blocked s.** Time in which there was room for another agent and a task had to wait for another task.
- **Conflicts**, **Sent back** (by a review), **Asks** (approvals somebody would have had to answer; the bench refuses
  them) and **Needs a person** (tasks that were not merged in the end).
- **Calls**, **Tokens** and **USD** come from the model calls on record.

Times and tokens are the median of an arm's runs, counts are sums. The arms swap their order every other round, so a
slow hour at the provider does not count for one of them. Two or three rounds show whether an arm is much better. They
do not settle small differences.

## What is known so far

One round of the `software` goal with a real model, `deepseek-v4-pro`, on 2027-01-01
([every event](benchmarks/2027-01-01-split-goal.json)):

| Arm | Met | Score | Wall s | Useful agents at once | Agent s lost | Conflicts | Calls | Tokens in / out | USD |
|---|---|---|---|---|---|---|---|---|---|
| `whole` | yes | 69 of 69 | 476 | 1.00 | 0 | 0 | 27 | 968k / 64k | 0.17 |
| `serial` | yes | 69 of 69 | 614 | 0.99 | 0 | 0 | 68 | 810k / 72k | 0.21 |
| `parallel` (3) | yes | 69 of 69 | 512 | 1.04 | 324 | 3 | 110 | 1188k / 97k | 0.29 |

- **Splitting this goal did not pay.** One agent with all of it was the fastest and the cheapest, and the result was as
  good. It is a small goal: one agent does it in eight minutes.
- **Working at the same time saved a sixth of the time** the same tasks took one after another. Three agents were at work
  in the first minute and a half. After that two of them settled conflicts in the two files every task adds a line to,
  three times, and each time the work was reviewed again. The fourth task waited for all of it.
- It is one round of one goal. It shows where the time goes, and it is too little to say by how much.

In that run a conflict still meant a clean tree and an agent told to do its task again. Agents are now handed the merge
with only the conflicting lines left to settle. What that saves has not been measured. `knowledge` has no finished run
with a real model yet: the money set aside for this round ran out in its first arm.

What the test does show (`tests/goal_bench.lua`, with a stand-in model whose work is known to be right): the held-back
checks can be passed in full, one planted mistake costs one point, and three agents that change the same two files at
the same time still meet the goal without a person. That last one did not hold before the bench was written. A task used
to start from the commit the goal started from, even when other tasks were merged by then, and a conflict used up one of
its two attempts. Now it starts from the merged work, and only a failure or a review that says no counts as an attempt.

[LLM Station](station-zmq.md) is optional for a goal. `tests/goal_station.lua` runs one with Station absent, there,
down, dying in the middle of a call and refusing the call. The goal is met each time, and the agent that asked is told
what went wrong.