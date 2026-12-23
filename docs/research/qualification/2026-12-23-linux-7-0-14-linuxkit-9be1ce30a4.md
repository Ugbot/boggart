# Linux 7.0.14-linuxkit qualification, 2026-12-23

Verdict: **partial**. Source `9be1ce30a43555243c75eeba53fc7d09ddce26e3`.

Written by `scripts/qualify.sh` / `scripts/qualify.ps1` (BTEST-31). A skipped
step is not qualified; any skip makes the verdict partial.

## Environment

This was an arm64 Docker container (Ubuntu 24.04, ordinary user, on a macOS host), not a physical Linux machine. The display was virtual (Xvfb) and GL was software (Mesa llvmpipe), so nothing here covers a real GPU, window manager or input device.

| Item | Value |
|---|---|
| OS | Linux 7.0.14-linuxkit |
| Architecture | aarch64 |
| Compiler | cc (Ubuntu 13.3.0-6ubuntu2~24.04.2) 13.3.0 |
| CMake | cmake version 3.28.3 |
| Build directory | /home/q/src/build-qualify-9be1ce30a4-1798018549 |

## Steps

| Step | Result | Seconds | Detail |
|---|---|---|---|
| fresh build | pass | 94 | configure + build of every target |
| ctest (full) | pass | 1290.0 | 643/648 passed; log qualify-ctest.log |
| scripted agent session | partial | 2.0 | 1 loop steps skipped; see qualify-session.log |
| Studio window interaction | pass | 23.0 | ui-check; log qualify-studio.log |

## CTest

648 tests: 643 passed, 0 failed, 5 skipped.

Skipped: jail_macos, terminal_resize_large, testrun_adapter_go, provider_claude_loader, wasm_core.

## Failures to ticket

None.

## Notes

Added by hand after the run.

- Partial because of skips only. `jail_macos` is for macOS and
  `terminal_resize_large` has a macOS capture as its fixture; `wasm_core` had
  no wasi-sdk and `testrun_adapter_go` no Go in this image;
  `provider_claude_loader` is live and runs only with `BMUX_CLAUDE_PROBE` set. The skipped session step is the Fleet launch with
  a worktree, which waits on BMUX-142.
- `wasm_core` was run separately, in a linux/amd64 container with the CI
  recipe, and passes there ([wasm-core.md](../../wasm-core.md)).
- Not covered by this record: a physical Linux host and display, Windows, and
  the GitHub Actions run.
