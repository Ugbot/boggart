# C terminal core (BMUX-14/15/16)

`src/lvt.c` owns byte parsing, not a window, PTY, screen or Lua state. Its
`lvt_parser` contains all mutable storage for one stream; the transition table
is immutable. The module requires C99, calls no allocator and has no global
mutable state. `boggart_vt` is compiled with both front ends; its `bterm`
consumer connects parser events directly to C grid dispatch. Both front ends
expose it through `require("terminal")`. Studio uses the C PTY/core and native
row renderer; see [process integration](terminal-process.md) and
[renderer evidence](benchmarks/2026-10-14-native-row-renderer.md).

```c
lvt_parser parser;
lvt_init(&parser);
lvt_feed(&parser, bytes, length, consume_event, context);
/* Repeat feed for each PTY read, without resetting the parser. */
lvt_finish(&parser, consume_event, context); /* Only at process EOF. */
```

`lvt_feed` decodes UTF-8 in the ground state. A consumer that sets `text_runs`, as
the terminal does, gets printable ASCII as one `LVT_TEXT` event for the whole
stretch and other text as `LVT_SCALARS`, an array of decoded codepoints; each
stands for the `LVT_PRINT` events it replaces. How a stream is cut into runs
depends on how it was fed, so only the text in them means anything. The scan uses
NEON or SSE2 where the compiler has them and 8-byte words elsewhere. CSI
sequences go through the same table and actions without an event list per byte.
The parser preserves partial scalars across reads, replaces malformed sequences, and
reprocesses rejected continuation bytes so an ESC/control byte cannot be lost.
Wide-cell widths and grapheme clustering belong to the grid/Unicode work.
String payloads in DCS/OSC/APC remain raw bytes; UTF-8 continuation bytes there
must not become C1 controls. The raw `lvt_next` API exposes the pinned parser
mechanism, including its C1 transition table, for state-machine tests.

Events arrive in exit, transition, entry order. They borrow buffers until the
next byte; consume/copy them synchronously, and never re-enter the same parser
from its callback. CSI/DCS events carry parameter arrays, intermediate bytes,
the final byte and a colon-separator mask. Numeric parameters saturate at
65535. Bounds match the pinned parser: four intermediates and 24 parameters;
excess parameters suppress dispatch. Cancellation/restart and DCS/APC lifetime
events are preserved.

OSC events carry up to 4096 raw payload bytes. Overflow drops the entire
command; CAN/SUB cancel it. A consumer that sets `osc_stream` (the terminal
does, for iTerm2 inline images) instead gets each byte past the buffer as
`LVT_OSC_PUT`, with the buffered prefix attached, and `LVT_OSC_END` carrying the
terminator (0x18/0x1a when cancelled). This deliberately separates the mechanism from
typed OSC handling (BMUX-17). The callback must not treat an OSC event as proof
that a command is valid. Title, cwd, hyperlinks, notifications and shell marks
need their own validation and dispatch. Grid semantics landed with BMUX-16;
Ghostty differential conformance is the BMUX-23 gate.

Verification:

```sh
ctest --test-dir build -R '^vt_parser$' --output-on-failure
python3 tools/check_ghostty_port.py
python3 tools/gen_vt_table.py /path/to/pinned/ghostty --check
```

The C suite traverses all 3584 state/byte combinations, checks cancellation and
restart from every state, high bytes in DCS, ordered events, CSI styles and
overflow, split UTF-8 including EOF, malformed recovery, bounded OSCs and
independent instances. It undoes the text runs and compares whole, split and
byte by byte feeds of random streams, events and parser state both. A million
deterministic adversarial bytes run through the parser for sanitizer coverage. ASan/UBSan and TSan are supported by the
existing `BOGGART_SANITIZER` build option and apply to both the parser library
and its test executable. This suite verifies the parser mechanism; it does not
claim that vim or a multiplexer renders correctly yet.

## Page and style storage (BMUX-15)

`src/lpage.c` stores fixed-geometry screens in contiguous allocations of 16
rows. Visible rows and bounded history use pointer rings; full-screen upward
scroll rotates visible pointers and, once history fills, recycles its oldest
row. Region scrolling moves only pointers within that region. History pointer
capacity grows lazily to its configured limit. Clearing history releases cell
styles/links and frees empty pages. `lpage_usage` reports owned capacity bytes, not
process RSS or allocator overhead. Geometry is limited to 1–4096 rows/columns;
resize/reflow is [terminal-resize.md](terminal-resize.md) (BMUX-20).

Cells preserve codepoint, style ID, hyperlink ID and width/flags. The page layer
now owns wide pairs: putting a width-two glyph creates a width-zero tail;
overwriting or erasing either half clears the pair, and insert/delete repairs
glyphs crossing a cut or the right edge. Whole pairs move with their references.
A WIDE_HEAD blank at a wrapped row's right edge records a wide glyph that starts
on the next row. The native printer (BMUX-19) writes these pairs. Rows expose wrapped and
damage state and a durable content revision. `lpage_ack_damage` acknowledges visible damage after a renderer
consumes it; scrolling conservatively damages the whole visible screen.
Borrowed rows/cells can move or recycle on any mutation, so renderers must not
retain their pointers across terminal updates.

`lpage_put_text` and `lpage_put_cells` write a stretch of cells with one style and
link, and take and drop their references once for the stretch. They stop before a
cell whose old glyph has to be taken apart, which `lpage_put_over` does one at a
time. A row records how far it has been written and whether it holds styles,
links, wide cells or clusters. Clearing a plain row only moves that extent back;
the blanks are written when the row is next read. A read can therefore write to
the row, so a screen belongs to one thread at a time for reading as well.

