/* lwebpush.h -- Web Push payload encryption, for src/lwebpush.c and its test. */
#ifndef BOG_LWEBPUSH_H
#define BOG_LWEBPUSH_H
#include <stddef.h>

/* The header (salt 16, record size 4, key length 1, our public key 65), the
 * 0x02 delimiter and the GCM tag. */
#define BOG_WEBPUSH_OVERHEAD (86 + 1 + 16)
/* One record of 4096 bytes, less the overhead: what every push service takes. */
#define BOG_WEBPUSH_MAX_PLAIN (4096 - BOG_WEBPUSH_OVERHEAD)

/* Encrypt one message for a subscription (RFC 8291 over RFC 8188). ua_pub is
 * the browser's P-256 key, uncompressed; auth its 16-byte secret; pad counts
 * zero bytes added after the delimiter. as_priv and salt are for the RFC's
 * example only: pass NULL and both are made here, new for every message.
 * -> bytes written to out, or -1 with a reason in err. */
int bog_webpush_seal(const unsigned char ua_pub[65], const unsigned char auth[16],
                     const void *plain, size_t n, size_t pad,
                     const unsigned char *as_priv, const unsigned char *salt,
                     unsigned char *out, size_t cap, char *err, size_t errn);

#endif
