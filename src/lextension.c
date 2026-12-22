/*
 * lextension.c -- native extensions: the in-process Lua binding and the
 * isolated `boggart extension-host` process (docs/native-extensions.md).
 *
 * Lua-facing (package.preload "extension_c"; lua/extensions/native.lua is the
 * API callers use, and it decides which of the two paths a plugin takes):
 *
 *   extension_c.load(path, "trusted") -> ext | nil, err, "abi_mismatch"|"load"|"untrusted"
 *   ext:call(op, input [, timeout_ms]) -> output | nil, err, status
 *   ext:info()  -> { name, version, abi, flags, inproc_safe, ops = {...} }
 *   ext:stats() -> { allocs, frees, live, refused, bad_frees }
 *   ext:logs()  -> { line... }   (the last 16 host->log lines)
 *   ext:close()
 *   extension_c.ABI_VERSION, ABI_MAJOR, ABI_MINOR
 *
 * The literal "trusted" argument is there so in-process loading is never a
 * default someone falls into: the call site has to say it.
 *
 * Isolated host protocol, little-endian u32 lengths, on the host's stdin and
 * a private copy of its stdout:
 *
 *   hello    host -> u32 len, u8 status (0 ok / 16 load failed), text
 *            ok text: "abi=..\nname=..\nversion=..\nflags=..\nops=a,b\n"
 *   request  u32 len, u32 timeout_ms, u32 op_len, op, input
 *   reply    u32 len, u8 status, output
 *
 * status is the plugin's BOGGART_EXT_* code, or 16 for a host refusal. The
 * reserved op "$stats" answers with the allocation counters instead of
 * reaching the plugin.
 */
#include "bext.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lua.h"
#include "lauxlib.h"

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#else
#include <unistd.h>
#endif

#define EXT_MT "boggart.extension"
#define HOST_REFUSED 16
#define MAX_FRAME (64u * 1024u * 1024u)

static bext *check_ext(lua_State *L) {
  bext *e = luaL_checkudata(L, 1, EXT_MT);
  if (!e->dl) luaL_error(L, "extension is closed");
  return e;
}

static int l_load(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  const char *trust = luaL_optstring(L, 2, "");
  if (strcmp(trust, "trusted") != 0) {
    lua_pushnil(L);
    lua_pushstring(L, "in-process loading needs an explicit \"trusted\"; use the isolated host");
    lua_pushstring(L, "untrusted");
    return 3;
  }
  bext *e = lua_newuserdatauv(L, sizeof *e, 0);
  memset(e, 0, sizeof *e);
  luaL_setmetatable(L, EXT_MT);
  char err[512];
  int mismatch = 0;
  if (bext_open(e, path, err, sizeof err, &mismatch) != 0) {
    lua_pushnil(L);
    lua_pushstring(L, err);
    lua_pushstring(L, mismatch ? "abi_mismatch" : "load");
    return 3;
  }
  /* The author's statement that it can live in our process is the second
   * half of the trust; without it the caller's word alone is not enough. */
  if (!(e->plugin.flags & BOGGART_EXT_FLAG_INPROC_SAFE)) {
    bext_close(e);
    lua_pushnil(L);
    lua_pushstring(L, "plugin does not declare BOGGART_EXT_FLAG_INPROC_SAFE; run it isolated");
    lua_pushstring(L, "untrusted");
    return 3;
  }
  return 1;
}

static const char *status_name(int rc) {
  switch (rc) {
  case BOGGART_EXT_ERROR: return "error";
  case BOGGART_EXT_CANCELLED: return "cancelled";
  case BOGGART_EXT_UNKNOWN_OP: return "unknown_op";
  default: return rc < 0 ? "refused" : "error";
  }
}

static int l_call(lua_State *L) {
  bext *e = check_ext(L);
  size_t op_len, in_len = 0;
  const char *op = luaL_checklstring(L, 2, &op_len);
  const char *in = luaL_optlstring(L, 3, "", &in_len);
  lua_Integer t = luaL_optinteger(L, 4, 0);
  uint8_t *out = NULL;
  size_t out_len = 0;
  int rc = bext_call(e, op, op_len, (const uint8_t *)in, in_len, t > 0 ? (uint32_t)t : 0, &out,
                     &out_len);
  if (rc == BOGGART_EXT_OK) {
    lua_pushlstring(L, out ? (const char *)out : "", out_len);
    bext_release(e, out);
    return 1;
  }
  lua_pushnil(L);
  if (out) lua_pushlstring(L, (const char *)out, out_len);
  else lua_pushfstring(L, "status %d", rc);
  bext_release(e, out);
  lua_pushstring(L, status_name(rc));
  return 3;
}

