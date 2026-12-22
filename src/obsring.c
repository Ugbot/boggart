/* obsring.c -- see obsring.h for what and why.
 *
 * ---- why a short mutex per ring and not a lock-free SPSC --------------------
 * Drop-oldest means the PRODUCER must move the tail when the ring is full, and
 * the tail is the consumer's index. A lock-free SPSC cannot do that without a
 * CAS race between "producer discards the oldest" and "consumer reads the
 * oldest", plus the acquire/release reasoning jwriter.c deliberately avoids
 * (see its header: weakly ordered arm64, MSVC's <stdatomic.h>). A per-ring
 * mutex makes both sides trivially right. It is held only for a fixed-size
 * memcpy on either side -- the drainer copies a batch out and releases it
 * before touching SQLite -- so the emitter never waits on I/O, only, rarely,
 * on another thread's memcpy. The rings are per thread, so two emitters never
 * share one.
 *
 * The registry of rings has its own mutex, taken when a ring is created,
 * retired or freed and when a drainer walks the list -- never on the emit
 * path, which reaches its ring through a thread-local pointer.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "uv.h"
#include "lua.h"
#include "lauxlib.h"
#include "obsring.h"

#if defined(_MSC_VER)
#define OBS_TLS __declspec(thread)
#else
#define OBS_TLS _Thread_local
#endif

#define OBS_DEFAULT_CAP 4096u
#define OBS_MIN_CAP 4u
#define OBS_MAX_CAP (1u << 20)

typedef struct obs_ring {
  struct obs_ring *next;      /* registry list; under g_reg */
  uv_mutex_t mu;              /* everything below */
  obs_rec *slots;
  uint32_t cap;
  uint64_t head;              /* records ever written */
  uint64_t tail;              /* oldest record still held */
  uint64_t seq;
  uint64_t pushed, dropped, drained;
  int retired;                /* the owning thread has exited */
  char thread[OBS_THREAD_MAX];
} obs_ring;

static uv_once_t g_once = UV_ONCE_INIT;
static uv_mutex_t g_reg;
static obs_ring *g_rings = NULL;
static uint32_t g_cap = OBS_DEFAULT_CAP;     /* under g_reg */
static int g_thread_seq = 0;                 /* under g_reg */
/* Counts from rings already freed, so totals never go backwards. */
static uint64_t g_freed_pushed = 0, g_freed_dropped = 0, g_freed_drained = 0;

static OBS_TLS obs_ring *t_ring = NULL;

static void reg_init(void) { uv_mutex_init(&g_reg); }

