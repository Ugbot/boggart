# ZMQ plugin contract

boggart can host out-of-process plugins over ZeroMQ. LLM Station has its own
daemon protocol (docs/station-zmq.md). This contract is the one any other peer
speaks, so a plugin author writes to a documented wire and boggart does not grow
a separate client for each peer.

- Helper: `lua/zplugin.lua` (`require("zplugin")`)
- Sample plugin: `examples/zmq-plugin/echo.lua`
- Tests: `tests/zplugin.lua` (in-memory pair in every build; real
  ROUTER/DEALER sockets in `-DBOGGART_ZMQ=ON` builds)

## Hosting plugins

List the endpoints to serve in kv `config.plugins.zmq`, or in the
`BOGGART_ZMQ_PLUGINS` environment variable, which takes precedence. Separate
entries with spaces or commas:

```
tcp://127.0.0.1:5591 ipc:///tmp/boggart-plugins.sock
```

At startup boggart binds a ROUTER on each endpoint. With nothing configured,
nothing is bound. An endpoint that cannot be served (a build without ZMQ, an
address in use) is logged and shown in `boggart doctor`, and the other
endpoints are still served.

When a plugin says `hello`, each declared tool joins the live tool registry as
`plugin__<plugin>__<tool>`, and asks before it runs until you say otherwise
([Permissions](#permissions)). The tools leave the registry when the plugin
says `bye`, misses its heartbeats or says `hello` again. A model call parks its turn until the plugin
answers. If the turn is cancelled, the plugin is sent `cancel` for the call.
A call that is still in flight when the plugin goes away comes back as
`Tool error: [uncertain] ...`. `boggart doctor` lists each endpoint with the
plugins connected to it and the number of tools they publish.

## Transport

The host binds a ROUTER and each plugin connects a DEALER. Each message is one
msgpack map in one frame, after the identity frame on the ROUTER side. The
msgpack codec (`zmq.pack` / `zmq.unpack`) is in every build. Sockets need
`-DBOGGART_ZMQ=ON`, and without it `zplugin.serve` and `zplugin.connect` return
`nil, "zmq not built ..."`. A DEALER remakes a dropped connection by itself; `sock:on_reconnect(fn)`
says when it has, for a protocol that has to greet its peer again.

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
| `reject` | host | `code, message, retryable` | session refused (`proto_mismatch`, `bad_hello`, `name_taken`) |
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
match `[A-Za-z0-9_-]+`. Duplicate names are rejected, and so is a plugin name
that holds `__` or ends in `_`: its tools' names could be read as another
plugin's. `effect` is one of `pure | read | write | unknown`, and any other
word is treated as `unknown`.

A `hello` offers at most 128 tools and is at most 1 MiB; a larger one gets
`reject{code="bad_hello"}` with the limit, and none of its tools are taken.
Escape sequences and control bytes are taken out of descriptions and of
`version`, which is one line of at most 64 bytes.

`effect` is what the plugin says about itself, and nothing checks it, so it
never lets a tool run. A tool declared `write` is registered as `write`, every
other one as `unknown`, and both ask. What was declared is kept as `claims`.

`host:descriptors(name)` returns capability descriptors with these fields:

- `id = "plugin.<name>.<tool>"`
- `version` set to the plugin's version
- `target = "plugin:<name>"`
- `effect` (`write` or `unknown`) and `claims`, the word the plugin used
- `requires_approval = true`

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
Calls in flight when a session ends become `uncertain`. `host:shutdown()` says
`bye` to every plugin.

A name belongs to the live plugin that has it, on every endpoint. A `hello`
from anyone else under that name gets `reject{code="name_taken"}` and changes
nothing. A plugin that crashed and came back is refused in the same way until
its old session is dropped (15s after its last message), so it should say
`hello` again every few seconds; `zplugin.connect` does. The connection that
has the session may say `hello` again at any time, to declare other tools or
take another name: its old session ends first.

## Permissions

Every call goes through the same permission gate as any other tool, and every
plugin tool asks, whatever its plugin declared. What runs unasked is yours to
say, with what you use for every other tool:

```
/toolpolicy allow plugin__echo__echo        one tool
/toolpolicy allow plugin__echo__*           every tool of one plugin
/toolpolicy block plugin__echo__note        never
```

or a rule in `permissions.lua` (`["plugin__echo__*"] = "allow"`), or "always"
on an approval ([policy.md](policy.md#the-persisted-per-tool-table-allow--ask--block)).
An allow for `builtin/*` does not cover plugins; `auto` mode runs everything,
plugin tools included. Plugins only receive the events they subscribed to.

The host does not ask a plugin to prove who it is. Anything that can reach the
endpoint can say `hello` under a name that is free, and then runs under what
you allowed for that name. Keep the endpoint where only you can reach it: an
`ipc://` path in a directory of yours rather than a TCP port on a shared
machine.
