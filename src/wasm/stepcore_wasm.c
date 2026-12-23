/*
 * stepcore_wasm.c -- the WASM entry for the step core (lua/stepcore.lua).
 *
 * Built only for wasm32-wasi (the boggart_wasm_core target). It is a WASI
 * reactor: the host calls _initialize once, then these exports, with JSON
 * strings passed through linear memory:
 *
 *   bog_alloc(n) / bog_free(p)      host-owned buffers for arguments
 *   bog_init(ptr, len)   -> ptr     config in, {ok, error?} out
 *   bog_step(ptr, len)   -> ptr     completions in, {pending, done, ...} out
 *   bog_result_len()     -> n       byte length of the last result
 *
 * A result stays valid until the next bog_init/bog_step call; the host copies
 * it out before calling again. The only imports are WASI preview1 (stderr,
 * the clock and random_get), so any WASI host -- node:wasi, a worker shim -- can run it
 * without boggart-specific glue.
 *
 * The Lua it runs is baked in by cmake/EmbedLua.cmake as bog_wasm_modules[].
 * It also carries SQLite and the native `db` binding (src/ldb.c), with the
 * file-less OS layer in sqlite_wasm_os.c; WASI random_get seeds SQLite.
 */
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"

#define BOG_EXPORT(name) __attribute__((export_name(#name)))

typedef struct { const char *name; const unsigned char *src; size_t len; } bog_wasm_module;
extern const bog_wasm_module bog_wasm_modules[];
extern const size_t bog_wasm_module_count;

int luaopen_boggart_json(lua_State *L);
int luaopen_boggart_db(lua_State *L);
int luaopen_boggart_hash(lua_State *L);

static lua_State *L_core;
static char *last_result;
static size_t last_len;

/* loslib.c and liolib.c are left out of the WASM build: tmpname, execute,
 * tmpfile and friends do not exist under WASI, and files would reach past the
 * host, which owns all state. This is the subset of "os" the core may use. */
static int os_getenv(lua_State *L) {
  const char *v = getenv(luaL_checkstring(L, 1));
  if (v) lua_pushstring(L, v); else lua_pushnil(L);
  return 1;
}
static int os_time(lua_State *L) {
  if (!lua_isnoneornil(L, 1)) return luaL_error(L, "os.time(t) is not available in the step core");
  lua_pushinteger(L, (lua_Integer)time(NULL));
  return 1;
}
static int os_clock(lua_State *L) {
  lua_pushnumber(L, (lua_Number)clock() / (lua_Number)CLOCKS_PER_SEC);
  return 1;
}
static int open_os(lua_State *L) {
  static const luaL_Reg f[] = {
    { "getenv", os_getenv }, { "time", os_time }, { "clock", os_clock }, { NULL, NULL } };
  luaL_newlib(L, f);
  return 1;
}

/* package.searchers would look on a filesystem the module does not have, so
 * every module is put in package.preload instead. */
static int load_embedded(lua_State *L) {
  const bog_wasm_module *m = (const bog_wasm_module *)lua_touserdata(L, lua_upvalueindex(1));
  if (luaL_loadbuffer(L, (const char *)m->src, m->len, m->name) != LUA_OK) return lua_error(L);
  lua_pushstring(L, m->name);
  lua_call(L, 1, 1);
  return 1;
}

