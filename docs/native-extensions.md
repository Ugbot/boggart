# Native extensions: a versioned C ABI

Most extensions are Lua ([extensions.md](extensions.md), [extending.md](extending.md)).
When one needs native code, such as a codec, a binding to a system library
or a hot loop, it can ship as a shared library built against
`include/boggart_extension.h`. Lua stays the caller. A plugin exposes named
operations that take bytes and return bytes. It never sees a `lua_State`, a
boggart struct or a C++ type, so it keeps working across boggart versions
as long as the ABI major is unchanged.

This is separate from the compile-time `BOGGART_EXTRA_SOURCES` hook. That
hook links trusted C into the binary and has no stable ABI.

## Writing one

    #include "boggart_extension.h"
    BOGGART_EXTENSION_DECLARE_ABI();

    static const boggart_ext_host *H;
    static const char *const OPS[] = { "upper", NULL };

    static int call(void *st, const char *op, size_t op_len,
                    const uint8_t *in, size_t in_len, uint8_t **out, size_t *out_len) {
      uint8_t *p = H->alloc(H->ctx, in_len);          /* the host owns it now */
      if (!p) return BOGGART_EXT_ERROR;
      for (size_t i = 0; i < in_len; i++) p[i] = toupper(in[i]);
      *out = p; *out_len = in_len;
      return BOGGART_EXT_OK;
    }

    BOGGART_EXT_EXPORT int boggart_extension_init(const boggart_ext_host *host,
        boggart_ext_plugin *p, char **err, size_t *err_len) {
      H = host;
      p->size = sizeof *p; p->name = "acme.upper"; p->version = "1.0.0";
      p->ops = OPS; p->call = call;
      return BOGGART_EXT_OK;
    }

Build it as a shared module (`add_library(x MODULE ...)`, or `cc -shared`).
The fixtures in `tests/fixtures/native/` are complete examples.

## The contract

The header states it in full. In short:

- **Version negotiation.** The library exports `boggart_extension_abi`, a
  `uint32_t` holding `(major << 16) | minor`. The host reads it as data and
  refuses a different major or a newer minor (`abi_mismatch`) *before*
  `boggart_extension_init` is looked up or called. Each struct carries its
  own `size`, and minor versions only append fields. Static constructors in
  the library still run when it is mapped. When the plugin runs isolated,
  they run in the host child, not in boggart.
- **Ownership.** Output and error buffers come from `host->alloc` and belong
  to the host from then on. Inputs are valid only during the call. A
  returned pointer the host did not allocate is refused (`refused`) and not
  freed. `stats()` reports `allocs`, `frees`, `live`, `refused` and
  `bad_frees`, so a leak is visible.
- **Errors.** A call returns `BOGGART_EXT_OK`, `_ERROR`, `_CANCELLED` or
  `_UNKNOWN_OP`. On failure the output is the message.
- **Threads.** `init`, `call` and `shutdown` run on one host thread, one at
  a time. The host table is valid only on that thread.
- **Cancellation.** Each call has a deadline, and `host->cancelled(ctx)`
  goes true when it passes. A plugin that polls it stops cleanly. An
  isolated plugin that does not poll is killed.
- **Lifecycle.** `shutdown` runs once, after the last call. A library is
  never unloaded while one of its calls is running. In process, one load
  per path is reference-counted, so a run that opened it keeps it mapped
  until it closes its handle.
- **stdout.** In the isolated host, stdout carries the protocol. A plugin's
  own stdout is sent to stderr. Use `host->log`.

## Calling one

    local native = require("extensions.native")
    local ext = assert(native.open("/path/acme_upper.so", {
      timeout_ms = 2000,
      allow  = { "upper" },                          -- optional allow-list
      policy = function(op, input, info) return #input < 1e6, "too big" end,
    }))
    print(ext:call("upper", "hello"))                -- HELLO
    ext:close()

`open` returns `nil, err, code` on failure. `call` returns the output, or
`nil, err, code`, where code is one of `denied`, `error`, `cancelled`,
`unknown_op`, `refused`, `timeout`, `crashed` or `closed`.

**Policy runs before dispatch.** An op the plugin did not declare, an op
outside `allow`, or one the `policy` function refuses never reaches the
plugin. Op names starting with `$` are reserved.

### Isolated (the default)

`open` starts `boggart extension-host <library>` (the same binary, or
`opts.exe` / `BOGGART_EXTENSION_HOST`). It speaks length-prefixed frames
over the child's stdin and stdout (see the header comment of
`src/lextension.c`). If the plugin crashes, the call returns `crashed`. If
it hangs past its deadline, the child is killed and the call returns
`timeout`. Either way the handle is dead and boggart keeps running. While
it waits, an isolated call yields to the scheduler the way `proc.run` does,
so other agents keep running.

### In process (explicitly trusted)

`native.open(path, { trusted = true })` loads the library into boggart.
Both sides have to agree. The caller passes `trusted`, and the plugin sets
`BOGGART_EXT_FLAG_INPROC_SAFE`. Without both, the load is refused
(`untrusted`). A crash here takes boggart down, so keep this for small,
well-tested code where the cost of a process hop matters.
`native.loaded()` lists every open plugin with its `mode`, so in-process
trust is visible.

## Platforms

Loading uses `dlopen` on Unix and `LoadLibrary` on Windows, and the host
uses `_setmode` and binary pipes on Windows. The `native_extensions` suite
has been run on:

| Platform | Result |
|---|---|
| macOS arm64 | passes |
| Linux arm64 (Ubuntu 24.04 container, GCC 13) | passes |
| Linux x86_64 (the same, under emulation) | passes |
| Windows | **not run**; the build path exists but is unverified |

## Tests

`tests/native_extensions.lua` (ctest `native_extensions`) uses four fixture
libraries: a well-behaved plugin, a crashing/hanging one, and two
ABI-mismatched ones whose `init` aborts. Because those two abort, the suite
can only pass if mismatched libraries are refused before `init`.

## Not yet

- No pack integration: a pack manifest cannot yet name a native library.
  Callers open libraries from Lua.
- No measured first use case ships in the core. The ABI and both hosts
  exist so that one can land without a new mechanism.
- The isolated host runs one call at a time per plugin, and does not
  restart a dead child automatically. Callers reopen it.
- The isolated child is not sandboxed by `boggart jail`.
