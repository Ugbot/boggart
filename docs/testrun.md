# testrun: hardened build and test runs

`testrun` is Boggart's runner for building and testing the projects an agent works on. It decides pass or fail
in code, from exit codes and parsed reports, never from words in a log. This document grows with the runner; it
describes only what is built.

Built so far:

- the spawn primitive's table form (`proc.start{argv, cwd, env, timeout_s}`);
- the child environment (`lua/testrun/env.lua`) and the shared secret-name patterns (`lua/secretish.lua`);
- `verify_cmd.run` running with that environment.
- registration, labels and the skip code for Boggart's own Lua suites (`cmake/TestRegistration.cmake`).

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

## Limits

This is not a sandbox. A child can still read any file the user can, reach the network, and start processes that
leave its process group. A child started in the background (`cmd &`) keeps running after `verify_cmd.run` returns
and its run dir is removed. The environment keeps credentials held in environment variables out of the child, and
the private HOME keeps the child's dotfiles away from the user's own. Files on disk that hold credentials are not
protected yet.