static void push_ops(lua_State *L, const boggart_ext_plugin *p) {
  lua_newtable(L);
  for (int i = 0; p->ops && p->ops[i]; i++) {
    lua_pushstring(L, p->ops[i]);
    lua_rawseti(L, -2, i + 1);
  }
}

static int l_info(lua_State *L) {
  bext *e = check_ext(L);
  lua_newtable(L);
  lua_pushstring(L, e->plugin.name); lua_setfield(L, -2, "name");
  lua_pushstring(L, e->plugin.version ? e->plugin.version : ""); lua_setfield(L, -2, "version");
  lua_pushinteger(L, e->plugin_abi); lua_setfield(L, -2, "abi");
  lua_pushinteger(L, e->plugin.flags); lua_setfield(L, -2, "flags");
  lua_pushboolean(L, (e->plugin.flags & BOGGART_EXT_FLAG_INPROC_SAFE) != 0);
  lua_setfield(L, -2, "inproc_safe");
  push_ops(L, &e->plugin); lua_setfield(L, -2, "ops");
  return 1;
}

static int l_stats(lua_State *L) {
  bext *e = check_ext(L);
  lua_newtable(L);
  lua_pushinteger(L, (lua_Integer)e->allocs); lua_setfield(L, -2, "allocs");
  lua_pushinteger(L, (lua_Integer)e->frees); lua_setfield(L, -2, "frees");
  lua_pushinteger(L, (lua_Integer)e->nlive); lua_setfield(L, -2, "live");
  lua_pushinteger(L, (lua_Integer)e->refused); lua_setfield(L, -2, "refused");
  lua_pushinteger(L, (lua_Integer)e->bad_frees); lua_setfield(L, -2, "bad_frees");
  return 1;
}

static int l_logs(lua_State *L) {
  bext *e = check_ext(L);
  lua_newtable(L);
  unsigned first = e->nlogs > BEXT_LOG_LINES ? e->nlogs - BEXT_LOG_LINES : 0;
  for (unsigned i = first, k = 1; i < e->nlogs; i++, k++) {
    lua_pushstring(L, e->logs[i % BEXT_LOG_LINES]);
    lua_rawseti(L, -2, (lua_Integer)k);
  }
  return 1;
}

static int l_close(lua_State *L) {
  bext *e = luaL_checkudata(L, 1, EXT_MT);
  if (!e->dl) return 0;
  if (bext_close(e) != 0) return luaL_error(L, "extension is running a call; not unloaded");
  return 0;
}

/* Collection unloads, except while a call is on the C stack: then the
 * library stays mapped for the life of the process rather than pulling code
 * out from under itself. */
static int l_gc(lua_State *L) {
  bext *e = luaL_checkudata(L, 1, EXT_MT);
  if (e->dl && !e->busy) bext_close(e);
  return 0;
}

int luaopen_boggart_extension(lua_State *L) {
  static const luaL_Reg methods[] = {
      {"call", l_call}, {"info", l_info}, {"stats", l_stats},
      {"logs", l_logs}, {"close", l_close}, {NULL, NULL}};
  if (luaL_newmetatable(L, EXT_MT)) {
    luaL_newlib(L, methods);
    lua_setfield(L, -2, "__index");
    lua_pushcfunction(L, l_gc);
    lua_setfield(L, -2, "__gc");
  }
  lua_pop(L, 1);
  static const luaL_Reg fns[] = {{"load", l_load}, {NULL, NULL}};
  luaL_newlib(L, fns);
  lua_pushinteger(L, BOGGART_EXT_ABI_VERSION); lua_setfield(L, -2, "ABI_VERSION");
  lua_pushinteger(L, BOGGART_EXT_ABI_MAJOR); lua_setfield(L, -2, "ABI_MAJOR");
  lua_pushinteger(L, BOGGART_EXT_ABI_MINOR); lua_setfield(L, -2, "ABI_MINOR");
  return 1;
}

/* ---- boggart extension-host <library> ---------------------------------- */

static int read_full(int fd, void *buf, size_t n) {
  uint8_t *p = buf;
  while (n) {
#ifdef _WIN32
    int r = _read(fd, p, (unsigned)(n > 1u << 30 ? 1u << 30 : n));
#else
    ssize_t r = read(fd, p, n);
#endif
    if (r <= 0) return -1;
    p += r; n -= (size_t)r;
  }
  return 0;
}

