/* lbus_ipc.c -- the ipc:// transport for the fabric bus (src/lbus.c): boggart
 * processes on one host share pub/sub topics and work queues over a unix
 * socket, with the same Lua API they use in-process.
 *
 *   bus.connect("ipc:///path/bus.sock", { topics = "ci.*", queues = "jobs.*" })
 *       -> "broker" | "peer"   (or nil, err)
 *   bus.disconnect()  -> true
 *   bus.ipc()         -> { endpoint, role, connected, peers, sent, received,
 *                          dropped, outbox } | nil
 *
 * ---- shape -------------------------------------------------------------------
 * One process is the broker: it listens on the socket and owns the shared
 * queues. Every other process is a peer with one connection to it. Who is
 * broker is decided by an exclusive flock() on "<path>.lock", not by who bound
 * the socket first: the kernel drops the lock when its holder dies, so after a
 * broker crash exactly one survivor can take it, unlink the stale socket and
 * bind. A "connect failed, so unlink and bind" rule instead lets two peers
 * that both saw the dead socket each unlink the other's fresh one.
 *
 * Pub/sub: a local publish on a topic matching `topics` is sent to the broker
 * (by a peer) or to every peer (by the broker); the broker relays a peer's
 * publish to the other peers. A received publish is dispatched to local
 * subscribers only, never forwarded again, so nothing loops.
 *
 * Work queues matching `queues` live on the broker. A peer's bus.push sends
 * the item to the broker. A peer's bus.pull returns what it already holds;
 * when it holds nothing it returns nil (pull is non-blocking, as in-process)
 * and asks the broker for one item, which arrives in the local queue for a
 * later pull. One outstanding ask per queue per peer, so a peer never hoards
 * more than one item it has not asked for again, and the broker hands items to
 * whoever asked first. Queue item tags (lbus.h) do not cross the socket.
 *
 * ---- failure -----------------------------------------------------------------
 * A peer that dies only costs the item it had been handed and not yet pulled
 * (at-most-once delivery for shared queues; the journal is the durable layer,
 * not this). The broker forgets its asks on EOF. A broker that dies is noticed
 * by every peer on EOF; each retries on a timer, one takes the lock and
 * becomes broker, the rest reconnect to it. While a peer is disconnected its
 * pushes and publishes wait in a bounded outbox and are sent on reconnect; a
 * peer that becomes broker instead keeps its queued pushes as local items.
 *
 * Drop policy, as in-process: publications are shed (and counted in
 * bus.ipc().dropped) when a connection's write backlog or the outbox is full,
 * so a slow or stuck peer can never block a publisher. Work items are never
 * shed: a push the outbox cannot take stays in the local queue instead.
 *
 * ---- threading ---------------------------------------------------------------
 * Every socket operation runs on the main thread's loop, and no handle here
 * holds that loop open (a finished one-shot must still exit): the process that
 * joins drives its loop for its own reasons, as the scheduler does. Other threads only
 * touch the outbox and the ask list, under `I.mu`, and wake the main loop
 * through the bus drain (bus__wake), which calls ipc__service().
 *
 * Unix sockets and flock() are POSIX; on Windows bus.connect reports that
 * ipc:// is unsupported and the bus stays in-process.
 */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <lua.h>
#include <lauxlib.h>
#include <uv.h>

#include "lbus.h"

#ifndef _WIN32
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

enum { F_PUB = 1, F_PUSH = 2, F_WANT = 3, F_ITEM = 4 };
enum { ROLE_NONE = 0, ROLE_BROKER = 1, ROLE_PEER = 2 };

#define IPC_FRAME_MAX  (16u << 20)  /* a bigger frame is a broken peer, not data */
#define IPC_WQ_MAX     (8u << 20)   /* per-connection write backlog before pubs shed */
#define IPC_OUTBOX_MAX 4096         /* frames held for the broker while disconnected */
#define IPC_RETRY_MS   50

/* One encoded wire frame: be32 length of the rest, u8 type, be16 name length,
 * name, payload. */
typedef struct Frame { struct Frame *next; int type; size_t len; char buf[]; } Frame;

