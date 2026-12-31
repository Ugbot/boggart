/* ldb.c -- minimal SQLite binding for boggart's local store.
 *
 *   db.open(path)               -> conn | nil, err
 *   conn:exec(sql)              -> true | nil, err          (raw, multi-statement; no params)
 *   conn:query(sql [, params])  -> rows (array of {col=val}) | nil, err
 *   conn:run(sql [, params])    -> { changes=n, rowid=n } | nil, err   (INSERT/UPDATE/DELETE)
 *   conn:stats()                -> { prepares=n, hits=n, cached=n }
 *   conn:close()                -> true | nil, err          (idempotent)
 *   conn:serialize([schema])    -> bytes | nil, err         (the database as one string)
 *   db.deserialize(bytes)       -> conn | nil, err          (a private in-memory copy)
 *   db.memory()                 -> used, peak               (SQLite's bytes, process-wide)
 *
 * serialize/deserialize let a host that has no local disk of its own keep the
 * store somewhere else (an object store, a request body) and still run it as
 * SQLite: snapshot the image after a step, load it before the next. The copy
 * a deserialized connection works on is its own; nothing is written back
 * unless the caller serializes it again.
 *
 * query and run keep a per-connection cache of prepared statements keyed by
 * the exact SQL text (least recently used out, DB_STMT_CACHE entries, fewer
 * or none with BOGGART_DB_STMT_CACHE=n). The
 * checkpoint, records and journal paths issue the same handful of statements
 * thousands of times, and parsing + planning each one again was most of the
 * cost of a small write. A cached statement is reset and its bindings cleared
 * before it is handed back, so a reused statement behaves like a fresh one;
 * sqlite3_prepare_v2 statements re-prepare themselves after a schema change.
 *
 * params is an array bound positionally to ? placeholders. Value mapping:
 * nil->NULL, boolean->0/1, integer->INTEGER, number->REAL, string->TEXT.
 * The amalgamation is compiled with FTS5 (see the Makefile), so full-text
 * search tables are available.
 */
#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "sqlite3.h"
#include "lua.h"
#include "lauxlib.h"
#include "bogassert.h"
#include "ldb.h"
#include "lauth.h"    /* boggart_auth_store_closing */

#define API_TYPE_DB "boggart.db"

#define DB_STMT_CACHE 64

typedef struct {
  char *sql;               /* owned copy of the key; NULL marks a free slot */
  size_t len;
  sqlite3_stmt *stmt;
  unsigned long long used; /* LRU clock value of the last acquire */
  int busy;                /* handed out and not yet released */
} CachedStmt;

typedef struct {
  sqlite3 *h; /* NULL once closed */
  int n;      /* slots in use, packed at the front of cache[] */
  int cap;    /* slots this connection may use, 0..DB_STMT_CACHE */
  unsigned long long tick;
  lua_Integer prepares, hits;
  CachedStmt cache[DB_STMT_CACHE];
} DBConn;

sqlite3 *boggart_db_handle(lua_State *L, int idx) {
  DBConn *c = (DBConn *)luaL_checkudata(L, idx, API_TYPE_DB);
  if (!c->h) luaL_error(L, "db: connection is closed");
  return c->h;
}

static DBConn *check_conn(lua_State *L) {
  DBConn *c = (DBConn *)luaL_checkudata(L, 1, API_TYPE_DB);
  if (!c->h) luaL_error(L, "db: connection is closed");
  return c;
}

