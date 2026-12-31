/* bogembed.c -- open boggart's capability libraries into a lua_State.
 *
 * Shared by the CLI (src/boggart.c) and the desktop app (app/src/main.c) so
 * there is one definition of "what boggart exposes" rather than two that drift.
 *
 * The app is the interesting caller: it hands us lite's interpreter, so the
 * editor and the agent end up in the *same* lua_State. That is deliberate. It
 * is what lets the agent reach the editor's own Lua -- add a command, bind a
 * key, write a syntax mode for the file it is looking at -- which is the thing
 * a subprocess-based agent panel structurally cannot do.
 */
#include <stdio.h>
#include <string.h>

#include "lua.h"
#include "lauxlib.h"

#include "embedded.h"
#include "bogversion.h"
#include "vendor/luv/luv.h"

int luaopen_boggart_http(lua_State *L);
int luaopen_boggart_sys(lua_State *L);
int luaopen_boggart_db(lua_State *L);
int luaopen_boggart_mining_parser(lua_State *L);
int luaopen_boggart_repo(lua_State *L);
int luaopen_boggart_swarm(lua_State *L);
int luaopen_boggart_mcp(lua_State *L);
int luaopen_boggart_auth(lua_State *L);
int luaopen_boggart_worker(lua_State *L);
int luaopen_boggart_git(lua_State *L);
int luaopen_boggart_bus(lua_State *L);  /* src/lbus.c: pub/sub + work-queue fabric */
int luaopen_boggart_voice(lua_State *L); /* src/lvoice.c: native voice input (opt-in) */
int luaopen_boggart_station(lua_State *L); /* src/lstation.c: LLM Station ZMQ client (opt-in) */
int luaopen_boggart_zmq(lua_State *L); /* src/lzmq.c: ZeroMQ sockets + msgpack */
int luaopen_boggart_json(lua_State *L);
int luaopen_boggart_hash(lua_State *L);
int luaopen_boggart_webpush(lua_State *L); /* src/lwebpush.c: encrypt a Web Push message */
int luaopen_boggart_terminal(lua_State *L);
int luaopen_boggart_channel(lua_State *L);
int luaopen_boggart_work(lua_State *L);     /* src/lwork.c: C work on the threadpool */
int luaopen_boggart_obs(lua_State *L);      /* src/obsring.c: per-thread observation rings */
int luaopen_boggart_frame(lua_State *L);    /* src/lframe.c: frame scheduling on uv_check */
int luaopen_boggart_fileview(lua_State *L); /* src/lview.c: lazy file views */    /* src/lhash.c: SHA-256 in C */    /* src/ljson.c: JSON + UTF-8 in C */
int luaopen_boggart_typesafe(lua_State *L); /* src/ltypesafe.c: TypeSafe System One codec */
int luaopen_boggart_planner(lua_State *L);  /* src/lplanner.c: GOAP + HTN planner core */
int luaopen_boggart_serve(lua_State *L); /* src/lserve.c: the inbound control surface (HTTP+SSE) */
int luaopen_luv(lua_State *L);
int luaopen_boggart_extension(lua_State *L); /* src/lextension.c: native extensions */
void boggart_open_extra_modules(lua_State *L); /* generated: BOGGART_EXTRA_MODULES */
void boggart_open_mem(lua_State *L);

/* Cancel outgoing terminal/Fleet/layout sockets while Lua userdata are alive.
 * Do not require an unused module or create a loop for parser-only processes. */
void boggart_transport_shutdown(lua_State *L) {
  int top=lua_gettop(L);
  lua_getfield(L,LUA_REGISTRYINDEX,LUA_LOADED_TABLE);
  if (!lua_istable(L,-1)) { lua_settop(L,top);return; }
  lua_pushliteral(L,"terminal.transport");lua_rawget(L,-2);
  if (lua_istable(L,-1)) {
    lua_pushliteral(L,"shutdown");lua_rawget(L,-2);
    if (lua_isfunction(L,-1)) {
      if (lua_pcall(L,0,0,0)!=LUA_OK) {
        const char *why=lua_tostring(L,-1);
        fprintf(stderr,"control transport shutdown: %s\n",why ? why : "unknown error");
      } else {
        uv_loop_t *loop=luv_loop(L);
        if (loop) uv_run(loop,UV_RUN_NOWAIT);
      }
    }
  }
  lua_settop(L,top);
}