typedef struct Conn {
  uv_pipe_t pipe;          /* first: the handle pointer is the Conn pointer */
  struct Conn *next;
  char  *rbuf; size_t rlen, rcap;
  char **wants; int nwants; /* broker side: this peer's outstanding asks */
  int    dead;
} Conn;

typedef struct { uv_write_t req; Frame *f; Conn *c; } WReq;

static struct {
  uv_mutex_t mu; uv_once_t once;
  uv_loop_t *loop;
  int   role, connected, connecting;
  char *endpoint, *path, *lockpath;
  int   lockfd;
  char *topics, *queues;    /* glob patterns of what is shared; NULL = nothing */
  uv_pipe_t listener; int listening;
  uv_timer_t retry; int retry_init;
  Conn *conns;              /* broker: every peer.  peer: just the broker */
  Frame *ob_head, *ob_tail; int ob_n;  /* peer outbox (any thread) */
  char **asked; int nasked;            /* peer: queues with an ask outstanding */
  uint64_t sent, received, dropped;
} I = { .once = UV_ONCE_INIT, .lockfd = -1 };

static void ipc_init_once(void) { uv_mutex_init(&I.mu); }
static void ipc_ready(void) { uv_once(&I.once, ipc_init_once); }

static void start_role(void);
static void conn_lost(Conn *c);

/* The role is written on the main thread only, but read by the hooks from any
 * thread, so writes go under the lock. Main-thread reads need no lock. */
static void set_role(int r) {
  uv_mutex_lock(&I.mu);
  I.role = r;
  uv_mutex_unlock(&I.mu);
}

/* ---- frames ------------------------------------------------------------- */
static Frame *frame_new(int type, const char *name, const char *data, size_t dlen) {
  size_t nl = strlen(name);
  if (nl > 0xffff) return NULL;
  size_t rest = 1 + 2 + nl + dlen;
  if (rest > IPC_FRAME_MAX) return NULL;
  Frame *f = malloc(sizeof(Frame) + 4 + rest);
  if (!f) return NULL;
  f->next = NULL; f->type = type; f->len = 4 + rest;
  unsigned char *b = (unsigned char *)f->buf;
  b[0] = (unsigned char)(rest >> 24); b[1] = (unsigned char)(rest >> 16);
  b[2] = (unsigned char)(rest >> 8);  b[3] = (unsigned char)rest;
  b[4] = (unsigned char)type;
  b[5] = (unsigned char)(nl >> 8); b[6] = (unsigned char)nl;
  memcpy(b + 7, name, nl);
  if (dlen) memcpy(b + 7 + nl, data, dlen);
  return f;
}

static int shared_topic(const char *t) { return I.topics && bus__glob(I.topics, t); }
static int shared_queue(const char *q) { return I.queues && bus__glob(I.queues, q); }

/* ---- writing (main thread) ------------------------------------------------ */
static void write_cb(uv_write_t *req, int status) {
  WReq *w = (WReq *)req;
  free(w->f);
  if (status < 0 && status != UV_ECANCELED && !w->c->dead) conn_lost(w->c);
  free(w);
}

/* Takes ownership of f. Publications are shed when the connection is backed
 * up; anything else is always written (it is work or flow control). */
static void conn_write(Conn *c, Frame *f) {
  if (c->dead) { free(f); return; }
  if (f->type == F_PUB &&
      uv_stream_get_write_queue_size((uv_stream_t *)&c->pipe) > IPC_WQ_MAX) {
    uv_mutex_lock(&I.mu); I.dropped++; uv_mutex_unlock(&I.mu);
    free(f);
    return;
  }
  WReq *w = malloc(sizeof *w);
  if (!w) { free(f); return; }
  w->f = f; w->c = c;
  uv_buf_t b = uv_buf_init(f->buf, (unsigned)f->len);
  if (uv_write(&w->req, (uv_stream_t *)&c->pipe, &b, 1, write_cb) != 0) {
    free(f); free(w);
    conn_lost(c);
    return;
  }
  uv_mutex_lock(&I.mu); I.sent++; uv_mutex_unlock(&I.mu);
}

