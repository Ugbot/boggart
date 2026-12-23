# Process-backed native terminals

`require('terminal').open(opts)` starts a Unix process with a controlling PTY
and feeds its output directly into the C terminal core on the shared libuv loop.
It returns the same terminal userdata as `terminal.new`, with row/snapshot,
damage, event and negotiated input-encoder methods. Lua does not read or parse
process output. `terminal.new` remains useful for parser-only terminals.

```lua
local terminal = require 'terminal'
local uv = require 'uv'
local t <close> = assert(terminal.open {
  cmd = '/bin/sh', args = {'-c', 'printf hello'},
  cols = 80, rows = 24, history = 2000,
})
uv.run()
local process = t:process_state()
assert(process.exited and process.eof and process.exit_status == 0)
print(t:row(1).cells[1].text)
```

Options are `cmd` (default `$SHELL`, then `/bin/sh`), `args` (argv tail, at most
1,024 strings), `cwd`, `cols`, `rows` and `history`. Dimensions/history use the
same bounds as `terminal.new`. Strings cannot contain NUL. Validation errors
raise; native spawn failures return `nil, error`. The child inherits the host
environment with `TERM=xterm-256color` and `COLORTERM=truecolor`. Command paths
and environment are prepared before fork; child setup avoids heap allocation.
Inherited host descriptors enumerated before fork are closed in the child.

Additional methods:

- `t:write(bytes)` accepts the whole string into a queue or returns `nil, error`
  without accepting bytes. Writable readiness drains it. The pending queue is
  bounded to 32 MiB; later I/O failures appear in process state.
- `t:process_state()` returns cached PID, exit/EOF status, exit code/signal,
  error code/message, revision, bytes read, read-callback count and queued bytes.
  Reading this state performs no PTY read or waitpid. Parser-only terminals
  return `nil`.
- `t:foreground_group()` explicitly queries the foreground process group;
  this is a process-group ID, not a distinct foreground process PID.
- `t:resize(cols, rows)` prepares both grids, applies kernel PTY geometry, then
  commits without allocation. Preparation/kernel failures preserve the grids.
  After EOF it resizes the frozen parsed grid without touching the closed PTY.
- `t:close()` immediately detaches the parser, stops polling and closes the
  master. HUP requests child shutdown; a 250 ms deadline kills a still-owned
  child. Native memory retires after child reaping and handle close callbacks.
  Explicit close and GC are safe; callers continue pumping uv for cleanup.

Application teardown in CLI, Studio and worker states closes and reaps any
remaining owned PTYs before luv's loop finalizer runs. A thread-local native
ownership list keeps worker loops separate. Parser-only terminals preserve
lazy loop creation. A new process cannot be opened after state teardown starts.

Automatic DA/DSR/OSC replies go directly back through the PTY queue in C.
`t:replies()` retains its explicit reply-queue behavior for parser-only objects.
Key, paste, mouse and focus encoders return bytes; the host sends those bytes
through `t:write`. Event retrieval roots an immutable payload image before
creating Lua tables, so finalizers may close/feed the terminal safely.

The transport lives in `src/bpty.c/.h`: the tracker initially proposed
`src/lterm.c`, but that file already implements CLI completion and stays intact.
`uv_poll` handles master readiness with a 256 KiB callback budget. A SIGCHLD
watcher waits only for its own child, alongside libuv's own process watchers.
Child exit and output EOF are separate: a fast exit cannot discard unread output.
One startup waitpid check covers a child that exits before open returns.

This API is compiled into CLI and Studio. Registered tests exercise actual
controlling terminals, automatic replies, queued input, coordinated resize,
immediate exits, final-output draining, native allocation/ioctl failures,
descriptor cleanup, uv_spawn coexistence, parser failure and deferred close/GC.
`terminal_process_studio` runs the same binding tests using SDL's dummy video
driver; it does not verify rendering or input delivery in a real window.

Studio's terminal pane now uses this API. The old frame-polled PTY module and
Lua byte parser have been removed from production. `geometry()` returns
columns/rows/history as three integers; `process_revision()` is an allocation-free
cached revision check for idle panes. The C renderer context retains only
currently visible immutable rows and reuses unchanged content revisions.

One app-level SDL waiter polls the Unix libuv backend descriptor, coalesces
wakeups and posts SDL events. The main thread dispatches the shared uv loop and
all C/Lua callbacks. Quiet and empty loops park; normal app quit joins the
waiter before native terminal/loop teardown. Windows uses a bounded central wait
fallback until its backend is exercised with BMUX-22.