Native rendering copies text/styles into retained C rows. Its revision cache
is independent of consumable damage flags and row allocation addresses.

`src/lgrapheme.c/h` owns cluster slots per screen. A flagged 16-byte cell stores
its pool ID in `codepoint`; C consumers use `lpage_codepoint` for the base scalar
and `lpage_grapheme` for the full borrowed scalar slice. Only the glyph base owns
that reference; continuation cells own their style/link references. Appending
copies shared clusters before mutation. Slots and scalar storage recycle/free
on last release, including erase, clipping and history eviction. Up to four
scalars sit in the slot itself; longer clusters have a block of their own. The pinned
Ghostty limit of one base plus 64 suffix scalars bounds each slot. Pool capacity
follows peak live cells, not the number of scroll operations. `usage()` includes
`graphemes` and `grapheme_bytes`; screen bytes include the pool. The native printer
and Lua row text use these accessors. A copied C cell can hold its style, link and
grapheme across mutations using `lpage_retain_cell` / `lpage_release_cell`.

`src/lstyle.c` interns default, indexed and RGB colours plus attributes in a
screen-owned hash table. Acquiring a style owns one reference; each cell owns
its own reference, including cells in history. Default style ID 0 is permanent
and uncounted; cell writes and row clearing bypass its ref calls. Non-default
styles keep normal validation and references. Cell edits transfer references
with their cells. Last release removes the hash entry and reuses its ID.
Default ID 0 is permanent. Retain an ID while holding it outside a cell; it
cannot be shared between screens, and a borrowed style value can be invalidated
by the next pool mutation.

```sh
ctest --test-dir build -R '^page_storage$' --output-on-failure
```

The storage suite checks style deduplication and reuse, history eviction,
stable owned bytes after history fills, cell insert/delete reference transfer,
region scrolling and damage. It compares 30,000 mixed operations against a
simple shifting reference screen with exact cell, wrap, history and reference
counts, including multiple page allocations, ring growth and history clearing.
The test and library use the existing sanitizer build option.
The Lua terminal object and live PTYs sit above it; this storage API does not
establish terminal compatibility by itself.

## Headless dispatch (BMUX-16)

`src/bterm.h` exposes a terminal with one owner thread, fixed geometry, a
primary screen with history, a lazily allocated alternate screen without
history, and an optional synchronous reply sink. `bterm_feed` keeps parser
state across reads; `bterm_finish` flushes incomplete UTF-8 at EOF. The callback
must copy or consume replies immediately and must not re-enter the terminal.
An allocation or reply failure makes feed/finish return false until reset;
earlier mutations are retained. Reset clears both screens, history, saved
cursors, modes and parser state while retaining geometry and the reply sink.

`bterm_state` copies cursor position, delayed wrap, margins, pen, cursor shape
and supported mode bits. Screen/style accessors borrow data until mutation;
acknowledge damage through `bterm_ack_damage`. No Lua calls or renderer/PTY
dependencies exist on the byte path.

Dispatch includes cursor movement/position, tab stops, erase, insert/delete
cells and lines, scrolling, top/bottom margins, saved cursors, alternate
screen modes 47/1047/1048/1049 and primary/secondary DA plus DSR/CPR replies.
Origin, autowrap, cursor visibility, insert/newline, application cursor/keypad,
focus, bracketed paste and reverse-video modes are represented. Their consumers
are the key/mouse/paste encoders (BMUX-18) and the live PTY (BMUX-21). Reply
bytes reach the provided sink, which a live terminal writes to its PTY.

SGR preserves indexed colours and supports semicolon and colon RGB forms,
optional colon colour-space fields, underline colour/styles, and standard
attributes/reset codes. Components truncate to eight bits as in the pinned
source. Malformed colon groups are ignored as a unit, a deliberate stricter
boundary than interpreting leftover subparameters as separate attributes.
Erase/insert/scroll blanks use the current background colour and default
attributes.

```sh
ctest --test-dir build -R '^terminal_dispatch$' --output-on-failure
```

Tests assert grids, wrapped rows, margin clipping, history isolation, repeated
alt-screen sets, cursor/style restoration, background erasure, exact reply
bytes and failed-sink recovery. Whole feeds and chunks of 1–17 bytes produce
identical grids/state/replies; 131,072 deterministic adversarial bytes also
match whole versus one-byte feeds and release styles on reset. The standalone
suite is included in sanitizer builds.

Native cells now preserve graphemes and width-two pairs using the generated
Unicode kernel; see [unicode.md](unicode.md). The printer now selects the pinned
SDK profile, while string helpers retain Unicode 16.0.0. Mode 2027 defaults on and
supports DECSET/DECRST and `CSI ? 2027 $ p` queries (1 = set, 2 = reset). RIS
restores the default. Width effects can grow or shrink an existing cell. A wide
glyph at the last column writes a spacer head before wrapping; a one-column
terminal writes a blank. The row it wraps onto is marked as the continuation, and
breaking the glyph there clears the spacer head only while that mark stands: lines
that move or are cleared lose it. Disabled autowrap ignores a wide glyph that cannot fit.
Resize and reflow are covered in [terminal-resize.md](terminal-resize.md) (BMUX-20).

