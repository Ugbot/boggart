/* What an Emscripten link of boggart-studio is short of (build.sh): the
 * per-platform file libuv has for every system it knows, and src/lserve.c,
 * whose peer-credential check has no Emscripten branch. The poll loop itself is
 * libuv's own posix-poll.c. */
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include "lauxlib.h"
#include "lua.h"
#include "uv.h"

int pthread_setname_np(pthread_t t, const char *name) { (void)t; (void)name; return 0; }
int pthread_getname_np(pthread_t t, char *name, size_t n) { (void)t; if (n) name[0] = 0; return 0; }
#ifndef __EMSCRIPTEN_PTHREADS__   /* the threaded libc has these */
int pthread_setschedparam(pthread_t t, int p, const struct sched_param *s) { (void)t; (void)p; (void)s; return ENOSYS; }
int sched_get_priority_max(int p) { (void)p; return 0; }
int sched_get_priority_min(int p) { (void)p; return 0; }
#endif

int uv_exepath(char *buf, size_t *size) {
  static const char path[] = "/boggart-studio";
  if (*size < sizeof path) return UV_ENOBUFS;
  memcpy(buf, path, sizeof path);
  *size = sizeof path - 1;
  return 0;
}
int uv_uptime(double *up) { *up = (double)uv_hrtime() / 1e9; return 0; }
void uv_loadavg(double avg[3]) { avg[0] = avg[1] = avg[2] = 0; }
uint64_t uv_get_free_memory(void) { return 0; }
uint64_t uv_get_total_memory(void) { return 0; }
uint64_t uv_get_constrained_memory(void) { return 0; }
uint64_t uv_get_available_memory(void) { return 0; }
int uv_resident_set_memory(size_t *rss) { *rss = 0; return UV_ENOSYS; }
int uv_cpu_info(uv_cpu_info_t **info, int *n) { *info = NULL; *n = 0; return UV_ENOSYS; }
int uv_interface_addresses(uv_interface_address_t **a, int *n) { *a = NULL; *n = 0; return UV_ENOSYS; }

/* serve: a page cannot listen. token() stays real, since lua/fleet.lua names
 * its records with it as it loads. */
static int l_listen(lua_State *L) {
  lua_pushnil(L);
  lua_pushliteral(L, "a browser page cannot listen on a port");
  return 2;
}
static int l_token(lua_State *L) {
  lua_Integer n = luaL_optinteger(L, 1, 24);
  unsigned char raw[64]; char hex[129];
  n = n < 8 ? 8 : n > 64 ? 64 : n;
  if (uv_random(NULL, NULL, raw, (size_t)n, 0, NULL) != 0) return luaL_error(L, "serve.token: no entropy source");
  for (int i = 0; i < n; i++) snprintf(hex + 2 * i, 3, "%02x", raw[i]);
  lua_pushlstring(L, hex, (size_t)n * 2);
  return 1;
}
int luaopen_boggart_serve(lua_State *L) {
  static const luaL_Reg lib[] = { {"listen", l_listen}, {"token", l_token}, {NULL, NULL} };
  luaL_newlib(L, lib);
  return 1;
}
void boggart_serve_shutdown(lua_State *L) { (void)L; }
