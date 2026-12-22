/* Fixture for the out-of-tree C module hook (BBONE-70, tests/extra_c_module.lua).
 * Deliberately outside src/: it must build from only the Lua headers a
 * packager's module would see. */
#include "lua.h"
#include "lauxlib.h"

static int ping(lua_State *L) {
  lua_pushliteral(L, "pong");
  return 1;
}

int luaopen_hello(lua_State *L) {
  static const luaL_Reg fns[] = {{"ping", ping}, {NULL, NULL}};
  luaL_newlib(L, fns);
  return 1;
}
