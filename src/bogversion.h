#ifndef BOGGART_BOGVERSION_H
#define BOGGART_BOGVERSION_H

/* --version for both front ends, and the build identity as Lua data
 * (BMUX-169). Header-only so the CLI (src/boggart.c), the embedded harness
 * (src/bogembed.c) and the studio (studio/src/main.c) share one copy; every
 * function is static inline, so a file that uses only one of them gets no
 * unused-function warning. */

#include <stdio.h>
#include <string.h>
#include "lua.h"
#include "version.h"

/* `boggart --version` prints "boggart <version>". With --json as well it
 * prints one JSON object: version, base, core (the commit, or null when the
 * build does not know it), dirty, schema_version (lua/store.lua's). */
static inline void bog_version_print(FILE *out, int json) {
  if (!json) {
    fprintf(out, "boggart %s\n", BOGGART_VERSION);
    return;
  }
  fprintf(out, "{\"version\":\"%s\",\"base\":\"%s\",\"core\":", BOGGART_VERSION, BOGGART_VERSION_BASE);
  if (BOGGART_BUILD_COMMIT[0]) fprintf(out, "\"%s\"", BOGGART_BUILD_COMMIT);
  else fputs("null", out);
  fprintf(out, ",\"dirty\":%s,\"schema_version\":%d}\n",
          BOGGART_BUILD_DIRTY ? "true" : "false", BOGGART_SCHEMA_VERSION);
}

/* 1 when argv asks for the version (and it has been printed), else 0.
 * Scans up to a "--" so a prompt that mentions --version is not a flag. */
static inline int bog_version_flag(int argc, char **argv) {
  int want = 0, json = 0;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--") == 0) break;
    if (strcmp(argv[i], "--version") == 0 || strcmp(argv[i], "-V") == 0) want = 1;
    else if (strcmp(argv[i], "--json") == 0) json = 1;
  }
  if (!want) return 0;
  bog_version_print(stdout, json);
  fflush(stdout);
  return 1;
}

/* Sets t.build = {version, base, suffix, core, dirty, schema_version} on the
 * table at the top of the stack (the `boggart` global being built). */
static inline void bog_version_push_build(lua_State *L) {
  lua_newtable(L);
  lua_pushstring(L, BOGGART_VERSION);        lua_setfield(L, -2, "version");
  lua_pushstring(L, BOGGART_VERSION_BASE);   lua_setfield(L, -2, "base");
  lua_pushstring(L, BOGGART_VERSION_SUFFIX); lua_setfield(L, -2, "suffix");
  if (BOGGART_BUILD_COMMIT[0]) { lua_pushstring(L, BOGGART_BUILD_COMMIT); lua_setfield(L, -2, "core"); }
  lua_pushboolean(L, BOGGART_BUILD_DIRTY);   lua_setfield(L, -2, "dirty");
  lua_pushinteger(L, BOGGART_SCHEMA_VERSION); lua_setfield(L, -2, "schema_version");
  lua_setfield(L, -2, "build");
}

#endif