static Frame *frame_copy(const Frame *f) {
  Frame *g = malloc(sizeof(Frame) + f->len);
  if (!g) return NULL;
  memcpy(g, f, sizeof(Frame) + f->len);
  g->next = NULL;
  return g;
}

/* ---- broker: handing shared items to peers that asked -------------------- */
static int conn_take_want(Conn *c, const char *q) {
  for (int i = 0; i < c->nwants; i++) {
    if (strcmp(c->wants[i], q)) continue;
    free(c->wants[i]);
    memmove(&c->wants[i], &c->wants[i + 1], (size_t)(c->nwants - i - 1) * sizeof(char *));
    c->nwants--;
    return 1;
  }
  return 0;
}

static int conn_has_want(Conn *c, const char *q) {
  for (int i = 0; i < c->nwants; i++) if (!strcmp(c->wants[i], q)) return 1;
  return 0;
}

static void serve_queue(const char *q) {
  for (Conn *c = I.conns; c; c = c->next) {
    if (c->dead || !conn_has_want(c, q)) continue;
    char *d = NULL; size_t n = 0; int64_t tag = 0;
    if (!bus__qpull_local(q, &d, &n, &tag)) return; /* nothing left to hand out */
    Frame *f = frame_new(F_ITEM, q, d, n);
    if (!f) { bus__qpush_local(q, d, n, tag); free(d); return; }
    free(d);
    conn_take_want(c, q);
    conn_write(c, f);
  }
}

static void serve_all(void) {
  for (Conn *c = I.conns; c; c = c->next) {
    /* Copy the names: serving removes wants from the very list we walk. */
    int n = c->nwants;
    char **names = n ? malloc((size_t)n * sizeof(char *)) : NULL;
    if (n && !names) return;
    for (int i = 0; i < n; i++) names[i] = strdup(c->wants[i]);
    for (int i = 0; i < n; i++) { if (names[i]) serve_queue(names[i]); free(names[i]); }
    free(names);
  }
}

/* ---- reading -------------------------------------------------------------- */
static void forget_asked_locked(const char *q) {
  for (int i = 0; i < I.nasked; i++) {
    if (strcmp(I.asked[i], q)) continue;
    free(I.asked[i]);
    I.asked[i] = I.asked[--I.nasked];
    return;
  }
}

static void handle_frame(Conn *src, int type, const char *name, const char *data, size_t dlen) {
  uv_mutex_lock(&I.mu); I.received++; uv_mutex_unlock(&I.mu);
  switch (type) {
  case F_PUB:
    bus__deliver(name, data, dlen);
    if (I.role == ROLE_BROKER) {
      Frame *f = frame_new(F_PUB, name, data, dlen);
      if (!f) return;
      for (Conn *c = I.conns; c; c = c->next) {
        if (c == src || c->dead) continue;
        Frame *g = frame_copy(f);
        if (g) conn_write(c, g);
      }
      free(f);
    }
    break;
  case F_PUSH:
    if (I.role != ROLE_BROKER) return;
    bus__qpush_local(name, data, dlen, 0);
    serve_queue(name);
    break;
  case F_WANT: {
    if (I.role != ROLE_BROKER) return;
    char *q = strdup(name);
    char **nw = q ? realloc(src->wants, (size_t)(src->nwants + 1) * sizeof(char *)) : NULL;
    if (!nw) { free(q); return; }
    src->wants = nw;
    src->wants[src->nwants++] = q;
    serve_queue(name);
    break;
  }
  case F_ITEM:
    if (I.role != ROLE_PEER) return;
    bus__qpush_local(name, data, dlen, 0);
    uv_mutex_lock(&I.mu); forget_asked_locked(name); uv_mutex_unlock(&I.mu);
    break;
  default:
    break;
  }
}

static void alloc_cb(uv_handle_t *h, size_t sug, uv_buf_t *buf) {
  Conn *c = (Conn *)h;
  if (c->rcap - c->rlen < sug) {
    size_t cap = c->rcap ? c->rcap : 4096;
    while (cap - c->rlen < sug) cap *= 2;
    char *nb = realloc(c->rbuf, cap);
    if (!nb) { *buf = uv_buf_init(NULL, 0); return; }
    c->rbuf = nb; c->rcap = cap;
  }
  *buf = uv_buf_init(c->rbuf + c->rlen, (unsigned)(c->rcap - c->rlen));
}

