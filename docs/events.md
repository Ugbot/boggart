# The event stream: `GET /events`

A running serve mirrors its event bus to every client of `GET /events` as
server-sent events. This page is the wire contract: how a frame looks, how a
client narrows the stream, how it catches up after a reconnect, and which
events it will see.

## Frames

```
id: 3fa9c2e17b04d6a1-42
event: serve:done
data: {"event":"serve:done","at":1766400000,"data":{"id":7,"ok":true,"text":"..."}}
```

- `id` is `<epoch>-<seq>`. The epoch is new each time the serve starts; `seq`
  counts up from 1 for every event the bridge forwards.
- `data` is one JSON object: `event` (the name again), `at` (unix seconds) and
  `data` (the payload; a non-table payload arrives as `{ "value": "..." }`).

## Topic filters

`GET /events?topics=serve:*,hook:github.*` keeps only events whose name matches
one of the comma-separated globs. `*` is the only wildcard; everything else is
literal (the same globs as `bog.events.on`). Without `topics` a client gets
everything.

## Catching up: Last-Event-ID

The serve keeps the last 1024 frames (and at most 8 MiB of them). A client
that sends `Last-Event-ID: <id>` (an `EventSource` does this by itself when
it reconnects) or `?last_event_id=<id>` first receives every held frame after
that id, through its topic filter, and then the live stream, with nothing lost
or repeated in between.

If the id is older than the oldest held frame, or comes from an earlier serve
(another epoch), the client first receives

```
event: gap
data: {"event":"gap","reason":"...","last_event_id":"...","resumed_from":"<epoch>-<seq>","missed":N}
```

and then everything still held. `missed` is present when the count is known.
A client that sees `gap` should re-read the state it cares about (`/threads`,
`/fleet`) rather than trust its incremental view.

## Read-scoped tokens

A read-scoped token gets every event except `tool:output` and `run:output`, the
text a command or a code-mode program prints as it runs. It still gets
`tool:result` with its 2 KB preview, and `GET /runs/<id>` shows it the first
2 KB of a run's output.

## Control routes stay quiet

Every HTTP route runs as an invocation named `control:<METHOD>:<path>`, so
without a rule each poll of `/health` or `/fleet` would put `tool:before`,
`tool:after` frames on every stream. Those frames are dropped from the stream
unless the serve was started with `trace_routes = true` or
`BOGGART_SERVE_TRACE_ROUTES=1`. Even then, and for in-process subscribers, a
route's `tool:before` / `tool:authorize` input is a summary,
`{ method, path, bytes }`, never the request: prompt text and webhook bodies
do not ride `tool:*` events.

## The vocabulary

The harness events, with their payload fields, are listed in
`lua/events.lua` (`M.EVENTS`): `session:*`, `turn:*`, `tool:*`, `run:*`,
`permission:*`, `context:*`, `graph:*`, `file:*`, `swarm:*`, `notify`. The
serve adds:

| Event | Payload |
|---|---|
| `serve:started` | `{ url, authenticated }` |
| `serve:stopped` | `{}` |
| `serve:prompt` | `{ id, text, source, sid?, thread_id? }`: a turn was queued |
| `serve:running` | `{ id, text, ... }`: a queued turn started |
| `serve:done` | `{ id, ok, cancelled?, interrupted?, thread_id?, text, result }` |
| `serve:paired` | `{ id, scope, paired_from, remote }`: a pairing code was redeemed |
| `serve:draining` | `{ reason, deadline }` |
| `memory:consolidated` | `{ summarised, folded, forgotten, failed }`: a run of [memory consolidation](memory.md#consolidation) ended |
| `embeddings:indexed` | `{ source, embedded, refused, left }`: a step of the [vector index](memory.md#finding-by-meaning) made some; `source` is `server` or `gguf`, `left` when there is more |
| `hook:<name>` | `{ name, body, raw, remote, verified }`: `POST /hooks/<name>`; `verified` when the hook has a secret and the signature matched |
| `hook:github.<event>` | `{ name, event, action, ref, repository, sender, delivery, verified, body, remote }`: a delivery carrying `X-GitHub-Event` |
| `inbox:waiting` | `{ title, body, count, open: "inbox", link, id?, thread_id? }`: asks nobody has answered after a while; `id` when it is one ask, `link` the `bmux://inbox` address that opens it |
| `trigger:done` | `{ name, run, command, number, ok, state, why?, exit? }`: a review or build a webhook started is over ([control-surfaces.md](control-surfaces.md)) |
| `gap` | see above; only ever sent to the one client that asked to resume |

Thread events (`thread:*`) have their own streams and contract:
[serve-threads-api.md](serve-threads-api.md).

## Handlers in Lua

Every other extension point in boggart runs one way round: the agent calls a
tool, the agent draws a panel. `lua/events.lua` turns that round, an idea taken
from Neovim's autocommands. Lua **registers interest** and the harness calls it:

```lua
local events = require("events")            -- or bog.events

local h = events.on("tool:*", function(name, data)
  events.notify(name .. " " .. data.name)   -- vim.notify, both worlds
end, { desc = "trace tool calls", once = false })

events.off(h)                               -- or events.off(h.id)
events.list()                               -- every registration, in firing order
events.emit("my:event", { ... })            -- your own events are fine too
```

Patterns are **globs, not Lua patterns**: `*` is the only metacharacter
(`"tool:*"`, `"file:write"`, `"*"`). Handlers fire in registration order.

Every event and its payload is listed in `events.EVENTS` (`lua/events.lua`).
They cover the store, sessions, turns, tool calls, model requests, approvals,
compaction, files, the swarm, MCP servers and `serve`. Three of them can stop
what they announce: a `tool:authorize` handler can deny a call, a
`model:request` handler can refuse a request, and a `skill:trust` handler can
refuse `/trust full`.

Payloads carry identifiers and sizes, never transcripts or file contents: an
event nobody can afford to subscribe to is an event nobody subscribes to.

**Registering from your own Lua**: drop a file in `~/.boggart/lua/events/`
(*not* `~/.boggart/lua/events.lua`, which is the overlay copy of the module
itself). Each file is called with the module as its only argument and is re-read
on every `reload`:

```lua
-- ~/.boggart/lua/events/audit.lua
local events = ...
events.on("file:*", function(ev, d)
  bog.store.kv_set("last_" .. ev, d.path)
end, { desc = "remember the last file touched" })
```

**Registering from the agent**: the `on_event` tool is `define_tool`'s mirror
image (`op = on | off | list`). Those handlers are **session-only** on
purpose: a persisted tool waits to be called in a conversation someone
is watching, while a persisted handler would run on every future start, on every
matching event, with no approval gate to put in front of it. Durable reactions
go through a file the user can see, which the agent may write with `write`.

**Isolation**: each handler runs in its own coroutine. Throwing affects neither
the emitter nor the other handlers (it is reported through `notify`, and five
failures unsubscribe it). Yielding (`sys.exec` under the swarm scheduler)
gets the handler dropped rather than allowed to suspend the agent's turn. Each
`emit` and `ask` callback has a five-million-Lua-instruction ceiling composed
with the caller's enclosing hook. A local limit trip is reported as a handler
failure and later `emit` handlers continue; an exhausted enclosing budget
propagates to the caller. This is an instruction limit, not a wall-clock or
native-call timeout, so handlers still must not block.
Emitting with nothing subscribed costs one comparison, so the hot events
(`turn:text`) are free when nobody is listening.
