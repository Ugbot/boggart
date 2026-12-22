/* lbb.c -- the shared blackboard's store operations (bog.repo:bb_*, work_*).
 *
 * The blackboard is coordination state that every agent reads and writes:
 * versioned facts and work items here, claims/leases in lua/claims.lua's
 * file_claims table. It lives in the store rather than in a process's memory
 * because "every agent" means the worker threads of one process AND every
 * other boggart process on the machine (bmux agents, Studio, a CLI). SQLite is
 * the reader/writer lock: WAL lets readers run beside the single writer, and
 * each write below is ONE statement, which takes the write lock before it
 * reads, so a compare-and-set or a take cannot interleave with another
 * process's. That is the whole correctness argument; no step here reads in one
 * statement and writes in another.
 *
 *   r:bb_put(key, value|nil, expect|nil, writer, now) -> version | nil, current
 *   r:bb_get(key)                -> value|nil, version, writer, updated, seq
 *   r:bb_list(prefix)            -> { {key, value, version, writer, updated, seq} }
 *   r:bb_changes(since, prefix, limit) -> { rows incl. deletions }, last_seq
 *   r:bb_seq()                   -> the latest change seq (a watcher's start)
 *   r:work_add(id, payload, queue, priority, deps, now) -> true | nil, "exists"
 *   r:work_take(owner, ttl, queue, now, prefix) -> item | nil
 *   r:work_done(id, owner, result, now) -> true | nil
 *   r:work_fail(id, owner, why, retry, now) -> true | nil
 *   r:work_renew(id, owner, ttl, now) -> lease_until | nil
 *   r:work_get(id) -> item (with deps) | nil
 *   r:work_list(queue, prefix) -> { items }
 *   r:work_cancel(queue, now)    -> n  (open items of the queue -> cancelled)
 *   r:work_forget(queue, all)    -> n  (delete its items nobody holds; all: every one)
 *
 * A queue forgotten while items are still held is remembered in bb_work_gone:
 * its held items are not handed on when their lease runs out, and they leave
 * the board when their holder reports (done or fail) or the lease expires.
 * Without that, an item a worker in another process finished after its group
 * was cancelled stayed on the board for good.
 *
 * Values are opaque strings; lua/bb.lua encodes Lua values as JSON. `now` is
 * seconds and passed in so a test can step past a lease without sleeping.
 */
#include <string.h>
#include <time.h>
#include <limits.h>

#include "lrepo.h"

/* Deleting a fact leaves a tombstone (value NULL) and bumps its version, so a
 * compare-and-set taken against the old value fails rather than succeeding
 * against a re-created key that merely restarted at version 1. */
static const char *BB_SCHEMA =
  "CREATE TABLE IF NOT EXISTS bb_facts ("
  "  key TEXT PRIMARY KEY,"
  "  value BLOB,"                          /* NULL: deleted (tombstone) */
  "  version INTEGER NOT NULL,"
  "  seq INTEGER NOT NULL,"                /* store-wide change order, for watchers */
  "  writer TEXT NOT NULL DEFAULT '',"
  "  updated INTEGER NOT NULL);"
  "CREATE INDEX IF NOT EXISTS bb_facts_seq ON bb_facts(seq);"
  "CREATE TABLE IF NOT EXISTS bb_work ("
  "  id TEXT PRIMARY KEY,"
  "  queue TEXT NOT NULL DEFAULT '',"
  "  payload BLOB,"
  "  status TEXT NOT NULL DEFAULT 'open'," /* open | claimed | done | failed | cancelled */
  "  priority INTEGER NOT NULL DEFAULT 0,"
  "  owner TEXT NOT NULL DEFAULT '',"
  "  lease_until INTEGER NOT NULL DEFAULT 0,"
  "  attempts INTEGER NOT NULL DEFAULT 0,"
  "  result BLOB,"
  "  created INTEGER NOT NULL,"
  "  updated INTEGER NOT NULL);"
  "CREATE INDEX IF NOT EXISTS bb_work_ready ON bb_work(status, queue, priority);"
  "CREATE TABLE IF NOT EXISTS bb_work_deps ("
  "  id TEXT NOT NULL, dep TEXT NOT NULL, PRIMARY KEY (id, dep));"
  "CREATE INDEX IF NOT EXISTS bb_work_deps_dep ON bb_work_deps(dep);"
  /* Queues forgotten while some of their items were still held: nobody waits
   * for those items any more, so they are never handed on, and each one leaves
   * the board as soon as its holder reports or its lease runs out. */
  "CREATE TABLE IF NOT EXISTS bb_work_gone (queue TEXT PRIMARY KEY);";

