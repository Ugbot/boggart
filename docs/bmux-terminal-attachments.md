# Bmux terminal attachment protocol

BMUX-70 adds coherent request/response attachment frames and explicit controller
leases to the [server-owned terminals](bmux-server-terminals.md). Each viewer
keeps an independent cursor and receives the same native cell data as a local
snapshot, including Unicode clusters, styles, links, wrapping and a bounded
scrollback tail. The server remains the sole parser/process owner.

BMUX-71 adds native-driven targeted SSE delivery. BMUX-72 supplies the
[native Lua/libuv client](bmux-terminal-client.md). BMUX-73 removes the small-UDS-
buffer transfer bottleneck and passes the BMUX-32 kill-client/sub-50ms gate in
[eight serial normal samples](benchmarks/2026-10-15-reconnect-latency.md).
Attached Studio and cTUI views consume it (BMUX-34/35, landed).

## Attach, update and detach

All routes use the existing native transport authentication and exact control
capability IDs. Terminal IDs and generations are the ones returned at creation.
Attachment IDs/tokens are separate random capabilities, never roster metadata.

| POST route | JSON fields |
| --- | --- |
| `/terminals/:id/attachments` | `generation`, optional `tail` (default 32, maximum 256) |
| `/terminals/:id/attachments/:attachment/updates` | `generation`, `attachment_token`, `after`, optional `control_token` |
| `/terminals/:id/attachments/:attachment/stream` | Same fields as updates; authorized SSE replay plus native-driven changes |
| `/terminals/:id/attachments/:attachment/control` | `generation`, `attachment_token`, optional `control_token`, optional `takeover` boolean |
| `/terminals/:id/attachments/:attachment/detach` | `generation`, `attachment_token` |

Attach returns a frozen JSON frame with `v=1`, terminal `id`, `generation`,
`attachment_id`, `attachment_token`, `reader_seconds`, `after=0`, `cursor=1`,
`kind="snapshot"`, `cols`, `rows`, `screen`, `state`, `process` and `scrollback`.
BMUX-74 also supplies validated native `input_state` negotiation metadata on
changed frames; mode-only changes participate in capture and push. See
[server-native input](bmux-terminal-input.md).
`screen` is the native row array; each row contains `wrapped` and `cells`, with
the existing native text/width/flags/style/link fields. `state` supplies cursor,
modes and alternate-screen state. `scrollback={first,total,rows}` is the current
tail window, using one-based indices into retained native history.

Call updates with the last fully applied cursor. A changed frame has a greater
cursor and `after` equal to the prior cursor. `kind="delta"` supplies
`changes=[{index,row}, ...]` for changed visible rows, plus current state/process
metadata. A changed history tail replaces the entire `scrollback` object;
`scrollback=false` preserves the prior window. Geometry or alternate-screen
changes produce a complete `kind="snapshot"` instead. An unchanged response has
`kind="unchanged"` and the same cursor. Do not advance a cursor until the whole
response has been validated and applied.

A pane showing inline images (BMUX-330) adds `images={placements,
placeholders, images, data}` to every changed frame; a frame without it shows
none. `placements` and `placeholders` are what the server terminal's
`images()` and `placeholders()` return for the rows the reader holds, and
`images` the metadata (`serial`, `format`, size, `frame`/`frames`, `version`)
of every image they name. `data=[{serial,frame,version,base64}]` carries
pixels the reader does not have yet: each image frame once per version, as
much as fits in what the frame leaves of its 4MiB (at most 2MiB of base64);
the rest follow in later frames without waiting for output. Both ends keep,
after each frame, the frames of the images it names at their current version
and drop everything else, so the server knows what the reader holds without
being told (`lua/terminal/images.lua`). The replica checks every field and
that RGBA pixels match their size. Kitty animations run on the server's clock:
capture advances them and the push stream wakes for the next frame, which
arrives as a frame naming the new current frame. An image is a frame's
metadata (and, once, its pixels), not a change to any row's revision, so the
image generation is part of what a reader has seen.

Only one frozen response frame is retained per reader. Retrying its prior
`after` value returns the **exact cached bytes**, even if newer output exists.
Older or future cursors return 409; explicitly reattach to obtain a new full
image. Attach/capture checks native revisions before and after constructing the
frame, with no event-loop yield in between. It returns 409 rather than publish
a mixed image if the source changes during capture. Native damage flags are
never consumed for cursor tracking. Two readers cannot clear each other's work.

Readers expire after 30 seconds without valid activity by default. Connected
streams retain read lifetime; update, control and accepted commands also renew
it. Detach/expiry drops
its cache and controller capability while leaving the PTY running. Terminal
close, eviction or server shutdown invalidates its attachments. Tokens are
local capabilities, not identities to persist in layouts or logs.

## One controller, explicit takeover

Initial attachment is read-only. The first successful attachment permanently
sets `attachment_controlled=true` for that terminal runtime. From then on,
legacy generation-only input/resize requests are refused, even after all
readers detach or expire. A viewer must explicitly acquire control.

The control route returns `control_token` and `lease_seconds` (default 10).
Renewal of an existing live controller requires its current control token.
Another reader receives 409 unless it explicitly sends `takeover=true`;
takeover and expiry replace the token and revoke the previous writer. Each new
lease bumps a per-terminal serial, returned as `lease_serial`. Frames carry
`lease={serial,held}` and a change in `held` is a frame of its own, so the
previous controller learns of a takeover on its update stream immediately
rather than at its next renewal. A client drops its controller when a frame at
or after its own `lease_serial` says `held=false`; older frames may predate its
acquisition and are ignored. A valid
updates request carrying the current control token renews the lease. Without
that token it is only reader activity. Capability policy can grant attach/update
routes without granting controller/input/resize routes; read-only attachment
tokens alone never confer those route permissions.

