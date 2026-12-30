/* lhttp.h -- run another C module's curl transfer on the interpreter's loop.
 *
 * src/lhttp.c owns one curl_multi per interpreter, driven by libuv: no module
 * needs a reactor of its own, and none may block the loop in
 * curl_easy_perform. A module configures an easy handle, embeds a
 * boggart_xfer with its completion callback, and starts it here. The callback
 * runs on the loop, after the handle has left the multi; it must not touch
 * the Lua state, and it owns the handle (curl_easy_cleanup is its business).
 */
#ifndef BOGGART_LHTTP_H
#define BOGGART_LHTTP_H

#include <curl/curl.h>
#include "lua.h"

typedef struct boggart_xfer {
  void (*done)(struct boggart_xfer *x, CURLcode rc);
} boggart_xfer;

/* The interpreter's transfer context, created on first use (raises when it
 * cannot be). It stays valid memory for the life of the process; once HTTP is
 * shut down, boggart_http_start refuses. */
void *boggart_http_ctx(lua_State *L);

/* 0, or -1 when the transfer was not started (done is then never called).
 * Takes CURLOPT_PRIVATE. */
int boggart_http_start(void *ctx, CURL *easy, boggart_xfer *x);

/* Take a transfer off the loop before it finishes: done will not be called.
 * Harmless for one that has finished or never started. */
void boggart_http_stop(void *ctx, CURL *easy);

#endif