static int64_t now_ms(void) {
  uv_timeval64_t tv;
  if (uv_gettimeofday(&tv) != 0) return (int64_t)time(NULL) * 1000;
  return (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
}

static void copy_str(char *dst, size_t cap, const char *src) {
  if (!src) { dst[0] = '\0'; return; }
  size_t n = strlen(src);
  if (n >= cap) n = cap - 1;
  memcpy(dst, src, n);
  dst[n] = '\0';
}

static obs_ring *ring_get(void) {
  if (t_ring) return t_ring;
  uv_once(&g_once, reg_init);
  obs_ring *r = (obs_ring *)calloc(1, sizeof *r);
  if (!r) return NULL;
  uv_mutex_lock(&g_reg);
  r->cap = g_cap;
  int n = ++g_thread_seq;
  uv_mutex_unlock(&g_reg);
  r->slots = (obs_rec *)calloc(r->cap, sizeof(obs_rec));
  if (!r->slots || uv_mutex_init(&r->mu) != 0) { free(r->slots); free(r); return NULL; }
  snprintf(r->thread, sizeof r->thread, "thread-%d", n);
  uv_mutex_lock(&g_reg);
  r->next = g_rings;
  g_rings = r;
  uv_mutex_unlock(&g_reg);
  t_ring = r;
  return r;
}

int obs_emit(const char *kind, const char *name, int has_value, double value,
             const char *text) {
  obs_ring *r = ring_get();
  if (!r) return -1;
  int64_t ts = now_ms(); /* outside the lock: a syscall on some platforms */
  uv_mutex_lock(&r->mu);
  if (r->head - r->tail == r->cap) { r->tail++; r->dropped++; }
  obs_rec *s = &r->slots[r->head % r->cap];
  s->seq = ++r->seq;
  s->ts_ms = ts;
  s->has_value = has_value;
  s->value = has_value ? value : 0;
  copy_str(s->kind, sizeof s->kind, kind);
  copy_str(s->name, sizeof s->name, name);
  copy_str(s->text, sizeof s->text, text);
  memcpy(s->thread, r->thread, sizeof s->thread);
  r->head++;
  r->pushed++;
  uv_mutex_unlock(&r->mu);
  return 0;
}

void obs_set_thread(const char *name) {
  obs_ring *r = ring_get();
  if (!r || !name) return;
  uv_mutex_lock(&r->mu);
  copy_str(r->thread, sizeof r->thread, name);
  uv_mutex_unlock(&r->mu);
}

void obs_thread_exit(void) {
  obs_ring *r = t_ring;
  if (!r) return;
  t_ring = NULL;
  uv_mutex_lock(&r->mu);
  r->retired = 1;
  uv_mutex_unlock(&r->mu);
}

/* Unlink and free retired rings with nothing left in them. Caller holds g_reg;
 * a retired ring has no emitter, so once empty nobody else can touch it except
 * a drainer, and every drainer walks the list under g_reg. */
static void reap_locked(void) {
  obs_ring **pp = &g_rings;
  while (*pp) {
    obs_ring *r = *pp;
    uv_mutex_lock(&r->mu);
    int dead = r->retired && r->head == r->tail;
    uv_mutex_unlock(&r->mu);
    if (dead) {
      *pp = r->next;
      g_freed_pushed += r->pushed;
      g_freed_dropped += r->dropped;
      g_freed_drained += r->drained;
      uv_mutex_destroy(&r->mu);
      free(r->slots);
      free(r);
    } else {
      pp = &r->next;
    }
  }
}

#define OBS_BATCH 256

int obs_drain(obs_sink fn, void *ud, int max) {
  uv_once(&g_once, reg_init);
  if (max <= 0) max = 0x7fffffff;
  static OBS_TLS obs_rec *buf = NULL; /* per drainer thread; reused */
  if (!buf) { buf = (obs_rec *)malloc(sizeof(obs_rec) * OBS_BATCH); if (!buf) return 0; }
  int taken = 0;
  uv_mutex_lock(&g_reg);
  for (obs_ring *r = g_rings; r && taken < max; r = r->next) {
    for (;;) {
      int want = max - taken < OBS_BATCH ? max - taken : OBS_BATCH;
      int n = 0;
      uv_mutex_lock(&r->mu);
      while (n < want && r->tail != r->head) {
        buf[n++] = r->slots[r->tail % r->cap];
        r->tail++;
      }
      r->drained += (uint64_t)n;
      uv_mutex_unlock(&r->mu);
      /* The sink runs with only the registry lock held: emitters on this ring
       * are already free to write again. A sink that does I/O should buffer
       * and write after obs_drain returns (jwriter.c does), so a thread making
       * its first ring is not kept waiting on the registry. */
      for (int i = 0; i < n; i++) fn(&buf[i], ud);
      taken += n;
      if (n < want || taken >= max) break;
    }
  }
  reap_locked();
  uv_mutex_unlock(&g_reg);
  return taken;
}

void obs_stats(obs_totals *out) {
  uv_once(&g_once, reg_init);
  memset(out, 0, sizeof *out);
  uv_mutex_lock(&g_reg);
  out->pushed = g_freed_pushed;
  out->dropped = g_freed_dropped;
  out->drained = g_freed_drained;
  for (obs_ring *r = g_rings; r; r = r->next) {
    uv_mutex_lock(&r->mu);
    out->pushed += r->pushed;
    out->dropped += r->dropped;
    out->drained += r->drained;
    out->pending += r->head - r->tail;
    uv_mutex_unlock(&r->mu);
    out->rings++;
  }
  uv_mutex_unlock(&g_reg);
}

/* ---- Lua: the `obs` global -------------------------------------------------
 *   obs.emit(kind, name [, value] [, text]) -> true | nil, err
 *   obs.thread(name)          label this thread's ring
 *   obs.drain([max]) -> { {seq,ts,thread,kind,name,value,text}, ... }
 *   obs.stats() -> { pushed, dropped, drained, pending, rings, capacity }
 *   obs.capacity([n]) -> n    ring size for rings created from now on
 * Safe in workers: every call touches only this thread's ring or takes the
 * locks above. */

static int l_emit(lua_State *L) {
  const char *kind = luaL_checkstring(L, 1);
  const char *name = luaL_checkstring(L, 2);
  int has_value = 0;
  double value = 0;
  const char *text = NULL;
  if (lua_type(L, 3) == LUA_TNUMBER) {
    has_value = 1;
    value = lua_tonumber(L, 3);
    text = luaL_optstring(L, 4, NULL);
  } else {
    text = luaL_optstring(L, 3, NULL);
  }
  if (obs_emit(kind, name, has_value, value, text) != 0) {
    lua_pushnil(L);
    lua_pushliteral(L, "obs: out of memory");
    return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}

static int l_thread(lua_State *L) {
  obs_set_thread(luaL_checkstring(L, 1));
  return 0;
}

static void push_rec(const obs_rec *r, void *ud) {
  lua_State *L = (lua_State *)ud;
  lua_createtable(L, 0, 7);
  lua_pushinteger(L, (lua_Integer)r->seq); lua_setfield(L, -2, "seq");
  lua_pushinteger(L, (lua_Integer)r->ts_ms); lua_setfield(L, -2, "ts");
  lua_pushstring(L, r->thread); lua_setfield(L, -2, "thread");
  lua_pushstring(L, r->kind); lua_setfield(L, -2, "kind");
  lua_pushstring(L, r->name); lua_setfield(L, -2, "name");
  if (r->has_value) { lua_pushnumber(L, r->value); lua_setfield(L, -2, "value"); }
  if (r->text[0]) { lua_pushstring(L, r->text); lua_setfield(L, -2, "text"); }
  lua_rawseti(L, -2, (lua_Integer)lua_rawlen(L, -2) + 1);
}

static int l_drain(lua_State *L) {
  int max = (int)luaL_optinteger(L, 1, 0);
  lua_newtable(L);
  luaL_checkstack(L, 8, "obs.drain");
  obs_drain(push_rec, L, max);
  return 1;
}

static int l_stats(lua_State *L) {
  obs_totals t;
  obs_stats(&t);
  lua_createtable(L, 0, 6);
  lua_pushinteger(L, (lua_Integer)t.pushed); lua_setfield(L, -2, "pushed");
  lua_pushinteger(L, (lua_Integer)t.dropped); lua_setfield(L, -2, "dropped");
  lua_pushinteger(L, (lua_Integer)t.drained); lua_setfield(L, -2, "drained");
  lua_pushinteger(L, (lua_Integer)t.pending); lua_setfield(L, -2, "pending");
  lua_pushinteger(L, t.rings); lua_setfield(L, -2, "rings");
  uv_mutex_lock(&g_reg);
  lua_pushinteger(L, (lua_Integer)g_cap);
  uv_mutex_unlock(&g_reg);
  lua_setfield(L, -2, "capacity");
  return 1;
}

static int l_capacity(lua_State *L) {
  uv_once(&g_once, reg_init);
  uv_mutex_lock(&g_reg);
  if (!lua_isnoneornil(L, 1)) {
    lua_Integer n = luaL_checkinteger(L, 1);
    if (n < OBS_MIN_CAP) n = OBS_MIN_CAP;
    if (n > OBS_MAX_CAP) n = OBS_MAX_CAP;
    g_cap = (uint32_t)n;
  }
  lua_pushinteger(L, (lua_Integer)g_cap);
  uv_mutex_unlock(&g_reg);
  return 1;
}

int luaopen_boggart_obs(lua_State *L) {
  static const luaL_Reg f[] = {
    { "emit", l_emit }, { "thread", l_thread }, { "drain", l_drain },
    { "stats", l_stats }, { "capacity", l_capacity }, { NULL, NULL } };
  uv_once(&g_once, reg_init);
  /* The first interpreter on a thread with no ring yet is the process's own:
   * worker threads label theirs (lworker.c) before opening any library. */
  if (!t_ring) obs_set_thread("main");
  luaL_newlib(L, f);
  return 1;
}
