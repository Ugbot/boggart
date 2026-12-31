# Terminal performance ledger

BMUX targets a terminal multiplexer with cmux capabilities and lower overhead.
`termbench` measures repeatable parse/grid throughput in the native C terminal
core and the previous Lua reference. BMUX-9 supplies this harness. BMUX-101 adds
validated server-to-Studio presentation timing below; BMUX-102 adds
[separate-process startup, 1/10/100-pane resources and socket RTT](termbench-system.md).
BMUX-11 adds the [same-machine Ghostty parse baseline](#same-machine-ghostty-parse-baseline-bmux-11)
below; the application-level cmux/Ghostty rows are still pending
([how to measure them](#measuring-cmux-and-ghostty-bmux-11)). Startup
profiles and measured boundaries must match before drawing comparative conclusions.

## Server-to-Studio presentation latency (BMUX-101)

`tools/termbench/studio_latency.lua` runs a real server-owned C raw-PTY fixture,
joins the production layout, takes its controller lease, injects SDL key/text
events, and waits for the corresponding RGB cell in a successfully presented
frame. A native, opt-in script probe timestamps immediately after
`SDL_RenderPresent`, then validates one pixel from the retained scene texture.
No sampling/timing/readback occurs in ordinary sessions. It records every input,
timestamp, latency, frame serial and readback cost. Old frames, wrong pixels and
failed readbacks cannot satisfy a sample. Setup waits for real geometry and
scrolling to settle; an unchanged cached frame is not counted as a new present.

```sh
cmake --build build -j8
env -u SDL_VIDEODRIVER \
  HOME="$PWD/build/testhome/termbench-latency-real" \
  BOGGART_HOME="$PWD/build/testhome/termbench-latency-real/.boggart" \
  SHELL=/bin/sh BMUX_BENCH_FIXTURE="$PWD/build/termbench_pty" \
  BMUX_LATENCY_SAMPLES=200 BMUX_LATENCY_WARMUPS=20 \
  BMUX_BENCH_BUILD_LABEL=RelWithDebInfo-none \
  BMUX_LATENCY_REPORT="$PWD/build/studio-key-present.json" \
  BOGGART_STUDIO_SCRIPT="$PWD/tools/termbench/studio_latency.lua" \
  ./boggart-studio .
```

Run uncontended from the repo root, with the actual window renderer. The C
fixture is POSIX-only. `BMUX_LATENCY_FPS` optionally overrides production frame
pacing (default 60); samples allow 1–10000 and warmups 1–1000. Normal GC remains
enabled. The report includes both executable hashes, fixture/script/font
hashes, compiled terminal/renderer identities, machine and geometry. The
controller resizes the initial 80x24 PTY to the actual visible pane, which is
reported. The server uses the full control policy and named SQLite journal.

This measures **synthetic key to application presentation API return**, not
physical display scanout or randomized human arrival. Injection occurs from a
core coroutine after a frame. GPU readback follows the timestamp and is excluded
from the current sample; its cost can perturb subsequent frames. In particular,
SDL may submit work before the GPU completes it. Do not interpret this as a
photon latency, add it to unrelated draw timings, or compare it with another
terminal measured at a different boundary. See the official
[present](https://wiki.libsdl.org/SDL3/SDL_RenderPresent) and
[readback](https://wiki.libsdl.org/SDL3/SDL_RenderReadPixels) contracts.

Initial real Metal capture, 2026-10-16, Apple M5 Max, Darwin 25.6.0,
RelWithDebInfo/no sanitizer, 60 fps, 172x34 viewport, 200 samples after 20 warmups:

| Metric | p50 | p95 | p99 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Synthetic key to present return | 2.659 ms | 5.246 ms | 16.448 ms | 17.960 ms |
| Subsequent one-pixel validation readback | 5.653 ms | 6.171 ms | 6.256 ms | 7.621 ms |

[Raw samples and identities](benchmarks/2026-10-16-studio-key-present.json).
Nearest-rank quantiles; p95 requires at least 20 samples and p99 at least 100.
This is one Boggart capture and establishes no cmux/Ghostty advantage. CTest's
three-sample dummy-renderer run checks correctness only and emits no p95/p99.

A separate real Metal run on 2026-10-17 used the same 172x34 viewport and 200
samples, with the frame cap set to 120 fps. The single server-owned PTY was
otherwise idle; this was not a flood test.

| Metric | p50 | p95 | p99 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Synthetic key to present return | 14.651 ms | 25.583 ms | 28.566 ms | 36.840 ms |
| Subsequent one-pixel validation readback | 0.292 ms | 1.732 ms | 1.940 ms | 1.946 ms |

[Raw samples and identities](benchmarks/2026-10-17-studio-key-present-120.json).
This run misses the provisional p99-under-8-ms target. The 60 fps capture above
used a different build and was taken on a different day, so these runs do not
isolate the frame-cap effect. This remains a synthetic application-presentation
measurement, not a physical scanout or comparison with cmux/Ghostty.

### Flood gate (BMUX-28)

`BMUX_LATENCY_FLOOD=1` adds two floods to the run above, after the idle samples:
`yes`, and a repeated `cat` of a generated file. Each scrolls the attached pane
as fast as its PTY accepts bytes while keys are still injected and timed. Add to
the command above:

```sh
  BMUX_LATENCY_FPS=120 BMUX_LATENCY_FLOOD=1 BMUX_FLOOD_REQUIRE=pass \
```

`BMUX_LATENCY_FPS=120` sets the cap for this run only; Studio's own default
stays 60, and a flood run at a lower cap is reported as `invalid`.

| Environment option | Default | Meaning |
| --- | --- | --- |
| `BMUX_LATENCY_FLOOD` | `0` | `1` runs both floods |
| `BMUX_FLOOD_MIN_MS` | 10000 | shortest measured flood, 1–600000; sampling continues until both this and the sample count are met |
| `BMUX_FLOOD_CAT_MB` | 16 | size of the generated file, 1–1024, deleted afterwards; the `cat` restarts, so the pane sees as many bytes as the run lasts |
| `BMUX_FLOOD_REQUIRE` | unset | `pass`: exit 1 unless the gate passes; the report is written either way |

Both floods number their lines. Studio presents only frames that differ, and a
screen of bare `yes` never changes, so it has no frame rate to measure. The
fixture (`termbench_pty COMMAND...`) keeps the marker cell on the last row and
scrolls the flood above it, into history. A key therefore waits for what is
already queued in the PTY, as in a real shell.

Per flood, the report's `floods` entry holds presented frames per second, the
longest gap between two turns of the UI loop, key-to-present quantiles, bytes
through the pane and every raw key sample. The verdict, `flood_verdict`, is:

- `pass`: at least 114 presented fps (120 less 5%, since a paced loop lands just
  under its cap), no loop gap of 25 ms or more (three frame periods), and
  key-to-present p99 below 8 ms, for both floods;
- `fail`: one of those missed in a run that counts;
- `invalid`: the run cannot count: a dummy display, a cap below 120 fps, fewer
  than 100 key samples, or under 1 MB/s through the pane.

The one-pixel readback after each present is inside the loop gap and lowers the
frame rate slightly. CTest's `studio_termbench_flood` is a short dummy-display
run that checks the tool and must come out `invalid`. No flood has yet been
recorded on a real, idle display, so the gate is open.

### Metal backend decision gate (BMUX-29)

A native Metal backend is built only if the SDL_Renderer is what misses the
keypress-to-pixel target (p99 below 8 ms). Missing the target is not enough:
the miss has to be the renderer's. Each sample in a new report therefore also
carries `render_ns`: from the start of the presented frame's command replay
(`rencache_end_frame`) to the same post-present timestamp. That span covers
replay, compose and `SDL_RenderPresent`, which is all a different GPU backend
could shorten. Lua drawing, PTY, server, stream and frame pacing fall outside
it. GPU work that SDL submits but has not finished by present return is not in
it; the readback that follows shows that cost separately.

`measure.renderer_gate` subtracts `render_ns` from each sample's latency. If the
p99 of what is left still misses the target, even a renderer that cost nothing
would miss: the verdict is `not-renderer-bound` and no spike is warranted.
If the rest meets the target, the verdict is `renderer-bound` and the spike is
warranted. `met` means the target holds as it is. `studio_latency.lua` writes
the verdict into the report as `metal_gate`. For a saved report:

```sh
./boggart --eval tools/termbench/metal_gate.lua -- build/studio-key-present.json
```

Status: undetermined. Both recorded Metal captures above miss the target
(p99 16.4 ms at 60 fps, 28.6 ms at 120 fps), but they predate `render_ns`, so
the gate cannot tell the renderer's part from the rest and reports
`undetermined`. The 60 fps capture's median of 2.7 ms already includes one
whole render and present, and its p99 tail is about one 60 fps frame interval,
which suggests frame phase rather than the renderer, but that is not the
measurement. The next uncontended run of the command above decides it. The
Metal spike is not started.

```sh
ninja -C build termbench
ctest --test-dir build -R '^termbench$' --output-on-failure
BOGGART_HOME=build/termbench-home ./boggart --eval tools/termbench.lua -- --json --output build/termbench.json
BOGGART_HOME=build/termbench-home ./boggart --eval tools/termbench.lua -- --bytes 4194304 --samples 5 --chunk 4096
BOGGART_HOME=build/termbench-home ./boggart --eval tools/termbench.lua -- --backend termbench.backends.lua --output build/termbench-lua-comparison.json
```

Run from the repository root. `--help` lists all options. The Ninja target needs
no window server, PTY, child shell, Zig or external terminal installation, and
uses an isolated Boggart home. The JSON report includes machine/OS identity,
runtime versions, time, dimensions, chunk size, parser/corpus SHA-256 hashes and
every timed sample.

## What is measured

Five deterministic, vtebench-style workloads repeat complete units up to at
least the requested byte count:

| Scenario | Traffic |
| --- | --- |
| `plain` | Large text output with CR/LF, like `cat` |
| `dense-sgr` | Frequent attributes, 16/256-colour and RGB SGR |
| `unicode` | Multibyte scripts, wide characters, combining and ZWJ sequences |
| `scroll` | Sustained row output and scrollback eviction |
| `alt-screen` | Alternate-screen switches, clears, cursor addressing and scroll regions |

The runner precomputes feed chunks, validates whole-stream versus seven-byte
and requested-size chunks, warms once, then measures fresh terminals with
`uv.hrtime`. Construction, snapshot comparisons, JSON encoding, and full GC
before each sample are outside the interval. Normal GC during parsing remains
enabled. The interval includes grid writes and scrollback, not rendering or PTY
transport. MB/s means decimal megabytes per second, calculated from actual
bytes fed and the median elapsed time; all elapsed samples remain in the JSON.

The Lua reference backend loads the exact v1 Studio parser frozen at
`tools/termbench/reference/terminalview-v1.lua` before native pane integration
(origin commit `93772f7`, SHA256
`74b819186f68abd48ee7db85fbe12ef50cd9fcc148d11b022f35a020880a38b7`).
It uses inert UI dependencies in a separate Lua environment and is identified
as `studio-lua-reference`; it does not represent the current production pane.
It implements only the historical toy
behaviour: alternate screen, scroll regions, 256/RGB colour, wide-cell layout and
grapheme clustering are missing. Reports retain throughput for those streams
while listing missing features; `--require-features` rejects them. Agreement
between chunk sizes verifies streaming consistency, not VT conformance; the
[Ghostty differential suite](terminal-differential.md) (BMUX-23) checks that.

## Backend interface and budgets

The default `termbench.backends.native` adapter uses `require("terminal")` in
both front ends. Its feed call goes directly to the C parser/grid, with no Lua
callbacks per byte. It supports the tested alternate screen, scroll regions
and 256/RGB SGR paths, wide-cell pairs and bounded grapheme layout. Its
snapshot copies complete cluster text, the active screen, styles, cursor/modes, scrollback and pending
parser diagnostics. Both adapters use a 2000-row history limit. The native
report records 57 source/header hashes compiled into the current executable, and the
adapter rejects a checkout that differs from those hashes before timing.

`--backend MODULE` selects a Lua adapter loaded from `tools/?.lua` or the normal
module path. Its interface is:

```lua
return {
  name = "backend-name",
  features = { alt_screen = true, scroll_regions = true, truecolor = true,
    color256 = true, wide = true, graphemes = true },
  new = function(opts) -- opts.cols, opts.rows
    return terminal -- :feed(bytes), :snapshot(), :close()
  end,
}
```

`snapshot()` returns a deterministic JSON-compatible value containing observable
screen, cursor, styles, scrollback and pending parser state. Backend names and
feature declarations identify what each measurement actually covers.

`--budgets PATH` reads an explicit JSON object, for example
`{"plain":{"min_mbps":0.1},"scroll":{"min_mbps":0.1}}`. A floor can also be given
per processor, `{"plain":{"min_mbps":{"arm64":0.2,"x86_64":0.1}}}`: the command
takes the one of the machine it runs on, and fails where there is none. Unknown scenario names,
invalid budgets, inconsistent snapshots and throughput below a supplied floor
fail the command. Compare identical corpora, dimensions, chunk sizes, GC policy
and workload scope. Ghostty/cmux end-to-end PTY throughput must not be labelled
a parser-only comparison.

The `termbench` build target runs all five native scenarios with 1 MiB corpora,
25 timed samples, 4096-byte feeds and required feature coverage. It applies
[`tools/termbench/ci-budgets.json`](../tools/termbench/ci-budgets.json).
The same run is the ctest `termbench_gate` (labels `gate;perf`, run serially),
so the landing gate's ctest enforces the budgets. It adds `--cpu-clock`, which
times process CPU instead of the wall clock: the parser is CPU-bound, and on a
shared landing machine wall-clock throughput fell below the floors under load
while CPU throughput did not. A floor is held against the fastest sample
(`best_mbps`), not the median: other work on the machine only ever slows a
sample down, and a slower parser slows them all. The report's `clock` field says which was used; its report goes to
`build/termbench-gate-report.json`. `termbench_gate_trips` proves the gate can
fail: `BOGGART_TERMBENCH_INJECT_DELAY_MS=N` adds N ms to every timed sample
(`BOGGART_TERMBENCH_INJECT_SCENARIO=NAME` limits it to one scenario), and the
test passes only when the run fails naming `scroll`. A slowed report records
`injected_delay`. Both are registered only for non-Debug builds without a
sanitizer, since the floors assume optimized code.

A floor is about 0.6 of what the slowest machine of the landing gate reaches, so
that a loss of half the speed fails there and a busy machine still passes. MB/s
of CPU time on 2026-12-31, the lowest of the runs where there were several:

| Scenario | M5 Max, load 150 | Floor, arm64 | 2013 Mac Pro, quiet | The same, beside a test suite | Floor, x86_64 |
| --- | ---: | ---: | ---: | ---: | ---: |
| plain | 1,157 | 700 | 383 | 344 | 230 |
| dense-sgr | 297 | 180 | 89 | 90 | 60 |
| unicode | 146 | 90 | 42 | 46 | 29 |
| scroll | 634 | 400 | 209 | 184 | 125 |
| alt-screen | 137 | 85 | 46 | 40 | 27 |

The quiet column takes the slower of two Mac Pros (macOS 12) per scenario; the
suite ran five tests at a time on one of them. Every figure is at least 1.45
times its floor. On both kinds of machine, samples slowed to half the speed fail
all five scenarios and samples slowed to 0.8 of it pass. On the Mac Pros the CPU
clock does not hide other work: two threads share a core, and a busy neighbour
halves the CPU throughput for as long as it stays. Beside the suite some medians
of five samples came out at half (dense-sgr 45 for 90), because five samples of a
parser this fast are over in 60 ms. That is why the gate takes 25 and looks at
the fastest. A machine with every hardware thread busy throughout was not measured
and may fail.

Hosted CI runners apply
[`ci-budgets-hosted.json`](../tools/termbench/ci-budgets-hosted.json) instead
(`-DBOGGART_TERMBENCH_BUDGETS=...` at configure). Nobody has measured them, so
their floors are the permissive ones from before the parser had its fast paths.
None of the floors is a cmux or Ghostty parity claim. The target writes its machine-specific result to
`build/termbench-ci-report.json`. The local reference capture from 2026-10-17
is saved as [termbench CI Mac report](benchmarks/2026-10-17-termbench-ci-macos.json).

## Baseline status and phase gates

Development reference measured 2026-10-13 on this Mac (Darwin 25.6.0, arm64;
RelWithDebInfo build, Lua 5.5, libuv 1.52.1): 80×24, 4096-byte chunks,
three timed samples after warmup, approximately 1 MiB per scenario, GC enabled.
Parser source SHA-256:
`74b819186f68abd48ee7db85fbe12ef50cd9fcc148d11b022f35a020880a38b7`.
The complete local report is `build/termbench-lua-baseline.json`.

| Scenario | Bytes fed | Median ms | MB/s | Feature coverage |
| --- | ---: | ---: | ---: | --- |
| plain | 1,048,629 | 591.19 | 1.774 | current toy text/grid handling |
| dense-sgr | 1,048,608 | 564.15 | 1.859 | 256/RGB colour missing |
| unicode | 1,048,600 | 616.30 | 1.701 | wide/grapheme layout missing |
| scroll | 1,049,152 | 1,377.44 | 0.762 | current toy scrollback handling |
| alt-screen | 1,048,750 | 2,626.54 | 0.399 | alt-screen/scroll regions missing |

The Lua results are a development reference. The same-machine Ghostty parse
baseline is in the next section; the native core is ahead of it. BMUX-10
records Boggart's process startup, idle CPU/RSS at 1/10/100 panes, socket RTT
and validated key-to-presentation p99; see [system results](termbench-system.md)
and the presentation capture above. No performance win over the cmux or Ghostty
apps is established.

## Same-machine Ghostty parse baseline (BMUX-11)

`tools/ghostty/bench_parse.py` compiles one C harness,
[`tools/ghostty/parse_bench.c`](../tools/ghostty/parse_bench.c), twice: against
the native core and against the pinned libghostty-vt that the differential
oracle uses (`ghostty-oracle` target, upstream `05dcf887`, ReleaseFast). It
feeds both the exact termbench corpora, dumped by
`tools/termbench/dump_corpus.lua`, at 80×24, 4096-byte chunks and a 2000-line
history, with grapheme mode 2027 on for both. Construction and an end-state
digest (cursor, visible text, widths, colours) sit outside the timed loop; the
digest must agree between backends. Backend order rotates each round. Thread CPU
time is the headline clock and wall time is kept beside it.

```sh
cmake --build build --target ghostty-oracle   # or tools/ghostty/build_oracle.py --work-root DIR
python3 tools/ghostty/bench_parse.py --oracle-work-root build/ghostty-oracle \
  --output build/parse-native-vs-ghostty.json
# Optionally also time a SIMD build, as the Ghostty app ships:
#   (cd DIR/source && zig build -Demit-lib-vt=true -Doptimize=ReleaseFast -Dsimd=true --prefix DIR/install-simd)
#   ... --simd-prefix DIR/install-simd
```

Capture 2026-12-31, Apple M5 Max (18 cores), Darwin 25.6.0, RelWithDebInfo
native core, Apple clang 21, six rounds of five samples after one warmup per
backend. The machine was heavily shared (load average above 100 at start and
end), which slows every backend. The ratio is the comparable figure, since the
backends ran interleaved under the same load.
[Raw report](benchmarks/2026-12-31-parse-native-vs-ghostty.json).

| Scenario | Native CPU MB/s | Ghostty CPU MB/s | Ghostty SIMD CPU MB/s | Native ÷ Ghostty SIMD | End state agrees |
| --- | ---: | ---: | ---: | ---: | --- |
| plain | 1156.5 | 884.4 | 885.2 | 1.31 | yes |
| dense-sgr | 281.6 | 249.4 | 260.6 | 1.08 | yes |
| unicode | 141.1 | 109.1 | 117.3 | 1.20 | yes |
| scroll | 627.8 | 566.8 | 558.8 | 1.12 | yes |
| alt-screen | 145.4 | 103.8 | 106.7 | 1.36 | yes |

This was the slowest of three captures taken one after the other. The other two
gave ratios of 1.30 and 1.34 (plain), 1.09 and 1.11 (dense-sgr), 1.18 and 1.20
(unicode), 1.11 and 1.22 (scroll), 1.34 and 1.38 (alt-screen). A capture later that
day, after more fixes to the core, gave 1.26, 1.08, 1.16, 1.13 and 1.36.

The [2026-12-22 capture](benchmarks/2026-12-22-parse-native-vs-ghostty.json) had
the native core at 0.08, 0.26, 0.48, 0.10 and 0.24 of the SIMD build. The
difference is in the [terminal core](terminal-core.md): text reaches the grid in
runs instead of one character at a time, CSI sequences are read whole, and a row
knows how far it has been written, so a scroll or a clear does not visit blank
cells.

The native core writes the blanks of a cleared row when the row is first read,
and the digest that reads them is outside the clock. With a read of every row and
all of the history put inside it, a separate run on the same machine still had
the native core ahead in all five scenarios, nearest in dense-sgr at 1.04.

The figures are from one Apple silicon machine; x86_64 has not been measured
against Ghostty. This is library-to-library parse/grid work with no PTY, renderer
or application: it is not a comparison of the Ghostty or cmux apps.

## Targets

| Measure | Target | Status |
| --- | --- | --- |
| Parse/grid throughput | Per scenario, native CPU MB/s at least the Ghostty SIMD figure from `bench_parse.py` on the same machine and run (ratio ≥ 1.0) | Final. Measured 2026-12-31: ratio 1.08–1.36, met on Apple silicon |
| Cold start | Below 100 ms (provisional) | Pending matched cmux/Ghostty capture |
| Idle RSS at 1/10/100 panes | Below one quarter of cmux (provisional) | Pending matched cmux capture |
| Control socket RTT | Below 100 µs (provisional) | Pending matched cmux capture |
| Keypress-to-pixel p99 | Below 8 ms with 120 fps flood scrolling (provisional) | Pending matched capture. Boggart alone, idle pane: 16.4 ms at 60 fps, 28.6 ms at 120 fps, so unmet; whether the renderer is the cause is [undecided](#metal-backend-decision-gate-bmux-29) |

The parse target is final because both sides are measured through the same
harness and boundary. The others stay provisional until cmux and Ghostty are
measured on this machine. cmux 0.65.0 and Ghostty 1.3.1 are installed here, but
neither has been launched for a capture: the tools below open windows, take the
focus and create panes on the operator's desktop, and need an idle machine.
Later phase gates must also prove features, terminal correctness
([differential suite](terminal-differential.md)) and detach/reattach behaviour.

### Measuring cmux and Ghostty (BMUX-11)

Run these on macOS, uncontended, with neither app open. Both refuse to start
without `--launch`, and refuse when the app is already running.

```sh
python3 tools/termbench/cmux_baseline.py --launch --output docs/benchmarks/DATE-cmux.json
python3 tools/termbench/gui_baseline.py cmux --launch --output docs/benchmarks/DATE-cmux-gui.json
python3 tools/termbench/gui_baseline.py ghostty --launch --output docs/benchmarks/DATE-ghostty-gui.json
python3 tools/termbench/ledger.py --write docs/benchmarks/DATE-*.json
```

`cmux_baseline.py` measures launch to first control-socket answer, app-tree RSS
at 1/10/100 panes and `cmux ping` round trips. Its ping time includes CLI process
start, so it is an upper bound and not the raw-socket RTT Boggart reports.

`gui_baseline.py` measures from outside the app with `build/screen_probe`:

- launch to the first window the window server lists, polled about every
  millisecond. The window may not have terminal content yet, so this is not the
  boundary of Boggart's first validated terminal present;
- a posted key to the ScreenCaptureKit display time of the first captured frame
  that shows it, with `termbench_pty` running in the terminal. Warmup keys find
  the pixel to watch. This ends at display time, later than the present return
  Studio's own reports use, so do not compare the two.

Key timing needs the Screen Recording and Accessibility permissions for the
terminal that runs it; without them the probe exits 77 and measures nothing. No
Boggart figure has been taken at this boundary yet.

CTest's `termbench_baseline` runs these tools against stub apps.
`termbench_screen_probe` checks the probe on a stub window with known delays; it
shows that window on the desktop, so it is skipped unless `BOGGART_GUI_TESTS=1`.

## Saved captures

`tools/termbench/ledger.py --write REPORT...` writes these rows from saved
reports and links each to its evidence; do not edit them by hand. It refuses a
dummy display, and a load average above a quarter of the CPUs unless
`--allow-loaded` marks the row. The October reports predate the load field.
Compare only rows with the same boundary.

<!-- termbench-ledger:begin (written by tools/termbench/ledger.py) -->
| Subject | Measure | Result | Samples | Boundary | Captured | Load | Report |
| --- | --- | --- | ---: | --- | --- | --- | --- |
| Boggart | Cold start | p50 1011.669 ms, p95 1352.467 ms, max 1405.999 ms | 20 | server spawn to first validated terminal present | 2026-10-16 | not recorded | [report](benchmarks/2026-10-16-bmux-system.json) |
| Boggart | Control round trip, 1 pane | p50 0.654 ms, p99 11.570 ms | 1000 | `/health` on a new socket connection | 2026-10-16 | not recorded | [report](benchmarks/2026-10-16-bmux-system.json) |
| Boggart | Control round trip, 10 panes | p50 0.656 ms, p99 16.328 ms | 1000 | `/health` on a new socket connection | 2026-10-16 | not recorded | [report](benchmarks/2026-10-16-bmux-system.json) |
| Boggart | Control round trip, 100 panes | p50 0.644 ms, p99 10.068 ms | 1000 | `/health` on a new socket connection | 2026-10-16 | not recorded | [report](benchmarks/2026-10-16-bmux-system.json) |
| Boggart | Idle RSS, 1 pane | 194.5 MiB | 3 | server, Studio and fixture processes | 2026-10-16 | not recorded | [report](benchmarks/2026-10-16-bmux-system.json) |
| Boggart | Idle RSS, 10 panes | 238.4 MiB | 3 | server, Studio and fixture processes | 2026-10-16 | not recorded | [report](benchmarks/2026-10-16-bmux-system.json) |
| Boggart | Idle RSS, 100 panes | 596.3 MiB | 3 | server, Studio and fixture processes | 2026-10-16 | not recorded | [report](benchmarks/2026-10-16-bmux-system.json) |
| Boggart at 120 fps cap | Keypress to pixel, idle pane | p50 14.651 ms, p95 25.583 ms, p99 28.565 ms, max 36.840 ms | 200 | injected key to present return | 2026-10-17 | not recorded | [report](benchmarks/2026-10-17-studio-key-present-120.json) |
| Boggart at 60 fps cap | Keypress to pixel, idle pane | p50 2.659 ms, p95 5.246 ms, p99 16.448 ms, max 17.959 ms | 200 | injected key to present return | 2026-10-16 | not recorded | [report](benchmarks/2026-10-16-studio-key-present.json) |
<!-- termbench-ledger:end -->

## Native C development measurement

Measured sequentially on 2026-10-13 on the same Mac/configuration described
above, after full tests and sanitizer jobs finished: 80×24, 4096-byte chunks,
three samples, approximately 1 MiB per scenario, normal GC. Construction,
snapshots and encoding remain outside the timing interval. The Lua reference
and native core were measured with the same rebuilt executable. Corpus hashes,
byte counts and harness options were checked for equality before comparison.
Complete reports, including all samples and compiled source hashes, are saved
in [native report](benchmarks/2026-10-13-terminal-c.json) and
[Lua reference report](benchmarks/2026-10-13-terminal-lua.json).

| Scenario | Native median ms | Native MB/s | Lua MB/s | Scope |
| --- | ---: | ---: | ---: | --- |
| plain | 8.45 | 124.050 | 2.150 | text/grid; native 57.7× reference throughput |
| dense-sgr | 8.04 | 130.416 | 2.589 | native 256/RGB supported; Lua lacks them |
| unicode | 6.03 | 173.866 | 2.505 | both lack wide/grapheme layout |
| scroll | 12.25 | 85.658 | 1.533 | grid/history; native 55.9× reference throughput |
| alt-screen | 46.59 | 22.512 | 1.063 | native alt-screen/regions supported; Lua lacks them |

Plain and scrolling show a substantial improvement over the previous Lua
byte path. Other rows record workload timings with their differing feature
coverage. These are parse/grid measurements, not shell-to-pixel performance or
a comparison with cmux/Ghostty. The studio still uses its Lua parser until
BMUX-21 integration; no live-terminal speed improvement is claimed here.


Link ownership verification (BMUX-17), measured separately after the full test
and parity runs, uses the same 1 MiB scenario targets, 4096-byte chunks and 80x24
geometry with five samples. The source-identified
[link ownership report](benchmarks/2026-10-13-terminal-links.json) records plain
117.913 MB/s, dense-SGR 126.271, Unicode 142.233, scroll 96.685 and alternate screen
24.822. Whole/fragmented grids agree. At that checkpoint Unicode width/graphemes
were unsupported;
these measurements describe native parse/grid work, with no cmux/Ghostty or
live-rendering speed claim. The earlier native artifact retains its original
13-file build identity; it is a historical measurement, not the current source.


Native Unicode printing checkpoint (BMUX-19): the
[Unicode report](benchmarks/2026-10-13-terminal-unicode.json) uses five samples,
1 MiB scenario targets, 4096-byte chunks, 80x24 geometry and 29 compiled source
hashes. All five workloads pass `--require-features` and whole/fragmented grids
agree. Mode 2027 is enabled and snapshots preserve complete cluster text.

| Scenario | MB/s |
| --- | ---: |
| plain | 49.223 |
| dense-sgr | 57.821 |
| unicode | 41.121 |
| scroll | 26.339 |
| alt-screen | 9.744 |

This is a headless parse/grid baseline after wide-pair and grapheme ownership
integration. Throughput is lower than the earlier link-ownership report; no
performance improvement or cmux/Ghostty speed parity is claimed. Studio still
needs the native PTY/parser and renderer integration.


Default-style hot-path optimization (BMUX-60):
[before](benchmarks/2026-10-13-default-style-before.json) and
[after](benchmarks/2026-10-13-default-style-after.json) use seven samples with
the same 1 MiB targets, 80x24 geometry, 2000 history rows, 4096-byte feeds and
normal GC. The 29-file compiled identities differ only in `src/lpage.c`; every
corpus hash, feature check and whole/fragmented equality check agrees.

| Scenario | Before MB/s | After MB/s |
| --- | ---: | ---: |
| plain | 15.065 | 54.460 |
| dense-sgr | 49.402 | 62.390 |
| unicode | 35.375 | 51.526 |
| scroll | 27.448 | 49.422 |
| alt-screen | 9.611 | 19.600 |

Default style ID 0 is permanent and uncounted. Cell retain/release and row
clearing now bypass style-pool calls for that ID; non-default styles, links and
graphemes retain their existing validation and ownership rules.

The [profile and pilot evidence](benchmarks/2026-10-13-default-style-analysis.json)
records a five-second macOS CPU sample (3,765 thread samples, 937 at style
retain/release) and eleven-sample C comparisons. DTrace timed out without
samples, so it supplies no performance evidence. The isolated C pilot improves
every workload; the normal runner's pre-change plain-text samples are highly
variable (21–119 ms), so its apparent plain-text gain is not a reliable estimate
of the optimization. Scroll and alternate-screen gains also appear in the
isolated pilot. Raw timings are retained in both sets of reports.

To reproduce the C pilot, build the chosen revision normally, generate the
1 MiB corpora using `tools/termbench/scenarios.lua`, and compile the
[preserved harness](benchmarks/2026-10-13-default-style-harness.c) with:

```sh
clang -O2 -g -std=c99 -Isrc docs/benchmarks/2026-10-13-default-style-harness.c build/libboggart_vt.a build/libboggart_unicode.a -o /tmp/bmux-core-bench
/tmp/bmux-core-bench /tmp/bmux-plain.bin 11 1
```

Each output line is one elapsed feed time in nanoseconds, after one unscored
warmup. Screen creation and destruction are outside timing. The profile used
the same harness with `plain.bin 1 300` and macOS `sample <pid> 5 1 -mayDie`.
The temporary candidate replaced only the page object; the official after
report uses the normal product build. This measures parse/grid work and does
not establish PTY, GPU, cmux/Ghostty or keypress-to-pixel performance.

Verification: full serial CTest 120/120 (122.32 s), ASan/UBSan focused 21/21
(16.85 s), CLI/Studio parity 32 identical fields, strict C99 warnings and
pinned attribution checks. Exact ownership, Unicode and GC snapshot tests
remain unchanged and pass.
