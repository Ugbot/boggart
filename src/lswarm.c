/* lswarm.c -- the swarm messaging layer: agent mailboxes and topics on the
 * fabric bus (src/lbus.c), plus a write-through journal to the shared SQLite
 * database. Agents are identified by integer id (their thread/session row id).
 * Payloads are opaque strings (the Lua layer JSON-encodes structured messages),
 * which keeps the journal trivial and makes every message durably serializable
 * and replayable.
 *
 *   swarm.attach(dbconn)              -- journal to the store's SQLite handle
 *   swarm.send(from, to, payload)     -- enqueue to one mailbox
 *   swarm.publish(from, topic, pay)   -> n   -- enqueue to every subscriber
 *   swarm.subscribe(id, topic) / swarm.unsubscribe(id, topic)
 *   swarm.recv(id)                    -> payload, journal_id | nil
 *   swarm.pending(id)                 -> count
 *   swarm.mark_processed(journal_id)  -- stamp processed_at (queued -> handled)
 *   swarm.redeliver()                 -> n   -- re-enqueue undelivered journal rows (resume)
 *
 * The journal row is the unit of durability: send/publish create rows with
 * processed_at NULL; a row is stamped processed only after the receiving agent
 * finishes the turn that consumed it. Resume = attach + redeliver().
 *
 * ---- one bus -----------------------------------------------------------------
 * There used to be a second, private bus here (its own mailbox and topic
 * lists), which meant /trace and every other bus subscriber could not see agent
 * traffic. Now:
 *   - an agent's mailbox is the bus work queue "agent.<id>.inbox"; the journal
 *     row id rides in the queue item's tag, so FIFO order and the id travel
 *     together;
 *   - a swarm topic T is a set of bus queue bindings "swarm.T" -> inbox;
 *   - every message that lands in an inbox is also published on the topic
 *     "agent.<id>.inbox" (only when someone is subscribed, so an untraced run
 *     pays one locked scan, not a copy).
 * Mailboxes stay unbounded, as before: the journal holds every message anyway,
 * and dropping a queued agent message would lose work, not telemetry.
 *
 * ---- threading ---------------------------------------------------------------
 * The bus is mutex-guarded, but the journal is not: g_db and the inline write
 * path belong to the main thread. lworker.c denies `swarm` to worker states for
 * that reason. Durable journal writes cross to the writer thread by ownership
 * transfer through the SPSC ring in jwriter.c.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "sqlite3.h"
#include "lua.h"
#include "lauxlib.h"
#include "ldb.h"
#include "jwriter.h"
#include "lbus.h"

static sqlite3 *g_db = NULL;

static void inbox_name(char *buf, size_t n, int id) { snprintf(buf, n, "agent.%d.inbox", id); }

static void topic_name(char *buf, size_t n, const char *t) { snprintf(buf, n, "swarm.%s", t); }

/* Enqueue one message into an agent's inbox and show it to bus observers. */
static void mbox_push(int id, const char *data, size_t len, sqlite3_int64 jid) {
  char q[48];
  inbox_name(q, sizeof q, id);
  bus_qpush(q, data, len, (int64_t)jid);
  if (bus_has(q)) bus_emit(q, data, len);
}

/* ---- journal ---------------------------------------------------------------
 * Journal rows are handed to the writer thread (jwriter.c) rather than written
 * inline: an fsync on the Lua thread would sit directly in the path of an
 * actor's turn, and the writer batches a burst of messages into one commit.
 *
 * The row id is allocated here rather than taken from SQLite's rowid, so
 * swarm.send() can still return an id immediately without waiting for the
 * write. If the writer is not running (start failed, or tests that never
 * attach) everything falls back to the original inline path.
 */
static sqlite3_int64 journal_write(int from, int to, int has_to, const char *topic_s,
                                   const char *kind, const char *payload, size_t plen,
                                   int processed);

static sqlite3_int64 journal_insert(int from, int to, int has_to, const char *topic_s,
                                    const char *kind, const char *payload, size_t plen,
                                    int processed) {
  if (!g_db) return -1;

  int64_t id = jwriter_running() ? jwriter_next_id(g_db) : -1;
  if (id >= 0) {
    jw_rec r;
    memset(&r, 0, sizeof(r));
    r.kind = JW_INSERT;
    r.id = id;
    r.ts = (int64_t)time(NULL);
    r.from_id = from;
    r.to_id = to;
    r.has_to = has_to;
    r.kind_s = kind; /* always a static literal from the call sites below */
    r.processed = processed;
    if (topic_s) r.topic = strdup(topic_s);
    if (payload) {
      r.payload = (char *)malloc(plen ? plen : 1);
      if (r.payload) { memcpy(r.payload, payload, plen); r.plen = plen; }
    }
    if (jwriter_push(&r) == 0) return (sqlite3_int64)r.id; /* ownership moved */
    free(r.topic);
    free(r.payload); /* push refused: fall through and write inline */
  }
  return journal_write(from, to, has_to, topic_s, kind, payload, plen, processed);
}

