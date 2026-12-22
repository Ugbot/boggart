/*
 * bext.h -- loading one native extension library (include/boggart_extension.h).
 *
 * Shared by the in-process Lua binding (src/lextension.c) and the isolated
 * `boggart extension-host` process, so both apply the same ABI check, the
 * same ownership rules and the same descriptor validation.
 */
#ifndef BOGGART_BEXT_H
#define BOGGART_BEXT_H

#include <stddef.h>
#include <stdint.h>
#include "boggart_extension.h"

#define BEXT_LOG_LINES 16
#define BEXT_LOG_LINE 512

typedef struct bext {
  void *dl;
  boggart_ext_host host;
  boggart_ext_plugin plugin;
  uint32_t plugin_abi;
  int inited;         /* boggart_extension_init returned OK */
  int busy;           /* a call is running: never unload */
  uint64_t deadline_ms; /* 0: no deadline; host->cancelled compares to it */
  /* Every live host->alloc pointer, so an output the host did not allocate
   * is refused instead of handed to free(). */
  void **live;
  size_t nlive, caplive;
  uint64_t allocs, frees, refused, bad_frees;
  char logs[BEXT_LOG_LINES][BEXT_LOG_LINE];
  unsigned nlogs;     /* total lines logged; the ring keeps the last 16 */
} bext;

/* Load, check the ABI, run boggart_extension_init and validate the
 * descriptor. 0 on success; otherwise -1 with a message in err. *mismatch is
 * set when the library was refused on its ABI version, which happens before
 * boggart_extension_init is looked up or called. */
int bext_open(bext *e, const char *path, char *err, size_t errn, int *mismatch);

/* Run one operation. Returns the plugin's status, or -1 for a host-side
 * refusal with *out a malloc'd message. On any return *out (may be NULL) is
 * the caller's to release with bext_release. */
int bext_call(bext *e, const char *op, size_t op_len, const uint8_t *in, size_t in_len,
              uint32_t timeout_ms, uint8_t **out, size_t *out_len);
void bext_release(bext *e, uint8_t *p);

/* shutdown + unload. Refused (returns -1) while a call is running. */
int bext_close(bext *e);

uint64_t bext_now_ms(void);

/* `boggart extension-host <library>` (src/lextension.c): one plugin behind a
 * framed stdin/stdout protocol, so a crash or a hang costs a child process. */
int boggart_extension_host_main(int argc, char **argv);

#endif