static int bfail(lua_State *L, sqlite3 *h, const char *ctx) {
  return luaL_error(L, "repo %s: %s", ctx, sqlite3_errmsg(h));
}

static RepoSqlite *bb_repo(lua_State *L) {
  RepoSqlite *r = repo_check_sqlite(L);
  if (!r->bb_ready) {
    char *err = NULL;
    if (sqlite3_exec(r->h, BB_SCHEMA, NULL, NULL, &err) != SQLITE_OK) {
      lua_pushfstring(L, "repo bb schema: %s", err ? err : "?");
      sqlite3_free(err);
      lua_error(L);
      return NULL;
    }
    r->bb_ready = 1;
  }
  return r;
}

static sqlite3_stmt *prep(lua_State *L, RepoSqlite *r, const char *sql, const char *ctx) {
  sqlite3_stmt *st = NULL;
  if (sqlite3_prepare_v2(r->h, sql, -1, &st, NULL) != SQLITE_OK) bfail(L, r->h, ctx);
  return st;
}

static sqlite3_int64 opt_now(lua_State *L, int idx) {
  return lua_isnoneornil(L, idx) ? (sqlite3_int64)time(NULL) : (sqlite3_int64)luaL_checkinteger(L, idx);
}

static void bind_lstr(lua_State *L, sqlite3_stmt *st, int col, int idx) {
  size_t n;
  const char *s = lua_tolstring(L, idx, &n);
  luaL_argcheck(L, n <= INT_MAX, idx, "value too large");
  sqlite3_bind_text(st, col, s, (int)n, SQLITE_TRANSIENT);
}

/* bind arg `idx` as text, or NULL when it is nil */
static void bind_opt(lua_State *L, sqlite3_stmt *st, int col, int idx) {
  if (lua_isnoneornil(L, idx)) sqlite3_bind_null(st, col);
  else { luaL_checkstring(L, idx); bind_lstr(L, st, col, idx); }
}

/* The current row as a table of column -> value; NULL columns are left out. */
static void push_row(lua_State *L, sqlite3_stmt *st) {
  int n = sqlite3_column_count(st);
  lua_createtable(L, 0, n);
  for (int i = 0; i < n; i++) {
    switch (sqlite3_column_type(st, i)) {
    case SQLITE_NULL: continue;
    case SQLITE_INTEGER: lua_pushinteger(L, (lua_Integer)sqlite3_column_int64(st, i)); break;
    default: {
      const char *v = (const char *)sqlite3_column_blob(st, i);
      lua_pushlstring(L, v ? v : "", (size_t)sqlite3_column_bytes(st, i));
    }
    }
    lua_setfield(L, -2, sqlite3_column_name(st, i));
  }
}

/* Step a statement that returns at most one row; push it or nil. */
static int step_one(lua_State *L, RepoSqlite *r, sqlite3_stmt *st, const char *ctx) {
  int rc = sqlite3_step(st);
  if (rc == SQLITE_ROW) {
    push_row(L, st);
    rc = sqlite3_step(st); /* drain so a RETURNING statement completes */
  } else {
    lua_pushnil(L);
  }
  sqlite3_finalize(st);
  if (rc != SQLITE_DONE) return bfail(L, r->h, ctx);
  return 1;
}

static sqlite3_int64 fact_version(lua_State *L, RepoSqlite *r, int kidx) {
  sqlite3_stmt *st = prep(L, r, "SELECT version FROM bb_facts WHERE key=?", "bb version prepare");
  bind_lstr(L, st, 1, kidx);
  sqlite3_int64 v = 0;
  if (sqlite3_step(st) == SQLITE_ROW) v = sqlite3_column_int64(st, 0);
  sqlite3_finalize(st);
  return v;
}