Mode 2026 (synchronized output) is tracked as `terminal.SYNC`; attachment
readers, and so the cTUI and Studio, hold the last complete frame while it is
set and release it on reset or after one second (`sync_limit`). `CSI ? Ps $ p`
and `CSI Ps $ p` (DECRQM) answer every mode the terminal accepts with 1/2 and
anything else with 0. DECLRMM (mode 69) enables DECSLRM (`CSI Pl ; Pr s`):
printing wraps, CR returns, IND/RI/SU/SD/IL/DL scroll and ICH/DCH shift within
the left/right margins, cursor movement stops at them from the inside, and
origin mode is relative to them. A wrap at a side margin does not join rows.
Reverse wrap (`terminal.REVERSE_WRAP`, mode 45) takes CUB and BS from the left
edge back to the row above when that row wrapped into this one; mode 1045
(`terminal.REVERSE_WRAP_EXTENDED`) goes to any row above, and from the top to
the bottom. Both need DECAWM.
XTWINOPS answers size reports only: 18/19 in cells, 14/16 in pixels once the
host has called `bterm_set_cell_size`. Window manipulation and the title report
(21) are deliberately ignored, as are title push/pop (22/23).

Character sets follow Ghostty (BMUX-321): `ESC ( ) * +` designate UTF-8,
ASCII (`B`), UK (`A`) or DEC Special Graphics (`0`) into G0-G3; SI/SO, LS2/LS3
and the one-character SS2/SS3 invoke them into GL. Only 0x00-0xff is remapped.
DECSC/DECRC save the designations and RIS restores UTF-8. DECSTR (`CSI ! p`)
resets cursor visibility, IRM, DECOM, DECAWM (to on, as Ghostty and xterm do),
DECCKM, DECKPAM, DECLRMM, reverse wrap, all margins, the pen, protection, charsets, cursor
style and modifyOtherKeys, and forgets the saved cursor; the screen with its
rows' prompt marks, the cursor position and other modes stay. DECALN (`ESC # 8`)
writes every row and drops the marks. DECSCA (`CSI 1 " q`) and SPA/EPA (`ESC V`/`ESC
W`) write protected cells. DECSED/DECSEL (`CSI ? J`/`CSI ? K`) skip them, and
after SPA so do ED, EL and ECH until a DECSCA or reset. DCS answers DECRQSS
(`m`, ` q`, `r`, and `s` with DECLRMM; anything else gets `ESC P 0 $ r`) and
XTGETTCAP for `TN`, `Co`, `colors` and `RGB`; DCS `q` is sixel (below); other
DCS strings, and APC strings other than kitty graphics, are consumed without a
reply. DA1 and DECID (`ESC Z`) answer `CSI ? 62 ; 4 ; 22 c`: the 4 announces
sixel. DECRQCRA (`CSI Pi ; Pg ; Pt ; Pl ; Pb ; Pr * y`) reports a checksum of a
rectangle, which lets a program read the screen a cell at a time, so it is
silent until the host allows it with `terminal:checksum_policy(true, flags)`
(`bterm_checksum_policy`); no shipped host does. flags are the XTCHECKSUM
(`CSI Ps # y`) bits in force at the start and after RIS or DECSTR, 0 for the DEC
checksum. The pinned
Ghostty differential suite (BMUX-23) is described in
[terminal-differential.md](terminal-differential.md). These C tests cover
dispatch; they are not by themselves evidence that a given application renders
correctly.

Native `terminal:width(text)` and `terminal:take(text, columns)` now expose the
pinned profile and current mode for plain-text layout, with bounded cluster
prefixes. They do not interpret VT cursor/escape behavior or change existing
cell widths. See [native text measurement](terminal-text-layout.md). The general
`sys.width`/`sys.wtake` helpers keep their Unicode 16 scalar policy
([unicode.md](unicode.md)).

## Lua terminal object

`src/lterminal.c` is registered as `terminal` in both front ends and worker
states. It owns the C terminal through userdata; `close`, `__gc` and Lua's
to-be-closed scope cleanup release it. All operations on a closed object fail
except repeated close. The CLI's existing `term` completion API remains separate.

```lua
local terminal = require "terminal"
local t <close> = terminal.new(80, 24, 2000) -- columns, rows, history limit
t:feed(bytes)                              -- entire read goes straight to C
for _, y in ipairs(t:damage()) do
  local row = t:row(y)                      -- copy only the rows needed
  -- render row.cells and row.wrapped
end
t:ack_damage()                             -- after consuming the rows
local reply_bytes = t:replies()             -- consume queued DA/DSR replies
t:resize(100, 30)                          -- transaction across both screens
```

`resize(columns, rows)` accepts dimensions in 1..4096. Same-size calls preserve
all state; allocation failure preserves both screens and raises a recoverable
error. Success reflows primary text when autowrap is enabled, crops alternate
text, remaps cursor/save positions, resets margins and width-dependent tabs,
damages all rows, and invalidates mouse motion. Parser fragments, replies/events,
input modes and host policies survive. Shared pools preserve held style/link IDs
while unpublished geometry retains copied cells. See
[terminal-resize.md](terminal-resize.md) for verified ownership, cached-capacity growth and the
SDK comparison (BMUX-20).

Rows and cursor/margin coordinates are one-based in Lua. Each copied cell has
base `codepoint`, complete UTF-8 `text`, `width`, `flags`, `hyperlink` and a copied
`style` with tagged `fg`, `bg`, `underline` colours and `attrs`. Blank codepoint
is zero and blank/tail text is empty. Pool IDs never appear as Lua codepoints.
The module
exports colour tags and commonly consumed mode bits. `state()` copies cursor,
margins, modes, alternate/pending-wrap state, cursor style and pen.

