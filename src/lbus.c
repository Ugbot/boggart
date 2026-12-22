/* lbus.c -- the messaging fabric core: a pub/sub bus and named work queues,
 * exposed to Lua as the global `bus`. Phase 1 of docs/actors-and-bus.md.
 *
 * Two patterns over one structure:
 *   - PUB/SUB: bus.publish(topic, data) fans out to every subscriber whose glob
 *     pattern matches the topic. This is the observability substrate -- turns,
 *     tools, loops, the supervisor all publish; a trace / the journal / (later)
 *     cross-thread consumers subscribe.
 *   - PUSH/PULL: bus.push(queue, item) / bus.pull(queue) is a named FIFO work
 *     queue -- multi-producer, load-balanced consumers pull the next item.
 *     bus.bind(topic, queue) + bus.route(topic, item) fan one item out into
 *     every bound queue; the swarm's agent mailboxes and topics are exactly
 *     that (src/lswarm.c, through the C API in lbus.h).
 *   - REQ/REP: bus.request(topic, msg, timeout_ms) offers msg to the responders
 *     registered with bus.respond(pattern, fn) and waits for the first reply.
 *     Responders are kept apart from subscribers on purpose: a "*" trace
 *     subscriber must not count as someone who will answer, or a request with
 *     no real responder would wait out its whole timeout instead of failing.
 *
 * Everything is guarded by ONE uv_mutex, so it is correct the day a worker
 * thread publishes -- even though Phase 1 only drives it from the main thread.
 * The Lua-callback dispatch (pcall) runs WITHOUT the lock held (snapshot the
 * matching refs under the lock, release, then call) so a subscriber that
 * publishes or unsubscribes during dispatch cannot deadlock. Removals are
 * deferred while a dispatch is in flight (a `dead` flag + compaction at depth 0),
 * exactly as lua/events.lua does.
 *
 * Cross-process: bus.connect("ipc:///path") joins other boggart processes on
 * one host to this bus (src/lbus_ipc.c).
 *
 * Payloads are BYTES (Lua strings). Nothing Lua crosses a thread here; a
 * cross-thread publisher hands over bytes and the main state dispatches -- that
 * routing is Phase 2 (uv_async drain), not built yet.
 */
#include <lua.h>
#include <lauxlib.h>
#include <string.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdio.h>
#include <uv.h>

#include "lbus.h"

/* luv.c: the uv loop a state's luv context is bound to, and the luv opener --
 * so attach_main can guarantee the main loop exists before it installs the
 * drain async. Same extern-it-here idiom the other .c files use. */
extern uv_loop_t *luv_loop(lua_State *L);
int luaopen_luv(lua_State *L);

/* ---- subscribers ---------------------------------------------------------- */
typedef struct {
  int   id;       /* handle returned to Lua for unsubscribe */
  char *pat;      /* glob pattern, e.g. tool:*  agent.N.turn  or  *  (star=any run) */
  int   ref;      /* LUA_REGISTRYINDEX ref to the callback */
  int   dead;     /* removed during a dispatch; compacted at depth 0 */
  int   rep;      /* a responder (bus.respond): gets requests, never publishes */
} Sub;

/* ---- open requests (REQ/REP reply boxes) ---------------------------------- */
/* One per bus.request in flight. It is a Lua userdata on the requester's stack,
 * so a requester that is abandoned mid-wait (its coroutine killed) still gets
 * unlinked by __gc instead of leaking a box a late reply could write into. The
 * first reply wins; later ones find the box filled (or gone) and are dropped. */
typedef struct Req {
  struct Req *next;
  char     addr[40];   /* the reply address a responder passes to bus.reply */
  uint64_t deadline;   /* uv_hrtime() ns */
  int      linked, filled, failed;
  char    *data; size_t len;
  char     err[200];
} Req;

/* ---- work-queue items (a bytes FIFO) -------------------------------------- */
typedef struct QItem { struct QItem *next; int64_t tag; size_t len; char data[]; } QItem;
typedef struct { char *name; QItem *head, *tail; size_t depth; } Queue;

/* ---- queue bindings (topic -> queue) -------------------------------------- */
/* Kept apart from subscribers: a binding has no Lua callback and is never
 * touched by bus.publish, so a topic that feeds agent mailboxes cannot pick up
 * unrelated event traffic that happens to share its name. */
typedef struct { char *topic; char *queue; } Bind;

/* ---- cross-thread pending publications ------------------------------------ */
/* A publish from a non-main thread cannot dispatch (subscriber callbacks live in
 * the main state's registry); it enqueues bytes here and the main state drains
 * and dispatches them via `drain`. */
typedef struct PItem { struct PItem *next; char *topic; char *data; size_t len;
                       char *reply_to; /* non-NULL: a request to offer, not a publish */ } PItem;
#define PEND_MAX 4096

