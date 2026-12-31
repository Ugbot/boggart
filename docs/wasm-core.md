# The WASM step core

The step core is the agent turn loop as a step function, built as a
WebAssembly module so a host with no machine of its own can run it: a node
process today, a worker runtime later. It runs a real turn (model call, `read`,
`write` and `edit` tool calls, tools the host declares, persisted state), but it
is a small core of its own, not yet the full boggart runtime. "What is not here yet"
below lists the gaps.

| Piece | File |
|---|---|
| Step driver and agent turn (pure Lua) | `lua/stepcore.lua` |
| WASM entry (exports, embedded Lua, `os` subset) | `src/wasm/stepcore_wasm.c` |
| SQLite's OS layer inside the module (no files) | `src/wasm/sqlite_wasm_os.c` |
| Build target `boggart_wasm_core` producing `build/boggart-core.wasm` | `cmake/WasmCore.cmake`, `cmake/EmbedLua.cmake` |
| Node host | `tools/wasm/node_host.mjs` |
| Tests | `tests/stepcore.lua` (native), `tests/wasm_core.lua` (the module under node) |

## Why a step function

`lua/sched.lua` waits in `uv.run("once")` while actors are blocked. A WASM
instance cannot block like that, so the wait becomes a return to the host:

```
step(completions) -> { pending = [effect...], done, reply, turns, tool_calls, suspended, files, errors }
```

The host calls `step` with the results of effects that have finished. The core
hands each result to the actor waiting on it, resumes actors until every one is
blocked or finished, and returns what they are now waiting on. The host
performs those effects and calls `step` again. Lua coroutines hold the
suspended work between steps, so the module never suspends itself and needs
neither threads nor JSPI.

## Effects

Every outside action is an effect the host performs. The core touches no
socket, file or clock, so one module serves every host, and the model key
never enters it: the host attaches credentials when it makes the call.

| Kind | Request | Completion value |
|---|---|---|
| `store.get` | `key`, `encoding` | the stored body, or absent |
| `store.put` | `key`, `body`, `encoding` | `true` |
| `model.call` | `request`: an Anthropic Messages body (`model`, `system`, `tools`, `messages`) | the Messages response |
| `file.read` | `path`, `encoding` | the body of a file of the base, or absent (below) |
| `tool.call` | `key`, `tool_use_id`, `name`, `input` | the tool's result, or `suspended: true` beside `ok` in place of one |

A completion is `{ id, ok, value }` or `{ id, ok = false, error }`. A failed
effect ends the turn with the reason, and nothing is persisted. The exception
is `tool.call` and `file.read`: their failure is a tool error the model sees, and
the turn goes on.