/* ---- facts --------------------------------------------------------------- */

#define NEXT_SEQ "(SELECT COALESCE(MAX(seq),0)+1 FROM bb_facts)"

static int bb_put(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  luaL_checkstring(L, 2);
  int has_expect = !lua_isnoneornil(L, 4);
  lua_Integer expect = has_expect ? luaL_checkinteger(L, 4) : 0;
  sqlite3_int64 now = opt_now(L, 6);
  const char *sql;
  if (!has_expect)
    sql = "INSERT INTO bb_facts(key,value,version,seq,writer,updated) VALUES(?1,?2,1," NEXT_SEQ ",?3,?4) "
          "ON CONFLICT(key) DO UPDATE SET value=excluded.value, version=bb_facts.version+1, "
          "seq=excluded.seq, writer=excluded.writer, updated=excluded.updated RETURNING version";
  else if (expect == 0)
    sql = "INSERT INTO bb_facts(key,value,version,seq,writer,updated) VALUES(?1,?2,1," NEXT_SEQ ",?3,?4) "
          "ON CONFLICT(key) DO NOTHING RETURNING version";
  else
    sql = "UPDATE bb_facts SET value=?2, version=version+1, seq=" NEXT_SEQ ", writer=?3, updated=?4 "
          "WHERE key=?1 AND version=?5 RETURNING version";
  sqlite3_stmt *st = prep(L, r, sql, "bb_put prepare");
  bind_lstr(L, st, 1, 2);
  bind_opt(L, st, 2, 3);
  if (lua_isnoneornil(L, 5)) sqlite3_bind_text(st, 3, "", 0, SQLITE_STATIC);
  else { luaL_checkstring(L, 5); bind_lstr(L, st, 3, 5); }
  sqlite3_bind_int64(st, 4, now);
  if (has_expect && expect != 0) sqlite3_bind_int64(st, 5, (sqlite3_int64)expect);
  int rc = sqlite3_step(st);
  sqlite3_int64 v = rc == SQLITE_ROW ? sqlite3_column_int64(st, 0) : 0;
  if (rc == SQLITE_ROW) rc = sqlite3_step(st);
  sqlite3_finalize(st);
  if (rc != SQLITE_DONE) return bfail(L, r->h, "bb_put step");
  if (v > 0) { lua_pushinteger(L, (lua_Integer)v); return 1; }
  /* refused: report the version that won, so the caller can re-read and retry */
  lua_pushnil(L);
  lua_pushinteger(L, (lua_Integer)fact_version(L, r, 2));
  return 2;
}

static int bb_get(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  luaL_checkstring(L, 2);
  sqlite3_stmt *st = prep(L, r, "SELECT value,version,writer,updated,seq FROM bb_facts WHERE key=?",
                          "bb_get prepare");
  bind_lstr(L, st, 1, 2);
  int rc = sqlite3_step(st);
  if (rc == SQLITE_ROW) {
    if (sqlite3_column_type(st, 0) == SQLITE_NULL) lua_pushnil(L);
    else {
      const char *v = (const char *)sqlite3_column_blob(st, 0);
      lua_pushlstring(L, v ? v : "", (size_t)sqlite3_column_bytes(st, 0));
    }
    lua_pushinteger(L, (lua_Integer)sqlite3_column_int64(st, 1));
    lua_pushstring(L, (const char *)sqlite3_column_text(st, 2));
    lua_pushinteger(L, (lua_Integer)sqlite3_column_int64(st, 3));
    lua_pushinteger(L, (lua_Integer)sqlite3_column_int64(st, 4));
    sqlite3_finalize(st);
    return 5;
  }
  sqlite3_finalize(st);
  if (rc != SQLITE_DONE) return bfail(L, r->h, "bb_get step");
  lua_pushnil(L);
  lua_pushinteger(L, 0);
  return 2;
}

/* substr() rather than LIKE so a prefix holding % or _ means itself */
#define PREFIX_WHERE "(?1 IS NULL OR substr(key,1,length(?1))=?1)"