/* Bind params[1..n] (a Lua array at stack index `pidx`) to stmt. */
static int bind_params(lua_State *L, sqlite3_stmt *stmt, int pidx) {
  if (lua_isnoneornil(L, pidx)) return SQLITE_OK;
  luaL_checktype(L, pidx, LUA_TTABLE);
  int n = (int)luaL_len(L, pidx);
  for (int i = 1; i <= n; i++) {
    lua_geti(L, pidx, i);
    int t = lua_type(L, -1);
    int rc;
    if (t == LUA_TNIL) {
      rc = sqlite3_bind_null(stmt, i);
    } else if (t == LUA_TBOOLEAN) {
      rc = sqlite3_bind_int(stmt, i, lua_toboolean(L, -1));
    } else if (t == LUA_TNUMBER) {
      if (lua_isinteger(L, -1))
        rc = sqlite3_bind_int64(stmt, i, (sqlite3_int64)lua_tointeger(L, -1));
      else
        rc = sqlite3_bind_double(stmt, i, lua_tonumber(L, -1));
    } else if (t == LUA_TSTRING) {
      size_t len;
      const char *s = lua_tolstring(L, -1, &len);
      rc = sqlite3_bind_text(stmt, i, s, (int)len, SQLITE_TRANSIENT);
    } else {
      lua_pop(L, 1);
      return -1; /* unbindable type */
    }
    lua_pop(L, 1);
    if (rc != SQLITE_OK) return rc;
  }
  return SQLITE_OK;
}

/* Push one column value onto the Lua stack. */
static void push_column(lua_State *L, sqlite3_stmt *stmt, int col) {
  switch (sqlite3_column_type(stmt, col)) {
    case SQLITE_INTEGER:
      lua_pushinteger(L, (lua_Integer)sqlite3_column_int64(stmt, col));
      break;
    case SQLITE_FLOAT:
      lua_pushnumber(L, sqlite3_column_double(stmt, col));
      break;
    case SQLITE_NULL:
      lua_pushnil(L);
      break;
    default: { /* TEXT and BLOB both come back as Lua strings */
      const char *s = (const char *)sqlite3_column_blob(stmt, col);
      int len = sqlite3_column_bytes(stmt, col);
      lua_pushlstring(L, s ? s : "", (size_t)len);
      break;
    }
  }
}

static int fail(lua_State *L, sqlite3 *h, const char *ctx) {
  lua_pushnil(L);
  lua_pushfstring(L, "db %s: %s", ctx, sqlite3_errmsg(h));
  return 2;
}

/* geo_km(lat1, lon1, lat2, lon2) -> great-circle km (haversine), NULL if any
 * argument is NULL. geo_bearing(...) -> initial bearing in degrees 0..360.
 * Registered on every connection so story-world queries can use them in SQL. */
#define GEO_EARTH_KM 6371.0088
#define GEO_RAD(d) ((d) * 3.14159265358979323846 / 180.0)

static int geo_args(sqlite3_context *ctx, sqlite3_value **v, double out[4]) {
  for (int i = 0; i < 4; i++) {
    if (sqlite3_value_type(v[i]) == SQLITE_NULL) { sqlite3_result_null(ctx); return 0; }
    out[i] = sqlite3_value_double(v[i]);
  }
  return 1;
}

static void sql_geo_km(sqlite3_context *ctx, int argc, sqlite3_value **v) {
  double a[4]; (void)argc;
  if (!geo_args(ctx, v, a)) return;
  double dlat = GEO_RAD(a[2] - a[0]), dlon = GEO_RAD(a[3] - a[1]);
  double h = sin(dlat / 2) * sin(dlat / 2) +
             cos(GEO_RAD(a[0])) * cos(GEO_RAD(a[2])) * sin(dlon / 2) * sin(dlon / 2);
  if (h > 1) h = 1;
  sqlite3_result_double(ctx, 2 * GEO_EARTH_KM * asin(sqrt(h)));
}

static void sql_geo_bearing(sqlite3_context *ctx, int argc, sqlite3_value **v) {
  double a[4]; (void)argc;
  if (!geo_args(ctx, v, a)) return;
  double p1 = GEO_RAD(a[0]), p2 = GEO_RAD(a[2]), dl = GEO_RAD(a[3] - a[1]);
  double y = sin(dl) * cos(p2), x = cos(p1) * sin(p2) - sin(p1) * cos(p2) * cos(dl);
  double deg = atan2(y, x) * 180.0 / 3.14159265358979323846;
  sqlite3_result_double(ctx, fmod(deg + 360.0, 360.0));
}


