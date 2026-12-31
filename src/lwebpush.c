/* lwebpush.c -- the encryption a Web Push message needs (RFC 8291, RFC 8188).
 *
 * A push message goes through the browser vendor's push service, so its body
 * is encrypted to a key only the browser holds: a new P-256 key and salt for
 * every message, ECDH with the browser's key, HKDF-SHA256, AES-128-GCM.
 *
 * In C because the key made for each message must not enter the Lua state, and
 * because mbedTLS is already linked for HTTPS and the credential store. The
 * rest of Web Push (who subscribed, when to send, the VAPID token, which
 * src/lauth.c signs) is policy and lives in lua/webpush.lua.
 *
 * Windows builds have no mbedTLS; there seal() answers nil and the reason. */
#include <stdio.h>
#include <string.h>

#include "uv.h"
#include "lua.h"
#include "lauxlib.h"
#include "lwebpush.h"

#if !defined(_WIN32)
#define WEBPUSH_CRYPTO 1
#include "mbedtls/ecdh.h"
#include "mbedtls/ecp.h"
#include "mbedtls/gcm.h"
#include "mbedtls/hkdf.h"
#include "mbedtls/md.h"
#include "mbedtls/platform_util.h"

static int push_rng(void *ctx, unsigned char *buf, size_t n) {
  (void)ctx;
  return uv_random(NULL, NULL, buf, n, 0, NULL) == 0 ? 0 : -1;
}

int bog_webpush_seal(const unsigned char ua_pub[65], const unsigned char auth[16],
                     const void *plain, size_t n, size_t pad,
                     const unsigned char *as_priv, const unsigned char *salt,
                     unsigned char *out, size_t cap, char *err, size_t errn) {
  const mbedtls_md_info_t *md = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
  unsigned char secret[32], ikm[32], cek[16], nonce[12], rec[BOG_WEBPUSH_MAX_PLAIN + 1];
  unsigned char info[14 + 65 + 65];           /* "WebPush: info\0" and both keys */
  const char *why = NULL;
  size_t olen = 0;
  if (n > BOG_WEBPUSH_MAX_PLAIN || pad > BOG_WEBPUSH_MAX_PLAIN - n) {
    snprintf(err, errn, "the message is too long for a push");
    return -1;
  }
  size_t total = BOG_WEBPUSH_OVERHEAD + n + pad;
  if (cap < total) { snprintf(err, errn, "no room for the message"); return -1; }

  mbedtls_ecp_group grp; mbedtls_ecp_point Q, P; mbedtls_mpi d, z; mbedtls_gcm_context gcm;
  mbedtls_ecp_group_init(&grp); mbedtls_ecp_point_init(&Q); mbedtls_ecp_point_init(&P);
  mbedtls_mpi_init(&d); mbedtls_mpi_init(&z); mbedtls_gcm_init(&gcm);

  if (!md || mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1) != 0) why = "P-256 is not in this build";
  /* A point off the curve would leak our key's bits; the RFC asks for the check. */
  else if (ua_pub[0] != 4 || mbedtls_ecp_point_read_binary(&grp, &Q, ua_pub, 65) != 0
           || mbedtls_ecp_check_pubkey(&grp, &Q) != 0) why = "the browser's key is not a P-256 public key";
  else if (as_priv ? (mbedtls_mpi_read_binary(&d, as_priv, 32) != 0 || mbedtls_ecp_check_privkey(&grp, &d) != 0
                      || mbedtls_ecp_mul(&grp, &P, &d, &grp.G, push_rng, NULL) != 0)
                   : mbedtls_ecp_gen_keypair(&grp, &d, &P, push_rng, NULL) != 0) why = "could not make a key";
  else if (salt ? (memcpy(out, salt, 16), 0) : push_rng(NULL, out, 16) != 0) why = "no system randomness";
  else if (mbedtls_ecp_point_write_binary(&grp, &P, MBEDTLS_ECP_PF_UNCOMPRESSED, &olen, out + 21, 65) != 0
           || olen != 65) why = "could not write the public key";
  else if (mbedtls_ecdh_compute_shared(&grp, &z, &Q, &d, push_rng, NULL) != 0
           || mbedtls_mpi_write_binary(&z, secret, 32) != 0) why = "key agreement failed";
  if (!why) {
    out[16] = 0; out[17] = 0; out[18] = 0x10; out[19] = 0;   /* record size 4096 */
    out[20] = 65;
    memcpy(info, "WebPush: info", 14);                       /* its NUL is part of it */
    memcpy(info + 14, ua_pub, 65);
    memcpy(info + 79, out + 21, 65);
    memcpy(rec, plain, n);
    rec[n] = 2;                                              /* the last (only) record */
    memset(rec + n + 1, 0, pad);
    /* the sizes below count the NUL that ends each info string */
    if (mbedtls_hkdf(md, auth, 16, secret, 32, info, sizeof(info), ikm, 32) != 0
        || mbedtls_hkdf(md, out, 16, ikm, 32, (const unsigned char *)"Content-Encoding: aes128gcm", 28, cek, 16) != 0
        || mbedtls_hkdf(md, out, 16, ikm, 32, (const unsigned char *)"Content-Encoding: nonce", 24, nonce, 12) != 0
        || mbedtls_gcm_setkey(&gcm, MBEDTLS_CIPHER_ID_AES, cek, 128) != 0
        || mbedtls_gcm_crypt_and_tag(&gcm, MBEDTLS_GCM_ENCRYPT, n + 1 + pad, nonce, 12, NULL, 0,
                                     rec, out + 86, 16, out + 86 + n + 1 + pad) != 0) why = "encryption failed";
  }
  mbedtls_gcm_free(&gcm); mbedtls_mpi_free(&z); mbedtls_mpi_free(&d);
  mbedtls_ecp_point_free(&P); mbedtls_ecp_point_free(&Q); mbedtls_ecp_group_free(&grp);
  mbedtls_platform_zeroize(secret, sizeof(secret));
  mbedtls_platform_zeroize(ikm, sizeof(ikm));
  mbedtls_platform_zeroize(cek, sizeof(cek));
  mbedtls_platform_zeroize(nonce, sizeof(nonce));
  mbedtls_platform_zeroize(rec, sizeof(rec));
  if (why) { snprintf(err, errn, "%s", why); return -1; }
  return (int)total;
}
#endif

