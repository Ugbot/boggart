/* lwork.c -- C work on libuv's threadpool, awaited from a coroutine
 * (BSWARM-49, docs/async.md step 6).
 *
 * Everything boggart waits on is a handle on one uv loop, and the scheduler
 * sleeps in one uv.run. A slow synchronous operation on that thread -- hashing
 * a large file, reading or writing one, a git run -- stops every agent, the
 * TUI and the serve until it returns. This module moves such an operation to
 * the threadpool: the caller gets a job, yields until job:done(), and takes
 * job:result() on the loop thread, where Lua values can be made.
 *
 * The job's C state is separate from the Lua userdata. If the userdata is
 * collected while the work is still running (the actor was killed), the work
 * finishes on its own and after_work frees it; the pool thread never sees a
 * lua_State.
 *
 * Lua (module work_c; lua/work.lua builds sys.work on it):
 *   work_c.start(kind, ...) -> job          queue on the threadpool
 *   work_c.sync(kind, ...)  -> results      the same work on this thread
 *   job:done() -> bool      job:result() -> the kind's results (once)
 *
 * Kinds:
 *   read_file(path)         -> bytes | nil, "<path>: <reason>"  (io.open's shape)
 *   write_file(path, data)  -> true  | nil, "<path>: <reason>"
 *   sha256_file(path)       -> 64 hex chars | nil, "<path>: <reason>"
 * An unknown kind is an error: "unknown work kind: <kind>".
 *
 * JSON decoding makes Lua tables, which only the loop thread may do, so
 * json_decode_file lives in lua/work.lua as read_file here plus a decode
 * there. Index building already runs on the pool inside lview.c.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include "uv.h"
#include "lua.h"
#include "lauxlib.h"
#include "lwork.h"
#include "lhash.h"

extern uv_loop_t *luv_loop(lua_State *L);

#define JOB_MT "boggart.workjob"

typedef struct bogjob {
  uv_work_t work;
  void *ctx;
  bogjob_run_fn run;
  bogjob_push_fn push;
  bogjob_free_fn release;
  int queued;   /* on the pool and after_work not yet run */
  int orphan;   /* the userdata was collected while queued: after_work frees */
} bogjob;

typedef struct { bogjob *j; } jobud;

static void job_free(bogjob *j) {
  if (j->ctx && j->release) j->release(j->ctx);
  free(j);
}

static void work_cb(uv_work_t *w) {
  bogjob *j = (bogjob *)w->data;
  j->run(j->ctx);
}

/* On the loop thread. An orphan's results have nobody to take them. */
static void after_work_cb(uv_work_t *w, int status) {
  (void)status;
  bogjob *j = (bogjob *)w->data;
  j->queued = 0;
  if (j->orphan) job_free(j);
}

static bogjob *check_job(lua_State *L) {
  jobud *u = (jobud *)luaL_checkudata(L, 1, JOB_MT);
  if (!u->j) luaL_error(L, "work job: result already taken");
  return u->j;
}

static int job_done(lua_State *L) {
  jobud *u = (jobud *)luaL_checkudata(L, 1, JOB_MT);
  lua_pushboolean(L, u->j == NULL || !u->j->queued);
  return 1;
}

/* The results, once. The C state is freed before push's values are returned:
 * push copies what it needs onto the Lua stack. */
static int job_result(lua_State *L) {
  bogjob *j = check_job(L);
  if (j->queued) return luaL_error(L, "work job: not finished (wait for job:done())");
  jobud *u = (jobud *)lua_touserdata(L, 1);
  int n = j->push(L, j->ctx);
  /* push returned (an error would have left u->j for __gc to free) */
  u->j = NULL;
  job_free(j);
  return n;
}

static int job_gc(lua_State *L) {
  jobud *u = (jobud *)luaL_checkudata(L, 1, JOB_MT);
  bogjob *j = u->j;
  u->j = NULL;
  if (!j) return 0;
  if (j->queued) {
    /* Still on the pool: after_work frees it. Not uv_cancel: at lua_close
     * the loop may be gone before this finalizer runs, and a killed actor's
     * leftover read or hash is only wasted work. */
    j->orphan = 1;
    return 0;
  }
  job_free(j);
  return 0;
}

static void ensure_mt(lua_State *L) {
  if (luaL_newmetatable(L, JOB_MT)) {
    static const luaL_Reg m[] = { { "done", job_done }, { "result", job_result },
                                  { "__gc", job_gc }, { NULL, NULL } };
    luaL_setfuncs(L, m, 0);
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
  }
  lua_pop(L, 1);
}

int bogjob_call(lua_State *L, int async, void *ctx,
                bogjob_run_fn run, bogjob_push_fn push, bogjob_free_fn release) {
  ensure_mt(L);
  bogjob *j = (bogjob *)calloc(1, sizeof *j);
  if (!j) { release(ctx); return luaL_error(L, "work job: out of memory"); }
  j->ctx = ctx; j->run = run; j->push = push; j->release = release;
  j->work.data = j;
  /* The userdata exists before anything can fail, so an error from here on
   * (a push out of memory) still frees ctx through __gc. */
  jobud *u = (jobud *)lua_newuserdatauv(L, sizeof *u, 0);
  u->j = j;
  luaL_setmetatable(L, JOB_MT);
  int ud = lua_gettop(L);
  uv_loop_t *loop = async ? luv_loop(L) : NULL;
  if (loop) {
    j->queued = 1;
    if (uv_queue_work(loop, &j->work, work_cb, after_work_cb) == 0) return 1;
    j->queued = 0;
  }
  /* sync, or no loop to queue on: do it here, return the results directly */
  run(ctx);
  if (async) return 1;   /* still a job, already done */
  lua_pushcfunction(L, job_result);
  lua_pushvalue(L, ud);
  lua_call(L, 1, LUA_MULTRET);
  return lua_gettop(L) - ud;
}

