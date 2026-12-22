/*
 * boggart_extension.h -- the stable native extension ABI (docs/native-extensions.md).
 *
 * A native extension is a shared library (.so / .dylib / .dll) that boggart
 * loads either inside a separate `boggart extension-host` process (the
 * default) or, when the caller declares it trusted, in its own process. Lua
 * stays the caller: a plugin exposes named operations that take bytes and
 * return bytes, and never sees a lua_State, a boggart struct or a C++ type.
 *
 * The library exports exactly two symbols:
 *
 *   boggart_extension_abi    a const uint32_t, BOGGART_EXT_ABI_VERSION as the
 *                            plugin was compiled. The host reads it as data,
 *                            so a library built for another ABI is refused
 *                            before any of its code runs.
 *   boggart_extension_init   called once, only after the ABI check passed. It
 *                            fills in the plugin descriptor.
 *
 * Use BOGGART_EXTENSION_DECLARE_ABI() once in the library for the first.
 *
 * Rules every plugin follows:
 *
 *  - Versioning. The version is (major << 16) | minor. The host accepts a
 *    plugin whose major equals its own and whose minor is not newer. A minor
 *    bump only appends fields to the end of a struct; each struct carries its
 *    own `size`, and neither side reads a field past the other's size.
 *  - Ownership. Every buffer a plugin hands back (call output, error text)
 *    is allocated with host->alloc and becomes the host's to free. Input
 *    buffers belong to the host and are valid only for the duration of the
 *    call. A returned pointer the host did not allocate is refused, not
 *    freed.
 *  - Errors. Functions return a BOGGART_EXT_* status. On a non-OK status the
 *    output, if any, is a UTF-8 message.
 *  - Threads. init, call and shutdown run on one host thread, one at a time.
 *    The host table is only valid on that thread and only between init and
 *    the return of shutdown. A plugin may run its own threads, but must not
 *    call back into the host from them.
 *  - Cancellation. A long operation polls host->cancelled(host->ctx) and
 *    returns BOGGART_EXT_CANCELLED when it goes true. An isolated plugin that
 *    does not poll is killed at its deadline instead.
 *  - Lifecycle. shutdown is called once, after the last call. The host never
 *    unloads a library while one of its calls is running.
 *  - Output. stdout belongs to the host protocol when isolated; anything a
 *    plugin prints there is sent to stderr. Use host->log.
 */
#ifndef BOGGART_EXTENSION_H
#define BOGGART_EXTENSION_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BOGGART_EXT_ABI_MAJOR 1u
#define BOGGART_EXT_ABI_MINOR 0u
#define BOGGART_EXT_ABI_VERSION ((BOGGART_EXT_ABI_MAJOR << 16) | BOGGART_EXT_ABI_MINOR)

#if defined(_WIN32)
#define BOGGART_EXT_EXPORT __declspec(dllexport)
#else
#define BOGGART_EXT_EXPORT __attribute__((visibility("default")))
#endif

/* Status codes. */
#define BOGGART_EXT_OK 0
#define BOGGART_EXT_ERROR 1     /* the operation failed; output is the reason */
#define BOGGART_EXT_CANCELLED 2 /* host->cancelled() went true */
#define BOGGART_EXT_UNKNOWN_OP 3

/* Descriptor flags. */
/* The plugin's author states it is fit to run inside boggart's own process:
 * it does not block for long, does not crash on bad input, and does not keep
 * global state that a second load would break. In-process loading needs
 * this AND the caller's explicit trust. */
#define BOGGART_EXT_FLAG_INPROC_SAFE 0x1u

/* Log levels for host->log. */
#define BOGGART_EXT_LOG_DEBUG 0
#define BOGGART_EXT_LOG_INFO 1
#define BOGGART_EXT_LOG_WARN 2
#define BOGGART_EXT_LOG_ERROR 3

typedef struct boggart_ext_host {
  uint32_t abi_version; /* the host's BOGGART_EXT_ABI_VERSION */
  uint32_t size;        /* sizeof(boggart_ext_host) as the host compiled it */
  void *ctx;            /* pass back to every function below */
  void *(*alloc)(void *ctx, size_t n);        /* NULL on failure */
  void (*free)(void *ctx, void *p);           /* only for host->alloc memory */
  void (*log)(void *ctx, int level, const char *msg, size_t len);
  int (*cancelled)(void *ctx);                /* nonzero: stop and return CANCELLED */
} boggart_ext_host;

typedef struct boggart_ext_plugin {
  uint32_t size;        /* set by the plugin: sizeof(boggart_ext_plugin) it knows */
  const char *name;     /* static, NUL-terminated */
  const char *version;  /* static, NUL-terminated */
  uint32_t flags;       /* BOGGART_EXT_FLAG_* */
  const char *const *ops; /* static, NULL-terminated list of operation names */
  void *state;          /* the plugin's own, passed back to call and shutdown */
  /* Run one operation. On return *out and *out_len are a host->alloc buffer (or
   * NULL/0) owned by the host from then on. */
  int (*call)(void *state, const char *op, size_t op_len,
              const uint8_t *in, size_t in_len,
              uint8_t **out, size_t *out_len);
  void (*shutdown)(void *state);              /* may be NULL */
} boggart_ext_plugin;

/* The plugin's entry point. `plugin` arrives zeroed with plugin->size set to
 * the host's sizeof; fill in what you know and set plugin->size to your own
 * sizeof. Return BOGGART_EXT_OK, or an error with *err a host->alloc message. */
typedef int (*boggart_extension_init_fn)(const boggart_ext_host *host,
                                         boggart_ext_plugin *plugin,
                                         char **err, size_t *err_len);

#define BOGGART_EXTENSION_DECLARE_ABI() \
  BOGGART_EXT_EXPORT const uint32_t boggart_extension_abi = BOGGART_EXT_ABI_VERSION

#ifdef __cplusplus
}
#endif

#endif
