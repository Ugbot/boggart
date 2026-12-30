# Server-owned Bmux terminals

`boggart serve` now owns native PTY/grid objects independently of HTTP clients.
Closing a client connection leaves its terminals running. A later client uses
the same opaque terminal ID and runtime generation to read or control the same
process. This is BMUX-30's server foundation. Studio's local Bmux panes still
own their local terminals; thin Studio/cTUI attachment, live replay and layout
recovery are built on it (BMUX-32/34/35 and BMUX-31/33, landed): see
[terminal attachments](bmux-terminal-attachments.md), [the cTUI](bmux-ctui.md)
and [recovery](bmux-recovery.md).

Start a dedicated host on an owned private directory's Unix socket:

```sh
bmux_directory=$(mktemp -d /tmp/boggart-host-XXXXXX)
boggart serve --socket "$bmux_directory/control.sock"
```

From another terminal, create a shell with a literal executable/argument vector:

```sh
curl --unix-socket /path/to/private/control.sock \
  -H 'Content-Type: application/json' \
  --data '{"cmd":"/bin/sh","args":[],"cols":80,"rows":24,"history":2000}' \
  http://localhost/terminals
```

Use the returned `id` in subsequent routes. Private UDS peer/ownership checks
and the existing control capability policy apply. TCP listeners retain their
existing bearer-token rules; terminal routes do not bypass them.

| Method | Route | Input / result |
| --- | --- | --- |
| POST | `/terminals` | `{cmd?, args?, cwd?, env?, cols?, rows?, history?}` → 201 lifecycle record |
| GET | `/terminals?offset=0&limit=64` | Metadata page, total and next offset |
| GET | `/terminals/:id` | Native process outcome, geometry and lifecycle |
| GET | `/terminals/:id/screen?first=1&count=24` | Non-destructive visible cell rows, cursor/modes and process status |
| GET | `/terminals/:id/find?q=TEXT&dir=up\|down&from=LINE&limit=1..64&generation=N` | Find plain text (ASCII case-insensitive, never across rows) in the whole retained history and the screen, past any attachment's tail (BMUX-27). Lines count from the oldest history row; the scan starts next to `from` (exclusive) and does not wrap. Answers `{total, history, matches:[{line, text}]}` with control bytes replaced |
| POST | `/terminals/:id/clear` | Clear the scrollback, keeping the screen, as ED 3 does (BMUX-27). Body `{generation}`; a controlled terminal takes it only from its controller (the same credentials and `command_seq` as `input`) |
| POST | `/terminals/:id/input` | `{generation, text}` → accepted byte count |
| POST | `/terminals/:id/resize` | `{generation, cols, rows}` → current metadata |
| POST | `/terminals/:id/close` | `{generation}` → closed lifecycle record |

An omitted command uses the server's shell; cwd defaults to its working
directory. `args` and `env` are dense literal arrays. Environment overrides use
`KEY=value`, with the existing native TERM/private-channel rules. Neither argv
nor environment values are enumerated in lifecycle metadata. Commands may of
course print their own environment to the terminal grid. JSON input must be an
object and unknown option/mutation fields are rejected.

IDs include a random per-server prefix and monotonically increasing serial;
they are never reused within that host. This version creates generation 1 and
does not restart records in place. Input, resize and close require that exact
generation. After a client first attaches, input and resize also require its
explicit controller lease; see [attachment cursors and ownership](bmux-terminal-attachments.md).
A PID is metadata, not authority. Creation may return a record with
`state=failed` when the executable/cwd cannot be started; inspect its error.
Native exit status/signals and output EOF determine completion. Exited grids
remain readable/resizable until closed or evicted. Close is idempotent and
reports `stopped` if native completion was not already known; it requests native
teardown without inventing a successful exit or signal outcome.

## Bounds and ownership

The registry defaults to 256 retained records and 32Mi reserved logical cells,
accounting for `cols * (rows + history)` per open grid. These are admission
budgets, not measured RSS limits. Only completed/closed history can be evicted;
live terminals are never replaced to admit another request. Failed capacity
requests do not kill live processes. Trusted embedding callers may configure
`control.start{terminal_limits={max_records=..., max_cells=...}}`.

A terminal holds two of the server's open files, and each client showing it one
more. macOS starts a program with room for 256, so `boggart` and Studio raise
their own limit at start to 10240, or to the hard limit where that is lower.
Programs they start inherit it. With no file left, a request that needs one is
refused with an error; the terminals that are open stay.

Dimensions are 1..4096; history is 0..100000 rows. Argument vectors are bounded
to 128 entries/64KiB; environment overrides to 64 entries/64KiB. Input is at most
64KiB per request and retains the native bounded queue/backpressure behavior.
Listing returns at most 64 records. Screen reads return at most 64 visible rows
and 32768 cells; choose a smaller count for wide grids. Screen reads do not
acknowledge damage, consume terminal events or affect another reader. They are
an observation endpoint, not the ordered snapshot/replay protocol in BMUX-32.

Native C continues to own PTY I/O, parsing, replies, process status, deferred
close and reaping on the existing libuv loop. Lua holds the registry and route
policy. No per-terminal polling timer or worker thread was introduced, so
cross-thread bus delivery is not involved. `control.stop()` closes all retained
native terminals. Unix serve now catches SIGINT/SIGTERM and runs shutdown when
the daemon actor reaches its next job boundary; an in-flight model job is not
forcibly aborted by this change. Native teardown escalates owned children that
ignore HUP. SIGKILL, server crashes and machine restart do not preserve these
PTYs; durable restore is separate from live client disconnect survival.

The [product native attachment client](bmux-terminal-client.md) and snapshot/
replay transport now exist, including the measured normal-build reconnect gate.
Server-owned agents and their Fleet ([bmux-server-agents.md](bmux-server-agents.md)),
terminal CLI verbs such as `boggart ctl send-text` and `read-screen`
([bmux-manual-agents.md](bmux-manual-agents.md)) and Studio's reconnect to the
persistent session ([bmux-studio-layout.md](bmux-studio-layout.md)) are built on
it. Server panes get the same pane context as Studio's manual registrar
(BMUX-179). The Windows ConPTY transport exists but is not yet
qualified on Windows (see [terminal-process](terminal-process.md)).

See [the persistent-host design](tmux.md),
[native control/authentication](control-surfaces.md), and
[verification evidence](benchmarks/2026-10-15-server-terminals-verification.md).