static void read_cb(uv_stream_t *s, ssize_t nread, const uv_buf_t *buf) {
  (void)buf;
  Conn *c = (Conn *)s;
  if (nread < 0) { conn_lost(c); return; }
  c->rlen += (size_t)nread;
  size_t off = 0;
  while (!c->dead && c->rlen - off >= 4) {
    const unsigned char *b = (const unsigned char *)c->rbuf + off;
    size_t rest = ((size_t)b[0] << 24) | ((size_t)b[1] << 16) | ((size_t)b[2] << 8) | b[3];
    if (rest < 3 || rest > IPC_FRAME_MAX) { conn_lost(c); return; } /* not our protocol */
    if (c->rlen - off < 4 + rest) break;
    int type = b[4];
    size_t nl = ((size_t)b[5] << 8) | b[6];
    if (3 + nl > rest) { conn_lost(c); return; }
    char name[0x10000];
    memcpy(name, b + 7, nl); name[nl] = 0;
    handle_frame(c, type, name, (const char *)b + 7 + nl, rest - 3 - nl);
    off += 4 + rest;
  }
  if (c->dead) return;
  memmove(c->rbuf, c->rbuf + off, c->rlen - off);
  c->rlen -= off;
}

/* ---- connections ---------------------------------------------------------- */
static void conn_free_cb(uv_handle_t *h) {
  Conn *c = (Conn *)h;
  for (int i = 0; i < c->nwants; i++) free(c->wants[i]);
  free(c->wants);
  free(c->rbuf);
  free(c);
}

static void retry_cb(uv_timer_t *t) {
  (void)t;
  if (I.role == ROLE_PEER && !I.connected && !I.connecting) start_role();
}

static void schedule_retry(void) {
  if (!I.retry_init) {
    uv_timer_init(I.loop, &I.retry);
    uv_unref((uv_handle_t *)&I.retry);
    I.retry_init = 1;
  }
  uv_timer_start(&I.retry, retry_cb, IPC_RETRY_MS, 0);
}

static void conn_unlink(Conn *c) {
  for (Conn **pp = &I.conns; *pp; pp = &(*pp)->next)
    if (*pp == c) { *pp = c->next; break; }
}

static void conn_lost(Conn *c) {
  if (c->dead) return;
  c->dead = 1;
  conn_unlink(c);
  uv_close((uv_handle_t *)&c->pipe, conn_free_cb);
  if (I.role == ROLE_PEER) {
    /* The broker is gone, and with it every ask it was holding for us. */
    I.connected = 0;
    uv_mutex_lock(&I.mu);
    for (int i = 0; i < I.nasked; i++) free(I.asked[i]);
    I.nasked = 0;
    uv_mutex_unlock(&I.mu);
    schedule_retry();
  }
}

static Conn *conn_new(void) {
  Conn *c = calloc(1, sizeof *c);
  if (!c) return NULL;
  if (uv_pipe_init(I.loop, &c->pipe, 0) != 0) { free(c); return NULL; }
  /* The bus must not keep a finished process alive just because it is joined
   * to other processes; the caller's own work holds the loop open. */
  uv_unref((uv_handle_t *)&c->pipe);
  return c;
}

/* Send what the peer outbox holds. Main thread. Unsent frames stay queued. */
static void flush_outbox(void) {
  if (I.role != ROLE_PEER || !I.connected || !I.conns) return;
  uv_mutex_lock(&I.mu);
  Frame *list = I.ob_head;
  I.ob_head = I.ob_tail = NULL; I.ob_n = 0;
  uv_mutex_unlock(&I.mu);
  Conn *up = I.conns;
  while (list) {
    Frame *f = list; list = f->next; f->next = NULL;
    conn_write(up, f);
  }
}

