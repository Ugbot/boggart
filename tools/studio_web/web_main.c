/* studio/src/main.c for a browser page (build.sh frame|threads).
 *
 * The same start, in the same order, but core.run()'s blocking loop is
 * replaced: the browser calls frame() from requestAnimationFrame, and a frame
 * is what one turn of core.run() does without its two waits. So the C stack
 * never has to be suspended. main returns with everything still open. */
#include <emscripten.h>
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdlib.h>
#include "api/api.h"
#include "assets.h"
#include "renderer.h"
#include "version.h"

void boggart_open_libs(lua_State *L);
int boggart_boot(lua_State *L, const char *mode, const char *version);
lua_State *boggart_newstate(void);
int luaopen_webfetch(lua_State *L);

SDL_Window *window;
static lua_State *G;
static int frame_ref;

double studio_get_scale(void) {
  int w = 0, h = 0, pw = 0, ph = 0;
  if (window) { SDL_GetWindowSize(window, &w, &h); SDL_GetWindowSizeInPixels(window, &pw, &ph); }
  return w > 0 && pw > 0 ? (double)pw / w : 1.0;
}

/* The page's way in: run Lua, get the result as text (index.html, drive.mjs). */
EMSCRIPTEN_KEEPALIVE const char *studio_eval(const char *src) {
  static char out[65536];
  int top = lua_gettop(G);
  int ok = luaL_loadstring(G, src) == LUA_OK && lua_pcall(G, 0, 1, 0) == LUA_OK;
  snprintf(out, sizeof out, "%s%s", ok ? "" : "error: ", luaL_tolstring(G, -1, NULL));
  lua_settop(G, top);
  return out;
}

static void frame(void) {
  lua_rawgeti(G, LUA_REGISTRYINDEX, frame_ref);
  if (lua_pcall(G, 0, 0, 0) != LUA_OK) {
    fprintf(stderr, "frame: %s\n", lua_tostring(G, -1));
    lua_pop(G, 1);
    emscripten_cancel_main_loop();
  }
}

/* The same line main.c prints under BOGGART_STUDIO_STARTUP_TRACE. */
static void mark(const char *phase) { fprintf(stderr, "BMUX_STARTUP {\"phase\":\"%s\"}\n", phase); }

int main(int argc, char **argv) {
  mark("main_enter");
  if (!SDL_Init(SDL_INIT_VIDEO)) { fprintf(stderr, "SDL_Init: %s\n", SDL_GetError()); return 1; }
  window = SDL_CreateWindow("", 1280, 800, SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY);
  if (!window) { fprintf(stderr, "SDL_CreateWindow: %s\n", SDL_GetError()); return 1; }
  SDL_StartTextInput(window);
  ren_init(window);
  mark("renderer_initialized");

  lua_State *L = G = boggart_newstate();
  luaL_openlibs(L);
  api_load_libs(L);
  boggart_open_libs(L);
  luaL_getsubtable(L, LUA_REGISTRYINDEX, LUA_PRELOAD_TABLE);
  lua_pushcfunction(L, luaopen_webfetch);
  lua_setfield(L, -2, "webfetch");
  lua_pop(L, 1);
  mark("libraries_opened");
  if (boggart_boot(L, "embedded", BOGGART_VERSION) != 0) {
    fprintf(stderr, "harness: %s\n", lua_tostring(L, -1));
    lua_pop(L, 1);
  }
  mark("harness_booted");

  lua_newtable(L);
  for (int i = 0; i < argc; i++) { lua_pushstring(L, argv[i]); lua_rawseti(L, -2, i + 1); }
  lua_setglobal(L, "ARGS");
  lua_pushliteral(L, "1.11"); lua_setglobal(L, "VERSION");
  lua_pushstring(L, SDL_GetPlatform()); lua_setglobal(L, "PLATFORM");
  lua_pushnumber(L, studio_get_scale()); lua_setglobal(L, "SCALE");
  lua_pushliteral(L, "/boggart-studio"); lua_setglobal(L, "EXEFILE");
  studio_assets_open(L);
  /* run_threads is a local of core/init.lua, so it is read out of core.run. */
  int rc = luaL_dostring(L,
    "PATHSEP, EXEDIR, DATADIR = '/', '/', '@assets'\n"
    "local core = require('core'); core.init()\n"
    "local run_threads\n"
    "for i = 1, 30 do local n, v = debug.getupvalue(core.run, i); if n == 'run_threads' then run_threads = v end end\n"
    "assert(run_threads, 'core.run has no run_threads: see studio/data/core/init.lua')\n"
    "return function() core.frame_start = system.get_time(); core.step(); run_threads() end\n");
  if (rc != LUA_OK) { fprintf(stderr, "studio: %s\n", lua_tostring(L, -1)); return 1; }
  frame_ref = luaL_ref(L, LUA_REGISTRYINDEX);
  mark("core_initialized");
  emscripten_set_main_loop(frame, 0, 0);
  return 0;
}
