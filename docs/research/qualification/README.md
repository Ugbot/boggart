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

The build takes every core it sees, which in a container is all of the host's:
`-e CMAKE_BUILD_PARALLEL_LEVEL=6` beside `--cpus 6` holds it. On a machine
whose disk is busy most of the suites' time is spent syncing it;
`--tmpfs /home/q:exec,uid=1001,gid=1001,size=6g` keeps the run in memory. Give
`/tmp` more than 2 GB if it is memory too, since the test runner's own suites
refuse to start with less free.

### A real systemd unit

The suites check `boggart service` with a stand-in `systemctl`.
`scripts/qualify/service.sh` installs, moves, breaks and removes a real user
unit, in a container whose first process is systemd:

```sh
docker build -t boggart-qualify-systemd - < scripts/qualify/systemd.Dockerfile
docker run -d --rm --name boggart-systemd --tmpfs /run --tmpfs /run/lock \
  --security-opt writable-cgroups=true \
  -v /tmp/boggart.bundle:/boggart.bundle:ro boggart-qualify-systemd
docker exec boggart-systemd sh -c 'until loginctl enable-linger q; do sleep 1; done'  # systemd takes a moment
docker exec -u q boggart-systemd sh -c 'cd && git clone -q /boggart.bundle src && cd src &&
  cmake -B build -G Ninja && cmake --build build && scripts/qualify/service.sh ./boggart'
docker stop boggart-systemd
```

systemd must be able to write its cgroups, and needs nothing else: no added
capability, no `--privileged` (Docker 29.9, 30 December 2026).

### Landlock

The jail suites skip, or check less, where the kernel offers no Landlock. In a
container it is the host's kernel that counts. `./boggart doctor` must say
`jail: landlock abi N`, and

```sh
ctest --test-dir build -V -R '^(jail_linux|exec_jail|exec_jail_cwd|coordinator_sandbox|gitplant)$'
```

must show no `skipped` and no `applied no sandbox here`. A build tree in a temp
directory is skipped as well: the jail leaves those writable.

### x86-64 from an ARM machine

`docker build --platform linux/amd64` and `docker run --platform linux/amd64`
give an x86-64 container on an ARM machine, and the recipe above works in it.
Its programs are translated, and they run on the ARM kernel. Apple's translator
offers no Landlock, so every jail suite skips there and the x86-64 half of
`src/ljail.c` is not tested.

```sh
scripts/qualify/x86-vm.sh /tmp/x86-vm
```

builds `HEAD` in such a container, then boots Debian's x86-64 kernel with the
result under QEMU and runs the suites that need a sandbox. A second argument is
a `ctest -R` pattern for other suites. It is emulation all the way down: it
shows that the code is right on that kernel, not how fast it is.

## Records

- [2027-01-01, Linux x86-64 container on an ARM machine](2027-01-01-linux-7-0-14-linuxkit-6284a57f1a.md):
  fail, two suites: one real fault and one time limit, both fixed since. Translated
  code and a virtual display; the sandbox suites ran on an x86-64 kernel in QEMU.
- [2026-12-30, Linux arm64 container](2026-12-30-linux-7-0-14-linuxkit-869b3ff932.md):
  partial, no failures. Virtual display, not a physical host.
- [2026-12-24, Linux arm64 container](2026-12-24-linux-7-0-14-linuxkit-44df2f7970.md):
  partial, no failures. Virtual display, not a physical host.
- [2026-12-23, Linux arm64 container](2026-12-23-linux-7-0-14-linuxkit-9be1ce30a4.md):
  partial, no failures. Virtual display, not a physical host.

The September 2026 Linux run predates the scripts; see
[linux-runtime-qualification.md](../linux-runtime-qualification.md).