/* Finalize slot i and move the last slot into its place. Slots move, so a
 * caller holding a statement finds it again by pointer, never by index. */
static void slot_free(DBConn *c, int i) {
  sqlite3_finalize(c->cache[i].stmt);
  free(c->cache[i].sql);
  c->n--;
  if (i != c->n) c->cache[i] = c->cache[c->n];
  memset(&c->cache[c->n], 0, sizeof(CachedStmt));
}

/* Hand out a statement for `sql` in *out. Returns the prepare result code.
 * The statement is not cached when the cached copy is already handed out: a
 * GC finalizer or a params __index metamethod can run Lua that queries the
 * same connection while the outer call still holds the statement, and
 * stepping it twice would corrupt both result sets. stmt_release tells the
 * two cases apart. */
static int stmt_acquire(DBConn *c, const char *sql, size_t len, sqlite3_stmt **out) {
  *out = NULL;
  int busy_hit = 0;
  for (int i = 0; i < c->n; i++) {
    CachedStmt *e = &c->cache[i];
    if (e->len == len && memcmp(e->sql, sql, len) == 0) {
      if (e->busy) { busy_hit = 1; break; }
      /* reset again: a Lua error thrown mid-step skipped the release */
      sqlite3_reset(e->stmt);
      sqlite3_clear_bindings(e->stmt);
      e->busy = 1;
      e->used = ++c->tick;
      c->hits++;
      *out = e->stmt;
      return SQLITE_OK;
    }
  }
  sqlite3_stmt *stmt = NULL;
  /* len + 1 counts the terminator Lua strings always carry: SQLite then
   * need not copy the text. */
  int rc = sqlite3_prepare_v2(c->h, sql, (int)len + 1, &stmt, NULL);
  if (rc != SQLITE_OK) return rc;
  c->prepares++;
  *out = stmt;
  /* An empty or comment-only string prepares to NULL with SQLITE_OK. */
  if (!stmt || busy_hit) return SQLITE_OK;
  if (c->cap == 0) return SQLITE_OK; /* caching off: run uncached */
  if (c->n >= c->cap) {
    int victim = -1;
    for (int i = 0; i < c->n; i++)
      if (!c->cache[i].busy && (victim < 0 || c->cache[i].used < c->cache[victim].used))
        victim = i;
    if (victim < 0) return SQLITE_OK; /* every slot is in flight: run uncached */
    slot_free(c, victim);
  }
  char *key = (char *)malloc(len + 1);
  if (!key) return SQLITE_OK; /* uncached still works */
  memcpy(key, sql, len + 1);
  CachedStmt *e = &c->cache[c->n++];
  e->sql = key;
  e->len = len;
  e->stmt = stmt;
  e->busy = 1;
  e->used = ++c->tick;
  return SQLITE_OK;
}

/* Give a statement back. Resetting here, not only on the next acquire, ends
 * the statement's read transaction now instead of holding it open (and
 * blocking a WAL checkpoint) until the same SQL happens to run again. */
static void stmt_release(DBConn *c, sqlite3_stmt *stmt) {
  for (int i = 0; i < c->n; i++) {
    if (c->cache[i].stmt != stmt) continue;
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    c->cache[i].busy = 0;
    /* closed while this statement was out: close left it for us */
    if (!c->h) slot_free(c, i);
    return;
  }
  sqlite3_finalize(stmt);
}

static void cache_clear(DBConn *c) {
  for (int i = c->n - 1; i >= 0; i--)
    if (!c->cache[i].busy) slot_free(c, i);
}

/* BOGGART_DB_STMT_CACHE=n caps each new connection's cache at n statements
 * (0 turns it off). For measuring what the cache buys and for ruling it out
 * when a store misbehaves; unset or out of range, the full DB_STMT_CACHE. */