static struct {
  uv_mutex_t mu;
  int        inited;
  lua_State *L;          /* the MAIN state; its registry holds the callback refs
                           * and all dispatch happens on its thread */
  Sub   *subs;  int nsub, capsub, next_id, disp_depth;
  Queue *qs;    int nq,   capq;
  Bind  *binds; int nbind, capbind;
  uint64_t published, delivered, dropped;

  /* cross-thread delivery */
  uv_thread_t main_thread; int main_thread_set;  /* captured at init = main */
  uv_async_t  drain;       int attached;          /* installed by attach_main */
  PItem *pend_head, *pend_tail; int pend_n;

  /* request/reply */
  uv_loop_t *loop;         /* the main loop (set by attach) */
  uv_timer_t reqtimer;     /* wakes a sleeping main loop at a request deadline */
  Req     *reqs;
  uint64_t next_req, requests, replies, timeouts;
} B;

/* Classic iterative wildcard match: `*` matches any run (including empty). */
static int glob_match(const char *p, const char *s) {
  const char *star = NULL, *ss = NULL;
  while (*s) {
    if (*p == '*') { star = p++; ss = s; }
    else if (*p == *s) { p++; s++; }
    else if (star) { p = star + 1; s = ++ss; }
    else return 0;
  }
  while (*p == '*') p++;
  return *p == 0;
}

static void ensure_init(void) {
  if (B.inited) return;
  uv_mutex_init(&B.mu);
  B.next_id = 1;
  /* First open is the main state on the main thread (it boots before any worker
   * exists); this is idempotent, so a worker's later open never overwrites it. */
  B.main_thread = uv_thread_self();
  B.main_thread_set = 1;
  B.inited = 1;
}

/* Drop dead subscribers once no dispatch is walking the list. Caller holds mu. */
static void compact_locked(lua_State *L) {
  if (B.disp_depth != 0) return;
  int w = 0;
  for (int i = 0; i < B.nsub; i++) {
    if (B.subs[i].dead) {
      luaL_unref(L, LUA_REGISTRYINDEX, B.subs[i].ref);
      free(B.subs[i].pat);
    } else {
      B.subs[w++] = B.subs[i];
    }
  }
  B.nsub = w;
}

/* ---- pub/sub -------------------------------------------------------------- */

/* The main thread's state. A callback ref is valid in any thread of the state
 * (one registry), but dispatch must run on the main thread itself: a coroutine
 * that happened to subscribe may be dead by the time a later publish arrives. */
static lua_State *main_state(lua_State *L) {
  lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_MAINTHREAD);
  lua_State *M = lua_tothread(L, -1);
  lua_pop(L, 1);
  return M ? M : L;
}

static int add_sub(lua_State *L, int rep) {
  const char *pat = luaL_checkstring(L, 1);
  luaL_checktype(L, 2, LUA_TFUNCTION);
  ensure_init();
  lua_pushvalue(L, 2);
  int ref = luaL_ref(L, LUA_REGISTRYINDEX);
  lua_State *ML = main_state(L);

  uv_mutex_lock(&B.mu);
  B.L = ML;   /* the registering (main) state owns the callbacks */
  if (B.nsub == B.capsub) {
    B.capsub = B.capsub ? B.capsub * 2 : 8;
    B.subs = realloc(B.subs, (size_t)B.capsub * sizeof(Sub));
  }
  int id = B.next_id++;
  B.subs[B.nsub++] = (Sub){ .id = id, .pat = strdup(pat), .ref = ref, .dead = 0, .rep = rep };
  uv_mutex_unlock(&B.mu);

  lua_pushinteger(L, id);
  return 1;
}

/* bus.subscribe(pattern, fn) -> id */
static int l_subscribe(lua_State *L) { return add_sub(L, 0); }

/* bus.respond(pattern, fn) -> id   (remove with bus.unsubscribe)
 * fn(topic, msg, reply_to) answers a bus.request either by returning a string
 * or by calling bus.reply(reply_to, data) later -- from any thread. */
static int l_respond(lua_State *L) { return add_sub(L, 1); }

/* bus.unsubscribe(id) -> bool */
static int l_unsubscribe(lua_State *L) {
  int id = (int)luaL_checkinteger(L, 1);
  int found = 0;
  ensure_init();
  uv_mutex_lock(&B.mu);
  for (int i = 0; i < B.nsub; i++) {
    if (B.subs[i].id == id && !B.subs[i].dead) { B.subs[i].dead = 1; found = 1; break; }
  }
  compact_locked(L);
  uv_mutex_unlock(&B.mu);
  lua_pushboolean(L, found);
  return 1;
}

/* bus.has(pattern) -> bool  -- any subscriber whose pattern would match a topic
 * that also matches `pattern`? Cheap guard so a publisher can skip building a
 * payload nobody wants. Approximate: true if any live subscriber's pattern
 * equals or is `*`, or the queried pattern matches it as a literal. */
static int l_has(lua_State *L) {
  lua_pushboolean(L, bus_has(luaL_checkstring(L, 1)));
  return 1;
}