`snapshot()` copies the active screen, state and diagnostic parser fields;
`snapshot(true)` includes active scrollback. `row(index, true)` copies history
oldest first. Snapshots/rows first copy a complete immutable image into rooted
Lua userdata, then allocate tables/strings. A Lua finalizer can close or mutate
the terminal without invalidating that image; closure during image allocation
raises a closed-terminal error, and growth beyond the allocated capacity raises
a changed-terminal error. Copies stay independent after feeds, reset and close.
Raw pending
intermediate/OSC bytes use numeric arrays so snapshots remain JSON-compatible
even during invalid UTF-8 or NUL-containing strings. Snapshot and damage queries
do not acknowledge damage or drain replies. Persisted sessions and attachment
live in the server ([bmux-journal.md](bmux-journal.md),
[bmux-terminal-attachments.md](bmux-terminal-attachments.md)).

`replies()` returns and drains the bounded 64 KiB reply queue. Overflow raises
a Lua error and leaves the core failed; `reset()` clears queued replies and
recovers it. Feed/finish/reset throw on failure, and successful mutation calls
return no values. `finish()` belongs at EOF, never at a read boundary.

`usage()` reports active screen capacity bytes, pages, row capacity, history
rows, live styles/links, link capacity bytes and queued reply bytes/capacity. Its screen byte count is not
whole-terminal RSS or Lua allocation accounting. C grid allocations belong to
the native core; snapshots and the userdata belong to Lua. `source()` returns
the 24 source/header hashes embedded during CMake configuration. Changes to
those files trigger regeneration; the native benchmark compares them with the
checkout and rejects a stale executable.

`tests/terminal.lua` covers copies, coordinates, colour tags, pending UTF-8/OSC,
damage, alt-screen isolation, reply draining/overflow/reset, invalid inputs,
explicit/scope close and garbage collection. `tools/fingerprint.lua` verifies
the same API, grid snapshot and reply bytes in CLI and studio. Live shells run on
it and Studio no longer has a Lua byte parser (BMUX-21,
[terminal-process.md](terminal-process.md)).


## Typed OSC events (BMUX-17 increment)

`src/bosc.c/h` parses OSC 0/2 (title), 7 (cwd file URI), 8 (hyperlink),
9/99/777 (notification), 133 (shell marks/status) and 52 (clipboard). It borrows
bounded input/scratch, validates UTF-8 and controls, requires explicit URI
schemes and valid percent escapes, and strictly decodes padded/unpadded base64.
Unsupported ConEmu OSC 9 commands produce no notifications. These are typed
metadata; parsing never executes, opens, fetches or changes a directory.

The C `bterm_set_event_sink` callback receives borrowed typed data plus zero-based
cursor coordinates and alternate-screen identity synchronously. It must copy
before returning and never re-enter the terminal. BEL also emits a typed event.
Without a sink these events are discarded. Clipboard policy defaults to denied;
`bterm_clipboard_policy` sets independent read/write permissions which survive
reset/RIS. `bterm_clipboard_reply` validates permitted text and sends base64 with
the request's BEL/ST ending through the ordinary reply sink. Native clipboard
access belongs to the future host permission provider, not this core.

Kitty OSC 99 title/body chunks assemble by ID in eight lazily allocated slots.
Each assembly holds at most 4096 text bytes and 256 ID bytes. Overflow discards
that ID through its completion; close cancels its assembly. If more than eight
incomplete IDs arrive, further unknown IDs are discarded until reset, so tails
of discarded chunks cannot become misleading complete notifications. Existing
assemblies can finish. Allocation pressure never fails normal grid output.
Urgency persists across chunks unless explicitly replaced. Close/query requests
are emitted as data; no notification extension or GUI action is advertised.

The Lua object copies events into a lazily allocated queue of at most 256 records
and 64 KiB payload bytes. `events()` returns the copied array plus the overflow
count and drains both; `usage()` exposes queue bounds/occupancy/loss. Overflow
preserves earlier events and continues parsing/rendering. Reset clears queues;
close/GC frees them. Lua event coordinates are one-based. Notifications include
`id`, `title`, `body`, `urgency`, `action`; shell marks include `mark`, optional
`status` and raw `options`; links include `id`/`uri`; clipboard requests include
`selection`, `query`, `text`, `bel` and policy generation.

```lua
local t <close> = require("terminal").new(80, 24, 2000)
t:clipboard_policy(false, false) -- host choice; shell bytes cannot change it
t:feed(bytes)
local count, dropped = require("terminal.events").drain(t, trusted_pane_id)
```

`terminal.events.drain` publishes JSON data on `terminal.title`, `.cwd`,
`.hyperlink`, `.notification`, `.shell`, `.clipboard` and `.bell` through the
existing bus. The caller supplies the trusted pane identity. Draining happens
before any subscribers run, avoiding Lua re-entry from byte parsing. Revocation
invalidates queued clipboard requests even if permission is later restored;
the bridge checks policy generation again before every clipboard publication,
since an earlier subscriber may revoke it. Deferred consumers must recheck host
permission before applying a clipboard side effect. `clipboard_policy()` with
no arguments reads policy/generation; `clipboard_reply(selection, bel, text)`
returns false for denied/invalid responses. These APIs touch no OS clipboard
themselves; the hosts below do.

### Hosts (BMUX-318, BMUX-319, BMUX-40)

A server pane drains its queue in exactly one place, `lua/terminal/signals.lua`,
from a registry observer installed when the pane opens, so events are drained
and published on `terminal.<type>` whether or not anyone is watching. The
drain folds them into `entry.signals`: latest title and cwd URI, bell and
notification counters, the last notification and the last OSC 52 write.
Everything else reads that state instead of calling `events()` itself: the
checkpoint journal takes the cwd, attachment frames carry a `signals` object
(title, counters, last notification, and the OSC 52 text once, to the
controlling reader or to every reader when nobody controls input), and the
Fleet row of an agent's pane gets `title`, `bells`, `notifications`,
`notification` and `attention`. An attached view (`terminal.remote`) turns the
frame back into ordinary typed events; its first image shows the title but
does not replay older bells, notifications or clipboard writes.