static int stmt_cache_cap(void) {
  const char *v = getenv("BOGGART_DB_STMT_CACHE");
  if (!v || !*v) return DB_STMT_CACHE;
  char *end = NULL;
  long n = strtol(v, &end, 10);
  if (*end != '\0' || n < 0 || n > DB_STMT_CACHE) return DB_STMT_CACHE;
  return (int)n;
}

/* Everything a connection gets however it was made, so a deserialized store
 * answers the same SQL (geo_km in a query) as one opened from a file. */
static int push_conn(lua_State *L, sqlite3 *h) {
  sqlite3_busy_timeout(h, 5000);
  sqlite3_create_function(h, "geo_km", 4, SQLITE_UTF8 | SQLITE_DETERMINISTIC, NULL, sql_geo_km, NULL, NULL);
  sqlite3_create_function(h, "geo_bearing", 4, SQLITE_UTF8 | SQLITE_DETERMINISTIC, NULL, sql_geo_bearing, NULL, NULL);
  DBConn *c = (DBConn *)lua_newuserdatauv(L, sizeof(DBConn), 0);
  memset(c, 0, sizeof(*c));
  c->h = h;
  c->cap = stmt_cache_cap();
  luaL_setmetatable(L, API_TYPE_DB);
  return 1;
}

static int l_open(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  sqlite3 *h = NULL;
  int rc = sqlite3_open(path, &h);
  if (rc != SQLITE_OK) {
    lua_pushnil(L);
    lua_pushfstring(L, "db open %s: %s", path, h ? sqlite3_errmsg(h) : "out of memory");
    if (h) sqlite3_close(h);
    return 2;
  }
  BOG_ASSERT(h != NULL, "sqlite3_open succeeded but returned no handle");
  return push_conn(L, h);
}

static int l_serialize(lua_State *L) {
  DBConn *c = check_conn(L);
  const char *schema = luaL_optstring(L, 2, "main");
  /* The image is what this connection sees now: a write transaction the
   * caller left open is captured as it stands, so snapshot between steps. */
  sqlite3_int64 n = 0;
  unsigned char *buf = sqlite3_serialize(c->h, schema, &n, 0);
  if (!buf) {
    /* NULL with n == 0 is an empty database, not a failure: a store that has
     * never had a table written is a legitimate thing to snapshot. */
    if (n == 0 && sqlite3_errcode(c->h) == SQLITE_OK) { lua_pushliteral(L, ""); return 1; }
    lua_pushnil(L);
    lua_pushfstring(L, "db serialize %s: %s", schema, sqlite3_errmsg(c->h));
    return 2;
  }
  lua_pushlstring(L, (const char *)buf, (size_t)n);
  sqlite3_free(buf);
  return 1;
}

static int l_deserialize(lua_State *L) {
  size_t n = 0;
  const char *bytes = luaL_checklstring(L, 1, &n);
  sqlite3 *h = NULL;
  int rc = sqlite3_open(":memory:", &h);
  if (rc != SQLITE_OK) {
    lua_pushnil(L);
    lua_pushfstring(L, "db deserialize: %s", h ? sqlite3_errmsg(h) : "out of memory");
    if (h) sqlite3_close(h);
    return 2;
  }
  if (n == 0) return push_conn(L, h); /* the empty image serialize gives back */
  if (n < 100) {
    sqlite3_close(h);
    lua_pushnil(L);
    lua_pushliteral(L, "db deserialize: image shorter than a database header");
    return 2;
  }
  /* SQLite owns the buffer from here (FREEONCLOSE), so it must come from its
   * allocator; RESIZEABLE lets the copy grow as it is written to. */
  unsigned char *buf = (unsigned char *)sqlite3_malloc64((sqlite3_uint64)n);
  if (!buf) {
    sqlite3_close(h);
    lua_pushnil(L);
    lua_pushliteral(L, "db deserialize: out of memory");
    return 2;
  }
  memcpy(buf, bytes, n);
  /* The store runs in WAL, and its header says so (bytes 18/19 == 2). An
   * in-memory database cannot have a WAL, and SQLite refuses to read such an
   * image ("unable to open database file"). The pages are complete -- serialize
   * read them through the pager -- so marking the copy rollback-journal is
   * exact, not lossy. */
  if (buf[18] == 2) buf[18] = 1;
  if (buf[19] == 2) buf[19] = 1;
  rc = sqlite3_deserialize(h, "main", buf, (sqlite3_int64)n, (sqlite3_int64)n,
                           SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_RESIZEABLE);
  if (rc != SQLITE_OK) {
    lua_pushnil(L);
    lua_pushfstring(L, "db deserialize: %s", sqlite3_errmsg(h));
    sqlite3_close(h);
    return 2;
  }
  /* deserialize does not read the image; a blob that is not a database would
   * only fail at the first query. Fail here, where the caller asked. */
  rc = sqlite3_exec(h, "SELECT count(*) FROM sqlite_schema", NULL, NULL, NULL);
  if (rc != SQLITE_OK) {
    lua_pushnil(L);
    lua_pushfstring(L, "db deserialize: not a database image (%s)", sqlite3_errmsg(h));
    sqlite3_close(h);
    return 2;
  }
  return push_conn(L, h);
}