/* Dispatch one (topic,data) to matching subscribers on the MAIN state (B.L).
 * MUST run on the main thread. Snapshots the matching refs under the lock, then
 * pcalls WITHOUT it (so a subscriber may publish/unsubscribe re-entrantly).
 * Returns the number delivered. */
static int deliver(const char *topic, const char *data, size_t dlen) {
  lua_State *L = B.L;
  uv_mutex_lock(&B.mu);
  int *refs = NULL, k = 0, cap = 0;
  for (int i = 0; i < B.nsub; i++) {
    if (B.subs[i].dead || B.subs[i].rep || !glob_match(B.subs[i].pat, topic)) continue;
    if (k == cap) { cap = cap ? cap * 2 : 8; refs = realloc(refs, (size_t)cap * sizeof(int)); }
    refs[k++] = B.subs[i].ref;
  }
  B.disp_depth++;
  uv_mutex_unlock(&B.mu);

  for (int j = 0; j < k && L; j++) {
    lua_rawgeti(L, LUA_REGISTRYINDEX, refs[j]);
    if (lua_type(L, -1) != LUA_TFUNCTION) { lua_pop(L, 1); continue; }
    lua_pushstring(L, topic);
    lua_pushlstring(L, data, dlen);
    if (lua_pcall(L, 2, 0, 0) != LUA_OK) lua_pop(L, 1); /* a thrower can't kill us */
  }
  free(refs);

  uv_mutex_lock(&B.mu);
  B.delivered += (uint64_t)k;
  B.disp_depth--;
  compact_locked(B.L);
  uv_mutex_unlock(&B.mu);
  return k;
}

/* ---- request/reply ------------------------------------------------------- */

/* Find an open box by its address. Caller holds mu. */
static Req *find_req_locked(const char *addr) {
  for (Req *r = B.reqs; r; r = r->next) if (strcmp(r->addr, addr) == 0) return r;
  return NULL;
}

/* Fill a box with the first reply. Caller holds mu. 1 if this reply won. */
static int fill_req_locked(const char *addr, const char *data, size_t len) {
  Req *r = find_req_locked(addr);
  if (!r || r->filled || r->failed) return 0;
  r->data = (char *)malloc(len ? len : 1);
  if (!r->data) return 0;
  memcpy(r->data, data, len);
  r->len = len; r->filled = 1;
  B.replies++;
  return 1;
}

static void fail_req_locked(const char *addr, const char *why) {
  Req *r = find_req_locked(addr);
  if (!r || r->filled || r->failed) return;
  r->failed = 1;
  snprintf(r->err, sizeof r->err, "%s", why);
}

/* A reply may land while the main loop sleeps in uv_run (a waiting requester
 * parked in the scheduler); the drain async is the one cross-thread-safe way to
 * wake it. An empty drain is harmless. */
static void wake_main(void) {
  uv_mutex_lock(&B.mu);
  int attached = B.attached;
  uv_mutex_unlock(&B.mu);
  if (attached) uv_async_send(&B.drain);
}

/* Offer a request to the matching responders, on the main thread, in
 * registration order, until one replies. A responder replies by returning a
 * string (or number), or later through bus.reply(addr). If every matching
 * responder raised, the request fails now with the error rather than waiting
 * out its timeout for an answer nobody will send. */
static void offer(lua_State *L, const char *topic, const char *data, size_t dlen,
                  const char *addr) {
  uv_mutex_lock(&B.mu);
  int *refs = NULL, k = 0, cap = 0;
  for (int i = 0; i < B.nsub; i++) {
    if (B.subs[i].dead || !B.subs[i].rep || !glob_match(B.subs[i].pat, topic)) continue;
    if (k == cap) { cap = cap ? cap * 2 : 8; refs = realloc(refs, (size_t)cap * sizeof(int)); }
    refs[k++] = B.subs[i].ref;
  }
  B.disp_depth++;
  uv_mutex_unlock(&B.mu);

  int nerr = 0;
  char err[160] = "";
  for (int j = 0; j < k && L; j++) {
    uv_mutex_lock(&B.mu);
    Req *r = find_req_locked(addr);
    int open = r && !r->filled && !r->failed;
    uv_mutex_unlock(&B.mu);
    if (!open) break;
    lua_rawgeti(L, LUA_REGISTRYINDEX, refs[j]);
    if (lua_type(L, -1) != LUA_TFUNCTION) { lua_pop(L, 1); continue; }
    lua_pushstring(L, topic);
    lua_pushlstring(L, data, dlen);
    lua_pushstring(L, addr);
    if (lua_pcall(L, 3, 1, 0) != LUA_OK) {
      nerr++;
      snprintf(err, sizeof err, "%s", lua_tostring(L, -1) ? lua_tostring(L, -1) : "?");
      lua_pop(L, 1);
      continue;
    }
    if (lua_type(L, -1) == LUA_TSTRING || lua_type(L, -1) == LUA_TNUMBER) {
      size_t n = 0;
      const char *rep = lua_tolstring(L, -1, &n);
      uv_mutex_lock(&B.mu);
      fill_req_locked(addr, rep, n);
      uv_mutex_unlock(&B.mu);
    }
    lua_pop(L, 1);
  }
  free(refs);

  uv_mutex_lock(&B.mu);
  B.delivered += (uint64_t)k;
  B.disp_depth--;
  compact_locked(B.L ? B.L : L);
  if (k == 0) fail_req_locked(addr, "no responder");
  else if (nerr == k) {
    char why[200];
    snprintf(why, sizeof why, "responder error: %s", err);
    fail_req_locked(addr, why);
  }
  uv_mutex_unlock(&B.mu);
}

