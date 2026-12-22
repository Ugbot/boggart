# Platform qualification records

One file per qualification run, named `<date>-<os>-<sha>.md` and written by
the qualification scripts (BTEST-31). A record covers one source revision on
one machine; changes after that revision need their own run.

| Platform | Command |
|---|---|
| Linux, macOS | `scripts/qualify.sh [new-build-dir]` |
| Windows | `powershell -ExecutionPolicy Bypass -File scripts\qualify.ps1 [new-build-dir]` |

Each run does, in order:

1. **Fresh build.** Configure and build every target in a build directory that
   must not exist yet. A failed build still writes a record, with the log tail.
2. **Full CTest**, serial by default (`QUALIFY_JOBS` to change), with a JUnit
   report that the record is computed from.
3. **Scripted agent session**: the thread loop of `tests/t3_loop_e2e.lua`
   (repository, worktree, one scripted turn against the stand-in Messages API,
   approval, commit, push, serve restart) in a private home. No model is
   called.
4. **Studio window interaction**: the `ui-check` target, which drives the real
   Studio window and needs a window server. Skipped, and recorded as skipped,
   when the Studio is not built or `QUALIFY_STUDIO=off`.

The verdict is `pass` only when every step passed and no test was skipped. Any
skip makes it `partial`, and any failure makes it `fail`. Every failure is
listed under "Failures to ticket". File a ticket for each one and add its key
before committing the record.

The September 2026 Linux run predates the scripts; see
[linux-runtime-qualification.md](../linux-runtime-qualification.md).
