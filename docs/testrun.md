# testrun: hardened build and test runs

`testrun` is Boggart's runner for building and testing the projects an agent works on. It decides pass or fail
in code, from exit codes and parsed reports, never from words in a log. This document grows with the runner; it
describes only what is built.

Built so far:

- the spawn primitive's table form (`proc.start{argv, cwd, env, timeout_s}`);
- the child environment (`lua/testrun/env.lua`) and the shared secret-name patterns (`lua/secretish.lua`);
- `verify_cmd.run` running with that environment.
- registration, labels and the skip code for Boggart's own Lua suites (`cmake/TestRegistration.cmake`);
- the manifest, `boggart.tests.lua`: loading it as data and planning it (`lua/testrun/{init,load,dsl,plan}.lua`).
  Nothing runs a plan yet.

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
}
local r = h:wait()   -- { out=, code=, timed_out=, truncated= }
```

- `argv` runs the program directly. The program is looked up on the `PATH` in `env`. `cmd` runs under
  `sh -c` (or `cmd /c` on Windows).
- With `env` given, the child gets exactly those variables and nothing from the parent. Without `env`, the child
  inherits, like the positional form. Names may not contain `=` or NUL.
- Both forms start the child in its own process group. On timeout the group gets SIGTERM, then SIGKILL one second
  later. Output from stdout and stderr is merged and capped at 16 MiB. A program that cannot be started gives
  code 127.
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
| `LANG` | `C.UTF-8` |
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

## `verify_cmd.run`

`verify_cmd.run(cmd, timeout_sec)` is the check behind `verify_cmd.green` and the skills that gate completion on
the project's tests. It:

1. admits the command exactly as a `bash` tool call (permission rules, headless policy, approvals, evidence), so a
   run the bash tool would refuse is refused here too and nothing executes;
2. creates a run dir, builds the environment above, and runs `cmd` under the shell in the project root;
3. removes the run dir with `rmrun`, whatever the outcome. If the dir still cannot be removed, `info.cleanup_error`
   holds the reason and the output ends with a `[testrun] run dir not removed: <dir>: <reason>` line. The
   verdict is unchanged;
4. returns `ok, output, info`. `output` starts with the bash tool's `[exit=N]` header, and `info` holds `run_dir`,
   `dropped`, `code`, `timed_out` and, when removal failed, `cleanup_error`.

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

```sh
ctest --test-dir build -L quick      # hermetic Lua suites
ctest --test-dir build -L gate       # quick plus the slow ones
ctest --test-dir build -N -L live    # list the live probes
```

A label that matches nothing makes ctest exit 0 with no tests run. A gate must check that tests ran, not only
the exit code.

Live probes, each skipping with 77 when its precondition is missing:

| Suite | Needs |
|---|---|
| `provider_claude_loader` | `BMUX_CLAUDE_PROBE` set to an installed Claude executable; runs its `Setup` hooks, no model turn |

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
local p, perr = testrun.plan(m, { profile = "gate" })      -- also host = {os=}, cell = {os=, tier=}
```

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
| `project "<name>" {...}` | `env_allow` (variable names), `protect` (globs) |
| `build "<name>" {...}` | `cmd`, `inputs`, `outputs`, `size`, `env`, `timeout_s` |
| `suite "<name>" {...}` | `adapter`, `cmd`, `args`, `needs` (build names), `files`, `size`, `labels`, `min_tests`, `retries`, `locks`, `network` (`none`, `localhost`, `any`), `expect` (`pass`, `fail`), `env`, `timeout_s` |
| `profile "<name>" {...}` | `labels`, `retries`, `select` (`all`, `affected`), `flaky` (`inconclusive`, `fail`), `no_tests` (`fail`, `inconclusive`), `require_trust` (`parsed`, `exit_only`, `shell`, `inferred`), `shuffle`, `sandbox` (`none`, `best`, `required`), `timeout_mult` |
| `when { "<key>:<value>", ... } { decls..., setting = v }` | conditions `os:` and `tier:`, `!` to negate; setting `timeout_mult` |

`size` is `small`, `medium`, `large` or `enormous`. An unknown field, a wrong type, a name declared twice or a verb
left without its body (`suite "x"` alone) is a load error.

**Commands.** A list is an argv and runs the program directly. A string runs under `sh -c` and the plan stamps it
`trust = "shell"`, because what it does depends on a shell's parsing.

**Tokens.** Strings in `cmd`, `args`, `env` values, `files`, `inputs` and `outputs` may use a fixed set of tokens:
`${root}`, `${run.home}`, `${run.tmp}`, `${run.out}`, `${cell.os}`, `${cell.tier}` and `$TEST_REPORT`. Any other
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
| `settings` | `when` settings that apply (`timeout_mult`) |
| `host`, `cell` | what the plan was resolved for; `cell.os` defaults to the host's |
| `manifest_digest` | sha256 of the manifest source |
| `plan_digest` | sha256 of `testrun.encode(plan)` without this field |

A profile selects the suites carrying any of its labels and only the builds they need. A suite with no `adapter`,
an `exit` suite with no `cmd`, a build with no `cmd`, a `needs` naming a build that is not declared for this host
and cell, and an unknown profile are plan errors. The same manifest planned for the same host, cell and profile
gives a byte-identical `testrun.encode` and the same digests.

## Limits

This is not a sandbox. A child can still read any file the user can, reach the network, and start processes that
leave its process group. A child started in the background (`cmd &`) keeps running after `verify_cmd.run` returns
and its run dir is removed. The environment keeps credentials held in environment variables out of the child, and
the private HOME keeps the child's dotfiles away from the user's own. Files on disk that hold credentials are not
protected yet.