/* Copy bytes into a pending node for the main thread to dispatch, wake it if
 * attached. Drop-on-full (tallied) so a producer never blocks on the consumer. */
static void enqueue_cross(const char *topic, const char *data, size_t dlen,
                          const char *reply_to) {
  PItem *p = (PItem *)malloc(sizeof *p);
  if (!p) return;
  p->next = NULL; p->len = dlen;
  p->topic = strdup(topic);
  p->data = (char *)malloc(dlen ? dlen : 1);
  p->reply_to = reply_to ? strdup(reply_to) : NULL;
  if (!p->topic || !p->data || (reply_to && !p->reply_to)) {
    free(p->topic); free(p->data); free(p->reply_to); free(p); return;
  }
  memcpy(p->data, data, dlen);
  uv_mutex_lock(&B.mu);
  int attached = B.attached;
  if (B.pend_n >= PEND_MAX) {
    B.dropped++;
    uv_mutex_unlock(&B.mu);
    free(p->topic); free(p->data); free(p->reply_to); free(p);
    return;
  }
  if (B.pend_tail) B.pend_tail->next = p; else B.pend_head = p;
  B.pend_tail = p; B.pend_n++;
  uv_mutex_unlock(&B.mu);
  if (attached) uv_async_send(&B.drain);
}

/* The main-loop drain: fires when a worker publish is queued. Splices the whole
 * pending list out under the lock, then dispatches it lock-free on the main
 * state. */
static void bus_drain_cb(uv_async_t *a) {
  (void)a;
  uv_mutex_lock(&B.mu);
  PItem *list = B.pend_head;
  B.pend_head = B.pend_tail = NULL; B.pend_n = 0;
  uv_mutex_unlock(&B.mu);
  while (list) {
    PItem *p = list; list = p->next;
    if (p->reply_to) offer(B.L, p->topic, p->data, p->len, p->reply_to);
    else { deliver(p->topic, p->data, p->len); ipc__pub_hook(p->topic, p->data, p->len); }
    free(p->topic); free(p->data); free(p->reply_to); free(p);
  }
  ipc__service();
}

/* bus.publish(topic, data?) -> delivered_count (0 for a cross-thread publish,
 * which is dispatched later on the main thread). */
static int l_publish(lua_State *L) {
  const char *topic = luaL_checkstring(L, 1);
  size_t dlen = 0;
  const char *data = luaL_optlstring(L, 2, "", &dlen);
  ensure_init();

  uv_thread_t self = uv_thread_self();
  int cross = B.main_thread_set && !uv_thread_equal(&B.main_thread, &self);

  uv_mutex_lock(&B.mu);
  B.published++;
  uv_mutex_unlock(&B.mu);

  if (cross) {
    enqueue_cross(topic, data, dlen, NULL); /* off the main thread: never touch B.L */
    lua_pushinteger(L, 0);
    return 1;
  }

  int n = deliver(topic, data, dlen);
  ipc__pub_hook(topic, data, dlen);
  lua_pushinteger(L, n);
  return 1;
}

/* bus_emit -- the C-callable publish, for the runtime itself (lworker.c emits
 * worker lifecycle here). Same thread rule as l_publish: dispatch inline on the
 * main thread, enqueue from any other. No Lua state needed by the caller. */
void bus_emit(const char *topic, const char *data, size_t len) {
  uv_thread_t self;
  int cross;
  ensure_init();
  self = uv_thread_self();
  cross = B.main_thread_set && !uv_thread_equal(&B.main_thread, &self);
  uv_mutex_lock(&B.mu);
  B.published++;
  uv_mutex_unlock(&B.mu);
  if (cross) enqueue_cross(topic, data ? data : "", len, NULL);
  else {
    deliver(topic, data ? data : "", len);
    ipc__pub_hook(topic, data ? data : "", len);
  }
}

/* ---- work queues (push/pull) --------------------------------------------- */
static Queue *find_queue_locked(const char *name, int create) {
  for (int i = 0; i < B.nq; i++) if (strcmp(B.qs[i].name, name) == 0) return &B.qs[i];
  if (!create) return NULL;
  if (B.nq == B.capq) {
    int cap = B.capq ? B.capq * 2 : 8;
    Queue *nq = realloc(B.qs, (size_t)cap * sizeof(Queue));
    if (!nq) return NULL;
    B.qs = nq; B.capq = cap;
  }
  char *nm = strdup(name);
  if (!nm) return NULL;
  B.qs[B.nq] = (Queue){ .name = nm, .head = NULL, .tail = NULL, .depth = 0 };
  return &B.qs[B.nq++];
}

