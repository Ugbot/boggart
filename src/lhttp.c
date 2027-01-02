/* lhttp.c -- minimal libcurl binding for boggart.
 *
 * Exposes one function to Lua:
 *
 *   http.request{
 *     url      = "https://...",         -- required
 *     method   = "POST",                 -- default "GET"
 *     headers  = { "content-type: ...", ... }, -- array of header lines
 *     auth     = true,                        -- attach the C-side credential
 *     body     = "…",                    -- request body (optional)
 *     on_chunk = function(s) ... end,    -- optional: called per received chunk (SSE)
 *     timeout  = 600,                     -- seconds, optional
 *     secret_body = true,                 -- ${NAME} in body = a sealed secret
 *     seal     = { access_token = "NAME" }, -- store answer fields as secrets
 *     want_header = "WWW-Authenticate",   -- return that header's value too
 *   }  ->  status:int, body:string[, header]  (on success)
 *      ->  nil, errmsg:string                 (on transport failure)
 *
 * The full response body is always accumulated and returned; on_chunk lets the
 * caller stream Server-Sent Events as they arrive. The C side knows nothing
 * about the Anthropic API -- request shaping and SSE parsing live in Lua.
 *
 * secret_body and seal exist for OAuth token endpoints (lua/mcpoauth.lua): a
 * refresh token has to be SENT, and the tokens a grant answers with have to be
 * KEPT, and neither should pass through the Lua state, where a debug print,
 * a log line or an error message could carry it off. secret_body replaces
 * each ${NAME} in the body with that sealed secret (src/lauth.c), form-encoded;
 * a name the store does not hold fails the request unsent. seal maps fields of
 * a 2xx JSON object answer to secret names: each string field is stored there
 * and comes back to Lua as "[sealed]". A 2xx answer that is not a JSON object
 * is refused rather than handed over, since it may hold the tokens in a shape
 * this cannot redact. http.begin takes both as well: there a sealed answer is
 * sealed in C when the transfer completes, and take() gives nothing before.
 */
#include <curl/curl.h>
#include <string.h>
#include <stdlib.h>
#ifndef _WIN32
#include <sys/socket.h>
#include <netinet/in.h>
#else
#include <ws2tcpip.h>
#endif

#include "uv.h"

/* Credentials live in lauth.c and are attached here, so the key never enters
 * the Lua state: a request asks for auth with `auth = true` and the header is
 * built in C from the C-side store. */
const char *boggart_auth_header(void);
/* The credential for the endpoint THIS request is going to (src/lauth.c). Lua
 * names a url/wire; the key itself never crosses the boundary. */
const char *boggart_auth_header_for(const char *url, const char *wire,
                                    const char *slot, const char *style);
/* A credential chosen for this one request by a credential provider: the key
 * itself (auth_key) or the name of a sealed secret (auth_secret), which with
 * auth_account is that of key_slot's account (lua/provideraccounts.lua). */
const char *boggart_auth_header_with(const char *key, const char *secret, const char *account,
                                     const char *url, const char *slot,
                                     const char *wire, const char *style);

#include "lua.h"
#include "lauxlib.h"
#include "bogassert.h"
#include "cJSON.h"
#include "lauth.h"   /* BOGGART_SECRET_MAX */
#include "lhttp.h"

int boggart_auth_value(const char *key, const char *secret, const char *url,
                       const char *slot, char *out, size_t n);
int boggart_auth_put_secret(const char *name, const char *v, size_t vlen,
                            char *err, size_t errn);

/* Free a buffer that may hold a credential: zero it first, so the value does
 * not linger in freed heap for a later allocation (or a core file) to show. */
static void wipe_free(char *p, size_t n) {
  if (!p) return;
  volatile char *v = p;
  while (n--) *v++ = 0;
  free(p);
}

/* body with each ${NAME} replaced by the sealed secret NAME, percent-encoded
 * for an application/x-www-form-urlencoded body (RFC 3986 unreserved bytes
 * pass). A ${...} that is not a stored secret's name fails: sending the
 * literal reference to a token endpoint would only earn an invalid_grant, and
 * the name in the error is what the caller needs. -> malloc'd string (*outlen
 * set) or NULL with err filled. */
static char *expand_body_secrets(const char *s, size_t n, size_t *outlen,
                                 char *err, size_t errn) {
  size_t cap = n + 1, len = 0;
  char *out = malloc(cap);
  if (!out) { snprintf(err, errn, "out of memory"); return NULL; }
  static const char hex[] = "0123456789ABCDEF";
  size_t i = 0;
  while (i < n) {
    if (s[i] == '$' && i + 1 < n && s[i + 1] == '{') {
      const char *end = memchr(s + i + 2, '}', n - i - 2);
      size_t nl = end ? (size_t)(end - (s + i + 2)) : 0;
      char name[64], val[BOGGART_SECRET_MAX];
      if (!end || nl == 0 || nl >= sizeof(name)) {
        snprintf(err, errn, "a malformed ${...} in the body");
        wipe_free(out, cap); return NULL;
      }
      memcpy(name, s + i + 2, nl); name[nl] = 0;
      if (!boggart_auth_secret(name, val, sizeof(val))) {
        snprintf(err, errn, "the secret %s is not in the store", name);
        wipe_free(out, cap); return NULL;
      }
      size_t vl = strlen(val);
      if (len + vl * 3 + 1 > cap) {
        size_t ncap = (len + vl * 3 + 1) * 2 + (n - i);
        char *g = malloc(ncap);
        if (!g) { memset(val, 0, sizeof(val)); wipe_free(out, cap); snprintf(err, errn, "out of memory"); return NULL; }
        memcpy(g, out, len);
        wipe_free(out, cap);
        out = g; cap = ncap;
      }
      for (size_t k = 0; k < vl; k++) {
        unsigned char c = (unsigned char)val[k];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
            || c == '-' || c == '.' || c == '_' || c == '~') {
          out[len++] = (char)c;
        } else {
          out[len++] = '%'; out[len++] = hex[c >> 4]; out[len++] = hex[c & 15];
        }
      }
      memset(val, 0, sizeof(val));
      i += nl + 3;
      continue;
    }
    if (len + 2 > cap) {
      size_t ncap = cap * 2;
      char *g = malloc(ncap);
      if (!g) { wipe_free(out, cap); snprintf(err, errn, "out of memory"); return NULL; }
      memcpy(g, out, len);
      wipe_free(out, cap);
      out = g; cap = ncap;
    }
    out[len++] = s[i++];
  }
  out[len] = 0;
  *outlen = len;
  return out;
}

/* Seal the fields of a 2xx JSON answer: each named string field is stored as
 * that sealed secret, zeroed in the parsed copy and replaced by "[sealed]".
 * -> malloc'd redacted JSON, or NULL with err filled. Shared by the blocking
 * and the async path, so a token refresh made under the scheduler keeps the
 * same guarantee as one made from the CLI. */
