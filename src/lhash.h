/* lhash.h -- the streaming SHA-256 src/lhash.c shares with other C modules.
 * Thread-safe (no globals), so it can run on libuv's threadpool. */
#ifndef BOG_LHASH_H
#define BOG_LHASH_H
#include <stddef.h>
#include <stdint.h>
#if defined(__APPLE__)
#include <CommonCrypto/CommonDigest.h>
#endif

typedef struct {
#if defined(__APPLE__)
  CC_SHA256_CTX cc;
#else
  uint32_t h[8];
  unsigned char buf[64];
  size_t blen;
  uint64_t total;
#endif
} bog_sha256;

void bog_sha256_init(bog_sha256 *c);
void bog_sha256_update(bog_sha256 *c, const void *data, size_t n);
void bog_sha256_final(bog_sha256 *c, unsigned char out[32]);

#endif