int bus__qpush_local(const char *qn, const char *d, size_t n, int64_t tag) {
  ensure_init();
  QItem *it = malloc(sizeof(QItem) + n);
  if (!it) return 0;
  it->next = NULL; it->tag = tag; it->len = n;
  if (n) memcpy(it->data, d, n);
  uv_mutex_lock(&B.mu);
  Queue *Q = find_queue_locked(qn, 1);
  if (!Q) { uv_mutex_unlock(&B.mu); free(it); return 0; }
  if (Q->tail) Q->tail->next = it; else Q->head = it;
  Q->tail = it; Q->depth++;
  uv_mutex_unlock(&B.mu);
  return 1;
}

/* A queue the ipc transport shares goes to the broker when this process is a
 * peer; everywhere else it is a local push (and, on the broker, may satisfy a
 * peer's outstanding pull). */
int bus_qpush(const char *qn, const char *d, size_t n, int64_t tag) {
  if (ipc__push_hook(qn, d, n)) return 1;
  if (!bus__qpush_local(qn, d, n, tag)) return 0;
  ipc__pushed_local(qn);
  return 1;
}

int bus_qpull(const char *qn, char **data, size_t *len, int64_t *tag) {
  if (bus__qpull_local(qn, data, len, tag)) return 1;
  ipc__want_hook(qn); /* empty here: ask the broker for the next shared item */
  return 0;
}

int bus__qpull_local(const char *qn, char **data, size_t *len, int64_t *tag) {
  ensure_init();
  uv_mutex_lock(&B.mu);
  Queue *Q = find_queue_locked(qn, 0);
  QItem *it = Q ? Q->head : NULL;
  if (it) { Q->head = it->next; if (!Q->head) Q->tail = NULL; Q->depth--; }
  uv_mutex_unlock(&B.mu);
  if (!it) return 0;
  /* Hand the item's own allocation back would leak the header layout into the
   * caller; a copy keeps QItem private. Items are small (agent messages). */
  char *out = malloc(it->len ? it->len : 1);
  if (!out) { free(it); return 0; }
  memcpy(out, it->data, it->len);
  *data = out; *len = it->len;
  if (tag) *tag = it->tag;
  free(it);
  return 1;
}

size_t bus_qlen(const char *qn) {
  ensure_init();
  uv_mutex_lock(&B.mu);
  Queue *Q = find_queue_locked(qn, 0);
  size_t n = Q ? Q->depth : 0;
  uv_mutex_unlock(&B.mu);
  return n;
}

int bus_qdrop(const char *glob) {
  int dropped = 0;
  ensure_init();
  uv_mutex_lock(&B.mu);
  int w = 0;
  for (int i = 0; i < B.nq; i++) {
    if (!glob_match(glob, B.qs[i].name)) { B.qs[w++] = B.qs[i]; continue; }
    for (QItem *it = B.qs[i].head, *nx; it; it = nx) { nx = it->next; free(it); }
    free(B.qs[i].name);
    dropped++;
  }
  B.nq = w;
  w = 0;
  for (int i = 0; i < B.nbind; i++) {
    if (!glob_match(glob, B.binds[i].queue)) { B.binds[w++] = B.binds[i]; continue; }
    free(B.binds[i].topic); free(B.binds[i].queue);
  }
  B.nbind = w;
  uv_mutex_unlock(&B.mu);
  return dropped;
}

int bus_bind(const char *topic, const char *queue) {
  ensure_init();
  uv_mutex_lock(&B.mu);
  for (int i = 0; i < B.nbind; i++)
    if (strcmp(B.binds[i].topic, topic) == 0 && strcmp(B.binds[i].queue, queue) == 0) {
      uv_mutex_unlock(&B.mu);
      return 0;
    }
  if (B.nbind == B.capbind) {
    int cap = B.capbind ? B.capbind * 2 : 8;
    Bind *nb = realloc(B.binds, (size_t)cap * sizeof(Bind));
    if (!nb) { uv_mutex_unlock(&B.mu); return 0; }
    B.binds = nb; B.capbind = cap;
  }
  char *t = strdup(topic), *q = strdup(queue);
  if (!t || !q) { free(t); free(q); uv_mutex_unlock(&B.mu); return 0; }
  B.binds[B.nbind++] = (Bind){ .topic = t, .queue = q };
  uv_mutex_unlock(&B.mu);
  return 1;
}

