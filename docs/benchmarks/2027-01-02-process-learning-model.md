# Process learning with a real model, 2 January 2027

DeepSeek V4 Pro wrote a program for each of the two task families of the [process benchmark](../process-benchmark.md), and
both programs went through the whole learning cycle: every gate passed. Written once, a program then did its tasks for
less than half of what a model call per item costs. Against one call that is handed all the data, it saved little or
nothing at this size of task.

`tools/process_bench_model.lua`, seed 20261223, one run of 70 calls, $0.12 at DeepSeek's off-peak list prices: $0.66 in,
$0.022 cached and $1.98 out per million tokens, thinking counted as output.

| Family | Learning | Way | Verified | Calls | Per verified task | Learning is paid back after |
|---|---|---|---|---|---|---|
| slack | $0.048 | the learned program | 4 of 4 | 3 | $0.00035 | |
| | | a question per item | 4 of 4 | 25 | $0.00260 | 22 tasks |
| | | one question with all the data | 4 of 4 | 4 | $0.00077 | 115 tasks |
| novel | $0.043 | the learned program | 3 of 3 | 2 | $0.00137 | |
| | | a question per item | 3 of 3 | 25 | $0.00290 | 29 tasks |
| | | one question with all the data | 3 of 3 | 3 | $0.00084 | never, at this price |

- **Learning** is the model writing the program and the three observed runs the miner reads. 94% of it was writing: 43,000
  tokens of output for two programs of 25 lines, nearly all of them thinking.
- A learned program still makes one model call, for the text it ends with, and only when there is something to report.
- All three ways got every task right, so this says nothing about quality. The tasks are small: 2 to 10 items each. Both
  other ways cost more as the lists grow, and the learned program does not.

## The rules cost more than the program

The cycle can only learn from a program its miner can read ([the subset](../mining-compile.md#supported-source-lowering)).
Told nothing about that, the model wrote both programs for $0.023 in three replies; they worked, and the miner refused
them. Told all the rules, it wrote each in one reply, for $0.041 in one run and $0.086 in the next.

The programs also showed a gap, now closed: the miner did not know that a `return` ends a run. A guard clause such as
`if conflicts[1] == nil then return {conflicts = {}} end` before the last call made the run without conflicts look
impossible, and the whole family was refused with `source_correspondence_required`.

## What this is not

Two families, seven tasks, one seed, one run of the final version. The services are stubs, and the evaluation inside the
cycle uses stub models. What a program costs to write varied by a factor of four between runs, so read the break-even
points as tens of tasks, not as 22 and 29. The programs and every count are in
[the record](2027-01-02-process-learning-model.json).
