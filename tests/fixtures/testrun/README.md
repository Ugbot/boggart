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

Host names in the pytest reports are replaced with `fixture-host`.