int bus_unbind(const char *topic, const char *queue) {
  int found = 0;
  ensure_init();
  uv_mutex_lock(&B.mu);
  for (int i = 0; i < B.nbind; i++) {
    if (strcmp(B.binds[i].topic, topic) || strcmp(B.binds[i].queue, queue)) continue;
    free(B.binds[i].topic); free(B.binds[i].queue);
    /* memmove, not swap-with-last: bind order is delivery order. */
    memmove(&B.binds[i], &B.binds[i + 1], (size_t)(B.nbind - i - 1) * sizeof(Bind));
    B.nbind--;
    found = 1;
    break;
  }
  uv_mutex_unlock(&B.mu);
  return found;
}

int bus_bound(const char *topic, void (*fn)(const char *queue, void *ud), void *ud) {
  ensure_init();
  /* Snapshot the names under the lock and call without it, for the same reason
   * deliver() does: fn pushes into the queues, which takes the lock again. */
  uv_mutex_lock(&B.mu);
  char **names = NULL; int k = 0;
  for (int i = 0; i < B.nbind; i++) {
    if (strcmp(B.binds[i].topic, topic)) continue;
    char **nn = realloc(names, (size_t)(k + 1) * sizeof(char *));
    if (!nn) break;
    names = nn;
    if (!(names[k] = strdup(B.binds[i].queue))) break;
    k++;
  }
  uv_mutex_unlock(&B.mu);
  for (int j = 0; j < k; j++) { fn(names[j], ud); free(names[j]); }
  free(names);
  return k;
}

int bus_has(const char *topic) {
  int any = 0;
  ensure_init();
  uv_mutex_lock(&B.mu);
  for (int i = 0; i < B.nsub; i++)
    if (!B.subs[i].dead && !B.subs[i].rep && glob_match(B.subs[i].pat, topic)) { any = 1; break; }
  uv_mutex_unlock(&B.mu);
  return any;
}

/* bus.push(queue, item) -> true */
static int l_push(lua_State *L) {
  const char *qn = luaL_checkstring(L, 1);
  size_t n = 0;
  const char *d = luaL_checklstring(L, 2, &n);
  if (!bus_qpush(qn, d, n, 0)) return luaL_error(L, "bus.push: out of memory");
  lua_pushboolean(L, 1);
  return 1;
}

/* bus.pull(queue) -> item | nil   (non-blocking) */
static int l_pull(lua_State *L) {
  const char *qn = luaL_checkstring(L, 1);
  char *d = NULL; size_t n = 0;
  if (!bus_qpull(qn, &d, &n, NULL)) { lua_pushnil(L); return 1; }
  lua_pushlstring(L, d, n);
  free(d);
  return 1;
}

/* bus.qlen(queue) -> n */
static int l_qlen(lua_State *L) {
  lua_pushinteger(L, (lua_Integer)bus_qlen(luaL_checkstring(L, 1)));
  return 1;
}

/* bus.bind(topic, queue) -> added   /   bus.unbind(topic, queue) -> found */
static int l_bind(lua_State *L) {
  lua_pushboolean(L, bus_bind(luaL_checkstring(L, 1), luaL_checkstring(L, 2)));
  return 1;
}
static int l_unbind(lua_State *L) {
  lua_pushboolean(L, bus_unbind(luaL_checkstring(L, 1), luaL_checkstring(L, 2)));
  return 1;
}

typedef struct { const char *d; size_t n; int pushed; } RouteCtx;
static void route_one(const char *queue, void *ud) {
  RouteCtx *c = (RouteCtx *)ud;
  c->pushed += bus_qpush(queue, c->d, c->n, 0);
}

/* bus.route(topic, data) -> n  -- push data into every queue bound to topic.
 * Topic subscribers are not called: route is the work-queue fan-out, publish
 * is the observation fan-out, and a caller that wants both does both. */
static int l_route(lua_State *L) {
  const char *topic = luaL_checkstring(L, 1);
  RouteCtx c = { 0 };
  c.d = luaL_checklstring(L, 2, &c.n);
  bus_bound(topic, route_one, &c);
  lua_pushinteger(L, c.pushed);
  return 1;
}

/* bus.stats() -> { published, delivered, dropped, pending, subscribers, queues,
 *                  responders, requests, replies, timeouts, open_requests }
 * `dropped` = cross-thread publishes shed when the pending queue was full;
 * `pending` = cross-thread publishes awaiting the main-loop drain. */