static int collect(lua_State *L, RepoSqlite *r, sqlite3_stmt *st, const char *ctx) {
  lua_newtable(L);
  int n = 0, rc;
  while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
    push_row(L, st);
    lua_rawseti(L, -2, ++n);
  }
  sqlite3_finalize(st);
  if (rc != SQLITE_DONE) return bfail(L, r->h, ctx);
  return 1;
}

static int bb_list(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  sqlite3_stmt *st = prep(L, r,
    "SELECT key,value,version,writer,updated,seq FROM bb_facts "
    "WHERE value IS NOT NULL AND " PREFIX_WHERE " ORDER BY key", "bb_list prepare");
  bind_opt(L, st, 1, 2);
  return collect(L, r, st, "bb_list step");
}

/* Facts changed after `since` in change order, deletions included (no value),
 * and the last seq seen -- the cursor a watcher passes next time. */
static int bb_changes(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  lua_Integer since = luaL_optinteger(L, 2, 0);
  lua_Integer limit = luaL_optinteger(L, 4, 1000);
  sqlite3_stmt *st = prep(L, r,
    "SELECT key,value,version,writer,updated,seq FROM bb_facts "
    "WHERE seq>?2 AND " PREFIX_WHERE " ORDER BY seq LIMIT ?3", "bb_changes prepare");
  bind_opt(L, st, 1, 3);
  sqlite3_bind_int64(st, 2, (sqlite3_int64)since);
  sqlite3_bind_int64(st, 3, (sqlite3_int64)limit);
  collect(L, r, st, "bb_changes step");
  lua_Integer last = since;
  lua_Integer n = luaL_len(L, -1);
  if (n > 0) {
    lua_geti(L, -1, n);
    lua_getfield(L, -1, "seq");
    last = lua_tointeger(L, -1);
    lua_pop(L, 2);
  }
  lua_pushinteger(L, last);
  return 2;
}

static int bb_seq(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  sqlite3_stmt *st = prep(L, r, "SELECT COALESCE(MAX(seq),0) FROM bb_facts", "bb_seq prepare");
  int rc = sqlite3_step(st);
  sqlite3_int64 v = rc == SQLITE_ROW ? sqlite3_column_int64(st, 0) : 0;
  sqlite3_finalize(st);
  if (rc != SQLITE_ROW) return bfail(L, r->h, "bb_seq step");
  lua_pushinteger(L, (lua_Integer)v);
  return 1;
}

/* ---- work items ---------------------------------------------------------- */

static int savepoint(RepoSqlite *r, const char *sql) {
  return sqlite3_exec(r->h, sql, NULL, NULL, NULL);
}

/* A forgotten queue with nothing left in it needs no marker. */
#define GONE_EMPTY "DELETE FROM bb_work_gone WHERE NOT EXISTS (SELECT 1 FROM bb_work w WHERE w.queue=bb_work_gone.queue)"

/* Most boards never forget a held item; one indexed probe keeps the cleanup
 * off the take and finish paths for them. */
static int has_gone(RepoSqlite *r) {
  sqlite3_stmt *st = NULL;
  if (sqlite3_prepare_v2(r->h, "SELECT 1 FROM bb_work_gone LIMIT 1", -1, &st, NULL) != SQLITE_OK) return 1;
  int found = sqlite3_step(st) == SQLITE_ROW;
  sqlite3_finalize(st);
  return found;
}

static int exec_id(RepoSqlite *r, const char *sql, lua_State *L, int idx) {
  sqlite3_stmt *st = NULL;
  int rc = sqlite3_prepare_v2(r->h, sql, -1, &st, NULL);
  if (rc != SQLITE_OK) return rc;
  bind_lstr(L, st, 1, idx);
  rc = sqlite3_step(st);
  sqlite3_finalize(st);
  return rc == SQLITE_DONE ? SQLITE_OK : rc;
}

/* Items of forgotten queues whose lease ran out: their holder is presumed dead
 * and nobody waits for the outcome, so they go rather than being handed on. */
