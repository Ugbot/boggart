/* zlib (RFC 1950) and DEFLATE (RFC 1951) decompression, for the kitty
 * graphics protocol's o=z. The terminal core links no zlib of its own: the
 * studio's pinned zlib is an app-only dependency and the CLI must stay free
 * of it, so this is a small independent inflater written from the RFCs. */
#ifndef BOGGART_BINFLATE_H
#define BOGGART_BINFLATE_H
#include <stddef.h>
#include <stdint.h>

typedef enum {
  BINFLATE_OK,
  BINFLATE_BAD,     /* not a well-formed zlib stream, or the Adler-32 differs */
  BINFLATE_TOO_BIG, /* the output would pass limit */
  BINFLATE_NOMEM
} binflate_status;

/* Inflate one zlib stream. On BINFLATE_OK *out is a malloc'd buffer of
 * *out_length bytes (NULL when empty) that the caller frees; on anything else
 * *out is NULL. Bytes after the Adler-32 trailer are ignored. */
binflate_status binflate_zlib(const uint8_t *in, size_t length, size_t limit, uint8_t **out, size_t *out_length);
#endif
