/* Native extension fixture: the plugin the isolated host exists for. It
 * does not declare itself in-process safe; "crash" aborts, "hang" never
 * returns and never polls cancellation, "echo" works. */
#include "boggart_extension.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <unistd.h>
#endif

BOGGART_EXTENSION_DECLARE_ABI();

static const boggart_ext_host *H;
static const char *const OPS[] = {"echo", "crash", "hang", "print", NULL};

static int call(void *state, const char *op, size_t op_len, const uint8_t *in, size_t in_len,
                uint8_t **out, size_t *out_len) {
  (void)state;
  if (op_len == 5 && !memcmp(op, "crash", 5)) abort();
  if (op_len == 4 && !memcmp(op, "hang", 4)) {
    for (;;) {
#ifdef _WIN32
      Sleep(1000);
#else
      sleep(1);
#endif
    }
  }
  /* stdout is the host protocol's; this must land on stderr, not in a frame. */
  if (op_len == 5 && !memcmp(op, "print", 5)) { printf("garbage on stdout\n"); fflush(stdout); }
  uint8_t *p = H->alloc(H->ctx, in_len);
  if (!p) return BOGGART_EXT_ERROR;
  memcpy(p, in, in_len);
  *out = p;
  *out_len = in_len;
  return BOGGART_EXT_OK;
}

BOGGART_EXT_EXPORT int boggart_extension_init(const boggart_ext_host *host,
                                              boggart_ext_plugin *p, char **err,
                                              size_t *err_len) {
  (void)err; (void)err_len;
  H = host;
  p->size = sizeof *p;
  p->name = "fixture.crashy";
  p->version = "0.1.0";
  p->flags = 0;
  p->ops = OPS;
  p->call = call;
  return BOGGART_EXT_OK;
}