static int sweep_gone(RepoSqlite *r, sqlite3_int64 now) {
  static const char *const sql[] = {
    "DELETE FROM bb_work_deps WHERE id IN (SELECT w.id FROM bb_work w JOIN bb_work_gone g "
    "ON g.queue=w.queue WHERE w.status<>'claimed' OR w.lease_until<=?1)",
    "DELETE FROM bb_work WHERE queue IN (SELECT queue FROM bb_work_gone) "
    "AND (status<>'claimed' OR lease_until<=?1)",
    GONE_EMPTY,
  };
  if (!has_gone(r)) return SQLITE_OK;
  if (savepoint(r, "SAVEPOINT bb_work_sweep") != SQLITE_OK) return SQLITE_ERROR;
  for (size_t i = 0; i < sizeof sql / sizeof sql[0]; i++) {
    sqlite3_stmt *st = NULL;
    int rc = sqlite3_prepare_v2(r->h, sql[i], -1, &st, NULL);
    if (rc == SQLITE_OK) {
      if (i < 2) sqlite3_bind_int64(st, 1, now);
      rc = sqlite3_step(st) == SQLITE_DONE ? SQLITE_OK : SQLITE_ERROR;
    }
    sqlite3_finalize(st);
    if (rc != SQLITE_OK) {
      savepoint(r, "ROLLBACK TO bb_work_sweep"); savepoint(r, "RELEASE bb_work_sweep");
      return rc;
    }
  }
  return savepoint(r, "RELEASE bb_work_sweep");
}

static int work_add(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  luaL_checkstring(L, 2);
  if (!lua_isnoneornil(L, 3)) luaL_checkstring(L, 3);
  if (!lua_isnoneornil(L, 4)) luaL_checkstring(L, 4);
  lua_Integer prio = luaL_optinteger(L, 5, 0);
  if (!lua_isnoneornil(L, 6)) luaL_checktype(L, 6, LUA_TTABLE);
  sqlite3_int64 now = opt_now(L, 7);
  /* Probed before the transaction opens, as sweep_gone does: a read inside
   * it would make the first write an upgrade, and in WAL an upgrade after
   * another process committed fails at once with "database is locked",
   * without waiting out the busy timeout (several processes posting work
   * lost items under load, BTEST-38). Opened with a write, the transaction
   * waits for the lock like any single write. */
  int gone = !lua_isnoneornil(L, 4) && has_gone(r);
  /* item and its dependencies land together or not at all */
  if (savepoint(r, "SAVEPOINT bb_work_add") != SQLITE_OK) return bfail(L, r->h, "work_add begin");
  sqlite3_stmt *st = NULL;
  /* Posting to a forgotten queue's name starts a new group: the old group's
   * leftover held items would otherwise count as part of it. */
  if (gone) {
    if (exec_id(r, "DELETE FROM bb_work_deps WHERE id IN (SELECT w.id FROM bb_work w "
                   "JOIN bb_work_gone g ON g.queue=w.queue WHERE w.queue=?1)", L, 4) != SQLITE_OK ||
        exec_id(r, "DELETE FROM bb_work WHERE queue=?1 AND queue IN (SELECT queue FROM bb_work_gone)",
                L, 4) != SQLITE_OK ||
        exec_id(r, "DELETE FROM bb_work_gone WHERE queue=?1", L, 4) != SQLITE_OK) goto fail;
  }
  if (sqlite3_prepare_v2(r->h,
        "INSERT INTO bb_work(id,queue,payload,priority,created,updated) VALUES(?1,COALESCE(?2,''),?3,?4,?5,?5) "
        "ON CONFLICT(id) DO NOTHING", -1, &st, NULL) != SQLITE_OK) goto fail;
  bind_lstr(L, st, 1, 2);
  bind_opt(L, st, 2, 4);
  bind_opt(L, st, 3, 3);
  sqlite3_bind_int64(st, 4, (sqlite3_int64)prio);
  sqlite3_bind_int64(st, 5, now);
  if (sqlite3_step(st) != SQLITE_DONE) goto fail;
  sqlite3_finalize(st); st = NULL;
  if (sqlite3_changes(r->h) == 0) {
    savepoint(r, "ROLLBACK TO bb_work_add"); savepoint(r, "RELEASE bb_work_add");
    lua_pushnil(L);
    lua_pushliteral(L, "exists");
    return 2;
  }
  if (!lua_isnoneornil(L, 6)) {
    lua_Integer n = luaL_len(L, 6);
    for (lua_Integer i = 1; i <= n; i++) {
      lua_geti(L, 6, i);
      if (!lua_isstring(L, -1)) {
        lua_pop(L, 1);
        savepoint(r, "ROLLBACK TO bb_work_add"); savepoint(r, "RELEASE bb_work_add");
        return luaL_error(L, "work_add: dependency %d is not an id", (int)i);
      }
      if (sqlite3_prepare_v2(r->h, "INSERT OR IGNORE INTO bb_work_deps(id,dep) VALUES(?,?)",
                             -1, &st, NULL) != SQLITE_OK) { lua_pop(L, 1); goto fail; }
      bind_lstr(L, st, 1, 2);
      bind_lstr(L, st, 2, -1);
      lua_pop(L, 1);
      if (sqlite3_step(st) != SQLITE_DONE) goto fail;
      sqlite3_finalize(st); st = NULL;
    }
  }
  if (savepoint(r, "RELEASE bb_work_add") != SQLITE_OK) goto fail;
  lua_pushboolean(L, 1);
  return 1;
fail:
  lua_pushfstring(L, "repo work_add: %s", sqlite3_errmsg(r->h));
  if (st) sqlite3_finalize(st);
  savepoint(r, "ROLLBACK TO bb_work_add"); savepoint(r, "RELEASE bb_work_add");
  return lua_error(L);
}