static sqlite3_int64 journal_write(int from, int to, int has_to, const char *topic_s,
                                   const char *kind, const char *payload, size_t plen,
                                   int processed) {
  if (!g_db) return -1;
  sqlite3_stmt *st;
  const char *sql =
    "INSERT INTO journal(ts,from_id,to_id,topic,kind,payload,processed_at,id) "
    "VALUES(?,?,?,?,?,?,?,?)";
  /* Never SQLite's own next id: it can lie in a range another process holds.
   * A database without the ranges (not a Boggart store) has no such process. */
  int64_t id = jwriter_reserve(g_db, 1);
  if (sqlite3_prepare_v2(g_db, sql, -1, &st, NULL) != SQLITE_OK) return -1;
  if (id >= 0) sqlite3_bind_int64(st, 8, id);
  sqlite3_int64 t = (sqlite3_int64)time(NULL);
  sqlite3_bind_int64(st, 1, t);
  sqlite3_bind_int(st, 2, from);
  if (has_to) sqlite3_bind_int(st, 3, to); else sqlite3_bind_null(st, 3);
  if (topic_s) sqlite3_bind_text(st, 4, topic_s, -1, SQLITE_TRANSIENT); else sqlite3_bind_null(st, 4);
  sqlite3_bind_text(st, 5, kind, -1, SQLITE_TRANSIENT);
  if (payload) sqlite3_bind_text(st, 6, payload, (int)plen, SQLITE_TRANSIENT); else sqlite3_bind_null(st, 6);
  if (processed) sqlite3_bind_int64(st, 7, t); else sqlite3_bind_null(st, 7);
  sqlite3_step(st);
  sqlite3_int64 rid = sqlite3_last_insert_rowid(g_db);
  sqlite3_finalize(st);
  return rid;
}

/* ---- Lua entry points ---- */
static int l_attach(lua_State *L) {
  g_db = boggart_db_handle(L, 1);
  /* Start the journal writer on the same file. sqlite3_db_filename gives the
   * path the caller already opened, so the writer never needs it passed in.
   * An in-memory or temp database yields an empty name; there is nothing for a
   * second connection to attach to, so we stay on the inline path. */
  if (g_db) {
    const char *path = sqlite3_db_filename(g_db, "main");
    if (path && *path) jwriter_start(path);
  }
  return 0;
}

/* swarm.flush() -- block until every journalled record is committed. */
static int l_flush(lua_State *L) {
  (void)L;
  jwriter_flush();
  return 0;
}

/* swarm.jstats() -> pushed, written, stalls */
static int l_jstats(lua_State *L) {
  uint64_t p = 0, w = 0, st = 0;
  jwriter_stats(&p, &w, &st);
  lua_pushinteger(L, (lua_Integer)p);
  lua_pushinteger(L, (lua_Integer)w);
  lua_pushinteger(L, (lua_Integer)st);
  return 3;
}

static int l_send(lua_State *L) {
  int from = (int)luaL_checkinteger(L, 1);
  int to = (int)luaL_checkinteger(L, 2);
  size_t len;
  const char *payload = luaL_checklstring(L, 3, &len);
  /* Journal before enqueue, so a queued message always has its durable row:
   * a reader can never observe a message the journal lacks. */
  sqlite3_int64 jid = journal_insert(from, to, 1, NULL, "send", payload, len, 0);
  mbox_push(to, payload, len, jid);
  lua_pushinteger(L, (lua_Integer)jid);
  return 1;
}

typedef struct {
  int from; const char *tname; const char *payload; size_t len; int n;
} PubCtx;

static void publish_one(const char *queue, void *ud) {
  PubCtx *c = (PubCtx *)ud;
  int to = 0;
  if (sscanf(queue, "agent.%d.inbox", &to) != 1) return; /* not a mailbox */
  sqlite3_int64 jid = journal_insert(c->from, to, 1, c->tname, "publish", c->payload, c->len, 0);
  mbox_push(to, c->payload, c->len, jid);
  c->n++;
}

static int l_publish(lua_State *L) {
  PubCtx c;
  c.from = (int)luaL_checkinteger(L, 1);
  c.tname = luaL_checkstring(L, 2);
  c.payload = luaL_checklstring(L, 3, &c.len);
  c.n = 0;
  char tb[512];
  topic_name(tb, sizeof tb, c.tname);
  bus_bound(tb, publish_one, &c);
  if (c.n == 0) {
    /* no subscribers: record an audit row, already "processed" */
    journal_insert(c.from, 0, 0, c.tname, "publish", c.payload, c.len, 1);
  }
  lua_pushinteger(L, c.n);
  return 1;
}

static int l_subscribe(lua_State *L) {
  int id = (int)luaL_checkinteger(L, 1);
  const char *tname = luaL_checkstring(L, 2);
  char tb[512], q[48];
  topic_name(tb, sizeof tb, tname);
  inbox_name(q, sizeof q, id);
  if (bus_bind(tb, q)) journal_insert(id, 0, 0, tname, "subscribe", NULL, 0, 1);
  return 0;
}