static int write_full(int fd, const void *buf, size_t n) {
  const uint8_t *p = buf;
  while (n) {
#ifdef _WIN32
    int r = _write(fd, p, (unsigned)(n > 1u << 30 ? 1u << 30 : n));
#else
    ssize_t r = write(fd, p, n);
#endif
    if (r <= 0) return -1;
    p += r; n -= (size_t)r;
  }
  return 0;
}

static uint32_t get_u32(const uint8_t *b) {
  return (uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24;
}

static void put_u32(uint8_t *b, uint32_t v) {
  b[0] = (uint8_t)v; b[1] = (uint8_t)(v >> 8); b[2] = (uint8_t)(v >> 16); b[3] = (uint8_t)(v >> 24);
}

static int send_frame(int fd, int status, const void *data, size_t len) {
  uint8_t hdr[5];
  put_u32(hdr, (uint32_t)(len + 1));
  hdr[4] = (uint8_t)status;
  if (write_full(fd, hdr, 5) != 0) return -1;
  return len ? write_full(fd, data, len) : 0;
}

static int send_text(int fd, int status, const char *s) {
  return send_frame(fd, status, s, strlen(s));
}

int boggart_extension_host_main(int argc, char **argv) {
  if (argc < 1) {
    fprintf(stderr, "usage: boggart extension-host <library>\n");
    return 2;
  }
  /* The protocol owns a private copy of stdout; fd 1 becomes stderr so a
   * plugin's printf cannot corrupt a frame. */
#ifdef _WIN32
  int out = _dup(1);
  _dup2(2, 1);
  _setmode(0, _O_BINARY);
  _setmode(out, _O_BINARY);
#else
  int out = dup(1);
  dup2(2, 1);
#endif
  if (out < 0) return 2;

  static bext e;
  char err[512];
  int mismatch = 0;
  if (bext_open(&e, argv[0], err, sizeof err, &mismatch) != 0) {
    char msg[600];
    snprintf(msg, sizeof msg, "%s\n%s", mismatch ? "abi_mismatch" : "load", err);
    send_text(out, HOST_REFUSED, msg);
    return 3;
  }
  {
    char hello[4096];
    int n = snprintf(hello, sizeof hello, "abi=%u\nname=%s\nversion=%s\nflags=%u\nops=",
                     (unsigned)e.plugin_abi, e.plugin.name,
                     e.plugin.version ? e.plugin.version : "", (unsigned)e.plugin.flags);
    for (int i = 0; e.plugin.ops && e.plugin.ops[i] && n < (int)sizeof hello - 2; i++)
      n += snprintf(hello + n, sizeof hello - (size_t)n, "%s%s", i ? "," : "", e.plugin.ops[i]);
    if (n > (int)sizeof hello - 2) n = (int)sizeof hello - 2;
    hello[n++] = '\n';
    hello[n] = 0;
    if (send_text(out, 0, hello) != 0) return 1;
  }

  for (;;) {
    uint8_t hdr[4];
    if (read_full(0, hdr, 4) != 0) break; /* stdin closed: the caller is done */
    uint32_t len = get_u32(hdr);
    if (len < 8 || len > MAX_FRAME) { send_text(out, HOST_REFUSED, "bad frame length"); break; }
    uint8_t *req = malloc(len);
    if (!req || read_full(0, req, len) != 0) { free(req); break; }
    uint32_t timeout_ms = get_u32(req), op_len = get_u32(req + 4);
    if (op_len > len - 8) {
      free(req);
      send_text(out, HOST_REFUSED, "bad op length");
      break;
    }
    const char *op = (const char *)req + 8;
    const uint8_t *in = req + 8 + op_len;
    size_t in_len = len - 8 - op_len;
    int rc;
    if (op_len == 6 && memcmp(op, "$stats", 6) == 0) {
      char s[256];
      snprintf(s, sizeof s, "allocs=%llu\nfrees=%llu\nlive=%llu\nrefused=%llu\nbad_frees=%llu\n",
               (unsigned long long)e.allocs, (unsigned long long)e.frees,
               (unsigned long long)e.nlive, (unsigned long long)e.refused,
               (unsigned long long)e.bad_frees);
      rc = send_text(out, 0, s);
    } else {
      uint8_t *res = NULL;
      size_t res_len = 0;
      int st = bext_call(&e, op, op_len, in, in_len, timeout_ms, &res, &res_len);
      rc = send_frame(out, st < 0 ? HOST_REFUSED : st, res, res_len);
      bext_release(&e, res);
    }
    free(req);
    if (rc != 0) break;
  }
  bext_close(&e);
  return 0;
}