enum { SEAL_MAX = 8, SEAL_NAME = 64 };
static char *seal_answer(const char *body, size_t len, int nseal,
                         char field[][SEAL_NAME], char name[][SEAL_NAME],
                         char *err, size_t errn) {
  cJSON *j = body ? cJSON_ParseWithLength(body, len) : NULL;
  if (!cJSON_IsObject(j)) {
    cJSON_Delete(j);
    snprintf(err, errn, "the answer to seal is not a JSON object");
    return NULL;
  }
  char serr[600];
  serr[0] = 0;
  for (int k = 0; k < nseal && !serr[0]; k++) {
    cJSON *it = cJSON_GetObjectItemCaseSensitive(j, field[k]);
    if (!cJSON_IsString(it) || !it->valuestring) continue;
    const char *v = it->valuestring;
    if (boggart_auth_put_secret(name[k], v, strlen(v), serr, sizeof(serr)) != 0) break;
    size_t vl = strlen(v);
    volatile char *w = it->valuestring;
    while (vl--) *w++ = 0;
    cJSON_SetValuestring(it, "[sealed]");
  }
  if (serr[0]) {
    cJSON_Delete(j);
    snprintf(err, errn, "cannot seal the answer: %s", serr);
    return NULL;
  }
  char *out = cJSON_PrintUnformatted(j);
  cJSON_Delete(j);
  if (!out) snprintf(err, errn, "out of memory");
  return out;
}

/* Read a request's `seal` table (field -> secret name) into C arrays.
 * -> count, or -1 with err filled. Leaves the stack as it found it. */
static int read_seal(lua_State *L, char field[][SEAL_NAME], char name[][SEAL_NAME],
                     char *err, size_t errn) {
  int n = 0;
  lua_getfield(L, 1, "seal");
  if (lua_istable(L, -1)) {
    lua_pushnil(L);
    while (lua_next(L, -2)) {
      const char *f = lua_type(L, -2) == LUA_TSTRING ? lua_tostring(L, -2) : NULL;
      const char *nm = lua_type(L, -1) == LUA_TSTRING ? lua_tostring(L, -1) : NULL;
      if (!f || !nm || strlen(f) >= SEAL_NAME || strlen(nm) >= SEAL_NAME || n == SEAL_MAX) {
        lua_pop(L, 3);
        snprintf(err, errn, "seal maps at most 8 field names to secret names");
        return -1;
      }
      snprintf(field[n], SEAL_NAME, "%s", f);
      snprintf(name[n], SEAL_NAME, "%s", nm);
      n++;
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 1);
  return n;
}

/* The credential header for the request table at index 1, or NULL.
 *
 * auth_key / auth_secret win over `auth = true`: a credential provider
 * (lua/credentials.lua) has picked the credential for this request, and
 * falling back to <PROVIDER>_API_KEY or the stored key when it names one that
 * cannot be used would send a credential the provider deliberately did not
 * choose. So a provider's unusable credential means no header at all. */
static const char *request_auth_header(lua_State *L) {
  const char *ah = NULL;
  int top = lua_gettop(L);
  /* auth_query puts the credential in the URL instead (url_with_query_auth);
   * sending it as a header as well would hand it to the server twice. */
  lua_getfield(L, 1, "auth_query");
  int in_query = !lua_isnil(L, -1);
  lua_pop(L, 1);
  if (in_query) return NULL;
  lua_getfield(L, 1, "auth_key");
  const char *akey = lua_tostring(L, -1);
  lua_getfield(L, 1, "auth_secret");
  const char *asecret = lua_tostring(L, -1);
  lua_getfield(L, 1, "wire");
  const char *awire = lua_tostring(L, -1);
  lua_getfield(L, 1, "auth_style");
  const char *astyle = lua_tostring(L, -1);
  if (akey || asecret) {
    lua_getfield(L, 1, "auth_account");
    const char *account = lua_tostring(L, -1);
    lua_getfield(L, 1, "url");
    const char *aurl = lua_tostring(L, -1);
    lua_getfield(L, 1, "key_slot");
    ah = boggart_auth_header_with(akey, asecret, account, aurl, lua_tostring(L, -1), awire, astyle);
  } else {
    lua_getfield(L, 1, "auth");
    if (lua_toboolean(L, -1)) {
      lua_getfield(L, 1, "url");
      const char *aurl = lua_tostring(L, -1);
      lua_getfield(L, 1, "key_slot");
      const char *aslot = lua_tostring(L, -1);
      ah = boggart_auth_header_for(aurl, awire, aslot, astyle);
    }
  }
  /* The header is a thread-local buffer in lauth.c, not a Lua string, so
   * popping the fields does not invalidate it. */
  lua_settop(L, top);
  return ah;
}

/* auth_query = "NAME": the request's credential (auth_key, auth_secret, or
 * auth + key_slot, chosen as for a header) appended to the URL as
 * NAME=<percent-encoded value>, for the APIs that take a key only in the
 * query string. Built here so the value never enters the Lua state; the
 * returned malloc'd URL holds it and is wiped by the caller (*outlen is its
 * size). -> NULL with err filled when the name is not a plain query token or
 * there is no usable credential: sending the request without one would only
 * earn a 401 that says less than this. */
static char *url_with_query_auth(lua_State *L, const char *url, const char *name,
                                 size_t *outlen, char *err, size_t errn) {
  size_t nl = strlen(name);
  if (nl == 0 || nl > 64) { snprintf(err, errn, "auth_query: a bad parameter name"); return NULL; }
  for (size_t i = 0; i < nl; i++) {
    char c = name[i];
    if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
          || c == '-' || c == '_' || c == '.')) {
      snprintf(err, errn, "auth_query: a bad parameter name");
      return NULL;
    }
  }
  int top = lua_gettop(L);
  lua_getfield(L, 1, "auth_key");
  const char *akey = lua_tostring(L, -1);
  lua_getfield(L, 1, "auth_secret");
  const char *asecret = lua_tostring(L, -1);
  lua_getfield(L, 1, "auth");
  int use_slot = lua_toboolean(L, -1);
  lua_getfield(L, 1, "key_slot");
  const char *aslot = use_slot ? lua_tostring(L, -1) : NULL;
  char val[BOGGART_SECRET_MAX];
  int ok = boggart_auth_value(akey, asecret, url, aslot, val, sizeof(val));
  lua_settop(L, top);
  if (!ok) {
    snprintf(err, errn, "auth_query: no credential is available for this request");
    return NULL;
  }
  static const char hex[] = "0123456789ABCDEF";
  size_t ul = strlen(url), vl = strlen(val);
  size_t cap = ul + 1 + nl + 1 + vl * 3 + 1;
  char *out = malloc(cap);
  if (!out) { memset(val, 0, sizeof(val)); snprintf(err, errn, "out of memory"); return NULL; }
  size_t o = 0;
  memcpy(out, url, ul); o = ul;
  /* before any #fragment is not a case worth handling: request URLs have none */
  out[o++] = strchr(url, '?') ? '&' : '?';
  memcpy(out + o, name, nl); o += nl;
  out[o++] = '=';
  for (size_t k = 0; k < vl; k++) {
    unsigned char c = (unsigned char)val[k];
    if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
        || c == '-' || c == '.' || c == '_' || c == '~') {
      out[o++] = (char)c;
    } else {
      out[o++] = '%'; out[o++] = hex[c >> 4]; out[o++] = hex[c & 15];
    }
  }
  out[o] = 0;
  memset(val, 0, sizeof(val));
  *outlen = cap;
  return out;
}

/* luv gives each interpreter state its own uv loop; async HTTP lives on it. */
extern uv_loop_t *luv_loop(lua_State *L);

/* The response body is accumulated in an OWNED C buffer, not a luaL_Buffer
 * (BOG-7). write_cb runs the on_chunk Lua callback between appends, and a
 * luaL_Buffer that has grown keeps its storage in a box on the Lua stack --
 * any imbalance in that callback path and the next append writes through a
 * box that is no longer on top: the exact shape of the 2026-09-28 station
 * segfault. Owned memory has no such coupling; it becomes a Lua string once,
 * at the end. */
