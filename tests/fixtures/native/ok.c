/* Native extension fixture (tests/native_extensions.lua): a well-behaved
 * plugin that declares itself in-process safe. Each op exercises one rule of
 * include/boggart_extension.h. Built from only that header, as a third
 * party's plugin would be. */
#include "boggart_extension.h"

#include <string.h>

BOGGART_EXTENSION_DECLARE_ABI();

static const boggart_ext_host *H;
static int inits;

static const char *const OPS[] = {"echo", "upper", "fail", "log", "slow", "badbuf", "leak",
                                  "inits", NULL};

static int reply(const char *s, size_t n, uint8_t **out, size_t *out_len) {
  uint8_t *p = H->alloc(H->ctx, n);
  if (!p) return BOGGART_EXT_ERROR;
  memcpy(p, s, n);
  *out = p;
  *out_len = n;
  return BOGGART_EXT_OK;
}

static int op_is(const char *op, size_t len, const char *name) {
  return strlen(name) == len && memcmp(op, name, len) == 0;
}

static int call(void *state, const char *op, size_t op_len, const uint8_t *in, size_t in_len,
                uint8_t **out, size_t *out_len) {
  (void)state;
  if (op_is(op, op_len, "echo")) return reply((const char *)in, in_len, out, out_len);
  if (op_is(op, op_len, "upper")) {
    uint8_t *p = H->alloc(H->ctx, in_len);
    if (!p) return BOGGART_EXT_ERROR;
    for (size_t i = 0; i < in_len; i++)
      p[i] = (in[i] >= 'a' && in[i] <= 'z') ? (uint8_t)(in[i] - 32) : in[i];
    *out = p;
    *out_len = in_len;
    return BOGGART_EXT_OK;
  }
  if (op_is(op, op_len, "fail")) {
    reply("fixture failure", 15, out, out_len);
    return BOGGART_EXT_ERROR;
  }
  if (op_is(op, op_len, "log")) {
    H->log(H->ctx, BOGGART_EXT_LOG_WARN, (const char *)in, in_len);
    return BOGGART_EXT_OK;
  }
  if (op_is(op, op_len, "slow")) {
    /* Spins until the host says stop: cooperative cancellation. */
    volatile unsigned long n = 0;
    while (!H->cancelled(H->ctx)) n++;
    return BOGGART_EXT_CANCELLED;
  }
  if (op_is(op, op_len, "badbuf")) {
    /* Breaks the ownership rule on purpose: a static buffer. */
    static uint8_t stat[] = "not yours";
    *out = stat;
    *out_len = sizeof stat - 1;
    return BOGGART_EXT_OK;
  }
  if (op_is(op, op_len, "leak")) {
    (void)H->alloc(H->ctx, 32);
    return BOGGART_EXT_OK;
  }
  if (op_is(op, op_len, "inits")) {
    char c = (char)('0' + inits);
    return reply(&c, 1, out, out_len);
  }
  return BOGGART_EXT_UNKNOWN_OP;
}

static void shutdown_fn(void *state) { (void)state; }

BOGGART_EXT_EXPORT int boggart_extension_init(const boggart_ext_host *host,
                                              boggart_ext_plugin *p, char **err,
                                              size_t *err_len) {
  (void)err; (void)err_len;
  if (host->size < sizeof *host) return BOGGART_EXT_ERROR;
  H = host;
  inits++;
  p->size = sizeof *p;
  p->name = "fixture.ok";
  p->version = "1.0.0";
  p->flags = BOGGART_EXT_FLAG_INPROC_SAFE;
  p->ops = OPS;
  p->call = call;
  p->shutdown = shutdown_fn;
  return BOGGART_EXT_OK;
}
