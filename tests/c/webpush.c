/* webpush.c -- src/lwebpush.c against the example in RFC 8291 (section 5 and
 * appendix A), and what a browser does with a message.
 *
 * With no argument it runs the checks. The Lua suite (tests/webpush.lua) plays
 * the browser with the other two, so what the server sends is read by code
 * that shares nothing with what wrote it but mbedTLS:
 *   webpush_test keys              -> private, public and auth, in hex
 *   webpush_test open PRIV AUTH    <- a message in hex on stdin, -> its text  */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lwebpush.h"

#if defined(_WIN32)
int main(void) { printf("webpush: not in this build\n"); return 0; }
#else
#include "uv.h"
#include "mbedtls/base64.h"
#include "mbedtls/ecdh.h"
#include "mbedtls/gcm.h"
#include "mbedtls/hkdf.h"

static int g_bad = 0;
static void ck(int ok, const char *what) {
  if (!ok) { g_bad++; fprintf(stderr, "FAIL: %s\n", what); }
}

static int rng(void *c, unsigned char *b, size_t n) { (void)c; return uv_random(NULL, NULL, b, n, 0, NULL); }

/* base64url without padding, as the RFC prints it */
static size_t b64(const char *s, unsigned char *out, size_t cap) {
  char t[1024];
  size_t n = 0, olen = 0;
  for (; *s && n < sizeof(t) - 4; s++) t[n++] = *s == '-' ? '+' : *s == '_' ? '/' : *s;
  while (n % 4) t[n++] = '=';
  if (mbedtls_base64_decode(out, cap, &olen, (const unsigned char *)t, n) != 0) return 0;
  return olen;
}

static size_t unhex(const char *s, unsigned char *out, size_t cap) {
  size_t n = 0;
  unsigned v;
  while (n < cap && sscanf(s, "%2x", &v) == 1) { out[n++] = (unsigned char)v; s += 2; }
  return n;
}

static void hex(const unsigned char *p, size_t n) { while (n--) printf("%02x", *p++); printf("\n"); }

/* The browser's side: -> the length of the plaintext with its padding, or -1. */
static int open_push(const unsigned char priv[32], const unsigned char auth[16],
                     const unsigned char *msg, size_t n, unsigned char *out) {
  const mbedtls_md_info_t *md = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
  unsigned char ua[65], z[32], ikm[32], cek[16], nonce[12], info[144];
  size_t olen;
  if (n < BOG_WEBPUSH_OVERHEAD || msg[20] != 65) return -1;
  mbedtls_ecp_group g; mbedtls_ecp_point Q, P; mbedtls_mpi d, s; mbedtls_gcm_context c;
  mbedtls_ecp_group_init(&g); mbedtls_ecp_point_init(&Q); mbedtls_ecp_point_init(&P);
  mbedtls_mpi_init(&d); mbedtls_mpi_init(&s); mbedtls_gcm_init(&c);
  int rc = mbedtls_ecp_group_load(&g, MBEDTLS_ECP_DP_SECP256R1)
    || mbedtls_mpi_read_binary(&d, priv, 32) || mbedtls_ecp_mul(&g, &P, &d, &g.G, rng, NULL)
    || mbedtls_ecp_point_write_binary(&g, &P, MBEDTLS_ECP_PF_UNCOMPRESSED, &olen, ua, 65)
    || mbedtls_ecp_point_read_binary(&g, &Q, msg + 21, 65) || mbedtls_ecp_check_pubkey(&g, &Q)
    || mbedtls_ecdh_compute_shared(&g, &s, &Q, &d, rng, NULL) || mbedtls_mpi_write_binary(&s, z, 32);
  if (!rc) {
    memcpy(info, "WebPush: info", 14); memcpy(info + 14, ua, 65); memcpy(info + 79, msg + 21, 65);
    rc = mbedtls_hkdf(md, auth, 16, z, 32, info, 144, ikm, 32)
      || mbedtls_hkdf(md, msg, 16, ikm, 32, (const unsigned char *)"Content-Encoding: aes128gcm", 28, cek, 16)
      || mbedtls_hkdf(md, msg, 16, ikm, 32, (const unsigned char *)"Content-Encoding: nonce", 24, nonce, 12)
      || mbedtls_gcm_setkey(&c, MBEDTLS_CIPHER_ID_AES, cek, 128)
      || mbedtls_gcm_auth_decrypt(&c, n - 86 - 16, nonce, 12, NULL, 0, msg + n - 16, 16, msg + 86, out);
  }
  mbedtls_gcm_free(&c); mbedtls_mpi_free(&d); mbedtls_mpi_free(&s);
  mbedtls_ecp_point_free(&P); mbedtls_ecp_point_free(&Q); mbedtls_ecp_group_free(&g);
  return rc ? -1 : (int)(n - 86 - 16);
}