/* Take the best ready item: open, or claimed under a lease that ran out (its
 * taker is presumed dead), with every dependency done. One UPDATE, so two
 * takers in any two processes can never both get the same item: the second
 * one's subquery runs after the first one's write and no longer sees it. */
static int work_take(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  luaL_checkstring(L, 2);
  lua_Integer ttl = luaL_checkinteger(L, 3);
  luaL_argcheck(L, ttl > 0, 3, "ttl must be positive");
  sqlite3_int64 now = opt_now(L, 5);
  if (sweep_gone(r, now) != SQLITE_OK) return bfail(L, r->h, "work_take sweep");
  sqlite3_stmt *st = prep(L, r,
    "UPDATE bb_work SET status='claimed', owner=?1, lease_until=?2+?3, attempts=attempts+1, updated=?2 "
    "WHERE id=(SELECT w.id FROM bb_work w "
    "  WHERE (w.status='open' OR (w.status='claimed' AND w.lease_until<=?2 "
    "         AND w.queue NOT IN (SELECT queue FROM bb_work_gone))) "
    "    AND (?4 IS NULL OR w.queue=?4) "
    "    AND (?5 IS NULL OR substr(w.queue,1,length(?5))=?5) "
    "    AND NOT EXISTS (SELECT 1 FROM bb_work_deps d LEFT JOIN bb_work x ON x.id=d.dep "
    "                    WHERE d.id=w.id AND (x.status IS NULL OR x.status<>'done')) "
    "  ORDER BY w.priority DESC, w.created, w.rowid LIMIT 1) "
    "RETURNING id,queue,payload,status,owner,lease_until,attempts,priority",
    "work_take prepare");
  bind_lstr(L, st, 1, 2);
  sqlite3_bind_int64(st, 2, now);
  sqlite3_bind_int64(st, 3, (sqlite3_int64)ttl);
  bind_opt(L, st, 4, 4);
  bind_opt(L, st, 5, 6);
  return step_one(L, r, st, "work_take step");
}

/* Finishing needs the item still to be ours: if our lease ran out and another
 * worker took it over, our late result is refused, so an item completes once. */