static void on_connect(uv_connect_t *req, int status) {
  Conn *c = (Conn *)req->handle;
  free(req);
  I.connecting = 0;
  if (I.role != ROLE_PEER) { if (!c->dead) { c->dead = 1; uv_close((uv_handle_t *)&c->pipe, conn_free_cb); } return; }
  if (status < 0) {
    c->dead = 1;
    uv_close((uv_handle_t *)&c->pipe, conn_free_cb);
    schedule_retry();
    return;
  }
  c->next = NULL;
  I.conns = c;
  I.connected = 1;
  uv_read_start((uv_stream_t *)&c->pipe, alloc_cb, read_cb);
  flush_outbox();
}

static void on_connection(uv_stream_t *srv, int status) {
  if (status < 0) return;
  Conn *c = conn_new();
  if (!c) return;
  if (uv_accept(srv, (uv_stream_t *)&c->pipe) != 0) {
    c->dead = 1;
    uv_close((uv_handle_t *)&c->pipe, conn_free_cb);
    return;
  }
  c->next = I.conns; I.conns = c;
  uv_read_start((uv_stream_t *)&c->pipe, alloc_cb, read_cb);
}

#ifndef _WIN32
static int try_lock(void) {
  if (I.lockfd < 0) {
    I.lockfd = open(I.lockpath, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (I.lockfd < 0) return 0;
  }
  return flock(I.lockfd, LOCK_EX | LOCK_NB) == 0;
}
#endif

/* Holding the lock: take over the endpoint. Whatever socket file is there
 * belongs to a broker that no longer holds the lock, i.e. a dead one. */
static int become_broker(void) {
#ifndef _WIN32
  unlink(I.path);
#endif
  if (uv_pipe_init(I.loop, &I.listener, 0) != 0) return 0;
  int rc = uv_pipe_bind(&I.listener, I.path);
  if (rc == 0) rc = uv_listen((uv_stream_t *)&I.listener, 64, on_connection);
  if (rc != 0) {
    uv_close((uv_handle_t *)&I.listener, NULL);
    /* Let someone else try: holding the lock without the socket would leave
     * the endpoint with no broker at all. */
    flock(I.lockfd, LOCK_UN);
    return 0;
  }
#ifndef _WIN32
  chmod(I.path, 0600); /* same-user processes only: the bus carries agent traffic */
#endif
  uv_unref((uv_handle_t *)&I.listener);
  I.listening = 1;
  set_role(ROLE_BROKER);
  /* Our own queued pushes are now local work; queued publishes had nobody to
   * reach yet, and asks have nobody to answer them. */
  uv_mutex_lock(&I.mu);
  Frame *list = I.ob_head;
  I.ob_head = I.ob_tail = NULL; I.ob_n = 0;
  for (int i = 0; i < I.nasked; i++) free(I.asked[i]);
  I.nasked = 0;
  uv_mutex_unlock(&I.mu);
  while (list) {
    Frame *f = list; list = f->next;
    const unsigned char *b = (const unsigned char *)f->buf;
    if (f->type == F_PUSH) {
      size_t nl = ((size_t)b[5] << 8) | b[6];
      char name[0x10000];
      memcpy(name, b + 7, nl); name[nl] = 0;
      bus__qpush_local(name, (const char *)b + 7 + nl, f->len - 7 - nl, 0);
    } else if (f->type == F_PUB) {
      uv_mutex_lock(&I.mu); I.dropped++; uv_mutex_unlock(&I.mu);
    }
    free(f);
  }
  return 1;
}

static void start_role(void) {
#ifndef _WIN32
  if (try_lock() && become_broker()) return;
#endif
  set_role(ROLE_PEER);
  Conn *c = conn_new();
  uv_connect_t *req = c ? malloc(sizeof *req) : NULL;
  if (!req) {
    if (c) { c->dead = 1; uv_close((uv_handle_t *)&c->pipe, conn_free_cb); }
    schedule_retry();
    return;
  }
  I.connecting = 1;
  uv_pipe_connect(req, &c->pipe, I.path, on_connect);
}

/* ---- hooks called by lbus.c ----------------------------------------------- */

/* Queue a frame for the broker, from any thread. 0 when the outbox is full. */
static int outbox_add(Frame *f) {
  uv_mutex_lock(&I.mu);
  if (I.ob_n >= IPC_OUTBOX_MAX) { uv_mutex_unlock(&I.mu); return 0; }
  if (I.ob_tail) I.ob_tail->next = f; else I.ob_head = f;
  I.ob_tail = f; I.ob_n++;
  uv_mutex_unlock(&I.mu);
  if (bus__on_main()) flush_outbox(); else bus__wake();
  return 1;
}

int ipc__push_hook(const char *q, const char *d, size_t n) {
  ipc_ready();
  uv_mutex_lock(&I.mu);
  int go = I.role == ROLE_PEER && shared_queue(q);
  uv_mutex_unlock(&I.mu);
  if (!go) return 0;
  Frame *f = frame_new(F_PUSH, q, d, n);
  if (!f) return 0;
  if (outbox_add(f)) return 1;
  free(f);
  return 0; /* the outbox is full: keep the item as local work, never drop it */
}

void ipc__pushed_local(const char *q) {
  ipc_ready();
  uv_mutex_lock(&I.mu);
  int go = I.role == ROLE_BROKER && shared_queue(q);
  uv_mutex_unlock(&I.mu);
  if (!go) return;
  if (bus__on_main()) serve_queue(q); else bus__wake(); /* service() serves it */
}

void ipc__want_hook(const char *q) {
  ipc_ready();
  uv_mutex_lock(&I.mu);
  int go = I.role == ROLE_PEER && I.connected && shared_queue(q);
  for (int i = 0; go && i < I.nasked; i++) if (!strcmp(I.asked[i], q)) go = 0;
  char *dup = go ? strdup(q) : NULL;
  char **na = dup ? realloc(I.asked, (size_t)(I.nasked + 1) * sizeof(char *)) : NULL;
  if (na) { I.asked = na; I.asked[I.nasked++] = dup; } else free(dup);
  uv_mutex_unlock(&I.mu);
  if (!na) return;
  Frame *f = frame_new(F_WANT, q, "", 0);
  if (f && outbox_add(f)) return;
  free(f);
  uv_mutex_lock(&I.mu); forget_asked_locked(q); uv_mutex_unlock(&I.mu);
}

void ipc__pub_hook(const char *topic, const char *d, size_t n) {
  if (I.role == ROLE_NONE || !shared_topic(topic)) return;
  Frame *f = frame_new(F_PUB, topic, d, n);
  if (!f) return;
  if (I.role == ROLE_PEER) {
    if (!outbox_add(f)) { uv_mutex_lock(&I.mu); I.dropped++; uv_mutex_unlock(&I.mu); free(f); }
    return;
  }
  for (Conn *c = I.conns; c; c = c->next) {
    if (c->dead) continue;
    Frame *g = frame_copy(f);
    if (g) conn_write(c, g);
  }
  free(f);
}

void ipc__service(void) {
  if (I.role == ROLE_PEER) flush_outbox();
  else if (I.role == ROLE_BROKER) serve_all();
}

/* ---- Lua ------------------------------------------------------------------ */
static void teardown(void) {
  while (I.conns) {
    Conn *c = I.conns;
    I.conns = c->next;
    c->dead = 1;
    uv_close((uv_handle_t *)&c->pipe, conn_free_cb);
  }
  if (I.listening) {
    uv_close((uv_handle_t *)&I.listener, NULL);
    I.listening = 0;
#ifndef _WIN32
    unlink(I.path);
#endif
  }
  if (I.retry_init) uv_timer_stop(&I.retry);
#ifndef _WIN32
  if (I.lockfd >= 0) { close(I.lockfd); I.lockfd = -1; } /* releases the flock */
#endif
  uv_mutex_lock(&I.mu);
  while (I.ob_head) { Frame *f = I.ob_head; I.ob_head = f->next; free(f); }
  I.ob_tail = NULL; I.ob_n = 0;
  for (int i = 0; i < I.nasked; i++) free(I.asked[i]);
  I.nasked = 0;
  I.role = ROLE_NONE;
  free(I.topics); free(I.queues); I.topics = I.queues = NULL;
  uv_mutex_unlock(&I.mu);
  I.connected = I.connecting = 0;
  free(I.endpoint); free(I.path); free(I.lockpath);
  I.endpoint = I.path = I.lockpath = NULL;
}

static char *opt_pattern(lua_State *L, const char *field, const char *dflt) {
  const char *v = dflt;
  if (lua_istable(L, 2)) {
    lua_getfield(L, 2, field);
    if (!lua_isnil(L, -1)) v = luaL_checkstring(L, -1);
    lua_pop(L, 1);
  }
  return v ? strdup(v) : NULL;
}

/* bus.connect(endpoint, { topics = glob, queues = glob }) -> role | nil, err
 * topics defaults to "*" (every publication is shared); queues defaults to
 * none, because sharing a queue moves its items to another process and that
 * must be asked for by name. Main thread only. */
int ipc__l_connect(lua_State *L) {
  const char *ep = luaL_checkstring(L, 1);
  ipc_ready();
#ifdef _WIN32
  lua_pushnil(L);
  lua_pushstring(L, "ipc:// is not supported on Windows");
  return 2;
#else
  if (!bus__on_main()) return luaL_error(L, "bus.connect: main thread only");
  if (strncmp(ep, "ipc://", 6) != 0 || !ep[6]) {
    lua_pushnil(L);
    lua_pushfstring(L, "bus.connect: endpoint must be ipc://<path>, got %s", ep);
    return 2;
  }
  if (I.role != ROLE_NONE) {
    lua_pushnil(L);
    lua_pushfstring(L, "bus.connect: already joined to %s; bus.disconnect() first", I.endpoint);
    return 2;
  }
  I.loop = bus__attach(L);
  char *topics = opt_pattern(L, "topics", "*");
  char *queues = opt_pattern(L, "queues", NULL);
  size_t pl = strlen(ep + 6);
  char *lock = malloc(pl + 6);
  if (lock) { memcpy(lock, ep + 6, pl); memcpy(lock + pl, ".lock", 6); }
  uv_mutex_lock(&I.mu);
  I.topics = topics; I.queues = queues;
  uv_mutex_unlock(&I.mu);
  I.endpoint = strdup(ep);
  I.path = strdup(ep + 6);
  I.lockpath = lock;
  if (!I.endpoint || !I.path || !I.lockpath) {
    teardown();
    return luaL_error(L, "bus.connect: out of memory");
  }
  start_role();
  lua_pushstring(L, I.role == ROLE_BROKER ? "broker" : "peer");
  return 1;
#endif
}

/* bus.disconnect() -> true. A broker that leaves releases the lock, so a peer
 * takes over on its next retry. */
int ipc__l_disconnect(lua_State *L) {
  ipc_ready();
  if (I.role != ROLE_NONE) teardown();
  lua_pushboolean(L, 1);
  return 1;
}

/* bus.ipc() -> info | nil when not joined */
int ipc__l_info(lua_State *L) {
  ipc_ready();
  if (I.role == ROLE_NONE) { lua_pushnil(L); return 1; }
  int peers = 0;
  for (Conn *c = I.conns; c; c = c->next) if (!c->dead) peers++;
  uv_mutex_lock(&I.mu);
  uint64_t sent = I.sent, recv = I.received, drop = I.dropped;
  int ob = I.ob_n;
  uv_mutex_unlock(&I.mu);
  lua_newtable(L);
  lua_pushstring(L, I.endpoint);  lua_setfield(L, -2, "endpoint");
  lua_pushstring(L, I.role == ROLE_BROKER ? "broker" : "peer"); lua_setfield(L, -2, "role");
  lua_pushboolean(L, I.role == ROLE_BROKER || I.connected); lua_setfield(L, -2, "connected");
  lua_pushinteger(L, I.role == ROLE_BROKER ? peers : 0); lua_setfield(L, -2, "peers");
  lua_pushinteger(L, (lua_Integer)sent);  lua_setfield(L, -2, "sent");
  lua_pushinteger(L, (lua_Integer)recv);  lua_setfield(L, -2, "received");
  lua_pushinteger(L, (lua_Integer)drop);  lua_setfield(L, -2, "dropped");
  lua_pushinteger(L, ob);                 lua_setfield(L, -2, "outbox");
  return 1;
}