static int l_exec(lua_State *L) {
  DBConn *c = check_conn(L);
  const char *sql = luaL_checkstring(L, 2);
  char *err = NULL;
  int rc = sqlite3_exec(c->h, sql, NULL, NULL, &err);
  if (rc != SQLITE_OK) {
    lua_pushnil(L);
    lua_pushfstring(L, "db exec: %s", err ? err : sqlite3_errmsg(c->h));
    sqlite3_free(err);
    return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}

static int l_query(lua_State *L) {
  DBConn *c = check_conn(L);
  size_t len;
  const char *sql = luaL_checklstring(L, 2, &len);
  /* Raise on a bad params argument before a statement is handed out, so the
   * error cannot leave a cache slot marked busy. */
  if (!lua_isnoneornil(L, 3)) luaL_checktype(L, 3, LUA_TTABLE);
  sqlite3_stmt *stmt;
  if (stmt_acquire(c, sql, len, &stmt) != SQLITE_OK) return fail(L, c->h, "prepare");
  if (!stmt) {
    lua_pushnil(L);
    lua_pushliteral(L, "db prepare: no SQL statement");
    return 2;
  }
  if (bind_params(L, stmt, 3) != SQLITE_OK) {
    /* read the message first: the reset in release overwrites it */
    lua_pushnil(L);
    lua_pushfstring(L, "db bind: %s", sqlite3_errmsg(c->h));
    stmt_release(c, stmt);
    return 2;
  }

  lua_newtable(L); /* rows */
  int nrow = 0, ncol = 0, rc;
  while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
    /* Count columns after the first step, not before: a cached statement
     * re-prepares inside step when the schema changed since it was cached,
     * and a SELECT * can come back wider than it was. */
    if (nrow == 0) ncol = sqlite3_column_count(stmt);
    lua_newtable(L); /* row */
    for (int i = 0; i < ncol; i++) {
      push_column(L, stmt, i);
      lua_setfield(L, -2, sqlite3_column_name(stmt, i));
    }
    lua_rawseti(L, -2, ++nrow);
  }
  if (rc != SQLITE_DONE) {
    lua_pop(L, 1);
    lua_pushnil(L);
    lua_pushfstring(L, "db step: %s", sqlite3_errmsg(c->h));
    stmt_release(c, stmt);
    return 2;
  }
  stmt_release(c, stmt);
  return 1;
}