/* boggart.embedded(name) -> source | nil */
static int l_embedded(lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  size_t len = 0;
  const char *src = boggart_embedded_get(name, &len);
  if (!src) { lua_pushnil(L); return 1; }
  lua_pushlstring(L, src, len);
  return 1;
}

static int l_embedded_names(lua_State *L) {
  size_t n = boggart_embedded_count();
  lua_createtable(L, (int)n, 0);
  for (size_t i = 0; i < n; i++) {
    lua_pushstring(L, boggart_embedded_name(i));
    lua_rawseti(L, -2, (int)i + 1);
  }
  return 1;
}

/* The fallback searcher for baked-in modules: require("tools") finds
 * lua/tools.lua as it was at build time. An overlay under ~/.boggart/lua is
 * still consulted first, because boot.lua prepends it to package.path and the
 * path searcher runs ahead of this one. */
static int embedded_searcher(lua_State *S) {
  const char *name = luaL_checkstring(S, 1);
  char path[512];
  snprintf(path, sizeof(path), "%s", name);
  for (char *p = path; *p; p++) if (*p == '.') *p = '/';
  size_t len = 0;
  const char *src = boggart_embedded_get(path, &len);
  /* A package directory: require("testrun") finds lua/testrun/init.lua, as
   * the path searcher's ?/init.lua does for an overlay. */
  if (!src && strlen(path) + sizeof("/init") <= sizeof(path)) {
    strcat(path, "/init");
    src = boggart_embedded_get(path, &len);
  }
  if (!src) {
    lua_pushfstring(S, "\n\tno embedded module '%s'", name);
    return 1;
  }
  char chunkname[576];
  snprintf(chunkname, sizeof(chunkname), "@embedded:%s", name);
  if (luaL_loadbuffer(S, src, len, chunkname) != LUA_OK) return lua_error(S);
  return 1;
}

/* Open the capability globals. Same set the CLI gets: the agent's vocabulary
 * should not depend on which shell it is running inside. */
void boggart_open_libs(lua_State *L) {
  luaL_requiref(L, "http", luaopen_boggart_http, 0);   lua_setglobal(L, "http");
  luaL_requiref(L, "sys", luaopen_boggart_sys, 0);     lua_setglobal(L, "sys");
  luaL_requiref(L, "db", luaopen_boggart_db, 0);       lua_setglobal(L, "db");
  luaL_requiref(L, "mining_parser", luaopen_boggart_mining_parser, 0); lua_pop(L, 1);
  luaL_requiref(L, "repo", luaopen_boggart_repo, 0);   lua_setglobal(L, "repo");
  luaL_requiref(L, "swarm", luaopen_boggart_swarm, 0); lua_setglobal(L, "swarm");
  luaL_requiref(L, "mcp", luaopen_boggart_mcp, 0);     lua_setglobal(L, "mcp");
  luaL_requiref(L, "auth", luaopen_boggart_auth, 0);   lua_setglobal(L, "auth");
  /* Real OS worker threads (src/lworker.c). Registered here too so a worker
   * state -- which is assembled through this very function -- carries the
   * table its thread then overwrites with the worker-side half. */
  luaL_requiref(L, "worker", luaopen_boggart_worker, 0); lua_setglobal(L, "worker");
  luaL_requiref(L, "git", luaopen_boggart_git, 0);     lua_setglobal(L, "git");
  luaL_requiref(L, "bus", luaopen_boggart_bus, 0);     lua_setglobal(L, "bus");
  luaL_requiref(L, "serve", luaopen_boggart_serve, 0); lua_setglobal(L, "serve");
  luaL_requiref(L, "voice", luaopen_boggart_voice, 0); lua_setglobal(L, "voice");
  luaL_requiref(L, "json_c", luaopen_boggart_json, 0); lua_pop(L, 1);
  luaL_requiref(L, "hash_c", luaopen_boggart_hash, 0); lua_pop(L, 1);   /* src/lhash.c: sha256 */
  luaL_requiref(L, "webpush_c", luaopen_boggart_webpush, 0); lua_pop(L, 1); /* src/lwebpush.c */
  luaL_requiref(L, "fileview", luaopen_boggart_fileview, 0); lua_pop(L, 1);   /* src/lview.c: lazy file views */
  luaL_requiref(L, "work_c", luaopen_boggart_work, 0); lua_pop(L, 1);       /* src/lwork.c: sys.work's C side */
  luaL_requiref(L, "planner_c", luaopen_boggart_planner, 0); lua_pop(L, 1); /* src/lplanner.c */
  luaL_requiref(L, "obs", luaopen_boggart_obs, 0); lua_setglobal(L, "obs"); /* src/obsring.c */
  luaL_requiref(L, "frame", luaopen_boggart_frame, 0); lua_pop(L, 1);      /* src/lframe.c: require("frame") */
  luaL_requiref(L, "terminal", luaopen_boggart_terminal, 0); lua_pop(L, 1);
  luaL_requiref(L, "agent_channel", luaopen_boggart_channel, 0); lua_pop(L, 1);
  luaL_requiref(L, "zmq", luaopen_boggart_zmq, 0); lua_setglobal(L, "zmq");
  luaL_requiref(L, "station", luaopen_boggart_station, 0); lua_setglobal(L, "station");
  luaL_requiref(L, "typesafe_core", luaopen_boggart_typesafe, 0); /* package.loaded name differs so require("typesafe") reaches lua/typesafe.lua */ lua_setglobal(L, "typesafe");

  /* luv lazily: opening it creates a uv_loop_t, and the app only needs one
   * once an agent actually runs. */
  lua_getglobal(L, "package");
  lua_getfield(L, -1, "preload");
  lua_pushcfunction(L, luaopen_luv);
  lua_setfield(L, -2, "uv");
  lua_pushcfunction(L, luaopen_boggart_extension);
  lua_setfield(L, -2, "extension_c");
  lua_pop(L, 2);
  /* Same table as src/boggart.c, so worker states and the studio see the
   * same out-of-tree modules as the CLI's main state. */
  boggart_open_extra_modules(L);

  boggart_open_mem(L); /* sys.membytes(), for the tool memory limit */
}