static int cmd_keys(void) {
  unsigned char priv[32], pub[65], auth[16];
  size_t olen;
  mbedtls_ecp_group g; mbedtls_ecp_point P; mbedtls_mpi d;
  mbedtls_ecp_group_init(&g); mbedtls_ecp_point_init(&P); mbedtls_mpi_init(&d);
  int rc = mbedtls_ecp_group_load(&g, MBEDTLS_ECP_DP_SECP256R1) || mbedtls_ecp_gen_keypair(&g, &d, &P, rng, NULL)
    || mbedtls_mpi_write_binary(&d, priv, 32)
    || mbedtls_ecp_point_write_binary(&g, &P, MBEDTLS_ECP_PF_UNCOMPRESSED, &olen, pub, 65) || rng(NULL, auth, 16);
  mbedtls_mpi_free(&d); mbedtls_ecp_point_free(&P); mbedtls_ecp_group_free(&g);
  if (rc) return 1;
  hex(priv, 32); hex(pub, 65); hex(auth, 16);
  return 0;
}

static int cmd_open(const char *priv_hex, const char *auth_hex) {
  static char line[8200];
  unsigned char priv[32], auth[16], msg[4096], out[4096];
  if (!fgets(line, sizeof(line), stdin)) return 1;
  if (unhex(priv_hex, priv, 32) != 32 || unhex(auth_hex, auth, 16) != 16) return 1;
  int n = open_push(priv, auth, msg, unhex(line, msg, sizeof(msg)), out);
  while (n > 0 && out[n - 1] == 0) n--;
  if (n < 1 || out[n - 1] != 2) return 1;
  fwrite(out, 1, (size_t)n - 1, stdout);
  return 0;
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "keys") == 0) return cmd_keys();
  if (argc == 4 && strcmp(argv[1], "open") == 0) return cmd_open(argv[2], argv[3]);

  static const char *TEXT = "When I grow up, I want to be a watermelon";
  unsigned char ua_pub[65], ua_priv[32], as_priv[32], auth[16], salt[16], want[256];
  unsigned char got[4096], again[4096], plain[4096];
  char err[96] = "";
  ck(b64("BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4", ua_pub, 65) == 65, "receiver key");
  ck(b64("q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94", ua_priv, 32) == 32, "receiver private key");
  ck(b64("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw", as_priv, 32) == 32, "sender private key");
  ck(b64("BTBZMqHH6r4Tts7J_aSIgg", auth, 16) == 16, "auth secret");
  ck(b64("DGv6ra1nlYgDCS1FRnbzlw", salt, 16) == 16, "salt");
  size_t wn = b64("DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27ml"
                  "mlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPT"
                  "pK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN", want, sizeof(want));
  ck(wn == 144, "the RFC's message is 144 bytes (its Content-Length line says 145)");

  int n = bog_webpush_seal(ua_pub, auth, TEXT, strlen(TEXT), 0, as_priv, salt, got, sizeof(got), err, sizeof(err));
  ck(n == (int)wn && memcmp(got, want, wn) == 0, "the RFC 8291 example comes out byte for byte");

  /* a message of our own: opens with the browser's key, padded to one length */
  n = bog_webpush_seal(ua_pub, auth, "hello", 5, 59, NULL, NULL, got, sizeof(got), err, sizeof(err));
  ck(n == BOG_WEBPUSH_OVERHEAD + 64, "padding makes the length the one asked for");
  int m = n > 0 ? open_push(ua_priv, auth, got, (size_t)n, plain) : -1;
  ck(m == 65 && memcmp(plain, "hello\x02\0", 7) == 0, "the browser's key opens it");
  int k = bog_webpush_seal(ua_pub, auth, "hello", 5, 59, NULL, NULL, again, sizeof(again), err, sizeof(err));
  ck(k == n && memcmp(got, again, 16) != 0 && memcmp(got + 21, again + 21, 65) != 0,
     "every message has a new salt and a new key");
  got[90] ^= 1;
  ck(open_push(ua_priv, auth, got, (size_t)n, plain) < 0, "a changed message does not open");

  /* what must be refused */
  unsigned char off[65];
  memcpy(off, ua_pub, 65); off[64] ^= 1;
  ck(bog_webpush_seal(off, auth, "x", 1, 0, NULL, NULL, got, sizeof(got), err, sizeof(err)) < 0, "a point off the curve is refused");
  memset(off, 0, 65);
  ck(bog_webpush_seal(off, auth, "x", 1, 0, NULL, NULL, got, sizeof(got), err, sizeof(err)) < 0, "a zero key is refused");
  ck(bog_webpush_seal(ua_pub, auth, plain, BOG_WEBPUSH_MAX_PLAIN, 0, NULL, NULL, got, sizeof(got), err, sizeof(err)) == 4096,
     "the longest message is one 4096-byte record");
  ck(bog_webpush_seal(ua_pub, auth, plain, BOG_WEBPUSH_MAX_PLAIN, 1, NULL, NULL, got, sizeof(got), err, sizeof(err)) < 0, "one byte more is refused");
  ck(bog_webpush_seal(ua_pub, auth, "x", 1, (size_t)-1, NULL, NULL, got, sizeof(got), err, sizeof(err)) < 0, "a length that wraps is refused");
  ck(bog_webpush_seal(ua_pub, auth, "hello", 5, 0, NULL, NULL, got, 100, err, sizeof(err)) < 0, "a short buffer is refused");

  if (g_bad) return 1;
  printf("webpush: ok\n");
  return 0;
}
#endif