typedef struct {
  lua_State *L;
  int on_chunk_ref;   /* LUA_NOREF if absent */
  char *body;         /* accumulates the full response */
  size_t len, cap;
  int oom;            /* growth failed: the transfer is aborted */
  int cb_error;       /* set if the callback raised */
} http_ctx;

static int body_append(http_ctx *ctx, const char *p, size_t n) {
  if (ctx->len + n > ctx->cap) {
    size_t cap = ctx->cap ? ctx->cap : 16384;
    while (cap < ctx->len + n) cap *= 2;
    char *nb = (char *)realloc(ctx->body, cap);
    if (!nb) { ctx->oom = 1; return 0; }
    ctx->body = nb; ctx->cap = cap;
  }
  memcpy(ctx->body + ctx->len, p, n);
  ctx->len += n;
  return 1;
}

static size_t write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
  http_ctx *ctx = (http_ctx *)userdata;
  size_t n = size * nmemb;

  if (!body_append(ctx, ptr, n)) return 0;   /* short count: curl aborts the transfer */

  if (ctx->on_chunk_ref != LUA_NOREF && !ctx->cb_error) {
    lua_State *L = ctx->L;
    BOG_STACK_GUARD(L);   /* the callback must leave the stack as it found it */
    lua_rawgeti(L, LUA_REGISTRYINDEX, ctx->on_chunk_ref);
    lua_pushlstring(L, ptr, n);
    if (lua_pcall(L, 1, 0, 0) != LUA_OK) {
      /* Swallow the error string; flag it so we abort the transfer.
       * Returning a short count makes libcurl stop with CURLE_WRITE_ERROR. */
      ctx->cb_error = 1;
      lua_pop(L, 1);
      BOG_STACK_EXPECT(L, 0);
      return 0;
    }
    BOG_STACK_EXPECT(L, 0);
  }
  return n;
}

static int l_http_request(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);

  /* Read EVERY request field (and build the header slist) BEFORE curl_easy_init
   * so that no Lua-API call that could raise (metamethods, OOM) happens while we
   * own C resources that would leak. url/method/body are left on the Lua stack
   * for the whole call so their C string pointers stay pinned against GC --
   * CURLOPT_URL/POSTFIELDS do not copy. */
  lua_getfield(L, 1, "url");
  const char *url = luaL_checkstring(L, -1);   /* pinned at this stack slot */

  lua_getfield(L, 1, "method");
  if (!lua_isstring(L, -1)) { lua_pop(L, 1); lua_pushliteral(L, "GET"); }
  const char *method = lua_tostring(L, -1);    /* pinned */

  lua_getfield(L, 1, "body");
  size_t body_len = 0;
  const char *body = lua_isstring(L, -1) ? lua_tolstring(L, -1, &body_len) : NULL; /* pinned */

  lua_getfield(L, 1, "timeout");
  long timeout = (long)luaL_optinteger(L, -1, 600);
  lua_pop(L, 1); /* timeout is a scalar; safe to drop */

  /* seal is read into a C array now, before any C resource is owned. */
  char seal_field[SEAL_MAX][SEAL_NAME], seal_name[SEAL_MAX][SEAL_NAME];
  char rerr[96];
  int nseal = read_seal(L, seal_field, seal_name, rerr, sizeof(rerr));
  if (nseal < 0) { lua_pushnil(L); lua_pushfstring(L, "http.request: %s", rerr); return 2; }

  /* want_header = "Name": the value of that response header comes back as a
   * third result (the last one, if it repeats). Lets OAuth discovery read a
   * 401's WWW-Authenticate without a header callback. */
  char want_header[64];
  want_header[0] = 0;
  lua_getfield(L, 1, "want_header");
  if (lua_type(L, -1) == LUA_TSTRING) snprintf(want_header, sizeof(want_header), "%s", lua_tostring(L, -1));
  lua_pop(L, 1);

  /* secret_body: the body curl sends is an owned, expanded copy; the Lua body
   * string (which holds only ${NAME} references) stays pinned and unused. */
  char *xbody = NULL;
  size_t xbody_len = 0;
  lua_getfield(L, 1, "secret_body");
  int secret_body = lua_toboolean(L, -1);
  lua_pop(L, 1);
  if (secret_body && body) {
    char xerr[128];
    xbody = expand_body_secrets(body, body_len, &xbody_len, xerr, sizeof(xerr));
    if (!xbody) { lua_pushnil(L); lua_pushstring(L, xerr); return 2; }
  }

  /* auth_query: the URL curl is given is an owned copy carrying the
   * credential; the Lua url string stays pinned and unused. */
  char *qurl = NULL;
  size_t qurl_len = 0;
  lua_getfield(L, 1, "auth_query");
  if (lua_isstring(L, -1)) {
    char qerr[128];
    qurl = url_with_query_auth(L, url, lua_tostring(L, -1), &qurl_len, qerr, sizeof(qerr));
    if (!qurl) {
      lua_pop(L, 1);
      wipe_free(xbody, xbody_len);
      lua_pushnil(L); lua_pushstring(L, qerr); return 2;
    }
    url = qurl;
  }
  lua_pop(L, 1);

  struct curl_slist *hdrs = NULL;
  lua_getfield(L, 1, "headers");
  if (lua_istable(L, -1)) {
    lua_Integer n = luaL_len(L, -1);
    for (lua_Integer i = 1; i <= n; i++) {
      lua_geti(L, -1, i);
      const char *h = lua_tostring(L, -1);
      if (h) hdrs = curl_slist_append(hdrs, h);
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 1); /* headers table */

  /* auth = true: attach the credential in C. Lua never holds the value.
   * The credential is chosen for the URL this request is actually going to,
   * so a fleet running two models on two endpoints sends each its own key. */
  {
    const char *ah = request_auth_header(L);
    if (ah) hdrs = curl_slist_append(hdrs, ah);
  }

  http_ctx ctx;
  ctx.L = L;
  ctx.on_chunk_ref = LUA_NOREF;
  ctx.cb_error = 0;
  ctx.body = NULL; ctx.len = ctx.cap = 0; ctx.oom = 0;

  lua_getfield(L, 1, "on_chunk");
  if (lua_isfunction(L, -1)) {
    ctx.on_chunk_ref = luaL_ref(L, LUA_REGISTRYINDEX);
  } else {
    lua_pop(L, 1);
  }

  CURL *curl = curl_easy_init();
  if (!curl) {
    wipe_free(xbody, xbody_len);
    wipe_free(qurl, qurl_len);
    if (hdrs) curl_slist_free_all(hdrs);
    if (ctx.on_chunk_ref != LUA_NOREF)
      luaL_unref(L, LUA_REGISTRYINDEX, ctx.on_chunk_ref);
    lua_pushnil(L);
    lua_pushstring(L, "curl_easy_init failed");
    return 2;
  }

  curl_easy_setopt(curl, CURLOPT_URL, url);
  curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method);
  if (hdrs) curl_easy_setopt(curl, CURLOPT_HTTPHEADER, hdrs);
  if (xbody) {
    curl_easy_setopt(curl, CURLOPT_POSTFIELDS, xbody);
    curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, (long)xbody_len);
  } else if (body) {
    curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body);
    curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, (long)body_len);
  }
  curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, write_cb);
  curl_easy_setopt(curl, CURLOPT_WRITEDATA, &ctx);
  curl_easy_setopt(curl, CURLOPT_TIMEOUT, timeout);
  curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
  curl_easy_setopt(curl, CURLOPT_ACCEPT_ENCODING, ""); /* allow gzip */

  CURLcode rc = curl_easy_perform(curl);

  long status = 0;
  curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);

  char *hval = NULL;
  if (want_header[0] && rc == CURLE_OK) {
    struct curl_header *h = NULL;
    if (curl_easy_header(curl, want_header, 0, CURLH_HEADER, -1, &h) == CURLHE_OK && h && h->value) {
      size_t amount = h->amount;
      if (amount > 1) curl_easy_header(curl, want_header, amount - 1, CURLH_HEADER, -1, &h);
      hval = strdup(h->value);
    }
  }

  if (hdrs) curl_slist_free_all(hdrs);
  if (ctx.on_chunk_ref != LUA_NOREF)
    luaL_unref(L, LUA_REGISTRYINDEX, ctx.on_chunk_ref);
  curl_easy_cleanup(curl);
  wipe_free(xbody, xbody_len);
  wipe_free(qurl, qurl_len);

  if (ctx.cb_error) {
    /* the callback raised; surface it as a normal Lua error */
    free(hval);
    free(ctx.body);
    return luaL_error(L, "http.request: on_chunk callback error");
  }

  if (ctx.oom) {
    free(hval);
    free(ctx.body);
    lua_pushnil(L);
    lua_pushstring(L, "http.request: out of memory buffering the response");
    return 2;
  }

  if (rc != CURLE_OK) {
    free(ctx.body);
    lua_pushnil(L);
    lua_pushstring(L, curl_easy_strerror(rc));
    return 2;
  }

  if (nseal > 0 && status >= 200 && status < 300) {
    char serr[700];
    char *out = seal_answer(ctx.body, ctx.len, nseal, seal_field, seal_name, serr, sizeof(serr));
    wipe_free(ctx.body, ctx.cap);
    ctx.body = NULL;
    if (!out) {
      free(hval);
      lua_pushnil(L);
      lua_pushfstring(L, "http.request: %s", serr);
      return 2;
    }
    lua_pushinteger(L, status);
    lua_pushstring(L, out);
    free(out);
    if (hval) { lua_pushstring(L, hval); free(hval); return 3; }
    return 2;
  }

  lua_pushinteger(L, status);
  lua_pushlstring(L, ctx.body ? ctx.body : "", ctx.len);
  if (nseal > 0) wipe_free(ctx.body, ctx.cap); else free(ctx.body);
  if (hval) { lua_pushstring(L, hval); free(hval); return 3; }
  return 2;
}