static int l_stats(lua_State *L) {
  ensure_init();
  uv_mutex_lock(&B.mu);
  uint64_t pub = B.published, del = B.delivered, drp = B.dropped;
  int pend = B.pend_n;
  int nsub = 0, nrep = 0;
  for (int i = 0; i < B.nsub; i++) if (!B.subs[i].dead) { if (B.subs[i].rep) nrep++; else nsub++; }
  int nq = B.nq;
  uint64_t rq = B.requests, rp = B.replies, to = B.timeouts;
  int open = 0; for (Req *r = B.reqs; r; r = r->next) open++;
  uv_mutex_unlock(&B.mu);
  lua_newtable(L);
  lua_pushinteger(L, (lua_Integer)pub);  lua_setfield(L, -2, "published");
  lua_pushinteger(L, (lua_Integer)del);  lua_setfield(L, -2, "delivered");
  lua_pushinteger(L, (lua_Integer)drp);  lua_setfield(L, -2, "dropped");
  lua_pushinteger(L, pend);              lua_setfield(L, -2, "pending");
  lua_pushinteger(L, nsub);              lua_setfield(L, -2, "subscribers");
  lua_pushinteger(L, nq);                lua_setfield(L, -2, "queues");
  lua_pushinteger(L, nrep);              lua_setfield(L, -2, "responders");
  lua_pushinteger(L, (lua_Integer)rq);   lua_setfield(L, -2, "requests");
  lua_pushinteger(L, (lua_Integer)rp);   lua_setfield(L, -2, "replies");
  lua_pushinteger(L, (lua_Integer)to);   lua_setfield(L, -2, "timeouts");
  lua_pushinteger(L, open);              lua_setfield(L, -2, "open_requests");
  return 1;
}

static void reqtimer_cb(uv_timer_t *t) { (void)t; /* only wakes the loop */ }

/* Record the main state for dispatch, install the drain async and the request
 * timer on the main loop, flush any pre-attach backlog. Main thread only. */
static void attach(lua_State *L) {
  ensure_init();
  luaL_requiref(L, "uv", luaopen_luv, 0); lua_pop(L, 1); /* guarantee the loop */
  uv_loop_t *loop = luv_loop(L);
  uv_mutex_lock(&B.mu);
  B.L = main_state(L);
  int first = !B.attached;
  if (first) {
    uv_async_init(loop, &B.drain, bus_drain_cb);
    uv_unref((uv_handle_t *)&B.drain); /* the drain must not hold the loop open */
    /* Left ref'd: while a request is waiting its timer is what keeps the loop
     * alive, so uv_run("once") sleeps until the deadline instead of returning
     * at once and spinning. An idle (stopped) timer holds nothing open. */
    uv_timer_init(loop, &B.reqtimer);
    B.loop = loop;
    B.attached = 1;
  }
  uv_mutex_unlock(&B.mu);
  if (first) bus_drain_cb(&B.drain); /* flush any pre-attach backlog */
}

/* ---- internals the ipc transport (lbus_ipc.c) builds on ------------------ */
int bus__glob(const char *p, const char *s) { return glob_match(p, s); }

int bus__deliver(const char *topic, const char *data, size_t len) {
  ensure_init();
  return deliver(topic, data, len);
}

int bus__on_main(void) {
  ensure_init();
  uv_thread_t self = uv_thread_self();
  return !B.main_thread_set || uv_thread_equal(&B.main_thread, &self);
}

void bus__wake(void) { wake_main(); }

uv_loop_t *bus__attach(lua_State *L) {
  attach(L);
  return B.loop;
}

/* bus.attach_main() -- called once on the main thread (from activate_agents),
 * after its uv loop exists. Idempotent. */
static int l_attach_main(lua_State *L) {
  attach(L);
  bus_drain_cb(&B.drain);
  lua_pushboolean(L, 1);
  return 1;
}

/* bus.reply(addr, data) -> bool  -- answer a request. Safe from any thread.
 * false when the request already has its reply, failed, or gave up waiting. */
static int l_reply(lua_State *L) {
  const char *addr = luaL_checkstring(L, 1);
  size_t n = 0;
  const char *d = luaL_optlstring(L, 2, "", &n);
  ensure_init();
  uv_mutex_lock(&B.mu);
  int won = fill_req_locked(addr, d, n);
  uv_mutex_unlock(&B.mu);
  if (won) wake_main();
  lua_pushboolean(L, won);
  return 1;
}

static void req_unlink(Req *r) {
  uv_mutex_lock(&B.mu);
  if (r->linked) {
    for (Req **pp = &B.reqs; *pp; pp = &(*pp)->next)
      if (*pp == r) { *pp = r->next; break; }
    r->linked = 0;
  }
  free(r->data); r->data = NULL;
  uv_mutex_unlock(&B.mu);
}

static int req_gc(lua_State *L) {
  req_unlink((Req *)luaL_checkudata(L, 1, "boggart.busreq"));
  return 0;
}

/* Make sure the main loop wakes by `deadline`. One shared timer serves every
 * waiter: it is only ever pulled earlier, and each waiter re-arms for its own
 * deadline every time it re-parks, so no waiter sleeps past its timeout. */
static void arm_reqtimer(uint64_t deadline) {
  uint64_t now = uv_hrtime();
  uint64_t ms = deadline > now ? (deadline - now + 999999) / 1000000 : 1;
  if (ms == 0) ms = 1;
  if (uv_is_active((uv_handle_t *)&B.reqtimer) && uv_timer_get_due_in(&B.reqtimer) <= ms) return;
  uv_timer_start(&B.reqtimer, reqtimer_cb, ms, 0);
}