SDL key metadata feeds the existing native encoders. Printable keys wait for
associated text; IME composition and Kitty repeat/release avoid duplicate bytes.
Ctrl-Alt pane chords and valid Command shortcuts remain app-owned. Paste is
Command-V or Ctrl-Shift-V; Ctrl-V reaches the terminal. Focus, negotiated mouse
reports and fractional wheel input use the same native APIs. Fixed cell drawing
preserves wide tails, clusters, RGB/256 colors, native cursor style and SGR
decorations. One native row-context draw per pane feeds SDL3's existing glyph
batcher; Lua no longer draws or snapshots individual cells. Shaping, selection,
search and the remaining atlas/instancing contract remain Phase 2. Native SGR bold/italic use the family's real faces when the font has
them -- a matching subfont of the same collection (Menlo.ttc), or a sibling
file (`Name-Regular.ttf` beside `Name-Bold.ttf`, `-Italic`/`-Oblique`,
`-BoldItalic`) whose style bits say so -- drawn on the regular's cell metrics.
Whatever is not found is a cached synthetic outline variant sharing the base
font's bytes; see [font variant evidence](benchmarks/2026-10-14-font-variants.md).
Box drawing (U+2500..U+257F), block elements (U+2580..U+259F) and the powerline
separators U+E0B0..U+E0B3 are drawn from rectangles to the cell edges
(`studio/src/boxdraw.c`), so borders join across cells and rows at any font,
size or line height; `renderer.draw_grid` uses the same code.
Programming-font ligatures are optional (`config.terminal_ligatures`, off by
default): runs of single-cell printable ASCII with one style are shaped
together with the style's primary face, and when the font substitutes
anything (`liga`/`calt`, e.g. `->`, `=>`, `!=`) the run's glyphs are drawn,
each anchored to the cell of the character it came from, so the grid never
drifts. A style change, a wide or non-ASCII cell ends a run; runs the font
leaves alone draw exactly as without ligatures (`tests/studio_terminal_ligatures.lua`).

`renderer.new_terminal(font, terminal, theme)` roots its font, terminal and theme.
The theme contains `foreground`, `background` and a zero-based 16-color
`palette`, each an RGBA array, and an optional boolean `ligatures`. `context:draw(x, y, cell_width, cell_height,
first, last)` addresses the combined history/screen with inclusive one-based
rows. It caches C rows and queues independent retained commands. `stats()`
reports captures/submissions/cached rows; `renderer.terminal_sources()` reports
compiled renderer source hashes for benchmark freshness checks. See
[native row evidence](benchmarks/2026-10-14-native-row-renderer.md).
Dirty replay skips rows whose complete ink bounds miss the effective dirty clip.
`renderer.terminal_replay_stats()` reports queued/replayed/skipped rows and dirty
rectangle count for the last completed frame; see
[replay evidence](benchmarks/2026-10-14-row-replay.md).
GPU renderers coalesce synthetic style blocks into bounded shared atlas pages;
software renderers retain separate textures. Completed-frame replay diagnostics
also include glyph batches/quads/switches and logical texture capacities. See
[shared style atlas evidence](benchmarks/2026-10-14-shared-style-atlas.md).

Registered Studio tests cover SDL event injection, native pane/scrollback and
alternate-screen state, a real shell's final output, normal teardown with a
live child, and Vim editing where `/usr/bin/vim` is available. Real-window
macOS runs also verify the shell and Vim paths. The exact former Lua parser is
kept solely as an identified historical termbench reference.

On Windows the same interface is backed by ConPTY (`src/bpty_win.c`, BMUX-22):
`CreatePseudoConsole` over two libuv pipe pairs, child exit through a
registered wait that wakes the loop, `ClosePseudoConsole` (on the threadpool,
since it blocks until its output is read) then `TerminateProcess` after the
same 250 ms grace as POSIX `SIGHUP`/`SIGKILL`, and `ResizePseudoConsole`
inside the guarded resize. The command is resolved against `cwd` and `PATH`
as on POSIX. Windows before 10 1809 gets `UV_ENOSYS` from open; the agent
control channel (`control_fd`) and `foreground_group` return `UV_ENOTSUP`.

**Nothing in this backend has run on Windows yet**, so it is unqualified. What
exists:

- `pty_windows` (`tests/c/pty_windows.c`) is the runtime test: spawn, argv,
  environment and cwd, output, queued input, resize, exit code, kill, and a
  parent whose own output is redirected. It is registered only on Windows and
  has not been run. The Windows step of `scripts/qualify.ps1` (BTEST-31) and
  the Windows job in `ci.yml` run it along with the rest of ctest.
- `pty_windows_compile` and `pty_windows_link` run on other hosts where zig is
  installed. They cross-compile the transport with `zig cc` and link it with
  the runtime test, the terminal core and libuv for Windows. They show that it
  builds and links, not that it works.
- `pty_winargs` tests the argv quoting and environment-block rules everywhere.

No new application throughput, idle CPU, RSS or key-to-pixel latency claim follows from these tests.