Session state lives under `sessions/<id>/state.db`, and it is a SQLite
database: `meta` (version, session, turn count), `messages` (the transcript,
one row per message, content as Anthropic blocks in JSON, as on the native
wires), `files` (path, SHA-256 and size of each of the session's files) and
`calls` (the tool calls a suspended session waits on). The module carries the
vendored SQLite and the same `db` binding as the native binary (`src/ldb.c`).
At the start of a turn the core loads the stored image with `db.deserialize`,
and at the end it commits and hands the image back with `conn:serialize()`.

A file's body is an object of its own, `blobs/<sha256>`. The core fetches one
when the model first reads the file and checks it against its hash; at the end
of a turn it puts the bodies the turn wrote, then the image, so an image never
names a body the store lacks. Blobs are shared by every session and fork that
holds the same content, and the core never deletes one: which are still in use
is a question about the whole bucket, so sweeping them is the host's. A version
2 image, which kept the bodies inside, is converted by its next turn.

Images and blobs are bytes and effects are JSON, so every store effect carries
`encoding = "base64"` and the body is base64. The node host decodes it and
keeps the raw file in the bucket: the image is a plain database any SQLite can
open (`tests/wasm_core.lua` opens it with the native binary).

When a turn has been stored, its last step lists the session's files as `files`,
`[{ path, sha, size }, ...]`, so a host can pass them on without opening the
image. Their bodies are the blobs of those names.

## A base under the files

With `base: true` in the init config the session's files lie over a base the
host has, such as a repository at one commit. When the model reads or edits a
path the session has not written, the core asks for it with `file.read` and the
host answers with the body as base64, or with no value when there is no such
file. The base is never stored with the session: only a file the session wrote
is, so `files` is then the list of what it changed. The core has no tool that
deletes or lists files; a host can declare one that lists its base.

The host must give the same base on every invocation of a session. If the base
moved in between, an edit already stored would silently undo what moved.

The session id is the host's to give (`session` in the init config); the one
recorded in the image only guards against loading the wrong object. A fork
shares its parent's stored image until its first turn commits. Its host passes
`parent` (the parent session's id) in the init config, and the core adopts an
image whose `meta.session` names that parent, rewriting it to the fork's id; an
image naming any other session is still refused. A fork of a fork that has not
run yet still holds the first session's image, so `parent` may be an array of
all the ancestors.

A turn is one transaction, and the image is stored once, at its end. A turn
lost part-way leaves the last whole one in the bucket, and it is rolled back
in the core's own copy too.

## Host-declared tools

A host adds tools of its own with `tools` in the init config, an array in the
Messages API's shape (`name`, `description`, `input_schema`). The model is
shown them after the core's own `read`, `write` and `edit`, whose names it
cannot use. They are not part of the stored session:
the host declares them on every invocation. A call to one is a `tool.call`
effect, and the host answers it in one of two ways:

- **With the result**: `{ id, ok: true, value }`, or `ok: false` with `error`.
  The turn goes on. A `value` that is not a string reaches the model as JSON.
- **With `{ id, ok: true, suspended: true }`**: the result will come later. The
  core runs the other calls of the same model message, stores the session and
  finishes with `done: true`, no `reply`, and `suspended` listing every call
  still waiting as `{ key, tool_use_id, name, input }`. The instance can be
  thrown away; the waiting session is data in the store.

To carry on, start a new invocation with `results` in place of `prompt`:
`[{ key, ok, value?, error? }, ...]`. When every waiting call has a result the
core gives them to the model as one message and the turn continues; until then
it stores those it was given and reports what is still in `suspended` (an empty
array only asks). A session that is waiting refuses a prompt. Give a call
`ok: false` to abandon it.

`key` names a call for good: the same in the effect, in `suspended` and in
`results`, and the same again when a turn that was lost is rerun and makes the
same call. Three rules follow for a host:

- Start suspended work from the `suspended` list, once the state is stored, not
  from the effect. A turn can still fail after the effect, and then nothing
  waits for the result. The files the turn wrote are in the store by then too.
- Deduplicate on `key`, for work done inside the turn as well as after it. A
  session forked while it waits has the same keys as its parent, so the work is
  done once and its result resumes both.
- Keep a result until the invocation it was given to ends without errors. A
  resume that fails leaves the session waiting as it was. Delivering a result
  again while the session still waits on others is harmless: the first stands.

JSON arrays that are empty reach the host as `{}` inside `input`; the core's
codec does not tell the two apart.

## Module interface

The module is a WASI preview1 reactor. Its only imports are WASI (stderr, the
clock, and `random_get`, which seeds SQLite); there is no boggart-specific
import. SQLite is built with `SQLITE_OS_OTHER` and a VFS that refuses to open
files, so a database can only be in memory. After `_initialize`:

| Export | |
|---|---|
| `bog_alloc(n)`, `bog_free(p)` | buffers for arguments |
| `bog_init(ptr, len) -> ptr` | config JSON `{ session, prompt or results, parent?, tools?, base?, model?, system?, max_tokens? }` in; `{ ok, error? }` out |
| `bog_step(ptr, len) -> ptr` | completions JSON array in; the step result out |
| `bog_result_len() -> n` | byte length of the last result |

A result stays valid until the next `bog_init` or `bog_step`. The same entry
points exist in Lua as `stepcore.host_init` and `stepcore.host_step`, which is
what `tests/stepcore.lua` drives natively.

## Building

The target is built when configure finds a clang that targets
`wasm32-wasip1` and a WASI sysroot:

- wasi-sdk: set `WASI_SDK_PATH` (it carries both);
- Homebrew: `brew install llvm lld wasi-libc wasi-runtimes`;
- or point `BOGGART_WASM_CC` and `BOGGART_WASI_SYSROOT` at them.

`BOGGART_WASM` is `AUTO` (build when found, otherwise print why and skip),
`ON` (fail configure when not found) or `OFF`. The environment variable of the
same name overrides the cache. Lua's errors use `setjmp`/`longjmp`, which the
build lowers to WebAssembly exception handling (`-mllvm -wasm-enable-sjlj`,
`-lsetjmp`), and the configure probe checks exactly that.

`wasm_core` runs with the other suites, and exits 77 (skipped) where the target
was not built. On Linux (x86_64), with a pinned toolchain:

```sh
f=wasi-sdk-35.0-x86_64-linux.tar.gz
curl -fsSLO "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-35/$f"
echo "92848e3c1e3ba924d88489232ab916af7e7ff143ae9dd5f0e437ee0ba4e88d72  $f" | sha256sum -c - && tar -xzf "$f"
export WASI_SDK_PATH="$PWD/wasi-sdk-35.0-x86_64-linux" BOGGART_WASM=ON
```

Done in December 2026 in an Ubuntu 24.04 container: `stepcore` and `wasm_core`
pass. The node host works with Node 18, which that release ships, and later.

## Running the node host

```
node tools/wasm/node_host.mjs --core build/boggart-core.wasm \
  --bucket /tmp/bucket --session s1 --prompt "write a note" \
  --replies tests/fixtures/stepcore/turn1.json
```

The bucket is a directory standing in for object storage, and it persists
between runs: running session `s1` again resumes from the stored state.
`--replies` holds recorded Messages responses, consumed in order. The host
prints one JSON line with the core's result and what the host did, and exits
non-zero when the turn reported errors.

`--tools <file>` declares host tools. This host cannot run any: `--answers
<file>` maps a tool's name to the completion its calls get, and a tool without
an entry is suspended. `--results <file>` in place of `--prompt` resumes, and
`--parent <id>` names the session a fork came from. `--base <dir>` puts a
directory under the session's files:

```
node tools/wasm/node_host.mjs --core build/boggart-core.wasm --bucket /tmp/bucket \
  --session s2 --prompt "run the tests" --tools tests/fixtures/stepcore/tools.json \
  --replies tests/fixtures/stepcore/suspend1.json      # prints suspended[0].key
echo '[{"key": "<that key>", "ok": true, "value": "12 passed"}]' > /tmp/results.json
node tools/wasm/node_host.mjs --core build/boggart-core.wasm --bucket /tmp/bucket \
  --session s2 --results /tmp/results.json --tools tests/fixtures/stepcore/tools.json \
  --replies tests/fixtures/stepcore/suspend2.json
```

## What is not here yet

- The core is `lua/stepcore.lua`, not boggart's own scheduler and API layer.
  Moving `sched.lua` onto this step driver needs its wait behind a function
  and the remaining blocking calls (synchronous HTTP, `uv.sleep` backoff)
  moved to the yielding path.
- The node host answers model calls from recordings only; a live HTTP call
  with a host-held key is the next host feature.
- The core's own tools are `read`, `write` and `edit` on session files. There is
  no listing or deleting of files, no search, no shell, no approvals and no swarm in the module; a host
  can declare a shell or an approval as a tool of its own.
- Effects are issued one at a time, host tool calls and blob puts included.
- No bucket concurrency control yet (single writer, conditional put).