/* ------------------------------------------------------------------------
 * Async API (curl_multi) -- lets the swarm scheduler keep many streaming
 * requests in flight at once and interleave them cooperatively.
 *
 *   req = http.begin{url,method,headers,body,timeout}
 *   http.pump(timeout_ms)   -> running_handles     (advance all transfers once)
 *   req:take()              -> new bytes since last take ("" if none)
 *   req:status()            -> "running" | "done", status_code | "error", msg
 *   req:info()              -> { content_type, redirect_url, primary_ip,
 *                                content_length, truncated, bytes, retry_after } (before close)
 *                              retry_after: seconds the server's Retry-After
 *                              header asked for (delta or HTTP-date), absent
 *                              when it sent none. Rate-limited callers wait at
 *                              least that long instead of guessing.
 *   req:close()             (idempotent; also runs on __gc)
 *
 * Two options exist for fetching URLs a model chose (lua/web.lua):
 *   max_bytes = N      stop after N body bytes; the request still ends "done"
 *                      with info().truncated = true, not as a write error.
 *   public_only = true refuse to connect to a loopback, private, link-local or
 *                      otherwise non-public address, http/https only, no proxy.
 *   proxy = "..."      "" ignores the proxy environment variables; a URL is
 *                      used as the proxy. Absent: curl's default (the env).
 * And one for fetching a known file (lua/voice_download.lua):
 *   follow = true      follow up to 5 redirects in curl. Off by default, because
 *                      lua/web.lua must vet each hop's address itself.
 *
 * Unlike the blocking path, the write callback touches no Lua state (the
 * scheduler, not curl, drives Lua), and the body is copied into curl
 * (COPYPOSTFIELDS) so nothing needs pinning across scheduler iterations.
 * ---------------------------------------------------------------------- */
#define API_TYPE_REQ "boggart.httpreq"

/* Async HTTP is on the uv loop, not a second reactor. Each interpreter's loop
 * owns a curl_multi; curl's socket/timer callbacks register uv_poll / uv_timer
 * handles, so running the loop (uv_run) advances transfers and delivers
 * completions. http.pump is now a BOUNDED uv_run -- the same call that drives
 * subprocesses and MCP -- so one loop-run waits on every kind of IO at once and
 * a frame owner can wait bounded on all of it. There is no curl_multi_wait. */
typedef struct hctx hctx;

typedef struct {
  boggart_xfer x;     /* first, and x.done NULL: see check_completions */
  CURL *easy;
  struct curl_slist *hdrs;
  char *buf;          /* received bytes not yet taken by Lua */
  size_t len, cap;
  int added;          /* currently in a multi */
  int completed;      /* transfer finished */
  int oom;            /* buffer realloc failed */
  size_t total;       /* body bytes received over the whole transfer */
  size_t max_bytes;   /* 0 = no cap */
  int truncated;      /* the cap was hit and the transfer stopped there */
  int refused;        /* public_only refused the address curl tried */
  CURLcode result;
  long status;
  hctx *ctx;          /* the loop-owned multi this handle belongs to */
  /* seal / secret_body, as on the blocking path. A sealed request's body is
   * held back from take() until the transfer is done and sealed, since a
   * partial read could hand Lua part of a token. */
  int nseal;
  char seal_field[SEAL_MAX][SEAL_NAME], seal_name[SEAL_MAX][SEAL_NAME];
  char *seal_err;     /* sealing failed: status() reports it */
  char *xbody;        /* the expanded secret body; curl reads it in place */
  size_t xbody_len;
} httpreq;

static void seal_finished(httpreq *r);

typedef struct sockctx sockctx;

struct hctx {
  CURLM *multi;
  uv_loop_t *loop;
  uv_timer_t timer;       /* curl's requested timeout */
  uv_timer_t pump_timer;  /* bounds a pump()'s uv_run */
  int running;            /* running_handles, for pump()'s return */
  sockctx *socks;         /* live socket polls, so shutdown can close them all */
  int down;               /* shut down: its handles are closing, start nothing */
};

struct sockctx {
  uv_poll_t poll;
  curl_socket_t sockfd;
  hctx *ctx;
  sockctx *next, *prev;   /* intrusive list off hctx.socks */
};

/* Drain finished transfers into their httpreq, so status()/take() observe the
 * completion the frame it happens. Called after every socket/timer action. */
static void check_completions(hctx *ctx) {
  CURLMsg *m;
  int q;
  while ((m = curl_multi_info_read(ctx->multi, &q))) {
    if (m->msg != CURLMSG_DONE) continue;
    boggart_xfer *x = NULL;
    curl_easy_getinfo(m->easy_handle, CURLINFO_PRIVATE, (char **)&x);
    if (x && x->done) { /* another module's transfer (lhttp.h) */
      CURLcode rc = m->data.result; /* m goes with the handle */
      curl_multi_remove_handle(ctx->multi, m->easy_handle);
      x->done(x, rc);
      continue;
    }
    httpreq *r = (httpreq *)x;
    if (r) {
      r->completed = 1;
      r->result = m->data.result;
      curl_easy_getinfo(m->easy_handle, CURLINFO_RESPONSE_CODE, &r->status);
      if (r->added) { curl_multi_remove_handle(ctx->multi, m->easy_handle); r->added = 0; }
      if (r->nseal > 0) seal_finished(r);
    }
  }
}