static int finish(lua_State *L, const char *sql, const char *ctx, int now_idx) {
  RepoSqlite *r = bb_repo(L);
  luaL_checkstring(L, 2);
  luaL_checkstring(L, 3);
  if (!lua_isnoneornil(L, 4)) luaL_checkstring(L, 4);
  sqlite3_stmt *st = prep(L, r, sql, ctx);
  bind_lstr(L, st, 1, 2);
  bind_lstr(L, st, 2, 3);
  bind_opt(L, st, 3, 4);
  sqlite3_bind_int64(st, 4, opt_now(L, now_idx));
  int rc = sqlite3_step(st);
  sqlite3_finalize(st);
  if (rc != SQLITE_DONE) return bfail(L, r->h, ctx);
  if (sqlite3_changes(r->h) != 1) { lua_pushnil(L); return 1; }
  /* The report is accepted (the holder learns its result counted), but if the
   * item's queue was forgotten nobody will read it: drop it now. */
  if (has_gone(r)) {
    if (exec_id(r, "DELETE FROM bb_work_deps WHERE id=?1 AND EXISTS (SELECT 1 FROM bb_work w "
                   "JOIN bb_work_gone g ON g.queue=w.queue WHERE w.id=?1)", L, 2) != SQLITE_OK ||
        exec_id(r, "DELETE FROM bb_work WHERE id=?1 AND queue IN (SELECT queue FROM bb_work_gone)",
                L, 2) != SQLITE_OK ||
        sqlite3_exec(r->h, GONE_EMPTY, NULL, NULL, NULL) != SQLITE_OK)
      return bfail(L, r->h, ctx);
  }
  lua_pushboolean(L, 1);
  return 1;
}

static int work_done(lua_State *L) {
  return finish(L, "UPDATE bb_work SET status='done', result=?3, lease_until=0, updated=?4 "
                   "WHERE id=?1 AND owner=?2 AND status='claimed'", "work_done", 5);
}

static int work_fail(lua_State *L) {
  if (lua_toboolean(L, 5))
    return finish(L, "UPDATE bb_work SET status='open', owner='', result=?3, lease_until=0, updated=?4 "
                     "WHERE id=?1 AND owner=?2 AND status='claimed'", "work_fail", 6);
  return finish(L, "UPDATE bb_work SET status='failed', result=?3, lease_until=0, updated=?4 "
                   "WHERE id=?1 AND owner=?2 AND status='claimed'", "work_fail", 6);
}

static int work_renew(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  luaL_checkstring(L, 2);
  luaL_checkstring(L, 3);
  lua_Integer ttl = luaL_checkinteger(L, 4);
  luaL_argcheck(L, ttl > 0, 4, "ttl must be positive");
  sqlite3_stmt *st = prep(L, r,
    "UPDATE bb_work SET lease_until=?3+?4, updated=?3 WHERE id=?1 AND owner=?2 AND status='claimed' "
    "RETURNING lease_until", "work_renew prepare");
  bind_lstr(L, st, 1, 2);
  bind_lstr(L, st, 2, 3);
  sqlite3_bind_int64(st, 3, opt_now(L, 5));
  sqlite3_bind_int64(st, 4, (sqlite3_int64)ttl);
  step_one(L, r, st, "work_renew step");
  if (lua_istable(L, -1)) lua_getfield(L, -1, "lease_until");
  return 1;
}

#define WORK_COLS "id,queue,payload,status,priority,owner,lease_until,attempts,result,created,updated"

static int work_get(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  luaL_checkstring(L, 2);
  sqlite3_stmt *st = prep(L, r, "SELECT " WORK_COLS " FROM bb_work WHERE id=?", "work_get prepare");
  bind_lstr(L, st, 1, 2);
  step_one(L, r, st, "work_get step");
  if (lua_isnil(L, -1)) return 1;
  st = prep(L, r, "SELECT dep FROM bb_work_deps WHERE id=? ORDER BY dep", "work_get deps prepare");
  bind_lstr(L, st, 1, 2);
  lua_newtable(L);
  int n = 0, rc;
  while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
    lua_pushstring(L, (const char *)sqlite3_column_text(st, 0));
    lua_rawseti(L, -2, ++n);
  }
  sqlite3_finalize(st);
  if (rc != SQLITE_DONE) return bfail(L, r->h, "work_get deps step");
  lua_setfield(L, -2, "deps");
  return 1;
}

static int work_list(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  sqlite3_stmt *st = prep(L, r, "SELECT " WORK_COLS " FROM bb_work WHERE (?1 IS NULL OR queue=?1) "
                                "AND (?2 IS NULL OR substr(queue,1,length(?2))=?2) "
                                "ORDER BY created, rowid", "work_list prepare");
  bind_opt(L, st, 1, 2);
  bind_opt(L, st, 2, 3);
  return collect(L, r, st, "work_list step");
}