static int boot(void) {
  if (L_core) return 0;
  lua_State *L = luaL_newstate();
  if (!L) return -1;
  /* luaL_openlibs would pull in io; open the rest by hand. */
  static const luaL_Reg libs[] = {
    { LUA_GNAME, luaopen_base }, { LUA_LOADLIBNAME, luaopen_package },
    { LUA_COLIBNAME, luaopen_coroutine }, { LUA_TABLIBNAME, luaopen_table },
    { LUA_STRLIBNAME, luaopen_string }, { LUA_MATHLIBNAME, luaopen_math },
    { LUA_UTF8LIBNAME, luaopen_utf8 }, { LUA_DBLIBNAME, luaopen_debug },
    { LUA_OSLIBNAME, open_os }, { NULL, NULL } };
  for (const luaL_Reg *lib = libs; lib->func; lib++) {
    luaL_requiref(L, lib->name, lib->func, 1);
    lua_pop(L, 1);
  }
  luaL_requiref(L, "json_c", luaopen_boggart_json, 0);
  lua_pop(L, 1);
  /* the session store: an in-memory SQLite the host keeps as an image */
  luaL_requiref(L, "db", luaopen_boggart_db, 0);
  lua_pop(L, 1);
  /* file bodies are blobs named by their SHA-256 */
  luaL_requiref(L, "hash_c", luaopen_boggart_hash, 0);
  lua_pop(L, 1);
  lua_getglobal(L, "package");
  lua_getfield(L, -1, "preload");
  for (size_t i = 0; i < bog_wasm_module_count; i++) {
    lua_pushlightuserdata(L, (void *)&bog_wasm_modules[i]);
    lua_pushcclosure(L, load_embedded, 1);
    lua_setfield(L, -2, bog_wasm_modules[i].name);
  }
  lua_pop(L, 2);
  L_core = L;
  return 0;
}

static void set_result(const char *s, size_t n) {
  free(last_result);
  last_result = malloc(n + 1);
  if (!last_result) { last_len = 0; return; }
  memcpy(last_result, s, n);
  last_result[n] = '\0';
  last_len = n;
}

/* Calls stepcore[fn](arg). The Lua side already catches its own errors and
 * reports them as JSON; this pcall is the backstop for a failure before that
 * (out of memory, a module that does not load), so the host still gets JSON. */
static const char *call_core(const char *fn, const char *arg, size_t len) {
  static const char boot_err[] = "{\"done\":true,\"pending\":[],\"errors\":[\"step core failed to boot\"]}";
  if (boot() != 0) { set_result(boot_err, sizeof boot_err - 1); return last_result; }
  lua_State *L = L_core;
  lua_getglobal(L, "require");
  lua_pushliteral(L, "stepcore");
  if (lua_pcall(L, 1, 1, 0) == LUA_OK) {
    lua_getfield(L, -1, fn);
    lua_pushlstring(L, arg ? arg : "", arg ? len : 0);
    if (lua_pcall(L, 1, 1, 0) == LUA_OK && lua_type(L, -1) == LUA_TSTRING) {
      size_t n;
      const char *s = lua_tolstring(L, -1, &n);
      set_result(s, n);
      lua_settop(L, 0);
      return last_result;
    }
  }
  /* Encode the message through the codec rather than by hand so quotes and
   * control bytes in it cannot break the JSON. */
  if (lua_type(L, -1) != LUA_TSTRING) { lua_pop(L, 1); lua_pushliteral(L, "step core error"); }
  int err = lua_gettop(L);
  lua_newtable(L);
  int res = lua_gettop(L);
  lua_pushboolean(L, 1); lua_setfield(L, res, "done");
  lua_newtable(L); lua_pushvalue(L, err); lua_rawseti(L, -2, 1);
  lua_setfield(L, res, "errors");
  luaL_requiref(L, "json_c", luaopen_boggart_json, 0);
  lua_getfield(L, -1, "encode");
  lua_pushvalue(L, res);
  if (lua_pcall(L, 1, 1, 0) == LUA_OK && lua_type(L, -1) == LUA_TSTRING) {
    size_t n;
    const char *s = lua_tolstring(L, -1, &n);
    set_result(s, n);
  } else {
    set_result(boot_err, sizeof boot_err - 1);
  }
  lua_settop(L, 0);
  return last_result;
}

BOG_EXPORT(bog_alloc) void *bog_alloc(size_t n) { return malloc(n ? n : 1); }
BOG_EXPORT(bog_free) void bog_free(void *p) { free(p); }
BOG_EXPORT(bog_result_len) size_t bog_result_len(void) { return last_len; }
BOG_EXPORT(bog_init) const char *bog_init(const char *cfg, size_t len) { return call_core("host_init", cfg, len); }
BOG_EXPORT(bog_step) const char *bog_step(const char *comps, size_t len) { return call_core("host_step", comps, len); }