static int req_finish(lua_State *L, Req *r) {
  int nret;
  uv_mutex_lock(&B.mu);
  if (r->filled) { lua_pushlstring(L, r->data, r->len); nret = 1; }
  else {
    lua_pushnil(L);
    if (r->failed) lua_pushfstring(L, "%s for %s", r->err, lua_tostring(L, 1));
    else { B.timeouts++; lua_pushfstring(L, "timeout waiting for a reply on %s", lua_tostring(L, 1)); }
    nret = 2;
  }
  uv_mutex_unlock(&B.mu);
  req_unlink(r);
  return nret;
}

/* Wait for the box at stack index 4. Three ways, by where we are:
 *   - a worker (ctx=1): it owns its thread, so it simply polls; the responder
 *     runs on the main thread and the box is shared memory under the lock.
 *   - a coroutine on the main thread: yield "io" (the scheduler's protocol), so
 *     every other actor -- possibly the responder -- keeps running; the shared
 *     timer and the reply's wake_main bound how long the loop sleeps.
 *   - the main thread outside any coroutine: drive the loop here, as the other
 *     blocking calls do (runjob's wait, the http pump). */
static int req_wait(lua_State *L, int status, lua_KContext ctx) {
  (void)status;
  Req *r = (Req *)lua_touserdata(L, 4);
  for (;;) {
    uv_mutex_lock(&B.mu);
    int done = r->filled || r->failed;
    uv_mutex_unlock(&B.mu);
    if (done || uv_hrtime() >= r->deadline) return req_finish(L, r);
    if (ctx) { uv_sleep(1); continue; }
    arm_reqtimer(r->deadline);
    if (lua_isyieldable(L)) {
      lua_pushliteral(L, "io");
      return lua_yieldk(L, 1, ctx, req_wait);
    }
    uv_run(B.loop, UV_RUN_ONCE);
  }
}

/* bus.request(topic, msg?, timeout_ms?) -> reply | nil, err
 * err: "no responder for T" (at once), "responder error: ... for T", or
 * "timeout waiting for a reply on T". timeout_ms defaults to 5000; 0 takes only
 * an answer given synchronously by a responder on this thread. */
static int l_request(lua_State *L) {
  const char *topic = luaL_checkstring(L, 1);
  size_t dlen = 0;
  const char *data = luaL_optlstring(L, 2, "", &dlen);
  lua_Number tmo = luaL_optnumber(L, 3, 5000);
  if (tmo < 0) tmo = 0;
  lua_settop(L, 3);
  ensure_init();

  uv_thread_t self = uv_thread_self();
  int cross = B.main_thread_set && !uv_thread_equal(&B.main_thread, &self);

  int any = 0;
  uv_mutex_lock(&B.mu);
  for (int i = 0; i < B.nsub; i++)
    if (!B.subs[i].dead && B.subs[i].rep && glob_match(B.subs[i].pat, topic)) { any = 1; break; }
  uv_mutex_unlock(&B.mu);
  if (!any) {
    lua_pushnil(L);
    lua_pushfstring(L, "no responder for %s", topic);
    return 2;
  }

  Req *r = (Req *)lua_newuserdatauv(L, sizeof(Req), 0);   /* index 4 */
  memset(r, 0, sizeof *r);
  luaL_setmetatable(L, "boggart.busreq");
  r->deadline = uv_hrtime() + (uint64_t)(tmo * 1e6);
  uv_mutex_lock(&B.mu);
  snprintf(r->addr, sizeof r->addr, "_reply.%llu", (unsigned long long)++B.next_req);
  r->next = B.reqs; B.reqs = r; r->linked = 1;
  B.requests++;
  uv_mutex_unlock(&B.mu);

  if (cross) enqueue_cross(topic, data, dlen, r->addr);
  else { attach(L); offer(L, topic, data, dlen, r->addr); }
  return req_wait(L, 0, cross);
}

static const luaL_Reg bus_lib[] = {
  { "attach_main", l_attach_main },
  { "publish",     l_publish },
  { "subscribe",   l_subscribe },
  { "unsubscribe", l_unsubscribe },
  { "has",         l_has },
  { "respond",     l_respond },
  { "request",     l_request },
  { "reply",       l_reply },
  { "push",        l_push },
  { "pull",        l_pull },
  { "qlen",        l_qlen },
  { "bind",        l_bind },
  { "unbind",      l_unbind },
  { "route",       l_route },
  { "stats",       l_stats },
  { "connect",     ipc__l_connect },
  { "disconnect",  ipc__l_disconnect },
  { "ipc",         ipc__l_info },
  { NULL, NULL }
};

int luaopen_boggart_bus(lua_State *L);
int luaopen_boggart_bus(lua_State *L) {
  ensure_init();
  if (luaL_newmetatable(L, "boggart.busreq")) {
    lua_pushcfunction(L, req_gc);
    lua_setfield(L, -2, "__gc");
  }
  lua_pop(L, 1);
  luaL_newlib(L, bus_lib);
  return 1;
}