/* A curl socket became readable/writable: hand the event to curl. */
static void on_uv_poll(uv_poll_t *p, int status, int events) {
  sockctx *sc = (sockctx *)p->data;
  int flags = 0;
  if (events & UV_READABLE) flags |= CURL_CSELECT_IN;
  if (events & UV_WRITABLE) flags |= CURL_CSELECT_OUT;
  if (status < 0) flags |= CURL_CSELECT_ERR;
  curl_multi_socket_action(sc->ctx->multi, sc->sockfd, flags, &sc->ctx->running);
  check_completions(sc->ctx);
}

static void on_poll_close(uv_handle_t *h) { free(h->data); }

/* curl tells us which sockets to watch; we mirror each as a uv_poll handle. */
static int socket_cb(CURL *easy, curl_socket_t s, int what, void *userp, void *socketp) {
  (void) easy;
  hctx *ctx = (hctx *)userp;
  sockctx *sc = (sockctx *)socketp;
  if (what == CURL_POLL_REMOVE) {
    if (sc) {
      /* unlink from hctx.socks so shutdown does not touch a freed handle */
      if (sc->prev) sc->prev->next = sc->next; else ctx->socks = sc->next;
      if (sc->next) sc->next->prev = sc->prev;
      uv_poll_stop(&sc->poll);
      curl_multi_assign(ctx->multi, s, NULL);
      uv_close((uv_handle_t *)&sc->poll, on_poll_close); /* frees sc */
    }
    return 0;
  }
  if (ctx->down) return 0;
  if (!sc) {
    sc = (sockctx *)calloc(1, sizeof(*sc));
    if (!sc) return -1;
    sc->ctx = ctx;
    sc->sockfd = s;
    uv_poll_init_socket(ctx->loop, &sc->poll, s);
    sc->poll.data = sc;
    curl_multi_assign(ctx->multi, s, sc);
    sc->prev = NULL;                       /* link into the live-poll list */
    sc->next = ctx->socks;
    if (ctx->socks) ctx->socks->prev = sc;
    ctx->socks = sc;
  }
  int events = 0;
  if (what == CURL_POLL_IN) events = UV_READABLE;
  else if (what == CURL_POLL_OUT) events = UV_WRITABLE;
  else if (what == CURL_POLL_INOUT) events = UV_READABLE | UV_WRITABLE;
  uv_poll_start(&sc->poll, events, on_uv_poll);
  return 0;
}

/* curl's timeout fired: let it drive whatever is due. */
static void on_curl_timeout(uv_timer_t *t) {
  hctx *ctx = (hctx *)t->data;
  curl_multi_socket_action(ctx->multi, CURL_SOCKET_TIMEOUT, 0, &ctx->running);
  check_completions(ctx);
}

static int timer_cb(CURLM *multi, long ms, void *userp) {
  (void) multi;
  hctx *ctx = (hctx *)userp;
  if (ctx->down) return 0;
  if (ms < 0) uv_timer_stop(&ctx->timer);
  else uv_timer_start(&ctx->timer, on_curl_timeout, (uint64_t)ms, 0);
  return 0;
}

static void pump_stop_cb(uv_timer_t *t) { uv_stop((uv_loop_t *)t->data); }

/* One hctx per interpreter/loop, kept in that state's registry. Created lazily,
 * lives for the state -- as the old global multi did for the process. */
static char g_hctx_key;

static hctx *get_ctx(lua_State *L, int create) {
  lua_rawgetp(L, LUA_REGISTRYINDEX, &g_hctx_key);
  hctx *ctx = (hctx *)lua_touserdata(L, -1);
  lua_pop(L, 1);
  if (ctx || !create) return ctx;
  ctx = (hctx *)calloc(1, sizeof(*ctx));
  if (!ctx) { luaL_error(L, "http: out of memory"); return NULL; }
  ctx->loop = luv_loop(L);
  ctx->multi = curl_multi_init();
  if (!ctx->multi) { free(ctx); luaL_error(L, "curl_multi_init failed"); return NULL; }
  uv_timer_init(ctx->loop, &ctx->timer);
  ctx->timer.data = ctx;
  uv_timer_init(ctx->loop, &ctx->pump_timer);
  ctx->pump_timer.data = ctx->loop;
  curl_multi_setopt(ctx->multi, CURLMOPT_SOCKETFUNCTION, socket_cb);
  curl_multi_setopt(ctx->multi, CURLMOPT_SOCKETDATA, ctx);
  curl_multi_setopt(ctx->multi, CURLMOPT_TIMERFUNCTION, timer_cb);
  curl_multi_setopt(ctx->multi, CURLMOPT_TIMERDATA, ctx);
  lua_pushlightuserdata(L, ctx);
  lua_rawsetp(L, LUA_REGISTRYINDEX, &g_hctx_key);
  return ctx;
}

/* ---- transfers of other modules (lhttp.h) ---- */
void *boggart_http_ctx(lua_State *L) { return get_ctx(L, 1); }

int boggart_http_start(void *vctx, CURL *easy, boggart_xfer *x) {
  hctx *ctx = (hctx *)vctx;
  if (!ctx || ctx->down) return -1;
  curl_easy_setopt(easy, CURLOPT_PRIVATE, x);
  return curl_multi_add_handle(ctx->multi, easy) == CURLM_OK ? 0 : -1;
}

void boggart_http_stop(void *vctx, CURL *easy) {
  hctx *ctx = (hctx *)vctx;
  if (ctx && ctx->multi && easy) curl_multi_remove_handle(ctx->multi, easy);
}

/* Neutralise the raw curl-on-libuv handles this module leaves on luv's shared
 * loop, to be called from C right before lua_close(). lua_close() runs luv's
 * loop_gc, which uv_walks the loop and uv_closes every open handle through
 * luv_close_cb -- and that cb casts handle->data to a luv_handle_t*. Our two
 * ctx timers carry non-luv data (the ctx and the loop pointer, set in get_ctx),
 * so that cast is a type confusion and lua_rawgeti() on the garbage ref faults:
 * a use-after-free at process exit (SIGSEGV / exit 139). We can't hand luv our
 * timers to free (they're embedded in the calloc'd ctx, not luv_handle_t), but
 * luv_close_cb early-returns on a NULL data -- so we stop the timers and NULL
 * their data, and loop_gc then closes them as harmless no-ops. We deliberately
 * do NOT free the ctx: loop_gc still touches &ctx->timer while closing, and a
 * request or another module's transfer may outlive this call and points at it.
 *
 * The multi itself is freed. It holds the connections kept alive for the next
 * request, the TLS sessions and the name resolver's threads, and a worker is
 * one agent of many in a process that runs for weeks: left behind, each agent
 * that had finished kept its socket to the model open. Idempotent, and a no-op
 * when no HTTP was ever done. */
