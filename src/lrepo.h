#ifndef BOGGART_LREPO_H
#define BOGGART_LREPO_H
/* The repo's SQLite backend, shared between src/lrepo.c (kv, catalog, roles)
 * and src/lbb.c (the blackboard), which add methods to one metatable. */
#include "lua.h"
#include "lauxlib.h"
#include "sqlite3.h"

#define REPO_SQLITE "boggart.repo.sqlite"

typedef struct {
  sqlite3 *h;   /* borrowed from the bound connection; NULL once unbound */
  int bb_ready; /* blackboard tables ensured on this handle */
} RepoSqlite;

/* The repo at stack index 1, or a Lua error if it is unbound. */
RepoSqlite *repo_check_sqlite(lua_State *L);

extern const luaL_Reg repo_bb_methods[];

#endif
