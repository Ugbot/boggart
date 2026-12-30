# testrun adapter fixtures

Recorded reports for `lua/testrun/adapters/*` (BTEST-6), checked by
`tests/testrun_adapters.lua`. Each directory is pinned to the tool version that
wrote it; a new tool version gets a new directory next to the old one, never an
edit in place.

- `ctest-4.4.0/`: `ctest --test-dir <build> --no-tests=error --output-junit <file>`
  on `ctest_project/` (mixed.xml, exit 8), `ctest_empty/` (zero.xml, exit 8) and
  a project of two passing tests (pass.xml, exit 0).
- `pytest-8.4.2/` (CPython 3.9): `python3 -m pytest -p no:cacheprovider
  -p no:rerunfailures -p no:flaky --junitxml=<file>` on a file of pass, fail,
  skip, setup error, xfail and parametrized tests (mixed.xml, exit 1) and an
  empty directory (zero.xml, exit 5). `rerun_plugin.xml` is `pytest_rerun/`
  run WITHOUT the `-p no:` flags (the stand-in plugin ran each test three
  times); `rerun_blocked.xml` is the same project run with them.
- `ctest_flaky/`: one test that fails on its first run in a build dir and passes
  after, for the refusal of ctest's own `--repeat` in a suite's `cmd`.
- `tap13/`: written by hand to the TAP 13 specification.
- `go-1.26.5/` (BTEST-15): `go test -json -count=1` on `go_project/`
  (`./...`: mixed.jsonl, exit 1; `./empty`: zero.jsonl, exit 0;
  `-run 'TestAdd|TestTable' ./calc`: pass.jsonl, exit 0) and on
  `go_buildfail/` (buildfail.jsonl, exit 1). Recorded, with the `Time` field
  removed from each event (the adapter does not read it).
- `vitest-3.2.7/` (BTEST-15): `npx vitest run --reporter=junit
  --outputFile=<file> --retry=0` on a file of pass, fail, skip and a test
  outside any describe (mixed.xml, exit 1) and on an empty directory
  (zero.xml, exit 1: Vitest fails on no tests but still writes the report).
  Recorded.
- `jest-30.5.2-junit-16.0.0/` (BTEST-15): `npx jest <args> --ci
  --reporters=default --reporters=jest-junit` with `JEST_JUNIT_OUTPUT_FILE`
  set, on the same tests (mixed.xml, exit 1) and with a path pattern that
  matches nothing (zero.xml, exit 1, report still written). Recorded; the
  checkout path in the failure's stack is replaced with `/fixture` and the
  stack cut to three frames.
- `nextest-0.9.154/` (BTEST-15): `cargo nextest run --config-file <file>
  --profile default --retries 0 --no-fail-fast` on `nextest_project/`, with the
  config the adapter writes (mixed.xml, exit 100; `-E 'test(adds) + test(zero)'`:
  pass.xml, exit 0; a filterset that matches nothing: zero.xml, exit 4).
  flaky.xml is `test(sometimes)` with `FLAKY_MARK` set and `retries = 2`
  (exit 0). Recorded; thread numbers in panic messages are replaced with 1.
- `busted-2.3.0/` (BTEST-15, Lua 5.5): `busted -o busted_json.lua <dir>` in
  `busted_project/`, with the output handler the adapter writes: `spec`
  (mixed.log, exit 1), `spec --filter=adds` (pass.log, exit 0), `bad`
  (loaderror.log, exit 1), `empty` (zero.log, exit 0) and a path that does not
  exist (missing.log, exit 1). builtin_json.log is `spec` with busted's own
  `-o json`, which fails on a `pending()` block. Recorded.

Host names in the pytest and vitest reports are replaced with `fixture-host`.

`c_cmake/` and `py_pytest/` are the small projects of the demos (`tests/testrun_demo_c.lua`,
`tests/testrun_demo_py.lua`; docs/testrun.md, "Demo"). They declare no manifest: the agent writes it.
