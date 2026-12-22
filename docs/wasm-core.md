# The WASM step core

The step core is the agent turn loop as a step function, built as a
WebAssembly module so a host with no machine of its own can run it: a node
process today, a worker runtime later. This is the first slice. It runs a real
turn (model call, `read` and `write` tool calls, persisted state), but it is a
small core of its own, not yet the full boggart runtime. "What is not here yet"
below lists the gaps.

| Piece | File |
|---|---|
| Step driver and agent turn (pure Lua) | `lua/stepcore.lua` |
| WASM entry (exports, embedded Lua, `os` subset) | `src/wasm/stepcore_wasm.c` |
| Build target `boggart_wasm_core` producing `build/boggart-core.wasm` | `cmake/WasmCore.cmake`, `cmake/EmbedLua.cmake` |
| Node host | `tools/wasm/node_host.mjs` |
| Tests | `tests/stepcore.lua` (native), `tests/wasm_core.lua` (the module under node) |

## Why a step function

`lua/sched.lua` waits in `uv.run("once")` while actors are blocked. A WASM
instance cannot block like that, so the wait becomes a return to the host:

```
step(completions) -> { pending = [effect...], done, reply, turns, tool_calls, errors }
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
| `store.get` | `key` | the stored body, or absent |
| `store.put` | `key`, `body` | `true` |
| `model.call` | `request`: an Anthropic Messages body (`model`, `system`, `tools`, `messages`) | the Messages response |

A completion is `{ id, ok, value }` or `{ id, ok = false, error }`. A failed
effect ends the turn with the reason, and nothing is persisted.

Session state lives under `sessions/<id>/state.json`: the transcript (Anthropic
blocks, as on the native wires), the turn count and the session's files. The
`read` and `write` tools work on those files, so the core has no filesystem.
The state is written once, at the end of a turn, so a turn lost part-way leaves
the last whole one.

## Module interface

The module is a WASI preview1 reactor. Its only imports are WASI (stderr and
the clock); there is no boggart-specific import. After `_initialize`:

| Export | |
|---|---|
| `bog_alloc(n)`, `bog_free(p)` | buffers for arguments |
| `bog_init(ptr, len) -> ptr` | config JSON `{ session, prompt, model?, system?, max_tokens? }` in; `{ ok, error? }` out |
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

CI builds it on Linux with a pinned wasi-sdk and `BOGGART_WASM=ON`, and runs
`wasm_core`. On the other runners the suite exits 77 (skipped).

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

## What is not here yet

- The core is `lua/stepcore.lua`, not boggart's own scheduler and API layer.
  Moving `sched.lua` onto this step driver needs its wait behind a function
  and the remaining blocking calls (synchronous HTTP, `uv.sleep` backoff)
  moved to the yielding path.
- The session store is a JSON state document, not a serialised SQLite image.
- The node host answers model calls from recordings only; a live HTTP call
  with a host-held key is the next host feature.
- Tools are `read` and `write` on session files. There is no `edit`, no
  search, no shell, no approvals and no swarm in the module.
- No bucket concurrency control yet (single writer, conditional put).
