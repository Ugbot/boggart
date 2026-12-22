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
`lua/events.lua` (`M.EVENTS`): `session:*`, `turn:*`, `tool:*`,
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
| `hook:<name>` | `{ name, body, raw, remote, verified }`: `POST /hooks/<name>`; `verified` when the hook has a secret and the signature matched |
| `hook:github.<event>` | `{ name, event, action, ref, repository, sender, delivery, verified, body, remote }`: a delivery carrying `X-GitHub-Event` |
| `gap` | see above; only ever sent to the one client that asked to resume |

Thread events (`thread:*`) have their own streams and contract:
[serve-threads-api.md](serve-threads-api.md).