void boggart_http_shutdown(lua_State *L) {
  hctx *ctx = get_ctx(L, 0);
  if (!ctx) return;
  ctx->down = 1;
  uv_timer_stop(&ctx->timer);
  uv_timer_stop(&ctx->pump_timer);
  ctx->timer.data = NULL;
  ctx->pump_timer.data = NULL;
  /* Close every live socket poll. A completed transfer whose connection curl
   * kept alive leaves its poll OPEN and referenced -- which is what lets the
   * main scheduler sleep on the socket, but also what pins a worker's loop open
   * so its teardown uv_run() never returns. Closing them here lets the loop
   * drain. Tracked in an explicit list (not uv_walk) so we only ever touch polls
   * this module created. */
  sockctx *sc = ctx->socks;
  ctx->socks = NULL;
  while (sc) {
    sockctx *next = sc->next;
    curl_multi_assign(ctx->multi, sc->sockfd, NULL);
    uv_poll_stop(&sc->poll);
    if (!uv_is_closing((uv_handle_t *)&sc->poll))
      uv_close((uv_handle_t *)&sc->poll, on_poll_close); /* frees sc later */
    sc = next;
  }
  /* A request still in flight ends here, as an error for whoever asks: nothing
   * drives it any more. Another module's transfer only leaves the multi; its
   * done is not called, as for boggart_http_stop. */
  CURL **live = curl_multi_get_handles(ctx->multi);
  for (CURL **e = live; e && *e; e++) {
    boggart_xfer *x = NULL;
    curl_easy_getinfo(*e, CURLINFO_PRIVATE, (char **)&x);
    curl_multi_remove_handle(ctx->multi, *e);
    if (x && !x->done) {
      httpreq *r = (httpreq *)x;
      r->added = 0;
      r->completed = 1;
      r->result = CURLE_ABORTED_BY_CALLBACK;
    }
  }
  curl_free(live);
  /* a resolver thread stuck in a slow lookup is let go, not waited for: the
   * caller may be a kill */
  curl_multi_setopt(ctx->multi, CURLMOPT_QUICK_EXIT, 1L);
  curl_multi_cleanup(ctx->multi);
  ctx->multi = NULL;
  /* Flush the deferred close callbacks so the handles are gone before the
   * caller's next step (a worker's run-out uv_run, or lua_close's loop_gc).
   * Bounded: a handful of iterations clears any pending close. */
  for (int i = 0; i < 16 && uv_loop_alive(ctx->loop); i++)
    uv_run(ctx->loop, UV_RUN_NOWAIT);
  lua_pushnil(L);
  lua_rawsetp(L, LUA_REGISTRYINDEX, &g_hctx_key);
}

static size_t write_async(char *ptr, size_t size, size_t nmemb, void *ud) {
  httpreq *r = (httpreq *)ud;
  size_t full = size * nmemb, n = full;
  /* The cap keeps a model-chosen URL from filling memory. Keep what fits, then
   * a short count stops curl; status() reports that as done-and-truncated. */
  if (r->max_bytes && r->total + n > r->max_bytes) {
    n = r->max_bytes - r->total;
    r->truncated = 1;
  }
  if (r->len + n > r->cap) {
    size_t ncap = r->cap ? r->cap * 2 : 8192;
    while (ncap < r->len + n) ncap *= 2;
    char *nb = realloc(r->buf, ncap);
    if (!nb) { r->oom = 1; return 0; } /* abort the transfer */
    r->buf = nb;
    r->cap = ncap;
  }
  memcpy(r->buf + r->len, ptr, n);
  r->len += n;
  r->total += n;
  return n;   /* short of `full` once truncated: curl stops the transfer */
}

/* Is this a public unicast address? Anything a fetch of a model-chosen URL
 * could use to reach the machine itself or its LAN is not: loopback, RFC 1918,
 * CGNAT, link-local (cloud metadata lives at 169.254.169.254), unspecified,
 * multicast, reserved, and IPv6 ULA/link-local -- including those IPv4 ranges
 * when they arrive mapped or NAT64-embedded in an IPv6 address, and any
 * address of the old tunnels that embed one (6to4, Teredo). */
static int v4_public(const unsigned char *a) {
  if (a[0] == 0 || a[0] == 10 || a[0] == 127) return 0;
  if (a[0] == 100 && (a[1] & 0xC0) == 64) return 0;        /* 100.64/10 */
  if (a[0] == 169 && a[1] == 254) return 0;                 /* link-local */
  if (a[0] == 172 && (a[1] & 0xF0) == 16) return 0;         /* 172.16/12 */
  if (a[0] == 192 && a[1] == 168) return 0;
  if (a[0] == 192 && a[1] == 0 && a[2] == 0) return 0;      /* 192.0.0/24 */
  if (a[0] == 198 && (a[1] & 0xFE) == 18) return 0;         /* 198.18/15 */
  if (a[0] >= 224) return 0;                                /* multicast, 240/4 */
  return 1;
}

static int v6_public(const unsigned char *a) {
  static const unsigned char mapped[12] = {0,0,0,0,0,0,0,0,0,0,0xff,0xff};
  static const unsigned char nat64[12] = {0,0x64,0xff,0x9b,0,0,0,0,0,0,0,0};
  static const unsigned char zero[12] = {0};
  if (memcmp(a, mapped, 12) == 0 || memcmp(a, nat64, 12) == 0) return v4_public(a + 12);
  if (memcmp(a, zero, 12) == 0) return 0;      /* ::, ::1, IPv4-compatible */
  if (memcmp(a, nat64, 4) == 0) return 0;      /* 64:ff9b:1::/48, a site's own NAT64 */
  /* 6to4 and Teredo carry an IPv4 address the packet ends up at */
  if (a[0] == 0x20 && (a[1] == 0x02 || (a[1] == 0x01 && a[2] == 0 && a[3] == 0))) return 0;
  if ((a[0] & 0xFE) == 0xFC) return 0;         /* fc00::/7 unique local */
  if (a[0] == 0xFE && (a[1] & 0xC0) == 0x80) return 0;  /* fe80::/10 */
  if (a[0] == 0xFE && (a[1] & 0xC0) == 0xC0) return 0;  /* fec0::/10 site-local */
  if (a[0] == 0xFF) return 0;                  /* multicast */
  return 1;
}

static int addr_public(const struct sockaddr *sa) {
  if (sa->sa_family == AF_INET)
    return v4_public((const unsigned char *)&((const struct sockaddr_in *)sa)->sin_addr);
  if (sa->sa_family == AF_INET6)
    return v6_public((const unsigned char *)&((const struct sockaddr_in6 *)sa)->sin6_addr);
  return 0;
}

/* The check runs on the address curl is about to connect to, after its own DNS
 * lookup, so a name that resolves (or re-resolves) to 127.0.0.1 is caught where
 * a check on the URL text would let it through. */
static curl_socket_t opensocket_public(void *clientp, curlsocktype purpose,
                                       struct curl_sockaddr *address) {
  httpreq *r = (httpreq *)clientp;
  (void) purpose;
  if (!addr_public(&address->addr)) { r->refused = 1; return CURL_SOCKET_BAD; }
  return socket(address->family, address->socktype, address->protocol);
}

/* Raise SO_SNDBUF on each curl socket so a large request body is written in one
 * pass. libcurl calls this after socket() and before connect(). Best-effort:
 * the kernel clamps to kern.ipc.maxsockbuf, and a failure just leaves the
 * default. Not compiled on Windows, where the stall has not been observed and
 * the socket option differs. */
#ifndef _WIN32
static int sockopt_cb(void *clientp, curl_socket_t curlfd, curlsocktype purpose) {
  (void) clientp;
  if (purpose == CURLSOCKTYPE_IPCXN) {
    int sz = 8 * 1024 * 1024;   /* under macOS kern.ipc.maxsockbuf (8MB) */
    setsockopt(curlfd, SOL_SOCKET, SO_SNDBUF, &sz, sizeof(sz));
  }
  return CURL_SOCKOPT_OK;
}
#else
static int sockopt_cb(void *c, curl_socket_t f, curlsocktype p) {
  (void) c; (void) f; (void) p; return CURL_SOCKOPT_OK;
}
#endif