For controlled terminals, `/input` and `/resize` additionally require
`attachment_id`, `attachment_token`, `control_token` and `command_seq` alongside
the existing generation/text or generation/cols/rows fields. Sequences are
strictly increasing positive integers within the lease. Retrying the last
identical accepted command returns its prior result without writing or resizing
again. Reusing that sequence for different content, or replaying an older
sequence, returns 409. Failed native commands do not consume the sequence.
Deduplication retains only the last command/result for the current lease;
it is not a durable outbox across leases or server restarts. Lifecycle close
remains a separate explicit administrative route/capability.

## Bounds and implementation

Defaults: 128 readers per host, 32768 cells per attachment image, 256 requested
tail rows, 4MiB per encoded frame and 32MiB of retained frames. The visible grid
alone must fit the cell bound, at admission and on controlled resize. Each
frame then carries at most `min(tail, history, floor(32768/cols) - rows)`
history rows, so a wide grid narrows every reader's history window instead of
refusing the resize. Overlarge frames or exhausted cache capacity
return 503 without advancing the cursor or evicting another reader. Initial
capture failure leaves attachment/control admission unchanged. These are
logical/cache budgets, not measured RSS guarantees; native input queues and the
last controller command also have their existing separate bounds.

`terminal:row_versions(tail)` copies row generations before allocating Lua
result tables. It does not clear dirty flags. `lua/terminal/attachments.lua`
owns snapshots/cursors/leases; `terminal.registry` remains the PTY owner and
`terminal.routes` stays under `control` authentication/policy. No reader owns a
native terminal handle, and no per-reader polling timer was added.

## Native push stream

Open `/stream` with the last applied cursor. Its first SSE `message` event
contains the cached/current frame or unchanged acknowledgement, followed by
`message` events carrying the same `v=1` frames on native changes. Subscription
authorizes the exact attachment and captures replay before enabling its private
channel. Output between initial snapshot and subscription is replayed; later
changes schedule delivery without a polling timer. Separate viewers should use
separate attachments; connections for one attachment share its cursor.

Native changes are frame paced per terminal (BMUX-28, `lua/terminal/pacer.lua`).
The first change after a quiet interval is captured and sent at once; changes
inside the interval collapse into one trailing frame at the interval boundary, so
the final screen always arrives. A flooded pane (`yes`, a large `cat`) therefore
sends at most `terminal_limits.push.fps` frames a second (default 120) while the
PTY is still parsed as fast as it delivers, and the stream's write queue no
longer fills with frames the client would overwrite. The only timer is the
one-shot trailing wake, armed only while a frame is owed. Lease changes bypass
pacing. `tests/terminal_flood.lua` floods a real pane and checks the frame bound,
loop responsiveness and final-screen delivery.

Apply complete frames whose `after` matches the local cursor. Ignore an
already-applied cursor, since HTTP updates/retries and SSE can deliver the same
frame. Stale cursors require a new snapshot. Stream capture/cache failure retires
the attachment and closes its stream. Transport failure closes the connection;
its retained frame may still allow replay. Reconnect from the last applied
cursor, and reattach if it is unavailable.

Frames never traverse global `/events` broadcasts. The transport targets only
the exact channel authorized by the stream route. It reads streams solely for
peer EOF/unexpected input and closes write failures or backpressure at an 8MiB
queued-write bound, which fits a 4MiB frame. Detach, terminal retirement and
control-client revocation close open streams. Disconnect leaves the PTY alive.
A disconnected reader's unreferenced watch is retired on the next terminal/server
activity; it does not poll or wake while idle. Reader/cache quotas still apply.

Streaming retains observation lifetime and does not renew controller authority.
The controller must explicitly renew through updates/control or accepted commands.
Stream subscription has its own exact policy grant, separate from attach/update
and execution routes.

## Native embedding hooks

`terminal:watch(callback|nil)` queues one initial notification and coalesces later
PTY/feed/resize changes into a deferred callback receiving its terminal owner.
Feeding never calls Lua. Pending work references the loop until delivered; idle
watches are unreferenced. A callback may unwatch, replace itself or close its
owner. Errors disable the watch while leaving the terminal usable;
`watch_state()` reports active state, callback count and a bounded diagnostic.
Weak ownership permits abandoned terminal/callback cycles to collect. Callbacks
use the interpreter's main Lua state, so collecting the creating coroutine is
safe. Interpreter/worker teardown closes pending handles before luv finalization.

Generic SSE handlers may return `"stream", channel, initial_json`.
`server:broadcast(event,data,channel)` targets one channel; omitted channel
targets global streams. `clients()` counts all streams, `clients(channel)`
counts one channel, and `close_streams(channel)` closes it (omitted channel closes
all). `backlog(channel)` is the most bytes any stream on the channel has not yet
handed to the kernel. Channel/event names are bounded and reject NUL/newlines.

Terminal push never queues a frame behind one a reader has not drained
(BMUX-313). A scroll at 120 columns with a 256-row tail resends a ~3.5MB
history window, so a 400-line burst used to stack frames until the 8MB write
cap closed the stream and the client saw `stream disconnected`. A backlogged
reader is skipped, its cursor unchanged, and the pane's pacer retries at the
next frame boundary; once drained it gets one delta from what it really holds.
A stalled viewer costs one queued frame, never its stream.
`entry.push_deferred` counts the skips. `tests/terminal_burst` covers a live
and a stalled reader.

See [cursor verification](benchmarks/2026-10-15-attachment-cursors-verification.md)
and [push/lifetime evidence](benchmarks/2026-10-15-terminal-push-verification.md).