OSC 52 policy comes from `lua/terminal/clipboard.lua`: `off`, `write` (the
default) or `read-write`, taken from `$BOGGART_TERMINAL_CLIPBOARD`, then the
host setting (Studio's `config.terminal_clipboard`), then `terminal_clipboard`
in `config.json`. An unknown value means `off`. Server panes only ever enable
writes: a query would need the viewer's clipboard, which no reply path
carries back. Studio's local panes answer queries under `read-write` and set
the system clipboard under `write`, through `lua/terminal/viewsignals.lua`,
which also publishes a local pane's events on the bus under its `studio-N`
identity. `tests/terminal_signals.lua` covers all of this.

Studio's `terminal:import-ghostty-config` (BMUX-54) copies a Ghostty config
once; editing the Ghostty file later changes nothing until it runs again.
`lua/ghosttyconfig.lua` reads `$XDG_CONFIG_HOME/ghostty/config` (then, on
macOS, `~/Library/Application Support/com.mitchellh.ghostty/config`) with its
`config-file` includes and `theme` (which sits beneath the config, picking
`dark:` from a light/dark pair). It takes `font-family` (found by file name in
the font folders), `font-size`, hex `foreground`, `background`, `cursor-color`,
`selection-background` and `palette` 0-15, and keybinds whose action has a
Studio command: copy, font size, `jump_to_prompt`, search and `new_split`.
`core/ghosttyimport.lua` applies them. The font goes through the font
settings; colors and keybinds are stored and applied again at every start.
Keybinds are added in front of a stroke's existing commands, so an editor
keeps its own Cmd-C. Every other key, global or sequence keybind, named color
and missing include or theme is logged with its file and line.
`tests/ghostty_config_import.lua` and `tests/studio_ghostty_import.lua` cover
it.

OSC 8 also changes the active cursor's link. `src/llink.c/h` owns copied key/URI
strings in a pool per screen. An explicit ID interns the (ID, URI) pair; each
open without an ID creates a distinct identity, even for the same URI. One
cursor reference keeps its link alive; printed cells independently retain it.
Closing the link releases only the cursor reference. Insertion/deletion and
scrolling transfer references with cells; overwrite, erasure, history eviction
and reset release them. At zero references strings are freed immediately and
numeric slots are reused, so memory does not grow with past OSC 8 activity.
Tables retain capacity for the maximum concurrent links seen on that screen.

Alternate-screen transitions and cursor restore end the active link without
changing previously printed cells. Repeated mode sets which do not switch
screens keep the active link. Reset/RIS clears links in both screens/history.
Malformed OSC 8 is ignored and preserves current state. Cells continue to expose
screen-local numeric `hyperlink` IDs; Lua rows/snapshots additionally copy
`link = {id = explicit_id_or_empty_string, uri = uri}` for linked cells. These
copies survive eviction and ID reuse. Consumers must not hold numeric IDs across
mutations without owning a reference. C accessors `bterm_link` / `lpage_link`
borrow the active screen's value. Studio renders and opens links (BMUX-26,
[studio-panels.md](studio-panels.md)); the core itself never opens a URI.

`usage().links` counts live links in the active screen, including its cursor.
`link_bytes` counts its pool metadata capacity and live string bytes, included
in `screen_bytes`; neither is total process RSS. The link pool bounds source
keys at 256 bytes and URIs at 4096, with parser validation at the OSC boundary.
`lpage_put` retains its own style/link references and leaves the caller's
acquired reference owned by the caller. It rejects dead link IDs and rolls back
its retained style without changing the old cell. `tests/c/links.c` verifies pool identity/copies/growth,
10,000 cycles of unique-link history eviction with stable capacity, insert/delete,
wraps, alternate-screen separation, reset and invalid-ID rejection. The storage
reference model now checks link reference counts across 30,000 operations.
`tests/c/osc.c`, `tests/c/terminal_events.c` and `tests/terminal.lua` cover payload
validation, ordering, fragmentation, interleaving, bounds, policy/revocation,
reply encoding, queue lifetime and actual bus subscriber delivery. CLI/studio
parity also fingerprints drained typed events.


## Native mouse input (BMUX-18 increment)

`src/bmouse.c/h` translates the pinned mouse encoder into allocation-free C99.
It accepts a normalized action/button/modifier event, explicit reporting options
and optional motion state, and returns complete encoded bytes. Its 64-byte
maximum covers X10, UTF-8, SGR, urxvt and signed SGR pixels. Cells are clamped to
visible geometry and encoded one-based; pixels follow the pinned encoder's
signed terminal coordinate convention without clamping or adding one. The host
subtracts pane origin/padding and applies scaling before calling. Hosts with
fractional positions should floor for cell formats and round for pixel format
before passing integer pixels; renderer-specific transforms stay outside C.

Event policies are none/X10/normal/button/any. X10 reports only presses of buttons
1–3 and omits modifiers; normal reports press/release; button tracking requires
a button for motion; any reports all valid events. Buttons 4–7 encode wheel
up/down/left/right and 8–9 encode extras. Legacy releases use button code 3;
SGR releases preserve button identity. Shift/Alt/Ctrl add modifier bits. Outside
press/motion needs a motion-capable mode and a held button; releases always
report when the policy permits them. Cell motion suppresses repeated cells,
while pixel motion keeps every event. Last-cell state updates only after emitted
bytes, including successful press/release reports. Failed capacity checks leave
output and motion state unchanged, unlike a partially written protocol report.