static int l_http_begin(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  hctx *ctx = get_ctx(L, 1); /* this loop's curl_multi, created on first use */

  /* Create the handle userdata FIRST so any later raise cleans up via __gc. */
  httpreq *r = (httpreq *)lua_newuserdatauv(L, sizeof(httpreq), 0);
  memset(r, 0, sizeof(*r));
  luaL_setmetatable(L, API_TYPE_REQ);
  int ridx = lua_gettop(L);

  {
    char rerr[96];
    r->nseal = read_seal(L, r->seal_field, r->seal_name, rerr, sizeof(rerr));
    if (r->nseal < 0) { r->nseal = 0; return luaL_error(L, "http.begin: %s", rerr); }
  }
  lua_getfield(L, 1, "secret_body");
  int secret_body = lua_toboolean(L, -1);
  lua_pop(L, 1);

  r->easy = curl_easy_init();
  if (!r->easy) return luaL_error(L, "curl_easy_init failed");

  lua_getfield(L, 1, "url");
  curl_easy_setopt(r->easy, CURLOPT_URL, luaL_checkstring(L, -1)); /* curl copies */
  lua_pop(L, 1);
  /* The streaming path has no use for a query-string credential, and quietly
   * sending the request without one would look like the server's fault. */
  lua_getfield(L, 1, "auth_query");
  if (!lua_isnil(L, -1)) return luaL_error(L, "http.begin: auth_query is supported by http.request only");
  lua_pop(L, 1);

  lua_getfield(L, 1, "method");
  curl_easy_setopt(r->easy, CURLOPT_CUSTOMREQUEST, luaL_optstring(L, -1, "GET"));
  lua_pop(L, 1);

  lua_getfield(L, 1, "body");
  if (lua_isstring(L, -1)) {
    size_t blen;
    const char *b = lua_tolstring(L, -1, &blen);
    if (secret_body) {
      /* held by the handle (and wiped on close) rather than copied into
       * curl, so no unwiped copy of a refresh token outlives the request */
      char xerr[128];
      r->xbody = expand_body_secrets(b, blen, &r->xbody_len, xerr, sizeof(xerr));
      if (!r->xbody) return luaL_error(L, "http.begin: %s", xerr);
      curl_easy_setopt(r->easy, CURLOPT_POSTFIELDSIZE, (long)r->xbody_len);
      curl_easy_setopt(r->easy, CURLOPT_POSTFIELDS, r->xbody);
    } else {
      curl_easy_setopt(r->easy, CURLOPT_POSTFIELDSIZE, (long)blen);
      curl_easy_setopt(r->easy, CURLOPT_COPYPOSTFIELDS, b); /* curl copies the body */
    }
  }
  lua_pop(L, 1);

  lua_getfield(L, 1, "headers");
  if (lua_istable(L, -1)) {
    lua_Integer n = luaL_len(L, -1);
    for (lua_Integer i = 1; i <= n; i++) {
      lua_geti(L, -1, i);
      const char *h = lua_tostring(L, -1);
      if (h) r->hdrs = curl_slist_append(r->hdrs, h);
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 1);
  {
    const char *ah = request_auth_header(L);
    if (ah) r->hdrs = curl_slist_append(r->hdrs, ah);
  }
  if (r->hdrs) curl_easy_setopt(r->easy, CURLOPT_HTTPHEADER, r->hdrs);

  /* timeout: the whole transfer, in seconds; 0 means no limit on the total.
   * idle_timeout: abort only when no byte has arrived for this many seconds
   * (curl's low-speed check at 1 byte/s), which also bounds the wait for the
   * first byte. A model stream that keeps producing tokens can run as long as
   * it needs; one that goes silent still ends. connect_timeout: TCP + TLS. */
  lua_getfield(L, 1, "timeout");
  curl_easy_setopt(r->easy, CURLOPT_TIMEOUT, (long)luaL_optinteger(L, -1, 600));
  lua_pop(L, 1);
  lua_getfield(L, 1, "idle_timeout");
  if (!lua_isnil(L, -1)) {
    lua_Integer idle = luaL_checkinteger(L, -1);
    if (idle > 0) {
      curl_easy_setopt(r->easy, CURLOPT_LOW_SPEED_LIMIT, 1L);
      curl_easy_setopt(r->easy, CURLOPT_LOW_SPEED_TIME, (long)idle);
    }
  }
  lua_pop(L, 1);
  lua_getfield(L, 1, "connect_timeout");
  if (!lua_isnil(L, -1))
    curl_easy_setopt(r->easy, CURLOPT_CONNECTTIMEOUT, (long)luaL_checkinteger(L, -1));
  lua_pop(L, 1);

  curl_easy_setopt(r->easy, CURLOPT_WRITEFUNCTION, write_async);
  curl_easy_setopt(r->easy, CURLOPT_WRITEDATA, r);

  lua_getfield(L, 1, "max_bytes");
  if (!lua_isnil(L, -1)) {
    lua_Integer mb = luaL_checkinteger(L, -1);
    if (mb > 0) r->max_bytes = (size_t)mb;
  }
  lua_pop(L, 1);
  /* proxy = "" connects direct whatever http_proxy/https_proxy/ALL_PROXY say;
   * a URL uses that proxy. Absent, curl reads the environment as usual. The
   * egress policy (lua/egress.lua) passes "" so a proxy variable inherited by
   * the agent cannot reroute, or observe, the requests a model chose. Set
   * before public_only, which must win. */
  lua_getfield(L, 1, "proxy");
  if (lua_type(L, -1) == LUA_TSTRING)
    curl_easy_setopt(r->easy, CURLOPT_PROXY, lua_tostring(L, -1)); /* curl copies */
  lua_pop(L, 1);
  lua_getfield(L, 1, "follow");
  if (lua_toboolean(L, -1)) {
    curl_easy_setopt(r->easy, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(r->easy, CURLOPT_MAXREDIRS, 5L);
  }
  lua_pop(L, 1);
  lua_getfield(L, 1, "public_only");
  if (lua_toboolean(L, -1)) {
    curl_easy_setopt(r->easy, CURLOPT_OPENSOCKETFUNCTION, opensocket_public);
    curl_easy_setopt(r->easy, CURLOPT_OPENSOCKETDATA, r);
    curl_easy_setopt(r->easy, CURLOPT_PROTOCOLS_STR, "http,https");
    /* Through a proxy the socket goes to the proxy and the proxy resolves the
     * target, so the address check would be checking the wrong host. */
    curl_easy_setopt(r->easy, CURLOPT_PROXY, "");
    /* The check runs when a socket is opened. A connection an unguarded
     * request to the same host left open would be used without one. */
    curl_easy_setopt(r->easy, CURLOPT_FRESH_CONNECT, 1L);
  }
  lua_pop(L, 1);
  // Async upload of a body larger than the socket send buffer (macOS default
  // 128KB) stalls: once the buffer fills, curl hands the overflow to the TLS
  // layer and polls the socket readable-only, so the queued ciphertext never
  // flushes and the peer waits forever for the rest of the request. Agent
  // requests routinely exceed 128KB (tools + system + history), so enlarge the
  // send buffer to fit them in one write. See sockopt_cb.
  curl_easy_setopt(r->easy, CURLOPT_SOCKOPTFUNCTION, sockopt_cb);
  curl_easy_setopt(r->easy, CURLOPT_NOSIGNAL, 1L);
  curl_easy_setopt(r->easy, CURLOPT_ACCEPT_ENCODING, "");
  curl_easy_setopt(r->easy, CURLOPT_PRIVATE, r);

  curl_multi_add_handle(ctx->multi, r->easy);
  r->added = 1;
  r->ctx = ctx;

  lua_settop(L, ridx); /* leave the request userdata on top */
  return 1;
}

/* Advance transfers by running the loop for up to `ms`. Since curl now lives on
 * the loop, this waits on curl sockets AND subprocesses AND timers together and
 * returns the instant any of them moves -- the single bounded wait the whole
 * design turns on. ms<=0 polls without blocking (a frame owner that has its own
 * clock). Returns the running-handle count, unchanged from before. */
static int l_http_pump(lua_State *L) {
  long ms = (long)luaL_optinteger(L, 1, 50);
  hctx *ctx = get_ctx(L, 0);
  if (!ctx) { lua_pushinteger(L, 0); return 1; }
  if (ms <= 0) {
    uv_run(ctx->loop, UV_RUN_NOWAIT);
  } else {
    uv_timer_start(&ctx->pump_timer, pump_stop_cb, (uint64_t)ms, 0);
    uv_run(ctx->loop, UV_RUN_ONCE);
    uv_timer_stop(&ctx->pump_timer);
  }
  check_completions(ctx);
  lua_pushinteger(L, ctx->running);
  return 1;
}

/* A sealed request just finished: seal a 2xx answer in place. Runs in C from
 * check_completions, so the raw body is never reachable from Lua. A non-2xx
 * answer is an OAuth error object and is passed on as the blocking path does. */
static void seal_finished(httpreq *r) {
  if (r->status < 200 || r->status >= 300 || r->result != CURLE_OK) return;
  char serr[700];
  char *out = seal_answer(r->buf, r->len, r->nseal, r->seal_field, r->seal_name, serr, sizeof(serr));
  wipe_free(r->buf, r->cap);
  r->buf = NULL; r->len = r->cap = 0;
  if (!out) { r->seal_err = strdup(serr); return; }
  r->buf = out;
  r->len = r->cap = strlen(out);
}

static int l_req_take(lua_State *L) {
  httpreq *r = (httpreq *)luaL_checkudata(L, 1, API_TYPE_REQ);
  if (r->nseal > 0 && !r->completed) { lua_pushliteral(L, ""); return 1; }
  lua_pushlstring(L, r->buf ? r->buf : "", r->len);
  if (r->nseal > 0 && r->buf) memset(r->buf, 0, r->len);
  r->len = 0;
  return 1;
}

static int l_req_status(lua_State *L) {
  httpreq *r = (httpreq *)luaL_checkudata(L, 1, API_TYPE_REQ);
  if (r->oom) { lua_pushstring(L, "error"); lua_pushstring(L, "response buffer OOM"); return 2; }
  if (!r->completed) { lua_pushstring(L, "running"); return 1; }
  if (r->seal_err) {
    lua_pushstring(L, "error");
    lua_pushfstring(L, "http: %s", r->seal_err);
    return 2;
  }
  if (r->refused) {
    lua_pushstring(L, "error");
    lua_pushstring(L, "private address refused");
    return 2;
  }
  if (r->result != CURLE_OK && !(r->truncated && r->result == CURLE_WRITE_ERROR)) {
    lua_pushstring(L, "error");
    lua_pushstring(L, curl_easy_strerror(r->result));
    return 2;
  }
  lua_pushstring(L, "done");
  lua_pushinteger(L, r->status);
  return 2;
}

static int l_req_info(lua_State *L) {
  httpreq *r = (httpreq *)luaL_checkudata(L, 1, API_TYPE_REQ);
  lua_createtable(L, 0, 6);
  if (r->easy) {
    char *s = NULL;
    if (curl_easy_getinfo(r->easy, CURLINFO_CONTENT_TYPE, &s) == CURLE_OK && s) {
      lua_pushstring(L, s); lua_setfield(L, -2, "content_type");
    }
    s = NULL;
    if (curl_easy_getinfo(r->easy, CURLINFO_REDIRECT_URL, &s) == CURLE_OK && s) {
      lua_pushstring(L, s); lua_setfield(L, -2, "redirect_url");
    }
    s = NULL;
    if (curl_easy_getinfo(r->easy, CURLINFO_PRIMARY_IP, &s) == CURLE_OK && s && *s) {
      lua_pushstring(L, s); lua_setfield(L, -2, "primary_ip");
    }
    /* curl parses Retry-After itself, both the delta-seconds and the
     * HTTP-date form, so no header callback is needed to read it. */
    curl_off_t ra = 0;
    if (curl_easy_getinfo(r->easy, CURLINFO_RETRY_AFTER, &ra) == CURLE_OK && ra > 0) {
      lua_pushinteger(L, (lua_Integer)ra); lua_setfield(L, -2, "retry_after");
    }
    /* The final response's Content-Length, once its headers are in; absent
     * while unknown (curl reports -1), so a progress display can tell. */
    curl_off_t cl = -1;
    if (curl_easy_getinfo(r->easy, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &cl) == CURLE_OK && cl >= 0) {
      lua_pushinteger(L, (lua_Integer)cl); lua_setfield(L, -2, "content_length");
    }
  }
  lua_pushboolean(L, r->truncated); lua_setfield(L, -2, "truncated");
  lua_pushinteger(L, (lua_Integer)r->total); lua_setfield(L, -2, "bytes");
  return 1;
}

static int l_req_close(lua_State *L) {
  httpreq *r = (httpreq *)luaL_checkudata(L, 1, API_TYPE_REQ);
  if (r->added && r->ctx) { curl_multi_remove_handle(r->ctx->multi, r->easy); r->added = 0; }
  if (r->easy) { curl_easy_cleanup(r->easy); r->easy = NULL; }
  if (r->hdrs) { curl_slist_free_all(r->hdrs); r->hdrs = NULL; }
  if (r->buf) {
    if (r->nseal > 0) wipe_free(r->buf, r->cap); else free(r->buf);
    r->buf = NULL; r->len = r->cap = 0;
  }
  if (r->xbody) { wipe_free(r->xbody, r->xbody_len); r->xbody = NULL; }
  if (r->seal_err) { free(r->seal_err); r->seal_err = NULL; }
  return 0;
}

static const luaL_Reg req_methods[] = {
  {"take", l_req_take},
  {"status", l_req_status},
  {"info", l_req_info},
  {"close", l_req_close},
  {"__gc", l_req_close},
  {NULL, NULL},
};

/* http.shutdown() -- tear down this loop's curl_multi and its socket polls, so a
 * loop with idle keep-alive connections can drain (a worker before it exits).
 * A no-op if no HTTP was done; the pool is recreated lazily on the next call. */
static int l_http_shutdown(lua_State *L) {
  boggart_http_shutdown(L);
  return 0;
}

static const luaL_Reg http_lib[] = {
  {"request", l_http_request},
  {"begin", l_http_begin},
  {"pump", l_http_pump},
  {"shutdown", l_http_shutdown},
  {NULL, NULL},
};

int luaopen_boggart_http(lua_State *L) {
  curl_global_init(CURL_GLOBAL_DEFAULT);

  luaL_newmetatable(L, API_TYPE_REQ);
  luaL_setfuncs(L, req_methods, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");
  lua_pop(L, 1);

  luaL_newlib(L, http_lib);
  return 1;
}