static int l_unsubscribe(lua_State *L) {
  int id = (int)luaL_checkinteger(L, 1);
  const char *tname = luaL_checkstring(L, 2);
  char tb[512], q[48];
  topic_name(tb, sizeof tb, tname);
  inbox_name(q, sizeof q, id);
  bus_unbind(tb, q);
  journal_insert(id, 0, 0, tname, "unsubscribe", NULL, 0, 1);
  return 0;
}

static int l_recv(lua_State *L) {
  int id = (int)luaL_checkinteger(L, 1);
  char q[48];
  inbox_name(q, sizeof q, id);
  char *d = NULL; size_t n = 0; int64_t jid = -1;
  if (!bus_qpull(q, &d, &n, &jid)) return 0; /* empty -> nil */
  /* Already off the queue, so an OOM raise out of lua_pushlstring can only
   * leak this one copy, never leave the mailbox half-modified. */
  lua_pushlstring(L, d, n);
  free(d);
  lua_pushinteger(L, (lua_Integer)jid);
  return 2;
}

static int l_pending(lua_State *L) {
  int id = (int)luaL_checkinteger(L, 1);
  char q[48];
  inbox_name(q, sizeof q, id);
  lua_pushinteger(L, (lua_Integer)bus_qlen(q));
  return 1;
}

static int l_mark_processed(lua_State *L) {
  sqlite3_int64 jid = (sqlite3_int64)luaL_checkinteger(L, 1);
  if (g_db && jid >= 0 && jwriter_running()) {
    jw_rec r;
    memset(&r, 0, sizeof(r));
    r.kind = JW_PROCESSED;
    r.id = (int64_t)jid;
    r.ts = (int64_t)time(NULL);
    /* Same queue as the insert: FIFO from a single producer is what guarantees
     * the stamp cannot be applied before the row it refers to exists. */
    if (jwriter_push(&r) == 0) return 0;
  }
  if (g_db && jid >= 0) {
    sqlite3_stmt *st;
    if (sqlite3_prepare_v2(g_db, "UPDATE journal SET processed_at=? WHERE id=?", -1, &st, NULL) == SQLITE_OK) {
      sqlite3_bind_int64(st, 1, (sqlite3_int64)time(NULL));
      sqlite3_bind_int64(st, 2, jid);
      sqlite3_step(st);
      sqlite3_finalize(st);
    }
  }
  return 0;
}

/* Re-enqueue every undelivered journalled message into its mailbox (resume).
 * Does NOT create new journal rows -- it carries the existing row ids.
 * redeliver(id): only the mail of that session and the agents under it, so the
 * mail of another swarm in the same store stays that swarm's. */
static int l_redeliver(lua_State *L) {
  int rooted = !lua_isnoneornil(L, 1);
  lua_Integer root = rooted ? luaL_checkinteger(L, 1) : 0;
  if (!g_db) { lua_pushinteger(L, 0); return 1; }
  /* Reading the journal back means every pending write must have landed. */
  jwriter_flush();
  sqlite3_stmt *st;
  const char *sql = rooted
    ? "WITH RECURSIVE mine(id) AS (SELECT ?1 UNION SELECT s.id FROM sessions s JOIN mine ON s.parent_id=mine.id) "
      "SELECT id,to_id,payload FROM journal "
      "WHERE processed_at IS NULL AND to_id IN (SELECT id FROM mine) ORDER BY id"
    : "SELECT id,to_id,payload FROM journal "
      "WHERE processed_at IS NULL AND to_id IS NOT NULL ORDER BY id";
  if (sqlite3_prepare_v2(g_db, sql, -1, &st, NULL) != SQLITE_OK) {
    const char *err = sqlite3_errmsg(g_db);
   
    return luaL_error(L, "swarm.redeliver: %s", err);
  }
  if (rooted) sqlite3_bind_int64(st, 1, (sqlite3_int64)root);
  int n = 0;
  while (sqlite3_step(st) == SQLITE_ROW) {
    sqlite3_int64 jid = sqlite3_column_int64(st, 0);
    int to = sqlite3_column_int(st, 1);
    const char *p = (const char *)sqlite3_column_text(st, 2);
    int plen = sqlite3_column_bytes(st, 2);
    mbox_push(to, p ? p : "", (size_t)plen, jid);
    n++;
  }
  sqlite3_finalize(st);
  lua_pushinteger(L, n);
  return 1;
}

/* Drop all in-memory mailboxes and subscriptions (used by tests for a clean
 * bus without discarding the journal). Only agent inboxes go: other bus queues
 * and subscribers belong to someone else. */
static int l_clear(lua_State *L) {
  (void)L;
  bus_qdrop("agent.*.inbox");
  return 0;
}

static const luaL_Reg swarm_lib[] = {
  {"attach", l_attach},
  {"send", l_send},
  {"publish", l_publish},
  {"subscribe", l_subscribe},
  {"unsubscribe", l_unsubscribe},
  {"recv", l_recv},
  {"pending", l_pending},
  {"mark_processed", l_mark_processed},
  {"redeliver", l_redeliver},
  {"clear", l_clear},
  {"flush", l_flush},
  {"jstats", l_jstats},
  {NULL, NULL},
};

int luaopen_boggart_swarm(lua_State *L) {
  luaL_newlib(L, swarm_lib);
  return 1;
}