Geometry is 1–4096 rows/columns with 1–65535 pixels per cell. Positions use signed
32-bit normalized pixels. Invalid enum/button/modifier values or zero/oversized
geometry return false; valid suppressed events return true with zero bytes.
Buttons 0 are valid only for motion. No encoding call allocates or calls Lua,
PTY, renderer or bus code.

The native dispatcher negotiates DEC modes 9/1000/1002/1003 and formats
1005/1006/1015/1016. This is last-set state, as in the pinned stream handler:
enabling replaces the event/format, and resetting any corresponding mode disables
reporting or resets its format to X10. RIS/reset disables reporting. Screen
transitions preserve negotiated mouse modes and clear motion deduplication;
repeating the existing screen mode leaves it alone. Cell-size changes invalidate
the cached cell without changing state on a failed encoding call. C callers use
`bterm_input_state` and `bterm_mouse`; these are separate from automatic DA/DSR
reply emission and do not put mouse bytes in the reply queue.

```lua
local terminal = require "terminal"
local t <close> = terminal.new(80, 24, 2000)
t:feed(shell_output)
local modes = t:input_state() -- mouse_mode / mouse_format names
local bytes = t:mouse { action = "press", button = 1, x = 19, y = 39,
  cell_width = 10, cell_height = 20, modifiers = terminal.SHIFT }
-- Host sends bytes to the PTY; empty means the event was suppressed.
```

`mouse` accepts raw fields of one event table; it does not run `__index` getters.
Action defaults to press; button defaults to zero (therefore required for press/
release), position and modifiers default to zero, and cell dimensions default
to one. `any_button_pressed` is an optional boolean; by default a button-bearing
press/motion implies held state. Explicit false supports out-of-viewport events
where no button is held. Modifiers use exported `SHIFT`, `ALT` and `CTRL` bits.
Invalid Lua events raise an error without failing the parser. Coordinates and
cell sizes must be integer values. `input_state()` is a copied input-mode view;
full persisted attach/restore state remains server-model work.

`tests/c/mouse.c` verifies exact byte vectors, every format, wheel/extras,
modifiers, coordinate boundaries, atomic capacity failure, motion policies and
100,000 adversarial normalized events. `tests/c/terminal_mouse.c` verifies the
parser-to-encoder path across 1–17-byte chunks, reset/RIS, screen transitions,
cell-size changes and failed writes. Lua tests cover strict validation,
raw-field reads, dimensions, motion and separation from replies; parity checks
encode mouse bytes and input state in both front ends.

## Native keyboard input (BMUX-18 increment)

