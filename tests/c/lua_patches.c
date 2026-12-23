/* tests/c/lua_patches.c -- boggart's patches to the vendored Lua C library
 * (liolib.c, lauxlib.c). Both faults only showed on Linux, so they are checked
 * here on the descriptor and the errno themselves, on any POSIX host. */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"

static int failed;
static void ok(int cond, const char *name) {
  if (!cond) { failed++; fprintf(stderr, "FAIL: %s\n", name); }
}

/* The file `expr` evaluates to must not survive an exec. */
static void cloexec(lua_State *L, const char *expr) {
  char code[256];
  snprintf(code, sizeof code, "return assert(%s)", expr);
  if (luaL_dostring(L, code) != LUA_OK) {
    failed++; fprintf(stderr, "FAIL: %s: %s\n", expr, lua_tostring(L, -1));
  } else {
    luaL_Stream *s = (luaL_Stream *)luaL_checkudata(L, -1, LUA_FILEHANDLE);
    int flags = fcntl(fileno(s->f), F_GETFD);
    ok(flags >= 0 && (flags & FD_CLOEXEC), expr);
  }
  lua_settop(L, 0);
}

int main(void) {
  lua_State *L = luaL_newstate();
  if (!L) return 1;
  luaL_openlibs(L);
  cloexec(L, "io.open('/dev/null', 'rb')");
  cloexec(L, "io.open('/dev/null', 'w')");
  cloexec(L, "io.tmpfile()");
  cloexec(L, "io.popen('exit 0', 'r')");
  cloexec(L, "io.output('/dev/null') and io.output()");

  /* A command that ran and exited 3, with errno left over from inside
   * system() (ENOSYS from a refused clone3), is still an exit code. */
  errno = ENOSYS;
  luaL_execresult(L, 3 << 8);
  ok(lua_isnil(L, -3) && !strcmp(lua_tostring(L, -2), "exit") && lua_tointeger(L, -1) == 3,
     "a stale errno does not replace the exit code");
  lua_settop(L, 0);
  /* A call that failed still reports why. */
  errno = ENOMEM;
  luaL_execresult(L, -1);
  ok(lua_isnil(L, -3) && lua_tointeger(L, -1) == ENOMEM, "a failed call reports errno");
  lua_close(L);
  if (!failed) puts("lua_patches: ok");
  return failed != 0;
}
