/*
 * bext.c -- load and drive one native extension (docs/native-extensions.md).
 *
 * The order in bext_open is the point of this file: the ABI word is read as
 * data and compared before boggart_extension_init is even looked up, so a
 * library built against another ABI never has a function of its called. A
 * mismatched struct layout is not something a plugin can be trusted to
 * notice for itself.
 */
#include "bext.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#include <time.h>
#endif

uint64_t bext_now_ms(void) {
#ifdef _WIN32
  return (uint64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
#endif
}

static void *dl_open(const char *path, char *err, size_t errn) {
#ifdef _WIN32
  HMODULE h = LoadLibraryA(path);
  if (!h) snprintf(err, errn, "load failed: %s (error %lu)", path, (unsigned long)GetLastError());
  return (void *)h;
#else
  /* RTLD_LOCAL: two plugins exporting the same helper names must not bind to
   * each other's copies. */
  void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (!h) snprintf(err, errn, "load failed: %s", dlerror());
  return h;
#endif
}

static void *dl_sym(void *h, const char *name) {
#ifdef _WIN32
  return (void *)GetProcAddress((HMODULE)h, name);
#else
  return dlsym(h, name);
#endif
}

static void dl_close(void *h) {
#ifdef _WIN32
  FreeLibrary((HMODULE)h);
#else
  dlclose(h);
#endif
}

/* ---- host table ------------------------------------------------------- */

static void *host_alloc(void *ctx, size_t n) {
  bext *e = ctx;
  if (e->nlive == e->caplive) {
    size_t cap = e->caplive ? e->caplive * 2 : 16;
    void **nl = realloc(e->live, cap * sizeof *nl);
    if (!nl) return NULL;
    e->live = nl; e->caplive = cap;
  }
  void *p = malloc(n ? n : 1);
  if (!p) return NULL;
  e->live[e->nlive++] = p;
  e->allocs++;
  return p;
}

/* Remove p from the live set; 1 if it was there. */
static int untrack(bext *e, void *p) {
  for (size_t i = e->nlive; i-- > 0;) {
    if (e->live[i] == p) { e->live[i] = e->live[--e->nlive]; return 1; }
  }
  return 0;
}

static void host_free(void *ctx, void *p) {
  bext *e = ctx;
  if (!p) return;
  /* A pointer the host never handed out is counted and left alone: freeing
   * it would corrupt the heap of whoever does own it. */
  if (!untrack(e, p)) { e->bad_frees++; return; }
  free(p);
  e->frees++;
}

static void host_log(void *ctx, int level, const char *msg, size_t len) {
  bext *e = ctx;
  static const char *names[] = {"debug", "info", "warn", "error"};
  const char *lv = (level >= 0 && level <= 3) ? names[level] : "info";
  if (len > BEXT_LOG_LINE - 16) len = BEXT_LOG_LINE - 16;
  snprintf(e->logs[e->nlogs % BEXT_LOG_LINES], BEXT_LOG_LINE, "%s: %.*s", lv, (int)len,
           msg ? msg : "");
  e->nlogs++;
}

static int host_cancelled(void *ctx) {
  bext *e = ctx;
  return e->deadline_ms && bext_now_ms() >= e->deadline_ms;
}

/* A host-owned copy of a message, so every buffer bext_call returns has one
 * owner and one release path. */
static uint8_t *host_msg(bext *e, size_t *len, const char *fmt, ...) {
  char tmp[512];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(tmp, sizeof tmp, fmt, ap);
  va_end(ap);
  if (n < 0) n = 0;
  if ((size_t)n >= sizeof tmp) n = (int)sizeof tmp - 1;
  uint8_t *p = host_alloc(e, (size_t)n);
  if (!p) { *len = 0; return NULL; }
  memcpy(p, tmp, (size_t)n);
  *len = (size_t)n;
  return p;
}

/* ---- lifecycle -------------------------------------------------------- */

/* The descriptor fields a 1.0 plugin must have filled. */
#define PLUGIN_V1_SIZE (offsetof(boggart_ext_plugin, shutdown) + sizeof(void (*)(void *)))

int bext_open(bext *e, const char *path, char *err, size_t errn, int *mismatch) {
  memset(e, 0, sizeof *e);
  if (mismatch) *mismatch = 0;
  e->dl = dl_open(path, err, errn);
  if (!e->dl) return -1;

  const uint32_t *abi = dl_sym(e->dl, "boggart_extension_abi");
  if (!abi) {
    snprintf(err, errn, "not a boggart extension: no boggart_extension_abi symbol");
    goto fail;
  }
  e->plugin_abi = *abi;
  uint32_t pmaj = *abi >> 16, pmin = *abi & 0xffffu;
  if (pmaj != BOGGART_EXT_ABI_MAJOR || pmin > BOGGART_EXT_ABI_MINOR) {
    snprintf(err, errn, "abi_mismatch: plugin built for ABI %u.%u, host speaks %u.%u",
             (unsigned)pmaj, (unsigned)pmin, BOGGART_EXT_ABI_MAJOR, BOGGART_EXT_ABI_MINOR);
    if (mismatch) *mismatch = 1;
    goto fail;
  }

  boggart_extension_init_fn init =
      (boggart_extension_init_fn)(uintptr_t)dl_sym(e->dl, "boggart_extension_init");
  if (!init) {
    snprintf(err, errn, "not a boggart extension: no boggart_extension_init symbol");
    goto fail;
  }

  e->host.abi_version = BOGGART_EXT_ABI_VERSION;
  e->host.size = (uint32_t)sizeof e->host;
  e->host.ctx = e;
  e->host.alloc = host_alloc;
  e->host.free = host_free;
  e->host.log = host_log;
  e->host.cancelled = host_cancelled;
  e->plugin.size = (uint32_t)sizeof e->plugin;

  char *perr = NULL;
  size_t perr_len = 0;
  int rc = init(&e->host, &e->plugin, &perr, &perr_len);
  if (rc != BOGGART_EXT_OK) {
    if (perr && untrack(e, perr)) {
      snprintf(err, errn, "init failed: %.*s", (int)(perr_len > 300 ? 300 : perr_len), perr);
      free(perr);
    } else {
      snprintf(err, errn, "init failed (status %d)", rc);
    }
    goto fail;
  }
  e->inited = 1;
  if (e->plugin.size < PLUGIN_V1_SIZE || !e->plugin.call || !e->plugin.name) {
    snprintf(err, errn, "bad descriptor: size %u, call %s, name %s", (unsigned)e->plugin.size,
             e->plugin.call ? "set" : "missing", e->plugin.name ? "set" : "missing");
    goto fail;
  }
  return 0;

fail:
  bext_close(e);
  return -1;
}

int bext_call(bext *e, const char *op, size_t op_len, const uint8_t *in, size_t in_len,
              uint32_t timeout_ms, uint8_t **out, size_t *out_len) {
  *out = NULL;
  *out_len = 0;
  if (!e->dl || !e->inited) { *out = host_msg(e, out_len, "extension is closed"); return -1; }
  if (e->busy) { *out = host_msg(e, out_len, "extension is busy (re-entrant call)"); return -1; }
  uint8_t *pout = NULL;
  size_t plen = 0;
  e->deadline_ms = timeout_ms ? bext_now_ms() + timeout_ms : 0;
  e->busy++;
  int rc = e->plugin.call(e->plugin.state, op, op_len, in, in_len, &pout, &plen);
  e->busy--;
  e->deadline_ms = 0;
  if (pout) {
    /* Ownership is checked, not assumed: a static string or a malloc from
     * the plugin's own heap returned here would be freed by the wrong
     * allocator. */
    if (!untrack(e, pout)) {
      e->refused++;
      *out = host_msg(e, out_len, "plugin returned a buffer not from host->alloc");
      return -1;
    }
    /* Back in the live set until the caller releases it. */
    e->live[e->nlive++] = pout;
    *out = pout;
    *out_len = plen;
  }
  return rc;
}

void bext_release(bext *e, uint8_t *p) {
  if (p) host_free(e, p);
}

int bext_close(bext *e) {
  if (e->busy) return -1;
  if (e->inited && e->plugin.shutdown) e->plugin.shutdown(e->plugin.state);
  e->inited = 0;
  if (e->dl) dl_close(e->dl);
  e->dl = NULL;
  /* Whatever the plugin allocated and never gave back dies with it. */
  for (size_t i = 0; i < e->nlive; i++) free(e->live[i]);
  free(e->live);
  e->live = NULL;
  e->nlive = e->caplive = 0;
  return 0;
}