static int l_run(lua_State *L) {
  DBConn *c = check_conn(L);
  size_t len;
  const char *sql = luaL_checklstring(L, 2, &len);
  /* Raise on a bad params argument before a statement is handed out, so the
   * error cannot leave a cache slot marked busy. */
  if (!lua_isnoneornil(L, 3)) luaL_checktype(L, 3, LUA_TTABLE);
  sqlite3_stmt *stmt;
  if (stmt_acquire(c, sql, len, &stmt) != SQLITE_OK) return fail(L, c->h, "prepare");
  if (!stmt) {
    lua_pushnil(L);
    lua_pushliteral(L, "db prepare: no SQL statement");
    return 2;
  }
  if (bind_params(L, stmt, 3) != SQLITE_OK) {
    /* read the message first: the reset in release overwrites it */
    lua_pushnil(L);
    lua_pushfstring(L, "db bind: %s", sqlite3_errmsg(c->h));
    stmt_release(c, stmt);
    return 2;
  }
  int rc;
  while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) { /* drain any rows */ }
  if (rc != SQLITE_DONE) {
    lua_pushnil(L);
    lua_pushfstring(L, "db step: %s", sqlite3_errmsg(c->h));
    stmt_release(c, stmt);
    return 2;
  }
  /* read both before anything that allocates: a GC finalizer run by an
   * allocation could write through this connection and move them */
  lua_Integer changes = sqlite3_changes(c->h);
  lua_Integer rowid = (lua_Integer)sqlite3_last_insert_rowid(c->h);
  stmt_release(c, stmt);
  lua_createtable(L, 0, 2);
  lua_pushinteger(L, changes);
  lua_setfield(L, -2, "changes");
  lua_pushinteger(L, rowid);
  lua_setfield(L, -2, "rowid");
  return 1;
}

static int l_stats(lua_State *L) {
  DBConn *c = check_conn(L);
  lua_createtable(L, 0, 3);
  lua_pushinteger(L, c->prepares);
  lua_setfield(L, -2, "prepares");
  lua_pushinteger(L, c->hits);
  lua_setfield(L, -2, "hits");
  lua_pushinteger(L, c->n);
  lua_setfield(L, -2, "cached");
  return 1;
}

static int l_close(lua_State *L) {
  DBConn *c = (DBConn *)luaL_checkudata(L, 1, API_TYPE_DB);
  if (!c->h) { lua_pushboolean(L, 1); return 1; }
  sqlite3 *h = c->h;
  c->h = NULL;
  cache_clear(c);
#ifndef __wasi__   /* the step core has no credentials, and no lauth.c */
  boggart_auth_store_closing(h);   /* src/lauth.c may have it for the credential registry */
#endif
  int rc = sqlite3_close(h);
  if (rc == SQLITE_OK) { lua_pushboolean(L, 1); return 1; }
  /* Something still holds a statement (one of ours in flight, or another C
   * module's). close_v2 lets the last finalize free the handle instead of
   * leaking it. */
  lua_pushnil(L);
  lua_pushfstring(L, "db close: %s", sqlite3_errmsg(h));
  sqlite3_close_v2(h);
  return 2;
}

static const luaL_Reg conn_methods[] = {
  {"exec", l_exec},
  {"query", l_query},
  {"run", l_run},
  {"stats", l_stats},
  {"serialize", l_serialize},
  {"close", l_close},
  {"__gc", l_close},
  {NULL, NULL},
};

/* db.memory() -> used, peak: bytes SQLite holds across every connection in
 * the process (its own allocator counters), for /perf's memory by
 * subsystem. The Lua heap tags cannot see these: SQLite mallocs natively. */
static int l_memory(lua_State *L) {
  lua_pushinteger(L, (lua_Integer)sqlite3_memory_used());
  lua_pushinteger(L, (lua_Integer)sqlite3_memory_highwater(0));
  return 2;
}

static const luaL_Reg db_lib[] = {
  {"open", l_open},
  {"memory", l_memory},
  {"deserialize", l_deserialize},
  {NULL, NULL},
};

int luaopen_boggart_db(lua_State *L) {
  luaL_newmetatable(L, API_TYPE_DB);
  luaL_setfuncs(L, conn_methods, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index"); /* mt.__index = mt */
  lua_pop(L, 1);

  luaL_newlib(L, db_lib);
  return 1;
}