/* webpush_c.seal(ua_public (65 bytes), auth (16 bytes), message [, size]) ->
 * body | nil, why. `size` pads a shorter message to that many bytes, so the
 * length seen on the way says nothing about what is in it. */
static int l_seal(lua_State *L) {
  size_t kn = 0, an = 0, n = 0;
  const char *key = luaL_checklstring(L, 1, &kn);
  const char *auth = luaL_checklstring(L, 2, &an);
  const char *msg = luaL_checklstring(L, 3, &n);
  lua_Integer size = luaL_optinteger(L, 4, 0);
#if defined(WEBPUSH_CRYPTO)
  unsigned char out[4096];
  char err[96] = "";
  int len = -1;
  if (kn != 65 || an != 16) snprintf(err, sizeof(err), "the browser's keys have the wrong length");
  else if (size > BOG_WEBPUSH_MAX_PLAIN) snprintf(err, sizeof(err), "the message is too long for a push");
  else len = bog_webpush_seal((const unsigned char *)key, (const unsigned char *)auth, msg, n,
                              size > (lua_Integer)n ? (size_t)size - n : 0, NULL, NULL,
                              out, sizeof(out), err, sizeof(err));
  if (len < 0) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  lua_pushlstring(L, (const char *)out, (size_t)len);
  return 1;
#else
  (void)key; (void)auth; (void)msg; (void)size;
  lua_pushnil(L);
  lua_pushliteral(L, "this build has no Web Push encryption");
  return 2;
#endif
}

static const luaL_Reg WEBPUSH[] = { {"seal", l_seal}, {NULL, NULL} };

int luaopen_boggart_webpush(lua_State *L) {
  luaL_newlib(L, WEBPUSH);
#if defined(WEBPUSH_CRYPTO)
  lua_pushboolean(L, 1);
#else
  lua_pushboolean(L, 0);
#endif
  lua_setfield(L, -2, "available");
  return 1;
}
