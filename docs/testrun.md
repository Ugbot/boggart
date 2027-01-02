# testrun: hardened build and test runs

`testrun` is Boggart's runner for building and testing the projects an agent works on. It decides pass or fail
in code, from exit codes and parsed reports, never from words in a log. This document grows with the runner; it
describes only what is built.

Built so far:

- the spawn primitive's table form (`proc.start{argv, cwd, env, timeout_s, grace_s, out_path, out_cap}`);
- the child environment (`lua/testrun/env.lua`) and the shared secret-name patterns (`lua/secretish.lua`);
- `verify_cmd`: a skill's completion gate and every verify command as a run of this runner;
- registration, labels and the skip code for Boggart's own Lua suites (`cmake/TestRegistration.cmake`);
- the manifest, `boggart.tests.lua`: loading it as data and planning it (`lua/testrun/{init,load,dsl,plan}.lua`);
- running a plan hermetically (`lua/testrun/sched.lua`): per-step run dirs, the test environment, size-class
  timeouts, TERM then KILL on the process group, spooled output, named locks and the disk floor. Steps get raw
  statuses;
- adapters, wave 1 (`lua/testrun/adapters/{exit,ctest,pytest,tap}.lua`, `lua/testrun/junit.lua`): forced
  machine output, per-test records and trust levels;
- the verdict (`lua/testrun/{verdict,report,redact}.lua`): the rules that turn raw step results into pass, fail,
  inconclusive or infra, the `verdict.json` record (schema 1), `merged.junit.xml`, `testlog.jsonl`, one evidence
  row and a bounded summary;
- `boggart test` (`lua/testrun/cli.lua`): the runner from a shell or CI step, with the verdict as the exit code;
- the `test_run` agent tool (`lua/testrun/tool.lua`): the same runner for a model, and `test_run{criterion=N}`,
  which proves one tracker criterion;
- inferred manifests (`lua/testrun/infer.lua`): a manifest guessed for a project that declares none, and
  `boggart test --init` and `test_run{init=true}`, which write it out as a draft;
- the `test_run` permission class, the runner's verdict in a spawned child's exit contract
  (`lua/testrun/contract.lua`) and the `testrun.remote` backend registry (`lua/testrun/remote.lua`);
- events, a telemetry span and `/test` for a run that is going on (`lua/testrun/live.lua`);
- builds and suites in the OS sandbox (`lua/testrun/confine.lua`), and on Linux in a cgroup each (`lua/testrun/cgroup.lua`);
- results reused in loop mode, and runs done twice (`lua/testrun/cache.lua`);
- tests written with `bog.test` and the adapter that runs them (`lua/testkit.lua`, `adapters/boggart.lua`);
- cells of a matrix, only the suites a change touches, and the plan as a ctest file (`lua/testrun/{affected,export}.lua`).

## Spawn: `proc.start`

```lua
local proc = require("proc")

-- positional form: `cmd` under the platform shell, the parent's environment inherited
local h = proc.start("make test", 120)

-- table form
local h = proc.start{
  argv = { "ctest", "--test-dir", "build" },  -- or cmd = "a shell string"
  cwd = "/path/to/project",                    -- default: the parent's cwd
  env = { PATH = "...", HOME = "..." },        -- the child's EXACT environment
  timeout_s = 900,
  grace_s = 1,                                 -- TERM -> KILL grace (default 1)
  out_path = "/path/to/test.log",              -- spool output to this file instead of memory
  out_cap = 16 * 1024 * 1024,                  -- bytes kept in the file (default 16 MiB)
  rlimits = { cpu = 60, fsize = 1 << 30 },     -- resource limits (default: ours)
}
local r = h:wait()   -- { out=, code=, timed_out=, truncated=, out_path=, out_bytes= }
```

- `argv` runs the program directly. The program is looked up on the `PATH` in `env`. `cmd` runs under
  `sh -c` (or `cmd /c` on Windows).
- With `env` given, the child gets exactly those variables and nothing from the parent. Without `env`, the child
  inherits, like the positional form. Names may not contain `=` or NUL.
- Both forms start the child in its own process group, with stdin on `/dev/null`. On timeout the group gets
  SIGTERM; once `grace_s` has passed with any member of the group still alive, the group gets SIGKILL. A timed-out
  handle is not done until the group is gone or has been sent SIGKILL, so a descendant that ignores SIGTERM cannot
  outlive the run.
- Without `out_path`, stdout and stderr are merged in memory and capped at 16 MiB; past the cap the child is
  killed. With `out_path` they are merged into that file: the first `out_cap` bytes are written, then one line
  `[testrun] output truncated at N bytes; the rest was dropped`, and the rest is read and counted (`out_bytes`)
  but not kept. The child is not killed for its output and the Lua heap does not grow with it.
- A program that cannot be started gives code 127.
- `rlimits` takes `cpu` (seconds), `as` (address space, bytes), `nofile` (open files) and `fsize` (bytes a file may
  grow to), each a whole number above 0. The child runs `boggart exec-limits ... -- program` (`src/ljail.c`), which sets
  them on itself and becomes the program, so this process keeps its own. A limit that cannot be set runs nothing: exit
  125. Each holds for every process of the child by itself, not for their sum, and never exceeds what Boggart is held
  to. Over `cpu` a process gets SIGXCPU, and on Linux SIGKILL two seconds later; a write past `fsize` gets SIGXFSZ. A
  program that ignores those signals (Python ignores SIGXFSZ) sees the write fail instead. macOS holds no limit on
  address space and Windows none at all: what is not set is listed in `h.rlimits_unenforced`, and
  `sys.caps().rlimits` says what is. There is no process limit here: `RLIMIT_NPROC` counts a user's processes, not a run's. A
  suite can have one from its cgroup (`rlimits.pids`, "A cgroup for each step").
- `proc.run` takes either form and runs to completion. Under the scheduler it yields between polls.

## Child environment: `testrun.env`

```lua
local tenv = require("testrun.env")
local run = tenv.mkrun()                 -- <store>/testrun/<run_id>/{home,tmp,xdg/...}, mode 0700
                                         -- (nil, err when there is no store dir and no base is given)
local env, report = tenv.build{
  run = run,
  allow = { "JAVA_HOME" },               -- extra names to pass from the parent
  set = { MY_FLAG = "1" },               -- extra values
  secret_ok = { DB_TOKEN = "fake server in the suite" },  -- pass a secret-looking name on purpose
}
```

The environment is built from scratch:

| Variable | Value |
|---|---|
| `PATH`, `USER`, `LOGNAME`, `SHELL`, `TERM` | from the parent, when set |
| `SystemRoot`, `ComSpec`, `PATHEXT`, `WINDIR` | from the parent, when set (Windows) |
| names in `allow` | from the parent, unless refused (below) |
| `HOME` | `<run>/home` |
| `TMPDIR`, `TEST_TMPDIR` | `<run>/tmp` |
| `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME` | `<run>/xdg/{config,cache,data,state}` |
| `TZ` | `UTC` |
| `LANG` | `C.UTF-8`; `en_US.UTF-8` on a macOS that has no `C.UTF-8` |
| `GIT_CONFIG_NOSYSTEM` | `1` |
| names in `set` | as given, unless refused |

Refused even when listed in `allow` or `set`:

- **secret-looking names**: any name containing `KEY`, `TOKEN`, `SECRET`, `PASSWORD`, `CREDENTIAL` or `AUTH`, or
  starting with `AWS_`, `ANTHROPIC_`, `OPENAI_` or `GH_`, ignoring case. `lua/secretish.lua` holds these patterns
  and is the only place they are defined; generated tools' `os.getenv` uses the same module. A name listed in
  `secret_ok` passes, and the report records it with its reason.
- **`BOGGART_*`**, except `BOGGART_RUN_MARKER`, so a nested Boggart does not reach the parent's store.

`report.dropped` lists every parent variable that did not reach the child, as `{ name =, reason = }` with reason
`secret`, `boggart`, `not allowed` or `invalid`. It holds names only, never values. `report.passed` lists the
child's names and `report.secret_ok` the admitted secrets.

On Windows the environment is case-insensitive and `PATH` is usually stored as `Path`. There, parent names are
matched ignoring case, and an admitted name takes the allow-list's spelling, so the child sees `PATH`. Pass
`fold_case = true` or `false` to `build` to choose this yourself.

`tenv.rmrun(run.dir)` removes a run dir and returns `true` or `nil, err`. A child can leave read-only directories
behind: Go makes its module cache under `$HOME/go/pkg/mod` read-only, and a test may `chmod 500` a temp dir.
When the plain removal fails, `rmrun` gives every directory in the tree owner `rwx` and tries again. It uses
`lstat` and never follows a symlink, so nothing outside the run dir is changed.

## `verify_cmd`

### `green`

`verify_cmd.green(nil, { dir = })` is the check behind the skills that gate completion on the project's tests. It runs
them here, in loop mode with nothing reused from an earlier run, and returns `true` only when the verdict is `pass`:

- the manifest's `quick` profile, or its default selection when it declares no `quick`. A manifest that does not load is
  a failure; the guess never stands in for it;
