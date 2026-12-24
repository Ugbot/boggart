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

`QUALIFY_NOTE` is printed at the top of the record's Environment section. Set
it whenever the machine is not a plain host with its own screen.

## Linux in a container

`scripts/qualify/linux.Dockerfile` holds what a Linux run needs, with Xvfb and
Mesa's software GL standing in for a display. Run it as the image's ordinary
user and with `--init` (some suites need orphans reaped), on a clone rather
than your checkout:

```sh
docker build -t boggart-qualify - < scripts/qualify/linux.Dockerfile
git bundle create /tmp/boggart.bundle HEAD
docker run --init --name boggart-qualify \
  -v /tmp/boggart.bundle:/boggart.bundle:ro \
  -e LIBGL_ALWAYS_SOFTWARE=1 \
  -e QUALIFY_NOTE="A container with a virtual display (Xvfb, software GL), not a physical host." \
  boggart-qualify sh -c 'git clone -q /boggart.bundle src && cd src &&
    xvfb-run -a -s "-screen 0 1920x1200x24" scripts/qualify.sh'
docker cp boggart-qualify:/home/q/src/docs/research/qualification/. docs/research/qualification/
docker rm boggart-qualify
```

This qualifies the build, the suites and the drawing code. It says nothing
about a real GPU, window manager, compositor or input device.

## Records

- [2026-12-24, Linux arm64 container](2026-12-24-linux-7-0-14-linuxkit-44df2f7970.md):
  partial, no failures. Virtual display, not a physical host.
- [2026-12-23, Linux arm64 container](2026-12-23-linux-7-0-14-linuxkit-9be1ce30a4.md):
  partial, no failures. Virtual display, not a physical host.

The September 2026 Linux run predates the scripts; see
[linux-runtime-qualification.md](../linux-runtime-qualification.md).