/* ---- the kinds ------------------------------------------------------------ */

enum { K_READ, K_WRITE, K_SHA256 };

typedef struct {
  int kind;
  char *path;
  char *data;       /* write: the bytes (a copy: the Lua string may be gone
                     * before the pool thread gets to it); read: the result */
  size_t len;
  char hex[65];
  int err;          /* errno on failure; formatted on the loop thread, where
                     * strerror's static buffer is not shared with the pool */
} filejob;

static void filejob_free(void *p) {
  filejob *f = (filejob *)p;
  free(f->path); free(f->data);
  free(f);
}

static void set_err(filejob *f, int e) { f->err = e ? e : EIO; }

/* stdio rather than uv_fs: the messages then match io.open's word for word,
 * so a caller sees the same error whether the read ran here or inline. */
static void filejob_run(void *p) {
  filejob *f = (filejob *)p;
  if (f->kind == K_WRITE) {
    FILE *fp = fopen(f->path, "wb");
    if (!fp) { set_err(f, errno); return; }
    size_t w = f->len ? fwrite(f->data, 1, f->len, fp) : 0;
    int e = (w != f->len) ? errno : 0;
    if (fclose(fp) != 0 && !e) e = errno ? errno : EIO;
    if (e || w != f->len) set_err(f, e ? e : EIO);
    free(f->data); f->data = NULL;
    return;
  }
  FILE *fp = fopen(f->path, "rb");
  if (!fp) { set_err(f, errno); return; }
  char chunk[65536];
  size_t got;
  if (f->kind == K_SHA256) {
    bog_sha256 c;
    bog_sha256_init(&c);
    while ((got = fread(chunk, 1, sizeof chunk, fp)) > 0) bog_sha256_update(&c, chunk, got);
    if (ferror(fp)) { int e = errno ? errno : EIO; fclose(fp); set_err(f, e); return; }
    fclose(fp);
    unsigned char d[32];
    bog_sha256_final(&c, d);
    static const char *hx = "0123456789abcdef";
    for (int i = 0; i < 32; i++) { f->hex[2*i] = hx[d[i] >> 4]; f->hex[2*i+1] = hx[d[i] & 15]; }
    f->hex[64] = '\0';
    return;
  }
  size_t cap = 0, len = 0;
  char *buf = NULL;
  while ((got = fread(chunk, 1, sizeof chunk, fp)) > 0) {
    if (len + got > cap) {
      size_t nc = cap ? cap * 2 : 262144;
      while (nc < len + got) nc *= 2;
      char *nb = (char *)realloc(buf, nc);
      if (!nb) { free(buf); fclose(fp); set_err(f, ENOMEM); return; }
      buf = nb; cap = nc;
    }
    memcpy(buf + len, chunk, got);
    len += got;
  }
  if (ferror(fp)) { int e = errno ? errno : EIO; free(buf); fclose(fp); set_err(f, e); return; }
  fclose(fp);
  f->data = buf; f->len = len;
}

static int filejob_push(lua_State *L, void *p) {
  filejob *f = (filejob *)p;
  if (f->err) {
    lua_pushnil(L);
    lua_pushfstring(L, "%s: %s", f->path, strerror(f->err));
    return 2;
  }
  if (f->kind == K_WRITE) lua_pushboolean(L, 1);
  else if (f->kind == K_SHA256) lua_pushlstring(L, f->hex, 64);
  else lua_pushlstring(L, f->data ? f->data : "", f->len);
  return 1;
}

static int start_kind(lua_State *L, int async) {
  const char *kind = luaL_checkstring(L, 1);
  int k;
  if (strcmp(kind, "read_file") == 0) k = K_READ;
  else if (strcmp(kind, "write_file") == 0) k = K_WRITE;
  else if (strcmp(kind, "sha256_file") == 0) k = K_SHA256;
  else return luaL_error(L, "unknown work kind: %s", kind);
  size_t pl;
  const char *path = luaL_checklstring(L, 2, &pl);
  size_t dl = 0;
  const char *data = k == K_WRITE ? luaL_checklstring(L, 3, &dl) : NULL;
  filejob *f = (filejob *)calloc(1, sizeof *f);
  if (!f) return luaL_error(L, "work job: out of memory");
  f->kind = k;
  f->path = (char *)malloc(pl + 1);
  if (f->path) memcpy(f->path, path, pl + 1);
  if (k == K_WRITE) {
    f->data = (char *)malloc(dl ? dl : 1);
    if (f->data && dl) memcpy(f->data, data, dl);
    f->len = dl;
  }
  if (!f->path || (k == K_WRITE && !f->data)) {
    filejob_free(f);
    return luaL_error(L, "work job: out of memory");
  }
  return bogjob_call(L, async, f, filejob_run, filejob_push, filejob_free);
}

static int l_start(lua_State *L) { return start_kind(L, 1); }
static int l_sync(lua_State *L) { return start_kind(L, 0); }

int luaopen_boggart_work(lua_State *L) {
  ensure_mt(L);
  static const luaL_Reg f[] = { { "start", l_start }, { "sync", l_sync }, { NULL, NULL } };
  luaL_newlib(L, f);
  return 1;
}