`src/bkey.c/h` translates the pinned keyboard encoder and legacy function-key
behavior into normalized C99 events. It supports press/repeat/release, application
cursor/keypad modes, DEC backarrow/NumLock handling, modifyOtherKeys mode 2,
legacy C0/fixterms and all five Kitty flags. Functional keys cover the pinned
Ghostty set (F1–F25, navigation, keypad, locks and left/right modifiers). Their
Kitty numeric ranges derive from the [primary protocol](https://sw.kovidgoyal.net/kitty/keyboard-protocol/#functional-key-definitions);
`kitty.zig` remains studied. The Foot-based legacy mappings retain Daniel
Eklöf's copyright and the full `THIRD_PARTY/foot-LICENSE` notice, whose hash and
derivative headers are checked alongside the Ghostty ledger.

Physical printable keys use `key="text"` plus explicit `base_layout` and
`unshifted` Unicode scalars. The host supplies the physical PC-layout character
and the unshifted character in the active layout separately; text contains the
actual UTF-8 produced by the event. Modifiers are held-state bits after the
event, with separate consumed modifiers and right-side bits. Consumed modifiers
affect text-bearing binding decisions, while Kitty reports the original held
state. Lock bits are excluded from legacy bindings. Shift/Alt/Ctrl/Super match
the pinned behavior; Hyper/Meta additionally encode their primary Kitty bits.
The host supplies post-event modifier state, including releases with the other
side still held; the encoder does not infer the OS's key state.

Text is valid UTF-8, at most 4096 bytes per event. Unshifted/base scalars must be
valid Unicode (zero means absent). Unlike the pinned writer's invalid-UTF-8
fallbacks, invalid input is rejected before any bytes are written. A sizing pass
and an emission pass produce atomic output without allocation, including at
insufficient capacity. Associated text skips C0/DEL as in the pinned encoder,
and also excludes C1 controls as required by the primary protocol. The maximum
output bound is `BKEY_CAPACITY` (32864 bytes); output must not alias input.

Composing/preedit events are suppressed, except Kitty modifier events in
all-key mode. IME confirmation on Enter sends committed text directly and
Backspace with preedit text emits nothing, preserving the pinned behavior.
An unidentified pure text event also retains the pinned direct-text fallback,
even with Kitty flags set. The host must submit each committed text event once;
text delivery and physical key callbacks need coordinated routing in Studio.

```lua
local terminal = require "terminal"
local t <close> = terminal.new(80, 24)
t:feed(child_output)
local bytes = t:key { key = "text", action = "press", text = "A",
  unshifted = 97, base_layout = 97, modifiers = terminal.SHIFT,
  consumed_modifiers = terminal.SHIFT }
-- Host writes bytes once to the child PTY.
```

`key` reads raw fields and validates action/key names, scalars, UTF-8, modifiers,
sizes and booleans. Action defaults to press, key to text, and absent fields to
zero/empty/false. `option_as_alt` is `none` (default), `all`, `left` or `right`.
On macOS the side and policy govern Option text translation, Alt prefixes and
associated text. Elsewhere Alt always represents a modifier. C callers can
explicitly select macOS behavior for portable tests using `bterm_key_options`
or `bterm_key`. Input output remains separate from automatic terminal replies.

Native DEC modes 1/66/67/1035/1036 and ESC keypad mode select keyboard options;
1035/1036 default on. CSI `>4;2m` enables modifyOtherKeys mode 2 and `>4m` or
`>4;0/1m` disables it. Each screen owns a fixed eight-entry Kitty flag ring:
CSI `>flags u` pushes, `<number u` pops, `=flags;mode u` replaces/sets/clears
bits, and `?u` emits `?flags u` through the reply sink. Missing push flags mean
zero, missing pop count means one, explicit zero count does nothing. As in the
pinned stack, large pops clear the ring and overflowing pushes evict old state.
Unknown flags/modes, colon parameters and excess parameters leave state alone.
The main and alternate screen stacks remain independent and RIS clears both.
`input_state()` now also copies `kitty_flags`, `backarrow`, `ignore_keypad_numlock`,
`alt_prefix` and `modify_other_keys_2`; application modes remain in `state().modes`.

`tests/c/key.c` covers exact legacy/application/Kitty sequences, C0 ambiguity,
non-Latin and Unicode input, modifier sides, IME, capacity atomicity and UTF-8
bounds, plus every functional-key/flag/modifier combination. Native tests cover
query replies, bounded stack overflow/pop, invalid negotiations, alternate
screens, RIS and 1–17-byte chunks. Lua tests cover the full negotiated path,
raw fields and validation; parity also fingerprints encoded keyboard bytes.

## Native paste and focus (BMUX-18 increment)

`src/bpaste.c/h` ports the pinned `src/input/paste.zig` transformation. It replaces
NUL, BS, ENQ, EOT, ESC, DEL and the pinned terminal-control byte set with spaces.
Other bytes are preserved, including UTF-8 text and tabs. Mode 2004 frames the
result with CSI `200~` / `201~` and preserves newlines. Without that mode, LF
becomes CR, so CRLF becomes CRCR as in the pinned implementation. The C encoder
accepts binary input, allocates nothing, checks size overflow and output capacity
before writing, and permits overlapping buffers through `memmove`. The maximum
added frame size is 12 bytes. Low-level `bpaste_encode` frames even empty data;
the terminal wrapper suppresses an empty paste, matching the higher-level paste
request's behavior. Invalid input/capacity leaves output unchanged and length zero.

```lua
local bytes = t:paste(clipboard_text) -- host sends the returned bytes once
local heuristic = t:paste_safe(clipboard_text) -- optional policy input
local focus_bytes = t:focus(false) -- false = lost, true = gained
```

`paste` accepts a string of at most 32 MiB, independently of the 4096-byte keyboard
event bound. Lua allocates a buffer and copies its encoded result to a string;
the core never owns or modifies the original Lua string. The binding rechecks
the live terminal after allocation, which can run finalizers. `paste_safe` is
the pinned, mode-aware heuristic: LF is flagged in unbracketed mode, and the
7-bit bracket terminator is flagged in either mode. It is separate from encoding
and does not authorize PTY writes or introduce an approval flow. This port
provides the encoder; clipboard readers, MIME selection, Kitty paste-event OTP
grants and higher-level host policy are not imported from `terminal/paste.zig`.

Mode 1004 enables [focus reports](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html#h2-FocusIn-FocusOut):
`focus(true)` returns CSI `I`, `focus(false)` returns CSI `O`, and disabled
reporting returns an empty string. Successful calls record host focus even when
reporting is off; insufficient C output capacity changes neither focus nor bytes.
The method accepts actual host transitions and does not infer or deduplicate
them. Enabling 1004 sends the current focus through the automatic reply sink,
as the pinned stream handler does, including repeated enables. Explicit focus
calls return bytes separately from that sink. New terminals start focused;
the embedder should set the actual pane/window state when attaching a view.

Focus belongs to the host view, so Boggart preserves it across RIS while
disabling focus reporting and bracketed paste. This deliberately differs from
the pinned full reset's default focus flag: a child's reset must not turn an
unfocused pane into a focused one. Mouse/input negotiation and keyboard stacks
still reset as documented above. Paste/focus modes remain global across screen
switches. `input_state()` additionally copies `focused`, `focus_reporting` and
`bracketed_paste`.

`tests/c/paste.c` verifies exact framing/newline/Unicode vectors, all byte values,
overlap, size overflow, every insufficient frame capacity and the optional
heuristic. Native tests verify mode enable replies, actual focus events, atomic
capacity failure, alternate screens, reset and 1–17-byte stream chunks. Lua tests
cover binary replacement, large pastes, strict validation and closed objects.
CLI/studio parity fingerprints paste output and focus output/replies.

Studio's terminal panes route keys, mouse, paste and focus through these
encoders (BMUX-18) over the libuv PTY path (BMUX-21); see
[process-backed terminals](terminal-process.md).

### Unicode printing and copied text (BMUX-19)

Combining is determined from the cell preceding the cursor, including a wide
tail or a cell awaiting wrap. Replaying its bounded slice reconstructs break
state, so feed chunk boundaries and intervening SGR have no effect. Moving the
cursor can associate a new mark with an existing cell; there is no separate
stream-local attachment pointer. Mode 2027 off attaches zero-width marks without
segmentation and otherwise prints scalar widths. Emoji selectors change width
only in Unicode mode and only after a valid selector base. REP repeats the last
separately printed base scalar. A cluster moved by widening preserves its
original style and hyperlink even when scrolling recycles the original row.

`tests/c/terminal_unicode.c` covers cursor/wrap rules, Hangul, Indic, flags, ZWJ,
VS15/16, legacy mode, all byte split points, the suffix cap, and 10,000 history
recycles. `tests/terminal_graphemes.lua` checks complete UTF-8 text, links, JSON
copies, mode queries, fragmentation, and finalizers closing/mutating the terminal
inside row/snapshot allocation. Studio's existing terminal view and scalar
width/prefix renderer still require integration before BMUX-19 can close.

## Inline images (BMUX-330)

`src/bterm_image.c` takes three image protocols and keeps, per screen, what was
sent and where it was placed; `bterm_images()` lists the active screen's
placements and Studio's terminal pane draws them over the cells
(`TerminalView:draw_images`). Lua sees `terminal:images()` (metadata and a
generation), `terminal:image(serial)` (one stored image's metadata, placed or
not), `terminal:image_data(serial)` (the bytes shown now),
`terminal:placeholders(first, last)` (kitty placeholder runs) and
`terminal:animate(now_ms)` (kitty animation, below), and the host reports its
cell size with `terminal:cell_size(w, h)`, which also answers XTWINOPS 14/16.

- **kitty graphics** (APC `G`): actions `t`, `T`, `p`, `d` (`a`/`i`/`c`/`z`,
  uppercase frees data) and `q`; formats 24, 32 and 100 (PNG); direct
  transmission with `m=1` chunking; `c`/`r` sizing, `z`, `C=1` and `q`. Replies
  go to commands that carry an `i`. `o=z` data is inflated by the core's own
  RFC 1950/1951 decoder (`src/binflate.c`; the CLI links no zlib). File
  (`t=f`), temp-file (`t=t`) and POSIX shared-memory (`t=s`) media are read
  with `O`/`S` offsets, under kitty's rules: absolute paths to regular files
  only, nothing under `/proc`, `/sys` or `/dev`, a temp file only inside a temp
  directory with `tty-graphics-protocol` in its name, and temp files and
  shared memory removed once read.
- **kitty animation**: `a=f` adds a frame (on a copy of frame `c`, or on the
  colour `Y`) or edits frame `r`, with its data at `x`,`y`, alpha-blended or,
  with `X=1`, replacing; `z` sets the frame's gap (negative: gapless). `a=a`
  stops (`s=1`), runs in loading mode (`s=2`, waiting at the last frame for
  more) or loops (`s=3`), makes frame `c` current, sets frame `r`'s gap and the
  loop count `v`. `a=c` copies a rectangle of frame `r` onto frame `c`. `d=f`
  drops an image's frames. Frames are whole RGBA pictures: an image that gains
  frames is decoded to RGBA, PNG included (`src/bpng.c`, every colour type,
  bit depth, tRNS and Adam7, through the core's own inflater), and frames count
  against the same memory caps. The core keeps no clock: the host calls
  `bterm_images_animate(now_ms)`, which moves running animations to the frame
  due and returns when the next one is. A placement reports `frame`, `frames`
  and a `version` that changes with any frame's pixels.
- **kitty Unicode placeholders**: `a=p` or `a=T` with `U=1` makes a virtual
  placement (`c`x`r` cells, by default the image's own size) that moves no
  cursor and draws nothing by itself. Cells holding U+10EEEE draw it: the
  foreground colour is the image id (its high byte from a third combining
  mark), the underline colour the placement id, and the first two combining
  marks the grid row and column, each mark standing for its index in kitty's
  diacritic table (`src/bterm_placeholder.c`). A mark left out continues the
  cell to its left, so a row of plain placeholder cells after one marked cell
  is one run. `bterm_image_placeholders()` lists the runs on a range of rows,
  history included; the renderer fits the image into the placement's grid
  (keeping its aspect, centred) and clips it to each run. Studio draws no
  glyph for a placeholder cell.
- **sixel** (DCS `q`): raster attributes, RGB and HLS colour registers, the
  VT340 default palette and repeats. Undrawn pixels are transparent. The cursor
  ends on the row below the image, at its left column. XTSMGRAPHICS
  (`CSI ? Pi ; Pa ; Pv S`) reports 256 colour registers and the largest image
  (4096 pixels a side, capped to the screen once the cell size is known);
  setting either answers failure, as both are fixed.
- **iTerm2** (OSC `1337;File=`): `inline=1` PNG, JPEG or GIF with `width` and
  `height` in cells, `px`, `%` or `auto` and `preserveAspectRatio`; an image
  wider than the screen is shrunk to fit. Files far beyond the OSC buffer stream
  through (`osc_stream`). iTerm2 3.5's `MultipartFile=` / `FilePart=` /
  `FileEnd` sequence assembles the parts (each of any length) into one file.

RGBA pixels are stored decoded; PNG/JPEG/GIF stay as the file bytes (the core
reads only the header for the size) and the renderer decodes them. One image is
capped at 64 MiB and a terminal's images at 256 MiB, past which the oldest go,
unplaced ones first. Placements move with their rows when the screen scrolls,
into history and out of it with the row they sit on, and with the cursor row on
resize. ED 2/ED 3, the rows 1049 wipes, and RIS drop them; a scroll region drops
the ones it pushes out. Virtual placements belong to no screen and stay until
their image is deleted. Attached panes get images over the attachment stream
([bmux-terminal-attachments.md](bmux-terminal-attachments.md)), with the
server running kitty animations, and Studio draws them as it does local ones.
