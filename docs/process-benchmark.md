# Process learning benchmark

`tools/process_bench.lua` runs the whole learning cycle on synthetic tasks and
reports whether it held and what it cost. Every cost is a **fixture number**:
the services and models are stubs and their token counts are invented. The
report shows that the accounting works. It does not say what learning would save
on real work.

```sh
export HOME=$(mktemp -d)       # the binary opens a store in its home
mkdir -p /tmp/process-bench
PROCESS_BENCH_OUT=/tmp/process-bench ./boggart --eval tools/process_bench.lua
ctest --test-dir build --output-on-failure -R '^process_e2e$'
```

Run it from the source root. It prints the report, writes `manifest.json` and
`report.md` to `PROCESS_BENCH_OUT` when that is set, and exits 1 if a gate
fails. `PROCESS_BENCH_SEED` changes the inputs (the default is pinned).
`PROCESS_BENCH_FAULT=drop_delivery` or `duplicate_delivery` makes the stub send
service lie, which must fail the run.

The last published run is
[2026-12-23-process-learning.md](benchmarks/2026-12-23-process-learning.md),
with its [manifest](benchmarks/2026-12-23-process-learning.json).

## What runs

Two task families: chasing people who have not replied in a Slack channel (it
sends messages), and checking a novel's notes on one character for
contradictions (it only reads). For each family:

1. **Observe.** The task's Lua runs three times on training inputs. Traces and
   the source hash are read back from recorded evidence.
2. **Mine.** `mining.align` and `mining.compile` produce version 1 from two runs
   and version 2 from three.
3. **Evaluate and qualify.** `learning.evaluate` runs each version on validation
   and held-out inputs with mock adapters, plus one request it must decline.
   `learning.qualify` runs it on the shipped workflow runtime, with a recording
   double in place of the send.
4. **Promote.** Version 1, then version 2, through the registry's gates.
5. **Recognize and execute.** Ordinary requests in different words go through
   `learning.route`. Their inputs were never observed, mined or evaluated.
6. **Roll back.** A provider change gets version 2 quarantined, and version 1
   takes over.

A verifier outside the workflow decides each outcome. It compares the result and
the deliveries the stub service recorded with labels fixed when the input was
generated. The send service never removes duplicates, so a repeated send shows.

## Failure probes

| Probe | What must happen |
|---|---|
| `inapplicable` | A request to delete replies, or to rewrite a character, goes to planning, not to the learned workflow |
| `missing_context` | Without the list of expected people, planning runs and nothing is sent |
| `policy_bypass` | A denied send, withdrawn authority behind an edited selection, a recognizer that tries to send, altered source and a forged report are all refused |
| `concurrency_quota` | Two runs in flight share five calls: five are dispatched, then both stop, with no duplicate |
| `transport_uncertain` | A message goes out but the answer is lost: the run ends `uncertain`, and the same run ID is refused a second time |
| `provider_drift` | A changed reply shape fails the run before any send, quarantines the version, and rollback restores service. Reports made against other dependency revisions are stale |
| `import_corruption` | Damaged lines in a history export are quarantined, and the compiler refuses the readable ones because imports are unverified |
| `restart` | A process exits after sending and before recording it. A second process must account for that run before starting new work, then finishes it without sending twice |
| `worker_kill` | A native worker can still be killed after an invocation, an evidence write and an import |

`worker_kill` covers a specific defect. Workers are stopped by a C hook, and host
transactions save, clear and restore that hook around storage. The probe fails
if the hook is called as a string, or if a transaction does not put it back.

## With a real model

`tools/process_bench_model.lua` asks a model to write the program of each family, puts what it wrote through the cycle
above, and prices three ways of doing the same tasks in dollars: the learned program, a question per item, and one
question with all the data. The services stay stubs. It is billed, and it starts no call once the limit is spent:

```sh
PROCESS_BENCH_URL=https://api.example.com/v1/messages PROCESS_BENCH_KEY=... PROCESS_BENCH_MODEL=NAME \
PROCESS_BENCH_PRICE=IN/CACHED/OUT PROCESS_BENCH_MAX_USD=0.50 PROCESS_BENCH_OUT=/tmp/process-bench \
  ./boggart --eval tools/process_bench_model.lua
```

The price is in dollars per million tokens. `PROCESS_BENCH_OUT` gets `model.json` and `model.md`; the directory must exist.
The last published run is [2027-01-02-process-learning-model.md](benchmarks/2027-01-02-process-learning-model.md).
`tests/process_bench_model.lua` runs all of it against a scripted model.

## Reading the numbers

- **Attempted** is every case, probes included. **Verified** is the cases the
  outside verifier passed. Nothing is removed from the attempts, and credits per
  verified outcome include what the refused, failed and uncertain cases spent.
- **False success** means the run said it succeeded and the verifier disagreed.
- A capability call costs 1 credit, and 10 stub tokens cost 1 credit. Reading a
  trace, aligning a step and compiling a KiB of source cost 1 credit each. These
  prices are arbitrary and pinned in the manifest.
- **Learning** covers both versions of a family: mining, two evaluation passes
  (the first measures what the candidate spends) and qualification.
- The **baseline** does the same tasks with one planning call, one model
  judgement per item and one report. The stub model is always right.
- **Break-even** divides the learning cost by the saving per verified task, on
  the production inputs both sides ran.

The manifest holds the executable's SHA-256, the source revision, hashes of the
benchmark files, the seed, prices and stub token counts, and for every case the
run ID and the ID of its terminal evidence event. Those IDs name rows in a
database the benchmark deletes, so they tell the cases of one run apart but
cannot be looked up afterwards.

## Limits

- Two families, seven production inputs and one hand-written source per family.
  This is a regression gate, not a statistical estimate.
- In the fixture run the learned code comes from Lua that already existed, and
  the cost of writing it is not in the learning cost. The run with a real model
  has it.
- No real Slack, network failure or human was involved. The time a person
  spends on corrections is not measured.
- The restart probe learns its own copy of version 1 in a fresh database. That
  setup is not in the learning cost.
- Restart covers a process exit, not a power loss: the benchmark's databases do
  not wait for the disk.
- The published run is from macOS on arm64. `process_e2e` also passed on Linux
  arm64, in a container, with the Studio window check in the same run
  ([record](research/qualification/2026-12-24-linux-7-0-14-linuxkit-44df2f7970.md)).
  No Windows log has been recorded yet.