/* A plan whose parent already failed must stop handing out its open items.
 * Claimed ones run on; their holders' results are simply not waited for. */
static int work_cancel(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  luaL_checkstring(L, 2);
  sqlite3_stmt *st = prep(L, r, "UPDATE bb_work SET status='cancelled', updated=?2 "
                                "WHERE queue=?1 AND status='open'", "work_cancel prepare");
  bind_lstr(L, st, 1, 2);
  sqlite3_bind_int64(st, 2, opt_now(L, 3));
  int rc = sqlite3_step(st);
  sqlite3_finalize(st);
  if (rc != SQLITE_DONE) return bfail(L, r->h, "work_cancel step");
  lua_pushinteger(L, sqlite3_changes(r->h));
  return 1;
}

/* Drop a finished queue so the board does not keep every plan's history. An
 * item still claimed stays (its holder may yet report) until it reports or its
 * lease runs out; its dependency rows go with the items, in one savepoint so a
 * crash leaves no orphans. */
static int work_forget(lua_State *L) {
  RepoSqlite *r = bb_repo(L);
  luaL_checkstring(L, 2);
  int all = lua_toboolean(L, 3);
  if (savepoint(r, "SAVEPOINT bb_work_forget") != SQLITE_OK) return bfail(L, r->h, "work_forget begin");
  sqlite3_stmt *st = NULL;
  if (sqlite3_prepare_v2(r->h,
        "DELETE FROM bb_work_deps WHERE id IN (SELECT id FROM bb_work WHERE queue=?1 AND (?2 OR status<>'claimed'))",
        -1, &st, NULL) != SQLITE_OK) goto fail;
  bind_lstr(L, st, 1, 2);
  sqlite3_bind_int(st, 2, all);
  if (sqlite3_step(st) != SQLITE_DONE) goto fail;
  sqlite3_finalize(st); st = NULL;
  if (sqlite3_prepare_v2(r->h, "DELETE FROM bb_work WHERE queue=?1 AND (?2 OR status<>'claimed')",
                         -1, &st, NULL) != SQLITE_OK) goto fail;
  bind_lstr(L, st, 1, 2);
  sqlite3_bind_int(st, 2, all);
  if (sqlite3_step(st) != SQLITE_DONE) goto fail;
  sqlite3_finalize(st); st = NULL;
  int n = sqlite3_changes(r->h);
  /* Held items stay for their holders; mark the queue so they leave when they
   * report or their lease runs out (see bb_work_gone). */
  if (sqlite3_prepare_v2(r->h,
        "INSERT OR IGNORE INTO bb_work_gone(queue) SELECT ?1 WHERE EXISTS (SELECT 1 FROM bb_work WHERE queue=?1)",
        -1, &st, NULL) != SQLITE_OK) goto fail;
  bind_lstr(L, st, 1, 2);
  if (sqlite3_step(st) != SQLITE_DONE) goto fail;
  sqlite3_finalize(st); st = NULL;
  if (sqlite3_exec(r->h, GONE_EMPTY, NULL, NULL, NULL) != SQLITE_OK) goto fail;
  if (savepoint(r, "RELEASE bb_work_forget") != SQLITE_OK) goto fail;
  lua_pushinteger(L, n);
  return 1;
fail:
  lua_pushfstring(L, "repo work_forget: %s", sqlite3_errmsg(r->h));
  if (st) sqlite3_finalize(st);
  savepoint(r, "ROLLBACK TO bb_work_forget"); savepoint(r, "RELEASE bb_work_forget");
  return lua_error(L);
}

const luaL_Reg repo_bb_methods[] = {
  {"bb_put", bb_put},
  {"bb_get", bb_get},
  {"bb_list", bb_list},
  {"bb_changes", bb_changes},
  {"bb_seq", bb_seq},
  {"work_add", work_add},
  {"work_take", work_take},
  {"work_done", work_done},
  {"work_fail", work_fail},
  {"work_renew", work_renew},
  {"work_get", work_get},
  {"work_list", work_list},
  {"work_cancel", work_cancel},
  {"work_forget", work_forget},
  {NULL, NULL},
};