/* The build's extension list (CMakeLists.txt), for the app; the CLI's is in
 * src/boggart.c. */
#ifndef BOGGART_DEFAULT_EXTENSIONS
#define BOGGART_DEFAULT_EXTENSIONS ""
#endif

/* The `boggart` table plus the embedded-module searcher, then run boot.
 *
 * `mode` selects what boot does at the end: the CLI passes "repl"/"oneshot"/…
 * and boot dispatches; the app passes "embedded", where boot wires the harness,
 * opens the store and returns, leaving `bog` on the globals for the UI to
 * drive. Returns 0 on success. */
int boggart_boot(lua_State *L, const char *mode, const char *version) {
  /* The fallback searcher for baked-in modules, installed before anything
   * requires them. Registered after lite's package.path setup in the app, so
   * an overlay under ~/.boggart/lua still wins. */
  lua_getglobal(L, "package");
  lua_getfield(L, -1, "searchers");
  int n = (int)luaL_len(L, -1);
  lua_pushcfunction(L, embedded_searcher);
  lua_rawseti(L, -2, n + 1);
  lua_pop(L, 2);

  lua_newtable(L);
  lua_pushstring(L, version);             lua_setfield(L, -2, "version");
  bog_version_push_build(L);
  lua_pushcfunction(L, l_embedded);       lua_setfield(L, -2, "embedded");
  lua_pushcfunction(L, l_embedded_names); lua_setfield(L, -2, "embedded_names");
  lua_pushstring(L, mode);                lua_setfield(L, -2, "mode");
  lua_newtable(L);                        lua_setfield(L, -2, "args");
  lua_pushboolean(L, 0);                  lua_setfield(L, -2, "resume");
  lua_pushboolean(L, 0);                  lua_setfield(L, -2, "tui");
  lua_pushstring(L, BOGGART_DEFAULT_EXTENSIONS); lua_setfield(L, -2, "default_extensions");
  lua_setglobal(L, "boggart");

  size_t len = 0;
  const char *boot = boggart_embedded_get("boot", &len);
  if (!boot) return -1;
  if (luaL_loadbuffer(L, boot, len, "@boot") != LUA_OK) return -1;
  if (lua_pcall(L, 0, 1, 0) != LUA_OK) return -1;
  lua_pop(L, 1);
  return 0;
}