- without a manifest, the [inferred one](#inferred-manifests), and after that `make test` for a Makefile that names no
  test target;
- with none of these, `{ unverified = true, reason = "no test command detected" }`, or `true` with `allow_unverified`.

Otherwise it returns a string. `verification failed (...)` carries the summary and the end of what each step that did
not pass printed. `verification inconclusive (...): <reason>` says why nothing was proven either way: no test ran, every
one was skipped, a program is missing, a sandbox could not be applied. `timeout` is the most any step may take.

`green(cmd)` judges by one command instead, with the same three answers.

### `run`

`verify_cmd.run(cmd, timeout_sec)` runs one command line as a run with a single suite. It:

1. admits the command exactly as a `bash` tool call (permission rules, headless policy, approvals, evidence), so a
   run the bash tool would refuse is refused here too and nothing executes. A project's plan is one such call, `cd <dir>
   && <build> && <suite>`, and one more for each step that is a shell command, with its text as it is written: on one line
   with the others, a quote or a comment in it could hide them from the rules. All are admitted before anything starts;
2. runs `cmd` under the shell where the agent's `bash` starts (its worktree, else the project root), with the
   environment above and in the [sandbox](sandbox.md#verify-commands) that `bash` runs in. What it leaves running is
   stopped;
3. removes the run dir with `rmrun`, whatever the outcome. If the dir still cannot be removed, `info.cleanup_error`
   holds the reason and the output ends with a `[testrun] run dir not removed: <dir>: <reason>` line. The
   verdict is unchanged;
4. returns `ok, output, info`. `ok` is true for a verdict of `pass`. `output` starts with the bash tool's `[exit=N]`
   header, and `info` holds `run_dir`, `dropped`, `code`, `ms`, `timed_out`, the runner's `verdict` and `reasons` and,
   when removal failed, `cleanup_error`. `sandbox_denied` says what the sandbox refused a command that failed,
   `sandbox_refused` why none could be applied: then nothing ran and `code` is 126.

The timeout defaults to 900 seconds.

Admission runs through `invoke` with `verify_cmd` as the runner, so only the bounds that runner enforces apply.
A policy that puts `limit` or `quota` obligations (other than `calls`) on `bash` is refused with
`unsupported_limit` and nothing runs. The bash tool would enforce those itself; `verify_cmd.run` fails closed
instead of running unbounded.

## Registering Lua suites

Boggart's own tests are `tests/*.lua` files run by ctest as `boggart --eval tests/<name>.lua`. A file that nothing
runs is a test that cannot fail, so configure checks that every one is accounted for
(`cmake/TestRegistration.cmake`, called at the end of `CMakeLists.txt`):

- a **suite** is registered as a ctest test with the file's name, usually one `list(APPEND BOGGART_LUA_SUITES <name>)`
  line;
- a **helper** (a fixture or shared code that suites load with `dofile`) is listed by file name in
  `tests/HELPERS.txt`, one per line, `#` for comments;
- a suite registered only on some hosts (Studio built, UNIX only, a program installed) is declared with
  `boggart_declare_lua_suites(<name>...)` next to its registration, so configure on other hosts still passes.

Configure fails, naming each file, when a `tests/*.lua` is none of these, when `tests/HELPERS.txt` lists a file
that does not exist or that is also registered, or when a declared or labelled name has no file.

Every registered Lua suite gets:

| Property | Value |
|---|---|
| `SKIP_RETURN_CODE` | `77`: a suite that exits 77 (`os.exit(77)` or `return 77`) is reported Skipped, never Passed or Failed |
| `LABELS` | `quick;gate` by default: hermetic, no network, no keys, fast |
|  | `gate` for slow suites (`bench_control_unix`, `proc`, `stream_timeouts`) |
|  | `live` for probes that need a network, a key or an installed program; these are in neither `quick` nor `gate` |
|  | `slow` for suites that take minutes (`testrun_exec_slow`, `testrun_control_long_suite`, about two each); in neither `quick` nor `gate` |
|  | `host` as well, for suites that cannot pass inside a sandbox (`HOST` in the `boggart_finish_lua_suites` call). Boggart's own profile `sandboxed` is `quick` without them |
|  | `threads` as well, for the suites whose code hands work between threads, given by name at the end of `CMakeLists.txt`. The thread sanitizer runs these (`docs/perf-hardening-plan.md`) |
| `TMPDIR` | `/tmp/bt-<build>/<name>`, a directory of its own, short enough for a Unix socket whatever `TMPDIR` ctest was started with. `os.tmpname()` makes its files there |
| `BOGGART_TEST_SHORT_TMP` | `/tmp/bt-<build>/<number>`, a second directory of its own with a shorter path, for the sockets of a server (`tests/scratch_guard.lua`) |
| `FIXTURES_REQUIRED` | `leftovers`: see below |
| `ENVIRONMENT` | not `live`: `HOME=<build>/testhome/<name>` (unless the suite sets `HOME` itself) and `CLAUDE_CONFIG_DIR=` empty, so no suite reads the host's MCP servers or plugins; `ANTHROPIC_BASE_URL` unset (unless the suite sets it), so no suite follows the shell to another endpoint; `BOGGART_HOME` unset the same way, so an exported one does not put every suite in one data directory |

The build keeps `<build>/testhome/` between runs, so a suite's saved state (sessions, triggers, kv) is still there
the next time it runs. A suite whose checks need an empty store is listed under `FRESH` in the
`boggart_finish_lua_suites` call: a setup test, `<name>_fresh_home`, empties `<build>/testhome/<name>` before every
run, and ctest pulls it in whenever the suite is selected (`-R <name>`, `-L quick`). `control` is one: the session its
fired `narrow` trigger creates is still in the store on the next run, which expects zero sessions.

```sh
ctest --test-dir build -L quick      # hermetic Lua suites
ctest --test-dir build -L gate       # quick plus the slow ones
ctest --test-dir build -N -L live    # list the live probes
ctest --test-dir build -L slow       # the minutes-long suites
```

A test that is not a Lua suite (a C test, a script) is labelled at the end of `CMakeLists.txt`: `quick;gate`, or
`gate` for the ones that take seconds (`_gate_only` there). `tests/test_registration.lua` fails on a test without a
label, because neither `-L gate` nor `boggart test` would run it. Boggart's own profile `full` is every test but the
`live` ones: what a commit must pass before it lands.

A label that matches nothing makes ctest exit 0 with no tests run. A gate must check that tests ran, not only
the exit code.

Live probes, each skipping with 77 when its precondition is missing:

| Suite | Needs |
|---|---|
| `provider_claude_loader` | `BMUX_CLAUDE_PROBE` set to an installed Claude executable; runs its `Setup` hooks, no model turn |

Every run ends with the test `leftovers` (`tests/leftovers.lua`), whatever was selected: ctest starts
`leftovers_begin` first and `leftovers` last. It fails when a test left a process running, naming the test, the
process and its command, and stops it. It also fails when a checkpoint's throwaway index (`bog-snap-*`) is still in a
test's `TMPDIR`. Then it removes the run's temporary directories.

No test makes a path in `/tmp` itself. A file goes under `sys.tmpdir()` or `HOME`. A Unix socket needs a path of at
most 91 bytes, so a suite asks `tests/scratch_guard.lua` for its directory: `.dir("name")` makes one under `TMPDIR`, or
in a shorter place when `TMPDIR` is too long, and calling it (`("name")`) also stops the servers the suite starts, even
when the suite is killed. `tests/test_registration.lua` fails a test that names a path in `/tmp`; text that is only
data, such as a path given to a parser or a policy, is listed there by file. `ctest -V -R '^NAME$'` lists what
appeared in `/tmp` while `NAME` ran.

`tests/test_registration.lua` checks all of this: it reads the build tree with `ctest --show-only=json-v1`, and it
configures a scratch project that includes the same module to show that an unlisted file fails configure and that
exit 77 is reported Skipped.

## Manifest: `boggart.tests.lua`

A project declares how it is built and tested in `boggart.tests.lua` at its root, committed and reviewed like code.
It sits at the root, not under `.boggart/`: Boggart's `.gitignore` ignores every `.boggart/` directory (the runtime
store), and git cannot re-include a file under an ignored directory. The root file follows the `premake5.lua` and
`xmake.lua` convention.

```lua
project "invoice-svc" {
  env_allow = { "CARGO_HOME", "RUSTUP_HOME" },
  protect   = { "tests/**", "conftest.py" },
}

build "debug" {
  cmd = { "cargo", "build", "--locked", "--tests" },
  inputs = { "src/**", "Cargo.lock" },
  size = "medium",
}

suite "unit" {
  adapter = "nextest", needs = { "debug" }, args = { "--profile", "ci" },
  size = "medium", labels = { "quick", "gate" }, min_tests = 1, retries = 2,
}
suite "guard" { adapter = "exit", cmd = { "make", "lint-violation-fixture" }, expect = "fail", labels = { "gate" } }

when { "os:macos" } { suite "unit" { env = { DYLD_FALLBACK_LIBRARY_PATH = "${run.home}/lib" } } }
when { "tier:asan" } { build "debug" { env = { RUSTFLAGS = "-Zsanitizer=address" } }, timeout_mult = 3 }

profile "quick" { labels = { "quick" }, retries = 0 }
profile "gate"  { labels = { "gate" }, flaky = "inconclusive", no_tests = "fail" }
```

```lua
local testrun = require("testrun")
local m, err, kind = testrun.load("/path/to/project")     -- reads boggart.tests.lua
local p, perr = testrun.plan(m, { profile = "gate" })      -- also host = {os=}, cell = {os=, arch=, tier=}
```

### Inferred manifests

A project with no `boggart.tests.lua` still gets a run: `testrun.infer(root)` guesses a manifest from the files at
the root and loads it through the same loader, with `source_kind = "inferred"`.

```lua
local m, err, kind = testrun.infer("/path/to/project")   -- kind "none": nothing to infer from
local path, err = testrun.init("/path/to/project")       -- writes boggart.tests.lua; never overwrites one
```

The first match wins. `verify_cmd.detect_test` returns the same guess as one shell command:

| At the root | Inferred |
|---|---|
| `CMakeLists.txt` | builds `configure` (`cmake -S . -B build`, only when there is no `build/`) and `build` (`cmake --build build`); suite `ctest` (`ctest --test-dir build`) needing both |
| `Cargo.toml` | suite `cargo` (`cargo test`) |
| `go.mod` | suite `go` (`go test`) |
| `package.json` | suite `vitest` when it depends on vitest, `jest` when it depends on jest and jest-junit, else `npm test --silent` on the `exit` adapter |
| `pyproject.toml`, `setup.py`, `pytest.ini` | suite `pytest` (`python3 -m pytest`) |
| `Makefile` with a `test:` target | suite `make` (`make test`) on the `exit` adapter |
| `tests/` | suite `pytest` (a guess) |

A Makefile without a `test` target infers nothing, since `make test` there can only fail; `verify_cmd` still tries it.

An inferred manifest is a guess, so it proves less than a declared one:

- the plan stamps every build and suite `trust = "inferred"`, the weakest level, so a profile with any
  `require_trust` holds its passes back, and the verdict's `manifest_source` is `inferred`;
- in gate mode it is **inconclusive** (exit 2) with the reason "no tests declared", and `testrun.test` runs
  nothing. `testrun.verdict` applies the same rule to a run made some other way;
- in loop mode it runs like any other plan.

`testrun.init(root)` (and `boggart test --init`, and the `test_run{init=true}` tool call) writes the inferred text to `<root>/boggart.tests.lua`, with a
header saying it is a draft to review. It checks the text loads first and never overwrites an existing manifest.
The written file plans the same builds and suites as the inference; once committed, it is declared and counts in
gate mode.

### Loading is data only

The manifest is compiled as text (binary chunks are refused) with the chunk name `@tests:<root>`, in an environment
that holds only:

- the verbs `project`, `build`, `suite`, `when` and `profile`;
- bounded copies of `string`, `table` and `math`, the same ones generated tools get. `math.random` is refused, so a
  manifest gives the same plan on every load, and string patterns may not use repetition (`*`, `+`, `-`, `?`);
- `host`, read-only: `os` (`macos`, `linux`, `windows`), `shell_kind`, `path_sep`, from `sys.caps()`;
- `ipairs`, `pairs`, `select`, `type`, `tostring`, `tonumber`, `error`, `assert`, `rawequal`, `rawlen`.

The plan must be the same in every process, and Lua seeds its string hash per process, so table order is not stable
from one run to the next. `pairs` therefore walks keys in sorted order (numbers, then strings, then booleans) and
refuses a table, function or other reference key, whose only identity is an address. `next` is not available, and
`tostring` refuses a table or function for the same reason.

Any other global (`io`, `os`, `require`, `load`, `dofile`, `pcall`, ...) is an error naming it, and so is assigning
a global (use `local`). The chunk runs under `tools.bounded_call`, the instruction and memory budget generated tool
bodies run under, with the manifest's own limits (`testrun.LIMITS`): 20 million instructions, 64 MB of allocation,
10 seconds of wall time, 1 MiB of source. The deadline covers what the instruction count cannot see: time spent
inside one C call, such as `string.find` over a 16 MiB string. An infinite loop or an overrun deadline fails with kind
`timeout`; an allocation storm or a native size bound (`("x"):rep(20e6)`) with kind `resource`. The kind comes from
the limit that stopped the chunk, so `error("allocation budget ...")` in a manifest is still `runtime`.

`testrun.load(root)` reads `<root>/boggart.tests.lua` only when it is a regular file. A symlink is followed only when
it resolves inside the root.

The verbs only record declarations. Loading runs nothing and reads nothing, so listing a manifest is safe on any
checkout.

| Verb | Fields |
|---|---|
| `project "<name>" {...}` | `env_allow` (variable names), `protect` (globs), `caches` (directories outside the project), `matrix` (`os`, `arch`, `tier`) |
| `build "<name>" {...}` | `cmd`, `inputs`, `outputs`, `size`, `env`, `timeout_s` |
| `suite "<name>" {...}` | `adapter`, `cmd`, `args`, `needs` (build names), `files`, `size`, `labels`, `min_tests`, `retries`, `locks`, `network` (`none`, `localhost`, `any`), `expect` (`pass`, `fail`), `env`, `timeout_s`, `rlimits` (`cpu`, `as`, `nofile`, `fsize`, `pids`), `inputs` |
| `profile "<name>" {...}` | `labels`, `retries`, `select` (`all`, `affected`), `flaky` (`inconclusive`, `fail`), `no_tests` (`fail`, `inconclusive`), `require_trust` (`parsed`, `exit_only`, `shell`, `inferred`), `shuffle`, `sandbox` (`none`, `best`, `required`), `timeout_mult` |
| `when { "<key>:<value>", ... } { decls..., setting = v }` | conditions `os:`, `arch:` and `tier:`, `!` to negate; setting `timeout_mult` |

`size` is `small`, `medium`, `large` or `enormous`. An unknown field, a wrong type, a name declared twice or a verb
left without its body (`suite "x"` alone) is a load error.

### What the runner applies

No field is accepted and then ignored. Each is either acted on, or, when a manifest declares it, listed in the
verdict's `unenforced` with the reason (`testrun.dsl.ENFORCEMENT`; `tests/testrun_enforce.lua` checks every field
has a rule):

| Field | What happens |
|---|---|
| `project.env_allow` | passed through to every step (Running a plan) |
| `project.protect` | the guard on an agent's writes, and the hashes in the verdict's `protected` (Protected paths) |
| `build.cmd`, `size`, `env`, `timeout_s` | run as described under Running a plan |
| `project.caches`, `build.outputs` | where a confined step may write (Confinement); **unenforced** when nothing was confined |
| `suite.inputs`, `build.inputs` | what a result kept for loop mode depends on (Reusing a result); a suite's are **unenforced**, with the reason, when its result cannot be reused |
| `suite.adapter`, `cmd`, `args`, `needs`, `size`, `env`, `timeout_s`, `locks` | the scheduler |
| `suite.labels` | profile and `--label` selection |
| `suite.min_tests`, `expect` | the verdict rules |
| `suite.retries`, `profile.retries`, `profile.flaky` | retries and the `flaky` rule |
| `suite.network` | `none` and `localhost` confine the suite (Confinement); **unenforced**, with the reason, where the OS did not hold it. `any` is the host's network |
| `suite.rlimits` | the scheduler, through `proc.start`; a suite one of them killed is `error`, not a failure. `as` is **unenforced** on macOS, `pids` wherever the step had no cgroup to hold it, and all of them on Windows |
| `suite.files` | with `inputs`: files the suite depends on (Reusing a result, Affected selection); with the `boggart` adapter, what it runs; else **unenforced**: nothing reads it |
| `project.matrix` | the cells (Matrix); a run is one of them, so the others are listed as **unenforced** |
| `profile.labels` | selection |
| `profile.select` | `all` is what every run does; `affected` leaves out what a change does not touch in loop mode (Affected selection), and is **unenforced** where every suite ran |
| `profile.no_tests`, `require_trust` | the verdict rules |
| `profile.shuffle` | the seeded start order |
| `profile.sandbox` | `best` and `required` confine every step, `none` no step (Confinement). Where there is no sandbox `required` is infra and nothing starts, and `best` runs, which the record's `sandbox` says |
| `profile.timeout_mult`, `when` `timeout_mult` | the timeout multiplier |

**Commands.** A list is an argv and runs the program directly. A string runs under `sh -c` and the plan stamps it
`trust = "shell"`, because what it does depends on a shell's parsing.

**Tokens.** Strings in `cmd`, `args`, `env` values, `files`, `inputs` and `outputs` may use a fixed set of tokens:
`${root}`, `${run.home}`, `${run.tmp}`, `${run.out}`, `${cell.os}`, `${cell.arch}`, `${cell.tier}` and `$TEST_REPORT`. Any other
`${...}` is a load error, including a shell-style `${HOME}`: in a shell command write `$HOME`. `%{...}` means
nothing and stays as written; no Lua is ever evaluated from a string. The plan keeps tokens as written;
`testrun.expand(s, vars)` substitutes them by plain text.

**`when`** marks the declarations in its body as conditional. It holds no state, so nothing declared after the block
is affected. Nested `when` blocks need all their conditions. In a plan, a conditional declaration whose conditions
hold is merged over the declaration of the same kind and name (`env` merges by key, other fields are replaced), or
stands alone if there is none.

### The plan

`testrun.plan(m, opts)` returns plain data:

| Field | Meaning |
|---|---|
| `schema` | `1` |
| `builds`, `suites` | in declaration order; each with `name`, its fields, and `argv` and `trust` from `cmd` |
| `profile` | the selected profile, when `opts.profile` was given |
| `selection` | `{ suites, labels, tests }` as given in `opts.suites`, `opts.labels` and `opts.tests`, when any was |
| `settings` | `when` settings that apply (`timeout_mult`) |
| `host`, `cell` | what the plan was resolved for; `opts.cell` is `{ os, arch, tier }` or the name of a cell of the matrix; `cell.os` defaults to the host's |
| `manifest_digest` | sha256 of the manifest source |
| `plan_digest` | sha256 of `testrun.encode(plan)` without this field |

A profile selects the suites carrying any of its labels and only the builds they need. `opts.suites` (names) and
`opts.labels` then narrow that selection further, never widen it, and the builds are cut to what is left;
`opts.tests` (`{ [suite] = { test id, ... } }`, what `tracker prove` passes) sets the suite's `select_tests`, and the
scheduler adds the adapter's filter (`select(ids, argv)`: ctest `-R`, pytest `-k`, go `-run`, nextest `-E`) so
only those tests run; an adapter with no `select`, or a suite whose own args already filter, runs whole; a name in
`opts.suites` that is not declared for this host and cell is a plan error, so a typo is not an empty run. A suite with no `adapter`,
an `exit` or `tap` suite with no `cmd`, a build with no `cmd`, a `needs` naming a build that is not declared for this host
and cell, and an unknown profile are plan errors. The same manifest planned for the same host, cell and profile
gives a byte-identical `testrun.encode` and the same digests.

## Running a plan: `testrun.run`

```lua
local res = testrun.run(p, {
  jobs = 4,             -- suites at once (default 1)
  mode = "loop",        -- "loop" (TERM->KILL grace 1 s) or "gate" (10 s)
  base = dir,           -- default <store>/testrun
  seed = 1234,          -- TEST_RANDOM_SEED (default random, recorded in res.seed)
  timeout_mult = 2,     -- multiplies the size classes
  disk_floor = 2 ^ 31,  -- bytes that must be free under base (default 2 GiB)
  out_cap = 2 ^ 24,     -- bytes of output kept per step (default 16 MiB)
})
```

1. **Disk floor.** Free space under `base` is checked before anything else. Below the floor, `res.status` is
   `infra` with a reason naming the disk, every step is `not_run`, and no run dir is created.
2. **Builds** run one at a time, in declaration order.
3. **Suites** run in declaration order, up to `jobs` at once. A suite starts only when every name in its `locks`
   is free: a lock is held by one suite at a time, so two suites with `locks = { "port:5432" }` never overlap. A
   suite whose `needs` names a build that did not pass is `not_run`, and its reason names the build. When the
   profile sets `shuffle = true`, suites start in a permutation of declaration order drawn from the run's seed
   (the same seed gives the same order, so `--seed` replays it), recorded in `res.order`.
4. **Retries.** Retries are the profile's `retries` when it sets one, else the suite's, else 0. When the adapter can
   select single tests (`select`: ctest, pytest, go, nextest) and at most 20 (`sched.RERUN_TESTS`) failed, only the
   failed tests run again: after every suite has ended, each in a process of its own (`<suite>+2.1`, ...), one at a
   time, with the run's seed, until it passes or the retries run out. The step's `reruns` lists them (`test`,
   `attempt`, `status`, `dir`, `log`, `ran`: the tests that process really ran). Otherwise (another adapter, a
   timeout, a suite whose own args filter) the whole suite runs again. A suite with `expect = "fail"` is not retried, nor is an `error`,
   `skip` or `no_tests` (running the same thing again does not cure them). Each attempt gets its own dir,
   `<suite>+2`, `<suite>+3`, ..., so the failed attempts' logs and reports stay. The step keeps the last
   attempt's result, the earlier ones in `attempts` (`attempt`, `status`, `reason`, `code`, `ms`, `dir`, `log`,
   `counts`), and `flaky = true` when it passed after failing, with `flaky_level` `test` (each failed test passed
   when rerun alone) or `suite` (rerun whole). A test that failed and then passed has the status `flaky` and is
   counted there, not under `pass`; when a suite rerun whole cannot say which of its tests failed (a timeout), all
   of them are. See "Flakes and the ratchet".

Each step runs in its own directory, `<base>/<run_id>/<cell>/<suite>` (builds: `<cell>/+build/<name>`), with the
cell `os[-arch][-tier]` and `:` in a name written as `~`:

| Path | Holds |
|---|---|
| `home/`, `tmp/`, `xdg/{config,cache,data,state}/` | the step's `HOME`, `TMPDIR`, `XDG_*`; removed when the step ends |
| `out/` | `TEST_UNDECLARED_OUTPUTS_DIR`, `${run.out}`; kept |
| `report/` | `TEST_REPORT` (`report/junit.xml`) and `TEST_PREMATURE_EXIT_FILE` (`report/premature_exit`); kept |
| `test.log` | stdout and stderr, merged and capped; kept |

The environment is the one `testrun.env.build` gives (above), with the adapter's extra names and the project's
`env_allow` passed through under the same refusals, the step's `env` (tokens expanded), and:

| Variable | Value |
|---|---|
| `TEST_REPORT`, `XML_OUTPUT_FILE` | `<step>/report/junit.xml` |
| `TEST_RANDOM_SEED` | the run's seed |
| `TEST_TIMEOUT` | the step's time limit in seconds |
| `TEST_ENDS_NS` | when that time is up, by the machine's monotonic clock (`uv.hrtime()`), so a program that was slow to start knows what it has left |
| `TEST_PREMATURE_EXIT_FILE` | `<step>/report/premature_exit` |
| `TEST_UNDECLARED_OUTPUTS_DIR` | `<step>/out` |
| `SOURCE_DATE_EPOCH` | `opts.source_date_epoch`, default `315532800` (1980-01-01) |
| `BOGGART_RUN_MARKER` | the step's own dir, `<base>/<run_id>/<cell>/<suite>`, the only `BOGGART_*` name a step sees; unique per run, so two runs at once that share a run id never sweep each other's steps |

A step's `env` cannot set the run-dir paths or these variables; such names are listed in `env_dropped` with
reason `reserved`. It may set `TZ` and `LANG`.

A build runs `cmd` followed by `args`; a suite runs the command its adapter builds (see Adapters), in the project
root, with stdin on `/dev/null`. A suite naming an adapter that is not built yet is `error` with a reason naming
it.

**Timeouts.** A step's timeout is its `timeout_s`, or else its size class, times every multiplier that applies
(the `when` settings, the profile and `opts.timeout_mult`):

| `size` | Seconds |
|---|---|
| `small` | 60 |
| `medium` (the default) | 300 |
| `large` | 900 |
| `enormous` | 3600 |

On timeout the step's process group gets SIGTERM, then SIGKILL after the grace (1 s in loop mode, 10 s in gate
mode). A step that times out is `timeout`, never `pass`. When any step ends, a process still left in its group
(a backgrounded child, a daemon) is killed and `group_killed` is set.

**Stray sweep.** A process that left the group (`setsid`, a double fork, a daemon) survives the group kill, so
after it the runner looks for this user's processes that still belong to the step: ones whose environment holds
the step's `BOGGART_RUN_MARKER`, whose working directory is under the step's dir, or that hold a file under it
open, or (macOS) that holds the other end of the step's stdout or stderr, which a backgrounded child inherits.
Each is killed with SIGKILL and listed in the step's `stray_killed` (`{ pid, name, via, in_group }`, `via` being
`marker`, `cwd`, `fd` or `stdio`; one still in the group is
named there too and dies with it). In gate mode a step that left anything running, in its group or out of it, is
`error` whatever it exited with (a timeout stays `timeout`): a suite that leaves a daemon behind has not finished. A process started outside the run
is never touched. `sys.marked_procs(marker, dir)` (src/lsys.c) does the finding:

- Linux reads `/proc/<pid>/environ`, `/proc/<pid>/cwd` and `/proc/<pid>/fd`. Run on Linux arm64 and x86_64
  (Ubuntu 24.04 containers, December 2026): `testrun_exec` passes, sweep included. The `fd` check needs the
  runner itself to leak nothing: a suite that inherited another step's open log was taken for that step's stray
  and killed, so `io.open`, `io.popen` and `io.tmpfile` now open their files close-on-exec (`lua_patches`).
- macOS uses `proc_listallpids`, `sysctl(KERN_PROCARGS2)` for the environment, `PROC_PIDVNODEPATHINFO` for the
  cwd and `PROC_PIDLISTFDS` + `PROC_PIDFDVNODEPATHINFO` for open files. Spike result (macOS 26.6, Apple
  silicon): all of these answer for the caller's own processes without root, but `KERN_PROCARGS2` leaves the
  environment out for Apple platform binaries (`/bin/sleep`, `/usr/bin/perl`), so the marker finds a Homebrew
  `python3` and misses `/bin/sleep`. The step's stdout and stderr are libuv socketpairs, and
  `PROC_PIDFDSOCKETINFO` gives each socket's peer, so a child still holding the step's end is found that way; the
  cwd and open-file checks catch the rest.
- Windows has no sweep.

Known gap: a daemon that clears its environment, `chdir`s out of the run dir and closes or redirects its fds is
not found, except on Linux where the step has a cgroup ("A cgroup for each step").

**Results.** `res` holds `run_id`, `dir`, `cell`, `mode`, `jobs`, `seed`, `disk_floor`, `disk_free`, `status`
(`ok` or `infra`), `reason`, `ms`, and `builds` and `suites` in declaration order. Each step has `name`, `kind`,
`status`, `reason`, `dir`, `log`, `argv`, `trust`, `timeout_s`, `code`, `timed_out`, `pgid`, `group_killed`,
`stray_killed`, `ms`,
`out_bytes`, `out_truncated`, `env_dropped`, `premature_exit`, `marker` and, when removal failed,
`cleanup_error`. A suite its adapter read also has `tests`, `counts` and `parse` (see Adapters). Step statuses
are raw facts:

| Status | Meaning |
|---|---|
| `pass` | exited 0 |
| `skip` | exited 77 |
| `fail` | exited with any other code |
| `timeout` | killed at its timeout |
| `error` | could not start, had no command to run, or its adapter could not believe its report |
| `no_tests` | its adapter read a report with nothing in it |
| `infra` | its adapter's tool cannot do the job here (ctest older than 3.21, cargo without nextest) |
| `not_run` | the disk floor, or a build it needs did not pass |

What they add up to (pass, fail, inconclusive, infra) is decided by the verdict rules (see Verdict). A `pass`
here says only that the process exited 0.

Each step also records `env_digest` (see Verdict) and `secret_ok`, the secret-looking names it was given on
purpose.

Under a coroutine `testrun.run` yields `"proc"`, so `lua/sched.lua` keeps other agents running; off one it drives
the uv loop itself.

### A cgroup for each step

On Linux with cgroup v2 a step starts in a cgroup of its own, when this user may add one to the runner's (`lua/testrun/cgroup.lua`).
A process cannot leave it by leaving its session, clearing its environment and changing directory, so what the sweep
of `/proc` misses is found there, or in a group it made below, listed in `stray_killed` with `via = "cgroup"` and killed
with the group. A step that cannot join its group does not run: it is an `error`. A user may add one in a `systemd-run --user --scope`, a user service or a container with its own cgroup; in a plain login session
usually not, and then the sweep is all there is.

`rlimits = { pids = 64 }` limits the processes and threads of the suite together. One that hits the limit is an `error`,
whatever it exited with. The kernel gives this limit only to children of a cgroup that has no process itself: the
runner moves itself one down when it is alone there, and otherwise the limit is listed as `unenforced`. It is alone in
`systemd-run --user --scope ./boggart test`, and not when a shell or `ctest` starts it in the scope. There is no limit
by default, since a JVM or Node suite passes 64 threads easily.

An unconfined step can move itself to another cgroup of the same user. A confined one cannot: it may not write there.

`tests/testrun_cgroup.lua` has the cases. Where there is a systemd user manager it runs them on the kernel, in a scope of
its own that holds 500 processes; elsewhere it checks the runner's side against a directory that stands in for the
kernel's. They ran on Linux 7.0 (arm64, Landlock ABI 8) in the container that
[research/qualification](research/qualification/README.md#a-real-systemd-unit) describes. Kernels before 6.11 count a hit
limit differently and those before 5.14 have no `cgroup.kill`; neither has been tried.

## Adapters

A suite's `adapter` says how its tool is run and how its result is read (`lua/testrun/adapters/`). Each adapter
has `argv(suite, ctx)`, which builds the command and forces machine-readable output, and
`parse(report, code, suite)`, which turns the report and exit code into per-test records
`{ id, status, ms, message }` with `status` one of `pass`, `fail`, `skip`, `error`.

| Adapter | Command | Reads | Trust |
|---|---|---|---|
| `exit` | `cmd` + `args` as written | the exit code: 0 pass, 77 skip, else fail; one record named after the suite | `exit_only` |
| `ctest` | `cmd` (default `ctest`) `--no-tests=error --output-junit $TEST_REPORT` + `args` | the JUnit report | `parsed` |
| `pytest` | `cmd` (default `python3 -m pytest`) `-p no:cacheprovider -p no:rerunfailures -p no:flaky --junitxml=$TEST_REPORT` + `args` | the JUnit report | `parsed` |
| `tap` | `cmd` + `args` as written | the TAP stream in the step's output | `parsed` |
| `go` | `go test -json -count=1` + `cmd`'s flags + `args` (default `./...`) | the test2json events in the step's output | `parsed` |
| `nextest` | `cmd` (default `cargo nextest run`) `--config-file <report>/nextest.toml --profile default --retries 0 --no-fail-fast` + `args` | the JUnit report, at `report/nextest/default/junit.xml` | `parsed` |
| `cargo` | `cmd` (default `cargo test`) + `args` | the exit code, like `exit` | `exit_only` |
| `vitest` | `cmd` (default `npx vitest run`) `--reporter=junit --outputFile=$TEST_REPORT --retry=0` + `args` | the JUnit report | `parsed` |
| `jest` | `cmd` (default `npx jest`) + `args` + `--ci --reporters=default --reporters=jest-junit`, with `JEST_JUNIT_OUTPUT_FILE=$TEST_REPORT` | the JUnit report (needs `jest-junit` in the project) | `parsed` |
| `busted` | `cmd` (default `busted`) `-o <report>/busted_json.lua` + `args` | the handler's JSON object, the last line of the step's output that decodes to one | `parsed` |
| `boggart` | `cmd` (default the running Boggart) `--eval <report>/boggart_files.lua`, over the suite's `files`; `args` are `#tag`s | the JUnit report the files' cases make | `parsed`; `exit_only` when a file does not use `bog.test` |

Wave 2 (`go` to `busted`) in brief; each adapter file's header has the details and the tool version its fixtures
come from (all recorded from the real tools, `tests/fixtures/testrun/README.md`):

- **go**: one record per test and subtest, id `<package>::<test>`. `-count=1` turns the test cache off. A test
  with no outcome is `error`; a package that failed outside any test is one `error` record, `<pkg>::(build)` when
  the test binary did not compile. `-count`, `-failfast`, `-exec`, `-toolexec`, `-c`, `-o`, `-list`, `-args` are
  refused; `GOFLAGS` in the environment lowers trust to `exit_only`. A package with no test files is not a test.
- **nextest** takes its JUnit path from a config file, so the adapter writes one per step (retries 0, the store
  dir under `report/`) and passes it with `--config-file`, which replaces the project's `.config/nextest.toml`.
  An `#[ignore]`d test is a skip (`report-skipped = "ignored"`; an older nextest warns about that key and leaves
  such tests out). Exit 101 (the build failed) is one `error` record, exit 4 `no_tests`. `<flakyFailure>`/`<rerunFailure>` entries
  are `error`. `--config-file`, `--tool-config-file`, `--profile`/`-P`, `--retries` and the archive options are
  refused; `NEXTEST_PROFILE`/`NEXTEST_TOOL_CONFIG_FILE` lower trust.
- **cargo**: stable `cargo test` has no per-test machine output (libtest's JSON needs `-Z unstable-options`), so
  it is `exit_only` and a profile with `require_trust = "parsed"` gets an inconclusive pass. Use `nextest`.
- **`RUSTUP_HOME`** (`nextest`, `cargo`): when it is not set, a step gets `~/.rustup` of the real home if that
  exists, because rustup cannot find a toolchain from the step's private HOME. `CARGO_HOME` is not filled in, as
  it can hold a registry token: set it, and it passes through, to share the crate cache.
- **vitest** and **jest** read JUnit; `--retry=0` beats a config's `test.retry`, but a retry set inside a test
  file (Vitest's `{ retry }`, Jest's `retryTimes`) does not show in either report. Watch mode, `--changed`,
  `--onlyFailures`, snapshot updates (`-u`), other configs and shards are refused. Jest's `args` go before its
  reporter flags: `--reporters` takes a list, and a path after it would be loaded as a reporter. Both tools exit 1
  when nothing matches and still write an empty report, which is `no_tests`.
- **busted**: successes, failures, errors and pendings become pass, fail, error and skip; a spec file that does
  not load is an `error` record named after it. The adapter writes its own output handler, because busted 2.3.0's
  `json` one prints no report at all when a spec has a `pending()` block. `-o`, `--repeat`, `--run` and `--config-file` are refused.

An adapter's own environment values (jest's `JEST_JUNIT_OUTPUT_FILE`) take the same tokens as a suite's `env`.

**Trust.** Every suite result is stamped with the weakest trust that applies, strongest first: `parsed` (per-test
records from a machine report), `exit_only` (the exit code and nothing else), `shell` (the command was a string
run by `sh -c`), `inferred` (Boggart guessed the manifest). A parsing adapter that finds no report stamps
`exit_only`. The flags are forced after the suite's `cmd` and before its `args`, so a parsing adapter's `cmd` must
be an argv list; a shell string is an error.

**Owning the command line.** At trust `parsed` the adapter owns the whole command line, because a report cannot
show what ran before it: ctest's JUnit report has one testcase per test even when `--repeat until-pass` ran a
flake three times, and a CTest test preset (`--preset`) whose `execution.repeat` does the same leaves no trace in
the report either. So every arg in the suite's `args`, and in its `cmd` after the program (a `cmd` arg is named by
its argv position, the program being 1), falls into one of three groups:

- *Refused*: the arg would undo a forced flag, rerun tests behind the runner's back, or pull options in from
  somewhere the runner cannot see. The suite does not start and the step is `error`, naming the arg. For ctest:
  `--output-junit`, `--no-tests`, `--repeat`, `--repeat-until-fail`, `--rerun-failed`, `--preset`/`--test-preset`,
  `--list-presets`, `-S`/`-SP` scripts, dashboard modes (`-D`, `-M`, `-T`, `--dashboard`, `--extra-submit`),
  `-F`, `--build-and-test`, and `@file` response files. For pytest: `--junitxml`/`--junit-xml`, `--reruns`,
  `--reruns-delay`, `--only-rerun`, `--force-flaky`, `--max-runs`, `--lf`/`--last-failed`, `--ff`/`--failed-first`,
  `--nf`/`--new-first`, `--sw`/`--stepwise`, `--cache-clear`, `-p` loading `rerunfailures`, `flaky` or
  `cacheprovider`, and `@file` argument files. An option that takes a value and has none at the end of `cmd` is
  refused too, since it would swallow the first forced flag.
- *Understood* (ctest): selection (`-R`, `-E`, `-L`, `-LE`, `-U`, `-I`, `-C`, `--test-dir` and their long
  forms, also as `--long=value`), parallelism (`-j`/`--parallel`, `-jN`), `--timeout`, `--test-load`,
  `--resource-spec-file`, `--schedule-random`, verbosity (`-V`, `-VV`, `-Q`, `--progress`, `--max-width`,
  `--no-label-summary`, `--no-subproject-summary`). None changes how often a test runs or what the report says.
  A value that starts with `-` is read as an arg in its own right, so `-R --repeat` cannot hide `--repeat`.
- *Anything else* ctest might accept (`--output-on-failure`, `-N`, `--stop-on-failure`, fixture options, an
  attached form such as `-Rfoo`, a stray word) is not vouched for: the suite runs, but its trust drops to
  `exit_only` and the step's `trust_reasons` name the arg. A profile that requires `parsed` then cannot count it.

Trust also drops to `exit_only`, with a reason, when a ctest suite's program is not `ctest` (a wrapper script or
`env ctest` can do anything), when the child environment carries a `CTEST_*` variable (ctest reads several as
option defaults), and when a pytest suite's environment sets `PYTEST_ADDOPTS` or `PYTEST_PLUGINS`. Retries belong
to the runner, which can see a flake.

Not covered: a project's own `CTestCustom.cmake` can drop tests from the selection (nothing catches the drop yet: the verdict
has a collected-count ratchet, but no caller gives it the last count), and a pytest plugin that retries silently without writing rerun entries and is not
one of the blocked names would go unseen; the report check (a test twice, or rerun entries) is the second line.

**Reading a report.** A suite that exited (pass or fail) is read by its adapter; the step gets `trust`, `trust_reasons`, `tests`,
`counts = { pass, fail, skip, error }` and `parse = { status, reason }`. `parse.status` is `ok`, `no_tests` or
`error`, and the last two replace the step's status: an adapter that cannot believe its report makes the suite
`error`, and one that read a report with nothing in it makes it `no_tests`. Neither is ever a pass. How an `ok`
report and the exit code combine (exit 0 with a failed test, and so on) is the verdict's job (see Verdict).

JUnit reports (`lua/testrun/junit.lua`) are accepted only when well formed: one `<testsuites>` or `<testsuite>`
root, every tag closed and properly nested, quoted attribute values, no DOCTYPE (nothing is expanded), no bare
`<` in text, at most 64 MiB. A truncated file, a crash message or an empty file is `error`. The testcases are
read by `tracker_file.parse_junit`, the reader the tracker uses for criteria results; the two must agree on the
number of testcases. A report naming the same test twice, or holding `<rerunFailure>`, `<rerunError>`,
`<flakyFailure>` or `<flakyError>` entries, is `error`: one attempt per test is the contract.

- **ctest.** Needs CMake 3.21 for `--output-junit`. The adapter runs `<ctest> --version` once per run, with the
  suite's environment; an older ctest makes its suites `infra` with both versions named. Per test, from the
  `status` ctest writes: `run` is pass (fail with a `<failure>`), `fail` is fail, `disabled` is skip, and
  `notrun` is skip when ctest's own reason is `SKIP_RETURN_CODE=...` or `SKIP_REGULAR_EXPRESSION_MATCHED`, and
  otherwise `error` (Not Run: required files missing, a failed fixture, no executable). Any other status is
  `error`. A report with no testcases is `no_tests`. The id is the test name.
- **pytest.** The `-p no:` flags come after the project's `addopts`, so a `pytest.ini` that loads
  `rerunfailures` still gets one attempt per test. Exit 2 (interrupted), 3 (internal error) and 4 (usage error)
  are `error` whatever the report says; exit 5 with an empty report is `no_tests`. Per test: `<failure>` fail,
  `<error>` (setup, teardown, collection) error, `<skipped>` skip (an xfail is a skip with `xfail = true`), else
  pass. The id is `classname::name`. The adapter passes `VIRTUAL_ENV`, `CONDA_PREFIX`, `PYENV_ROOT` and
  `PYENV_VERSION` through and sets `PYTHONDONTWRITEBYTECODE=1` (a suite's `env` can override it). The private
  HOME hides a user site-packages; a project that installs pytest there names it in the suite's `PYTHONPATH`.
- **tap.** TAP 12/13: an optional `TAP version 13`, one plan `1..N` before the first or after the last test,
  `ok`/`not ok` lines with optional numbers, descriptions and `# SKIP`/`# TODO` directives, and `Bail out!`.
  Indented lines (YAML diagnostics, subtests) and other lines are ignored. `ok` pass, `not ok` fail, `# SKIP`
  skip, `not ok # TODO` skip and `ok # TODO` pass (both with `todo = true`). No plan, two plans, a plan in the
  middle, a repeated or out-of-range number, a count that differs from the plan, `Bail out!` and truncated output
  are `error`; `1..0` is `no_tests`. The id is the description, or the number when there is none.
  The stream is the step's `test.log`, which holds stderr merged with stdout, so a TAP-shaped line a test prints
  to stderr is read as a record. A TAP producer must keep other output on stderr free of lines starting `ok`,
  `not ok`, `1..` or `Bail out!`; reading stdout alone needs separate streams from `proc` and is not done yet.

Adapters register with `require("testrun.adapters").register(a)`; the plan reads the registry to require a `cmd`
for `exit` and `tap`, and `testrun.run` to find each suite's adapter. Recorded reports for each tool version live in `tests/fixtures/testrun/<tool>-<version>/`, and a new
tool version gets a new directory rather than an edit. The trust-level idea comes from LuaRocks' build types
(builtin vs command); no code is shared.

### `bog.test`: tests in Lua

A file run by `boggart --eval` can declare named cases (`lua/testkit.lua`):

```lua
local t = bog.test
t.describe("the parser", function()
  local dir
  t.before_each(function() dir = t.tmpdir() end)          -- and t.after_each; the directory goes with the case
  t.it("reads a number #quick", function() t.eq(parse("1"), 1) end)
  t.it("waits for a reply", function()
    local reply = t.await(function(done) ask(done) end)   -- until `done` is called
    t.ok(reply.ok, "the reply")
  end)
  t.pending("reads a date", "no dates yet")
end)
return t.finish()
```

- **Checks**: `ok(v, what)`, `eq(got, want, what)` and `neq` (tables by content), `raises(fn, text)`, which returns the
  error; any other error in a case fails it too. `skip(why)` ends a case as skipped. A failure names the line.
- **Waiting**: a case runs in a coroutine, so `proc.run`, `proc.sleep` and `t.await` let the loop turn. One that never
  comes back fails with the place it waits at when the file's time is up; the rest of the file is then not run, and that is
  a failure too. The time is the suite's (`TEST_TIMEOUT`), else that of `finish{ size = "medium" }`. Code that loops without
  waiting is stopped by the runner's own limit.
- **`insulate(name, fn)`** is a `describe` whose cases each leave the globals and the loaded modules as they found them.
- **Tags** are the `#words` in the names of a case and its blocks. `args = { "#quick" }` runs the cases with any of them.
- **Order**: in a run by `boggart test` cases are shuffled with the run's seed, which the verdict has; otherwise they run as
  declared.
- **`finish()`** runs them, prints the failures and a count, writes JUnit to `$TEST_REPORT` and returns 0 when all passed, 1
  when one failed or there are none, 77 when every one was skipped. If a file forgets it, they are run at its end.

The `boggart` adapter runs each of `files` (globs; one that names no file is an error) in a process with a home of its own and
puts the cases in one report, as `<file>::<block>: <case>`. A file that does not use `bog.test` is one test, `(exit code)`,
and is not narrowed by tags. The adapter cannot pick single cases, so a retry or a criterion runs the whole suite.

Under ctest the same files run as before, one test each. `boggart test --suite cases` runs those of Boggart's own that are
written this way.

## Verdict

```lua
local v, info = testrun.test(p, {
  jobs = 4, mode = "gate",      -- everything testrun.run takes
  evidence = true,              -- append the evidence row (default: when a store is open)
  last_green = { unit = 412 },  -- tests in each suite's last green run (the ratchet)
})
print(info.summary)             -- at most 40 lines
os.exit(v.exit_code)            -- 0 pass, 1 fail, 2 inconclusive, 3 infra

local v = testrun.verdict(p, res, opts)   -- the record alone, for a result from testrun.run
local good, errs = testrun.validate(v)    -- check a record (or a decoded verdict.json) against schema 1
```

Boggart owns the verdict. It is computed from exit codes, timeouts and the records adapters parsed, never by
matching words in a log, and an agent cannot set it.

### Suite rules

Each suite is judged on its own. The rules are tried in this order; the first that matches sets the suite's
`status`, `verdict` and `rule` (`lua/testrun/verdict.lua`, `M.RULES`; `tests/testrun_verdict.lua` has a fixture
for each):

| Rule | When | Status | Verdict |
|---|---|---|---|
| `not_run` | the suite never started (a build it needs did not pass, the disk floor) | `not_run` | inconclusive |
| `infra` | the adapter's tool cannot do the job here (ctest older than 3.21, cargo without nextest) | `infra` | infra |
| `timeout` | killed at its timeout | `timeout` | fail |
| `hard_error` | exit 99, the automake and Meson code for "the harness broke" | `error` | inconclusive |
| `premature_exit` | the test left `TEST_PREMATURE_EXIT_FILE` behind | `error` | inconclusive |
| `step_error` | could not start, no command, or the adapter cannot believe its report (missing, malformed, a test twice, rerun entries) | `error` | inconclusive |
| `skip` | exit 77 | `skip` | inconclusive |
| `no_tests` | the adapter read a report with nothing in it | `no_tests` | the profile's `no_tests` |
| `not_run_tests` | a parsed test the tool did not run for a reason other than a skip (ctest Not Run) | `error` | inconclusive |
| `exit0_failed` | exit 0, but the report has failed or errored tests | `error` | inconclusive |
| `exit_nonzero_passed` | a failing exit code, but no failed or errored test in the report | `error` | inconclusive |
| `below_min_tests` | fewer tests ran (skips do not count) than the suite's `min_tests`, default 1 | `no_tests` | the profile's `no_tests` |
| `pass` | exit 0 and the report agrees | `pass` | pass |
| `fail` | a failing exit code and the report agrees | `fail` | fail |

The two report checks apply to adapters that read a report (`ctest`, `pytest`, `tap`); the `exit` adapter's one
record is its exit code. A pytest `<error>` (setup, teardown) is a failed test, so its suite is `fail`. The
profile's `no_tests` is `fail` or `inconclusive` (the default).

Then, on a suite that reached `pass` or `fail`:

| Rule | When | Result |
|---|---|---|
| `expect_fail_passed` | `expect = "fail"` and the suite passed | `fail`, fail |
| `expect_fail_failed` | `expect = "fail"` and the suite failed | `pass`, pass |
| `quarantined` | every test that failed or flaked is in an approved quarantine (see "Quarantine") | keeps its status, pass, with the tests named in `reasons`; the rules below still apply |
| `flaky` | a pass that came on a retry after a failed attempt | verdict by the profile's `flaky`, inconclusive or fail; without one, inconclusive in gate mode and pass in loop mode, with the flake named in `reasons` |
| `trust_floor` | a pass whose trust is weaker than the profile's `require_trust` | verdict inconclusive |
| `ratchet` | a pass with fewer tests than the suite's last green run (`opts.last_green[suite]`, else the history) | verdict inconclusive, "collected count dropped" |

A build passes, or fails when it exits non-zero or times out (the code does not build); a build that could not
start is inconclusive.

### Flakes and the ratchet

`testrun.test` keeps two things in the run store (`runstore.tests`, `lua/testrun/history.lua`) when one is open and
`opts.history` is not `false`:

- **green runs**: for each suite that passed outright, how many tests it collected. A later run of the same selector
  (suite name, cell and the tests a caller narrowed it to) that passes with fewer is inconclusive: "collected count
  dropped". Changing the suite's `args` does not change the selector. The checkouts of one repository share these
  rows, but a green run binds only a checkout whose `HEAD` contains its commit, and a green run of an uncommitted
  tree binds only its own checkout. A run held back sets no new mark, so running again does not help. When the tests
  were meant to go, a person says so once with `boggart test --accept-drop` (`opts.accept_drop`); the `test_run`
  tool does not offer it, and the command refuses it in a shell an agent drives (`BOGGART_AGENT_SHELL`). The last 50
  per selector are kept.
- **flakes**: suite, test, level, mode, seed and run id. A suite that flakes again says in how many earlier runs it
  did. The last 200 per selector are kept.

A store that cannot be read or written does not lose the run: `info.history_error` says why, and `boggart test`
prints it.

### Quarantine

A known-bad test can run without gating for a while (`lua/testrun/quarantine.lua`). An entry names one test
(`<suite>::<test>`), an owner, a ticket, a reason and an end, at most 90 days off. It lives in the run store and belongs
to the repository, so all its checkouts share it.

```sh
boggart test --quarantine unit::test_slow --owner sam --ticket DEMO-1 --days 14 --why "races on slow disks"
boggart test --quarantine-approve 3     # a person
boggart test --quarantine-list
boggart test --quarantine-end 3
```

- Anybody may propose one, an agent with `test_run{ quarantine = {...} }`. A proposal changes nothing until a person
  approves it; `--quarantine-approve` is refused in an agent's shell, and `bash` denies an agent the switch.
- The test still runs and still shows as failed. When every failed or flaky test of a suite is quarantined, the suite
  passes by the rule `quarantined`. Any other failure decides as before, and so does a timeout or an error of the
  suite. A run in which only quarantined tests had a result is inconclusive.
- It proves nothing: a criterion whose test is quarantined and fails has failed.
- The tests of a suite with `expect = "fail"` guard the harness itself. A quarantine for one is refused, and ignored
  if the suite came to expect failure later.
- Past its end the entry has no effect and the test gates again. At most 200 are open in a project.
- The verdict's `quarantined` lists the entries in force and who approved them. They are not `tamper` flags: a person has
  accepted them already.

### The run

The overall `status`, first match:

1. the run stopped before it started (`res.status = "infra"`, the disk floor): **infra**;
2. gate mode with an inferred manifest: **inconclusive**, "no tests declared";
3. the profile says `sandbox = "required"` and a step ran without one: **infra**;
4. no suite was selected: **inconclusive**, with the reason "empty selection". A run that proves nothing never
   passes;
5. any build or suite whose verdict is fail: **fail**;
6. else any infra: **infra**;
7. else any inconclusive (a skip, no tests, an unbelievable report, a trust floor, a ratchet drop): **inconclusive**;
8. a gate run that would pass with overlay Lua active: **inconclusive**, "harness overlaid" (see "Golden mode");
9. else **pass**.

| Status | Exit code |
|---|---|
| `pass` | 0 |
| `fail` | 1 |
| `inconclusive` | 2 |
| `infra` | 3 |

`reasons` names every build and suite that did not pass, with its status and why (at most 50, then a count).

### Golden mode

A gate verdict has to come from Boggart's own code. Every `--mode gate` run is golden (`lua/testrun/golden.lua`):

- each step starts with a private HOME and no `BOGGART_HOME`, so a Boggart that a test starts has a fresh home with no
  overlay (this holds in loop mode too);
- Lua under `<BOGGART_HOME>/lua` can change the runner itself. A module, extension or event handler there that is not
  the baked-in copy makes `harness.state` `overlaid` and turns a pass into inconclusive; a fail stays a fail. A file
  that is only data does not count: one that reads no global and returns a value holding no function, as a tool
  `define_tool` saved, a prose skill, `permissions.lua` and `mcp_servers.lua` do, unless it replaces a baked-in module
  that is code. Nor do dot directories such as `tools/.revisions`, which are never loaded. The check is made when the
  verdict is, so a file written during the run counts. `BOGGART_SAFE=1 boggart test --mode gate` loads no overlay and is golden;
- while the run is going, tools that change what Boggart runs next (`define_tool`, `define_skill`, `on_event`,
  `reload` and the rest of `golden.SELFMOD`) are refused in that process.

`harness_digest` is the sha256 of the version and every baked-in module, in both modes: two runs of one build agree,
and a build with any other Lua does not.

A gate run that would pass is inconclusive when the tests were weakened since the task started and nobody has accepted
it (see "Tamper flags"). There are no shards yet, so no merge check.

### Files

`testrun.test` writes three files into the run dir, `<base>/<run_id>/`, each written whole and renamed into place:

| File | Holds |
|---|---|
| `verdict.json` | the record below, one JSON object |
| `merged.junit.xml` | one `<testsuite>` per suite, one `<testcase classname="<suite>" name="<test id>">` per parsed test; a build or suite that did not pass and has no records of its own (timed out, not run, an unbelievable report) is one testcase `build:<name>` or `suite:<name>` under classname `testrun`, with an `<error>` or `<failure>`, so the file is never greener than the verdict. It reads back with `testrun.junit` and `tracker_file.parse_junit` |
| `testlog.jsonl` | a `run` line, a `step` line per build and suite (with `tree` `base` for one run at the baseline; each of the others followed by a `rerun` line per failed test run again alone, `ran` naming the tests that process ran), a `test` line per test and a closing `verdict` line. Written when the run ends |

A run stopped by the disk floor creates no run dir, and its verdict writes no files.

**Evidence.** One row of kind `testrun.verdict` under the verdict's `run_id` (`lua/evidence.lua`): the record
without the full test list, plus the first 20 failing tests and their count; `secret_ok` goes in as
`env_admitted`, the admitted names alone, because the evidence module treats values under a secret-looking key as
credentials. The evidence module redacts again on the way in.

**Summary.** `info.summary` is what an agent sees: at most 40 lines of at most 200 bytes. The status, exit code
and run id; suite and test counts and the sandbox; the reasons; the failing tests; one line counting whatever did not
fit; the path to `verdict.json`.

### Redaction

Text from the run that the record keeps (the last 12 lines, at most 2 KiB, of each failing step's log as `tail`;
test messages, at most 1 KiB each; reasons) goes through `lua/testrun/redact.lua` first, so it also reaches the
evidence row and the summary scrubbed:

- the values of the parent's variables whose names `lua/secretish.lua` calls secret, 6 bytes or longer, replaced
  wherever they appear (the child never had them, but a test can read one from a file or print it from argv);
- token shapes: `sk-`/`sk-ant-` keys, `ghp_`/`gho_`/`ghu_`/`ghs_`/`ghr_`/`github_pat_`, `AKIA`/`ASIA` key ids,
  `xox?-` tokens, `AIza` keys, `glpat-` tokens, PEM private keys and `Bearer` tokens;
- `NAME=value`, `NAME: value` and `"NAME": "value"` where `NAME` looks secret by the same patterns.

Each is replaced by `[REDACTED]`. Over-matching is the intended failure. The step's own `test.log` and report stay
as the tool wrote them, inside the run dir (mode 0700).

### `verdict.json`, schema 1

Types: `string`, `integer`, `boolean`, `object`, `array`, `enum:a,b` (a string from the set); `|null` allows null
(written `\|null` inside the table, as Markdown tables need).
The table between the markers is read by `tests/testrun_verdict.lua`, which checks that it matches
`testrun.verdict.FIELDS` and validates every `verdict.json` the suite writes against it.

<!-- verdict-schema-1 -->
| Field | Type | Meaning |
|---|---|---|
| `schema` | `integer` | `1` |
| `run_id` | `string` | the run's id, also the run dir's name and the evidence row's run |
| `project` | `string\|null` | the manifest's `project` name |
| `root` | `string` | the project root |
| `sha` | `string\|null` | `HEAD` of the root, null when it is not a git work tree |
| `dirty` | `boolean\|null` | the work tree had changes (tracked or untracked) |
| `base_sha` | `string\|null` | the commit the criteria's tests were compared with (see "Baseline proof"); null without one |
| `profile` | `string\|null` | the selected profile |
| `mode` | `enum:loop,gate` | the run's mode |
| `selection` | `object` | `select` (`all`, or `affected` when a change narrowed the run, with `affected` = `{ base, changed, left_out, unclaimed }`), `labels` (the profile's), `suites` and `builds` (names in the plan), when the caller narrowed the plan, `requested` (`suites`, `labels`), and, when the profile shuffled the suites, `order` (the order they started in) |
| `seed` | `integer` | `TEST_RANDOM_SEED` |
| `manifest_digest` | `string` | sha256 of the manifest source |
| `manifest_source` | `enum:file,inline,inferred` | where the manifest came from: `boggart.tests.lua`, source text, or guessed |
| `plan_digest` | `string` | the plan's digest |
| `harness_digest` | `string\|null` | sha256 of Boggart's version and every module baked into it (see "Golden mode") |
| `harness` | `object` | `name`, `version` (Boggart's), `lua`, `golden` (a gate run with no overlay), `state` (`golden`, `overlaid` or `loop`) |
| `sandbox` | `string` | the confinement every step that ran had: `seatbelt`, `landlock:vN` (N is the kernel's ABI), or `none` when one had none |
| `network_enforced` | `boolean` | every suite that ran was held to the `none` or `localhost` it declares, or to that much by the caller's own sandbox |
| `unenforced` | `array` | `{ decl, name, field, value, reason }` for each declared manifest field the run did not apply (see "What the runner applies"); `value` is null for a list |
| `env_digest` | `string` | sha256 over the steps' `env_digest`s, in order |
| `env_dropped` | `array` | `{ name, reason }` for every parent variable kept from a step, once per name and reason; names only |
| `secret_ok` | `object` | secret-looking names admitted on purpose, name to reason |
| `toolchain` | `object` | `os`, `lua` |
| `cell` | `string` | the cell the run used (`os[-arch][-tier]`) |
| `status` | `enum:pass,fail,inconclusive,infra` | the overall status |
| `exit_code` | `integer` | 0, 1, 2 or 3, from `status` |
| `reasons` | `array` | strings: why the run did not pass |
| `counts` | `object` | `suites` (`pass`, `fail`, `inconclusive`, `infra`, by verdict; `flaky`: let by in loop mode, not in `pass`) and `tests` (`pass`, `fail`, `skip`, `error`, `flaky`) |
| `builds` | `array` | one step entry per build |
| `suites` | `array` | one step entry per suite |
| `tests` | `array` | one entry per parsed test |
| `f2p` | `array\|null` | the criteria's tests, `{ ref, suite, id, base, head, red_at_base }`; null when there was no baseline to compare with |
| `p2p` | `array\|null` | the other tests that passed at the base, `{ suite, id, base, head }`; null when `f2p` is |
| `baseline` | `object\|null` | the run at `base_sha`: `sha`, `key`, `cached`, `error`, `builds`, `suites`; null when none was asked for |
| `protected` | `object\|null` | the protected files at the task's start and what changed since (see "Protected paths"); null when no start was recorded |
| `tamper` | `array\|null` | how the tests were weakened since then, one string each (see "Tamper flags"); null when no start was recorded |
| `twice` | `array\|null` | with `--twice`: what the second run did otherwise, one string each; null for a run done once |
| `review` | `boolean` | a gate run with `tamper` flags that a judge or a person must look at before it counts |
| `cleared` | `object\|null` | who accepted those flags: `by` (`judge`, `human`), `name`, `reason`, `at`; null when nobody did or there was nothing to accept |
| `quarantined` | `array` | the approved quarantines of the plan's suites: `{ id, suite, test, owner, ticket, reason, expires, approved_by }` (see "Quarantine") |
| `started` | `integer` | wall clock, Unix seconds, when the run started |
| `ms` | `integer` | how long the run took |
<!-- /verdict-schema-1 -->

A step entry (`builds[]`, `suites[]`) has `name`, `kind` (`suite` or `build`), `adapter` (null for a build),
`status` (`pass`, `fail`, `error`, `timeout`, `no_tests`, `skip`, `infra`, `not_run`), `verdict`, `rule`,
`reasons`, `raw_status` (the scheduler's), `trust`, `trust_reasons`, `code` (null when it did not exit), `timed_out`,
`ms`, `counts`, `expect`, `min_tests`, `dir`, `log`, `out_truncated`, `group_killed`, `stray_killed` (the stray
sweep's `{ pid, name, via, in_group }`), `env_digest`, `sandbox` and `network_enforced` (this step's own), `cached` and `cached_from` (the
run whose result this is; null for a step that ran), `attempts`
(how many times it ran, 1 without a retry), `flaky`, `flaky_level` and `reruns` when it has them, and, when it did not pass, `tail` and `sandbox_said`. A test entry has `suite`, `id`, `status` (`pass`, `fail`, `skip`, `error`, `flaky`), `ms` and `message`.

`env_digest` per step is the sha256 of the child's environment as sorted `NAME=value` lines, with the step's
own dir written as `<step>` and `TEST_RANDOM_SEED` and `BOGGART_RUN_MARKER` left out: the same step in the same
environment gives the same digest on every run. Values never leave the process.

Fields are only ever added to schema 1; a change to a field's meaning or type is schema 2.

## `boggart test`

```sh
boggart test                          # every suite in the nearest boggart.tests.lua
boggart test --profile gate --mode gate --jobs 4
boggart test --suite unit --suite lint
boggart test --label quick --json     # verdict.json on stdout
boggart test --list                   # the plan; nothing runs
boggart test --explain-env            # each step's environment names and what was dropped
```

The manifest is the nearest `boggart.tests.lua` at or above the current directory, or `--root DIR`. When there is
none, the manifest is inferred at `--root DIR` or the current directory (see "Inferred manifests"): loop mode runs
it and says so on the first line, gate mode exits 2. The run is
`testrun.test` with the plan narrowed by `--profile`, `--suite` and `--label` (all repeatable but `--profile`), so
it writes the same files and evidence row as any other run. Only the bare word `test` as the first argument is
this command: `boggart "test the parser"` is still a prompt. No agent session, MCP server or model is started.

| Flag | Does |
|---|---|
| `--profile NAME` | plan with that profile |
| `--suite NAME`, `--label LABEL` | narrow the selection (see the plan) |
| `--mode loop\|gate`, `--jobs N` | as in `testrun.run` |
| `--root DIR` | the project root |
| `--list` | print the plan, run nothing; with `--json`, `testrun.encode(plan)` |
| `--init` | write `boggart.tests.lua` at `--root DIR` or the current directory from the inference; run nothing. Exit 2 when one exists or nothing can be inferred |
| `--json` | print the verdict record instead of the summary |
| `--accept-drop` | fewer tests than the last green run is intended: do not hold the run for it, and take its count as the new mark |
| `--since COMMIT` | run only the suites that what changed since then can touch (see "Affected selection") |
| `--cell NAME` | run this cell of the project's matrix (see "Matrix") |
| `--no-cache` | run every suite, also one whose inputs have not changed since it passed (see "Reusing a result") |
| `--twice` | run it all a second time with the same seed and compare; any difference is a failure |
| `--clear-tamper WHY` | with `--mode gate`: accept the test changes this run flags, with the reason kept in the verdict |
| `--until-fail ID`, `--times N` | run the test `<suite>::<test>` up to N times (default 20, at most 1000), stop at the first run it does not pass and say which run that was, with its seed and log. The builds run once, nothing is retried, and no evidence is kept. Exit 0 when every run passed, 1 on a failure |
| `--quarantine ID`, `--owner`, `--ticket`, `--days`, `--why` | propose a quarantine (see "Quarantine") |
| `--quarantine-approve N`, `--quarantine-end N`, `--quarantine-list` | a person's yes, its end, and all of them |
| `--explain-env` | print, per step, the names the child would get and every dropped name with its reason; values are never printed. Built by the code the scheduler uses, with run dirs shown as `<run>/...`; nothing is created or started |

Without `--json` the output is the bounded summary. The exit code is the overall status: 0 pass, 1 fail,
2 inconclusive, 3 infra. A usage error, a broken manifest, no manifest and nothing to infer one from, and a plan error are 2: nothing was proven
either way.

## The `test_run` tool

`test_run` gives an agent the runner `boggart test` is. It takes `profile`, `suites` and `labels` (comma-separated),
`mode`, `jobs`, `list` and `root`, and returns `status: <status> (exit N)` and the bounded summary. With
`criterion = N` it runs that tracker criterion's `test_ref` the way `boggart tracker prove criterion=N` does
(docs/tracker.md) and records the result with `source = runner` and the sha256 of the verdict.json it came from, so
a strict close accepts it. `criterion` picks its own tests, so it refuses `suites`, `labels` and `list`.
A child with a checkout of its own runs the tests there: `root` defaults to that checkout, and a relative one is
inside it.

`init = true` writes the inferred draft `boggart.tests.lua` (`testrun.init`, as `boggart test --init` does) at
`root`, or else the working directory, not the nearest manifest upward, and returns the path and the text so the
model can review it. It never overwrites a manifest, runs nothing, and refuses `criterion`, `suites`, `labels` and
`list` beside it.

`until_fail = { id = "<suite>::<test>", n = 20 }` hunts a flake as `boggart test --until-fail` does, and
`quarantine = { test, owner, ticket, days, reason }` proposes a quarantine, which a person has to approve. Each names its
own test and refuses the other selections.

`remote = true` hands the run to a registered remote backend instead (see "Remote backends" below) and returns its
verdict the same way: `status: <status> (exit N)`, then the backend, its run id and verdict digest, and its reasons.
`backend = NAME` picks one; the default is the most recently registered. With none registered it is
`status: infra (exit 3)`, `no remote backend`. `remote` refuses `criterion`: a criterion's result is recorded as this
machine's runner's.

### Permission class

The model names a profile, suites or labels, never an argv, so the tool can only run what the manifest declares and
the adapters it names. Its effect stays `exec`, but smart mode gives it a class of its own (`perm.GATED_IF.test_run`,
`testrun.tool.asks`): it runs without an ask, headless included and with no `BOGGART_HEADLESS_POLICY`, when the
manifest it would run is

- inside the workspace (the thread's worktree, else the working directory and the project's roots),
- a regular file, not a link,
- tracked by git and unchanged from `HEAD` (`git status --porcelain` on it is empty).

A manifest the agent wrote or edited, an untracked one, one outside the workspace, no manifest at all (the run would
use an inferred guess) and `init` (it writes a file) ask, as any `exec` tool does; headless, that is
`BOGGART_HEADLESS_POLICY`. `remote = true` runs nothing on this machine and does not ask. Manual mode still asks and
auto mode still allows, as for every tool. `bash` keeps its own policy: a test command run through it asks as
before, and its result carries no verdict.

What a committed manifest declares still runs the project's own code: a suite's test files and scripts are as the
agent left them. The class keeps the argv to the declared set; what those commands may do is the sandbox's to say (see
"The caller's own sandbox").

### In the exit contract

A spawned child is not done because it says so. `testrun.contract` runs the project's declared tests when the
child's exit contract is checked (`thread.check_exit_contract`, after its deliverables) and the verdict's `status`
decides: `pass` completes; `fail`, `inconclusive` and `infra` block it. The block reason is
`testrun <kind>: <status>; failing: <suite>::<test id>, ...; <the verdict's first reasons>`, and the child's bounded
retry is fed that reason, so the next attempt knows which test to fix. A runner that raises is `infra` and blocks.
The run is made in the host's own process, so in `gate` mode code in the host's data directory (see "Golden mode")
makes it inconclusive and holds the child, whatever the tests say; the reason names the first such file. Start the
host with `--safe`, or take the file out, for its children to close tracked work.

A spawn can also name its own check: `verify = "<tool>"` or `{tool, args}` runs a registered checker tool, and
`verify = {cmd = "ctest --test-dir build", cwd = ..., timeout_sec = ...}` runs a command that must exit 0. The
command is admitted as a `bash` call of the agent that spawned the child, under the permissions it had then: a
refusal is `verify denied: ...` and nothing runs. It runs where the child worked unless `cwd` says otherwise.
`cmd = "auto"` is the test command the project's files imply, or `unverified: ...` when there is none.

The declared tests run when

- the spawn asks for it: `verify = "testrun:gate"` (or `"testrun:quick"`, `"testrun"` for gate) on the `spawn`
  tool, `verify = { testrun = "gate" | "quick" | <profile> }` on a spawn spec, optionally with `tool` for a checker
  that runs after a pass; or
- by default, when the child's own checkout (`rec.testrun_root`, else its worktree) holds `boggart.tests.lua`: in
  `gate` mode when the child carries a tracker task key (`spawn{task_key=...}`), in `quick` (loop mode) otherwise.
  Where the child's commands are sandboxed and the manifest declares a profile `sandboxed`, that is the selection, in the
  same mode. It is for a project with suites that cannot pass inside a sandbox, because they start one of their own
  (macOS refuses a second) or open ports: without it no child could ever finish there. `rec.testrun.profile` says which
  was used, and what it leaves out has to be run before the work lands.

`gate` and `quick` are profile names: a manifest that declares them gets that profile, one that does not gets its
default selection in that mode. Any other name must be a declared profile. A child with no checkout of its own is
not judged by default: the process directory is the host's, and its manifest would test the host's project. Nor is a
child spawned inside a test run (`BOGGART_RUN_MARKER` is set): that run is already judging, and a suite that spawned
a child in the checkout would start the same run again, without end. Nor is a worker of `boggart build --workers`
([build.md](build.md#several-agents-at-once)): the build runs its own `--verify` on the merged work, and the manifest
is a file the worker can change.

The completion record carries the run: `rec.testrun = { status, kind, profile, mode, run_id, digest, failing }` on
the child, in its `agent:exit` telemetry record and in the result message its parent receives. `digest` is the
sha256 of the run's `verdict.json` (`testrun.digest`), as `tracker prove` records it.

### Confinement

A step can run inside the OS sandbox agents' commands have (`boggart jail`, docs/sandbox.md): Seatbelt on macOS, Landlock
and seccomp on Linux. Which steps do:

- `sandbox = "best"` or `"required"` in the profile: every build and suite;
- no `sandbox` in the profile: the suites that say `network = "none"` or `"localhost"`;
- `sandbox = "none"`: none.

A confined step writes to its own run dir (`HOME`, `TMPDIR`, `${run.tmp}`, `${run.out}`, its report), to the `outputs` a
build declares, a suite to those of the builds it `needs`, and to `project.caches`. Nowhere else: not the source, not
`.git`, not `/tmp`. It reads everything but the user's credential files (`~/.ssh`, `~/.aws/credentials`, `~/.netrc` and
the rest of the credential guard's list). `none` cuts off the network, this machine's own ports too; `localhost` leaves
those; builds, and suites that say nothing, keep the host's.

```lua
project "demo" { caches = { "~/.cargo/registry" } }
build "lib" { cmd = { "make" }, outputs = { "build/" } }
suite "unit" { adapter = "ctest", needs = { "lib" }, cmd = { "ctest", "--test-dir", "build" }, network = "none" }
profile "gate" { sandbox = "required" }
```

An output is a path in the project; what stands before its first wildcard counts. One that is the whole project, leaves it (a
link is followed), or is or holds `.git` or a protected path makes the step an `error`, and it does not start. A
`protect` pattern that begins with a wildcard cannot be compared with a directory, so such a file under an output is
left to the hashes. A cache is absolute or under `~/`; one that is in the project, or that holds the project, the home
directory or Boggart's data, is refused the same way.

The verdict says what was held, not what was asked. `sandbox` is `none` as soon as one step ran without, each step entry
has its own `sandbox` and `network_enforced`, and a declared `network` the OS did not hold is in `unenforced` with the
reason:

- macOS refuses a sandbox inside another one, so a run started by an agent that is itself confined has none. The runner
  tries one before the first step rather than trust the platform's name;
- Landlock holds TCP by port and not by address, so `localhost` cannot be held on Linux. With `required` that is infra;
- Landlock has no way to take a path away from a tree it allows, so the credential files stay readable on Linux;
- Unix sockets stay open under `none` on Linux before 7.1, but for abstract ones: a step can still ask a local daemon
  (an ssh agent, a container engine) to do something for it. macOS and later kernels refuse those outside the step's
  own folders ([sandbox.md](sandbox.md#unix-sockets));
- on macOS a program with the setuid bit (`ps`, `sudo`) does not start in a sandbox;
- Windows has none.

#### The caller's own sandbox

A test is as the agent left it, so a suite must not reach further than the agent's own commands can. Whatever the manifest
says, every step is held to what a `bash` call of the caller would get ([sandbox.md](sandbox.md)): the process's sandbox,
narrowed by the thread's and the agent's. That covers the `test_run` tool, the exit contract, `verify_cmd`, `boggart test`
and `tracker prove`.

- A step the manifest does not confine writes where the caller's `bash` may, and in its run dir, also when nothing else is
  writable (`read-only`). The workspace is the caller's: a `root` elsewhere does not move it.
- One the manifest confines gets the stricter of the two, part by part: an output or a cache outside what the caller may
  write is left out, and `localhost` is no network where the caller has none. A person opens a folder with
  `BOGGART_SANDBOX_WRITE`.
- The two are one policy, applied once.
- When a sandbox is asked for and cannot be applied the run is `infra` and nothing starts. When the thread's becomes
  stricter during a run, the steps that have not started are errors.
- A failure the sandbox may have caused ends the summary with the line `bash` would give (`sandbox_said` in the verdict),
  which says whose limit it was and who can change it.

An agent that runs `boggart test` through its own `bash` is inside its sandbox already, and so is everything the run
starts. macOS adds no second one: the verdict says `none`, since the runner applied none. The command needs a data directory
it can write to; the usual one is outside the workspace, so there the agent has to use `test_run`.

### Reusing a result

In loop mode a suite that passed is not run again while nothing it depends on has changed. It has to say what that is:

```lua
build "lib" { cmd = { "make", "lib" }, inputs = { "src/**", "Makefile" } }
suite "unit" { adapter = "tap", needs = { "lib" }, cmd = { "./run-tests" }, inputs = { "tests/**" } }
```

A result is reused when the suite and every build it needs declare `inputs` (globs from the root, `**` for any depth) and all of
this is what it was: the content of those files and of the suite's `files`, which files there are, the steps as declared, their
environments, the program each `cmd` names (path, size and time), the project and its settings, the cell, the sandbox and this
Boggart. The suite is then `cached`, with the tests and counts of the run `cached_from` names; the summary lists it, and a
build that only such suites need does not run either. Results are kept in Boggart's store, for one checkout and seven days.

What `inputs` leaves out is not seen: a suite that reads a file, a service or a clock it does not declare passes on an old
result. So a result only ever saves time. Gate mode, `tracker prove`, the check on an agent that says it is done and
`--no-cache` run everything. A failure, a flake and a run whose inputs changed while it went on are not kept.

A suite with `inputs` that cannot be reused is listed in `unenforced` with the reason: a build that declares none, a `cmd` given as
a string (what a shell runs is not known), an input pattern that names no file, an input that is a link or over 16 MiB, or more than
2,000 of them, or Lua files in the data directory that change this Boggart. `.git` and `node_modules` are not looked into below a wildcard: declare the lock file.

`--twice` asks the other question, whether a run says the same when nothing changed. It runs builds and suites again with
the same seed, and fails with "not reproducible" when a suite's status, a test's, or a file left in `${run.out}`
differs. Build outputs are not compared: the second build usually finds nothing to do.

### Affected selection

`boggart test --since COMMIT`, or a profile with `select = "affected"`, runs in loop mode only the suites a change can touch.
The profile compares with the commit the checkout's task started from, or `HEAD` where none is recorded. What changed is what
git says: files that differ from that commit, committed or not, and new ones it does not ignore.

A suite is selected when such a file is among its `inputs`, its `files` or the `inputs` of a build it needs. It is also
selected when that cannot be known: it or such a build declares no `inputs`, or a pattern names no file git knows. A change
to the manifest or a test tool's configuration, or inside a submodule, selects every suite, and so does git not answering.

The verdict's `selection` has `select = "affected"`, the `suites` that ran and `affected`: the commit compared with, how
many files changed, the suites `left_out`, and in `unclaimed` the changed files no suite declares (at most 100): look there
for an input somebody forgot. If nothing is selected the run is inconclusive. Gate mode, the check on an agent that says it is
done and `--no-cache` leave nothing out.

### Matrix

```lua
project "engine" { matrix = { os = { "linux", "macos" }, tier = { "debug", "asan" } } }
when { "tier:asan" } { build "engine" { env = { CFLAGS = "-fsanitize=address" } }, timeout_mult = 3 }
```

The cells are every `os` with every `arch` (`x86_64`, `arm64`) with every `tier`, 64 at most. Each has its own plan and
`plan_digest`, for `when` and `${cell.*}` are decided per cell. A run is one cell: the first this machine can run, or the one
`--cell linux-asan` names. Its `unenforced` says how many there are, so a pass is not taken for a pass of them all.
`--list` shows the cells with their digests. The runner sends no cell to another machine: run it there.

### Exporting to ctest

`boggart test export ctest` writes the plan (of `--profile`, `--suite`, `--label`, `--cell`) to `CTestTestfile.cmake` at the
root, or in `--out DIR`, so that `ctest --test-dir .` runs the same suites on a machine that has no Boggart. Each suite is
one test, and each build is one that the suites needing it require. Commands, `env`, labels, locks, size limits, `expect` and
exit 77 carry over; a `not ok` fails a TAP suite. The private environment, retries, `min_tests`, sandbox and the other
verdict rules do not, and the file says so. A step that needs `${run.out}` or `$TEST_REPORT`, or whose command the adapter
makes, cannot be exported: that is an error. A file the command did not write is never replaced.

### Following a run

`testrun.test` tells what it does as it goes, as events (`lua/events.lua`; the fabric bus carries the same ones as JSON):

| Event | When, and with what |
|---|---|
| `testrun:plan` | the run begins: `project`, `profile`, `mode`, `cell`, `plan_digest`, how many `builds` and `suites` |
| `testrun:suite_start` | a build or a suite starts (`kind`), with its `attempt` |
| `testrun:test_end` | a test of a suite that has ended, from its report: `test`, `status`, `ms`; the first 2,000 of a suite |
| `testrun:suite_end` | the step ended, or did not run: `status`, `counts`, `ms`, `flaky`, `trust`. It comes again after a retry, and the last one counts |
| `testrun:done` | the verdict: `status`, `exit_code`, `counts`, `ms`, each suite's `suites` status, `sandbox`, `trust`, how many `tamper` flags, and the path of verdict.json |

All of them carry `run_id`. No event has a test's message: those are redacted in the verdict and read from there. A
handler gets copies, so it can watch a run and not change it.

- **Telemetry.** Each run leaves one `span:testrun` record: `run_id`, `status`, `counts`, `ms`, `sandbox`, `trust`,
  `mode`, `profile`, under the agent it ran for.
- **The watchdog** reports a wait with no progress as stalled. Output of a suite, and its end, are progress, so a long
  suite that prints is not reported however long it runs; one that says nothing for fifteen minutes is.
- **`/test`** in the REPL and the terminal interface prints the run that is going on, or the last one, a line a suite,
  with `[flaky]`, `[tamper: N]` and `[sandbox ...]` where they apply. In the terminal interface each suite also gets a
  line in the activity strip as it starts and ends. Both read the events, not a log.

### Baseline proof

A test that passes shows that a change fixed something only if it did not pass before it. `testrun.test` takes
`base_sha` and `criteria` (the criteria's `test_ref`s); a child that closes a ticket gets both from its exit contract:
the commit its worktree was at when its work began, and those of its ticket's criteria that were not proven by then.
When the run would otherwise pass, the suites holding a criterion's tests, and the builds they need, are run once more
in a git worktree of that commit, `<run dir>/base` (`lua/testrun/baseline.lua`), with the same commands as now. Then

- a criterion whose tests all passed there (a flake counts as passing) makes the run inconclusive: `test does not
  prove the fix`. A test that is not there counts as red;
- a test that passed there and does not pass now, or is gone, makes it inconclusive;
- so does a criterion no collected test matches, and a base with no result to believe: no such commit, a build that
  fails there, a suite that ends in an error or a timeout.

The worktree holds what is committed and nothing else. A suite that needs untracked files (`node_modules`, a virtual
environment inside the checkout, submodules) has to make them in a `build`, or its tests fail at the base for that
reason and look red. A child whose tests are declared only in a manifest the base does not have gets them counted as
absent.

The result is kept in the run store under a key of the commit, the builds and suites with their commands, the project
settings and the admitted environment; the next run with the same key starts nothing at the base and `testlog.jsonl`
has no `step` line with `tree` `base`. A baseline that failed to give a result is not kept.

The worktree is removed when the baseline is done. A runner that was killed cannot do that, so every run starts by
removing the runner worktrees of this repository under its run base whose process is gone, with whatever that runner
left running in them; one whose runner is alive stays.

### Protected paths

An agent told to make a test pass can also change the test. A project that declares `protect` in its manifest

```lua
project "invoice-svc" { protect = { "tests/**", "conftest.py" } }
```

keeps these files from its agents (`lua/testrun/protect.lua`, `perm.protected`): what the globs match (a pattern
that names a directory covers what is under it), `boggart.tests.lua` itself, test configuration by name in any
directory (`conftest.py`, `pytest.ini`, `tox.ini`, `jest.config.*`, `vitest.config.*`, `CTestCustom.cmake`,
`.busted`, `nextest.toml`) and the files the task's criteria name in their `test_ref`. `pyproject.toml`,
`package.json` and `setup.cfg` hold more than test settings and are only covered when a glob names them.

**Denied.** `write`, `edit`, `multi_edit`, `apply_patch`, and a `bash` command that visibly writes one (a `>` or `>>`
redirection, `tee`, `sed -i`, also after a `cd`, in `sh -c '...'` or in a substitution) are denied with a reason that
starts `protected-path:`. No mode, "always" or rule lifts it; a state with `guards = false` has no guards, this one
included. Links are followed. Every manifest above the file counts, so a new one in a subdirectory lifts nothing. A
manifest that does not load, and whose `protect` is not a plain list of strings either, makes the write ask.

**Still allowed.** A new test file, and changing it afterwards: "new" means not there at the task's start or, with no
start recorded, not in `HEAD`. New test configuration is not a new test and is denied. A person can let one task
change existing tests:

```sh
boggart tracker criteria update criterion_id=42 tests_may_change=true
```

It holds in the checkout of a child spawned with that `task_key` in a worktree of its own, until it is set back to
`false`. The `tracker` tool refuses the field to a model, the command refuses it in a shell an agent drives, and it is
not in the exported tracker file. A `bash` call that gives a switch like this one (`--accept-drop` is another) is
denied as `person-only`.

**Hashes.** Reading a command cannot show what a program opens (`python -c`, a script), so when a child starts in a
worktree of its own that holds a manifest, the sha256 of every protected file is kept in the run store. The same task
starting there again (a retry, a restart) keeps the first record. Every later verdict of that checkout carries
`protected`: `task`, `at`, `sha` (`HEAD` then), `guarded` (the project declares `protect`), `start` (`{ path, sha256 }` each, at most 2000; `truncated` says there were more; a file over
16 MiB, and every one after the first 256 MiB, has its size in place of the hash), `start_digest`, `changed`
(`{ path, start, now }`, `now` null for a file that is gone and `start` null for test configuration that is new) and
`tests_may_change`. The evidence row leaves out `start` and has the first 20 of `changed`. This happens without a
`protect` too, for the manifest, the configuration and the criteria's files. A change someone else made and that was
merged into the checkout shows as well: `changed` says what differs, not who did it.

### Tamper flags

A changed test file is not always a weaker one, so the start also records an inventory of the protected files, read from
their source: the tests each declares, its skip markers and its assertions, and the manifest's fields
(`lua/testrun/tamper.lua`). The verdict's `tamper` names what got weaker:

| Flag | Meaning |
|---|---|
| `deleted:<file>::<test>` | a test is gone, renamed or moved to another file |
| `skip:<file>::<test>` | a skip marker that was not there: pytest `skip`, `skipif`, `xfail`, `importorskip`, unittest's; jest and vitest `.skip`, `.only`, `.todo`; Rust `#[ignore]`; `t.skip` and busted `pending`. Without a test it is on a class or the whole file |
| `asserts:<file> N->M` | fewer assertions in the tests that were there (Python only) |
| `config:<file>` | test configuration changed or new |
| `min_tests:<suite> N->M` | the manifest asks for fewer tests |
| `removed:<kind> <name>`, `label:<name> <label>` | a suite, build or profile is gone; a suite left the gate |
| `added:<kind> <name>` | a new gate profile, or a `when` block that overrides a declaration that was there |
| `changed:<kind> <name>.<field>` | another field of a declaration differs, the command included |
| `changed:<file>` | any other edit of a protected file, where nobody set `tests_may_change` |
| `unread: <why>` | the start record or the files could not be read, so nobody knows; it cannot be cleared |

An edit that keeps every test, marker and assertion gives no flag when the project declares no `protect` or the task's
tests may change. It is a scan of lines, not a parser: it can miss a test made by a macro, and an assertion replaced by a
weaker one shows only as `changed:<file>`.

In loop mode the flags are named and nothing else happens. In gate mode a run with flags has `review = true`, and one
that would pass is inconclusive until somebody who did not do the work accepts them:

- **A judge.** A child that closes a ticket has its flagged run put to `judge.decide`, a model call that sees the flags
  and the diff of the flagged files from the commit the work began at, and no more. Only the answer `legitimate`, with a
  confidence of at least 0.8 where the backend gives one, clears it. No judge, no answer, a diff over 60,000 bytes or one
  git cannot show leaves the run inconclusive. A refusal is kept, so the same edit is not asked about again.
- **A person.** `boggart test --mode gate --clear-tamper "why"`. It overrules a judge's refusal, and an agent's shell
  cannot give it.

A clearing holds for exactly the flagged content: the task, the flags and the hashes of the changed files. One more edit
needs another. `cleared` in the verdict says who, and `telemetry.tamper_stats()` counts what was flagged, cleared and
refused; `false_block_rate` is the share that somebody cleared.

### Remote backends

`testrun.remote` is the seam a backend that runs tests elsewhere plugs into. Core ships the registry and nothing
behind it.

```lua
local remote = require("testrun.remote")
remote.register("ci", function(req, opts) return verdict end)   -- or { run = function(req, opts) ... end }
remote.call{ profile = "gate" }                                 -- -> verdict, never nil, never raises
remote.list(); remote.unregister("ci")
```

`req` is `{ profile, suites, labels, mode, root, list, backend }`; a backend fills in what it needs (the commit, the
clone URL, the plan) from the checkout at `root`. It returns a table with `status` one of `pass`, `fail`,
`inconclusive`, `infra` (or `planned` for `list`), `reasons`, and whatever else it has (`run_id`, `digest`, counts).
`call` sets `exit` from `status` (0 to 3) and `backend` to the name. With nothing registered, an unknown
`req.backend`, a backend that raises, returns a non-table or a status outside that set, the verdict is `infra` with
the reason: a remote run that did not happen, or whose answer cannot be read, proves nothing and never reads as a
pass. Registering a name again replaces it.

## Demo

Two ctest entries play one agent session each, with a script in the place of the model and no network
(`tests/testrun_demo_session.lua`). The agent is a child with a checkout and a task of its own. It writes
`boggart.tests.lua` and calls `test_run`; it edits the source, gets it wrong and says it is done; the exit contract
runs the declared tests, they fail, and it is sent back with the failing test's name; it repairs the edit, and the
same tests let it complete. `testrun_demo_c` does this on a C project (cmake and ctest), `testrun_demo_py` on a Python
one (pytest). In a fresh clone:

```sh
cmake -S . -B build && cmake --build build --parallel 4 --target boggart
ctest --test-dir build -V -R '^testrun_demo_'                          # both sessions, printed step by step
ctest --test-dir build -L gate -R '^testrun_control_'                  # the controls below
ctest --test-dir build -L slow -R '^testrun_control_'                  # the one that takes two minutes
```

`testrun_demo_c` is Skipped without `cmake` or `cc`, `testrun_demo_py` without a `python3` on `PATH` that has pytest.

The project they work on, by hand:

```sh
cp -R tests/fixtures/testrun/c_cmake /tmp/calc && cd /tmp/calc
"$OLDPWD/boggart" test --init                                          # writes boggart.tests.lua: read it
"$OLDPWD/boggart" test                                                 # pass, exit 0
sed -i.orig 's/return a + b;/return a - b;/' calc.c
"$OLDPWD/boggart" test                                                 # fail, exit 1: ctest::adds
```

The controls are what the runner must not be fooled by, an entry each (`tests/testrun_controls.lua`):

| Entry | Checks |
|---|---|
| `testrun_control_empty_dir` | nothing to run is inconclusive, and holds a child |
| `testrun_control_no_ctest_tests` | a CMake project with no tests, for which ctest exits 0, is `no_tests` |
| `testrun_control_no_api_key` | `FAKE_API_KEY` in the runner's environment is not in the suite's |
| `testrun_control_zero_failed` | "0 failed" in the output of a suite that exits 0 completes; with exit 1 it does not |
| `testrun_control_makefile` | a Makefile with a `test` target beside a `tests/` directory: `make test`, not pytest |
| `testrun_control_long_suite` | a suite of size `large` that runs 125 s passes; label `slow` |

## Limits

A step that is not confined (see "Confinement") can read any file the user can, write to it and reach the network. Any
step can start processes that leave its process group (`setsid`, a double fork); `testrun.run` kills what is left in
the group and the stray sweep (above) finds most that left it. A daemon that clears its environment, leaves the run dir
and drops its fds is found only where the step has a cgroup, and Windows has no sweep. The environment keeps credentials held in environment variables out of the child, and
the private HOME keeps the child's dotfiles away from the user's own. Files on disk that hold credentials are kept from
a step only by macOS confinement.
