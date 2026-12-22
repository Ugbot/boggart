# ZMQ plugin contract

boggart can host out-of-process plugins over ZeroMQ. LLM Station has its own
daemon protocol (docs/station-zmq.md). This contract is the one any other peer
speaks, so a plugin author writes to a documented wire and boggart does not grow
a separate client for each peer.

- Helper: `lua/zplugin.lua` (`require("zplugin")`)
- Sample plugin: `examples/zmq-plugin/echo.lua`
- Tests: `tests/zplugin.lua` (in-memory pair, every build)

## Transport

The host binds a ROUTER and each plugin connects a DEALER. Each message is one
msgpack map in one frame, after the identity frame on the ROUTER side. The
msgpack codec (`zmq.pack` / `zmq.unpack`) is in every build. Sockets need
`-DBOGGART_ZMQ=ON`, and without it `zplugin.serve` and `zplugin.connect` return
`nil, "zmq not built ..."`.

The host and plugin halves (`zplugin.host{send=...}`,
`zplugin.plugin(spec, {send=...})`) take a `send` function. The protocol logic
is the same over a socket and over an in-memory pair.

## Envelope

```
{ v = 1, type = "<message type>", id = "<correlation id, optional>", body = { ... } }
```

A message with a different `v`, without a string `type`, or with a `body`
that is not a map is refused with `error{code="bad_envelope"}`. A peer that
sends a message type belonging to the other side gets `error{code="bad_type"}`.

| type | from | body | meaning |
|---|---|---|---|
| `hello` | plugin | `proto, name, version, tools[], subscribe[]` | open a session, declare capabilities |
| `welcome` | host | `proto, name` | session accepted |
| `reject` | host | `code, message` | session refused (`proto_mismatch`, `bad_hello`) |
| `call` | host | `tool, args` (id) | invoke a declared tool |
| `progress` | plugin | `data` (id) | streamed partial output, any number |
| `result` | plugin | `data` (id) | the call succeeded |
| `error` | either | `code, message, retryable, not_started` (id) | the call (or a message) failed |
| `cancel` | host | (id) | ask the plugin to stop a call |
| `event` | either | `topic, data` | publish; host to plugin only for subscribed topics |
| `ping` / `pong` | either | | liveness |
| `bye` | either | | end the session |

## Discovery and declared capabilities

`hello.tools` is a list of `{name, description, input_schema, effect}`. Names
match `[A-Za-z0-9_-]+`. Duplicate names are rejected. `effect` is one of
`pure | read | write | unknown`, and any other word is treated as `unknown`.

Declarations are claims, and the host makes the decisions.
`host:descriptors(name)` returns capability descriptors with these fields:

- `id = "plugin.<name>.<tool>"`
- `version` set to the plugin's version
- `target = "plugin:<name>"`
- `effect`
- `requires_approval = true` for anything that is not `pure` or `read`

`hello.subscribe` lists host topics the plugin wants (`chat.*` matches every
`chat.` topic).

## Invocation, progress, errors

`host:call(name, tool, args, cb, on_progress)` refuses a plugin that is not
connected and a tool that was not declared. `cb(data, meta)` runs exactly once,
with one of these outcomes:

- `meta.status = "succeeded"`: the plugin sent a `result`.
- `meta.status = "failed"`: the plugin sent an `error` with `not_started = true`.
  The plugin is stating that it did nothing (`unknown_tool`, `no_session`).
- `meta.status = "cancelled"`: the plugin sent an `error` with
  `code = "cancelled"`.
- `meta.status = "uncertain"`: any other error, a plugin crash mid-run
  (`runtime_error`), or the plugin going away while the call was in flight
  (`plugin_down`). The host cannot prove the tool had no effect.

## Cancellation

`host:cancel(id)` sends `cancel`. The plugin's `ctx.cancelled()` becomes true,
and the tool decides when to stop. The call settles on the plugin's answer.
A result that races the cancel is still reported, because the host needs to
see what actually happened.

## Lifecycle

`hello` → `welcome` → calls and events → `bye`. Any message from the plugin
counts as liveness. `host:tick()` (call it periodically) pings a plugin after
`HEARTBEAT_S` (5s) of silence and drops it after `HEARTBEAT_S * MISSES` (15s).
A plugin that says `hello` again under the same name replaces the old session,
and the old session's in-flight calls become `uncertain`. `host:shutdown()`
says `bye` to every plugin.

## Permissions

The plugin never decides its own admission. The host's descriptors carry the
effect class and the approval requirement, and registering them with the
capability layer (`lua/capability.lua`) puts each call through the same gate
as any other tool. Plugins only receive the events they subscribed to.

## Not yet built

- Registering `host:descriptors()` into the live tool registry at boot. A
  config entry would list which plugin endpoints to serve.
- A test over real ROUTER/DEALER sockets. Builds with `-DBOGGART_ZMQ=ON` have
  `zplugin.serve` and `zplugin.connect`, but CI does not build libzmq.
