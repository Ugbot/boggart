/* lframe.c -- frame scheduling on the uv loop (BSWARM-96, perf plan T4-7).
 *
 * A UI that paints wherever state changes paints many times per loop turn
 * when a burst arrives (a dozen stream chunks in one read), and one that
 * paints on a timer wakes an idle process for nothing. This module makes a
 * paint a request: any number of request() calls in one loop iteration become
 * at most ONE render, run from a uv_check handle -- after the iteration's I/O
 * callbacks, so it sees all of their changes -- and when nothing is requested
 * no handle is active at all, so an idle loop never wakes for frames.
 *
 * The handles, and why each:
 *   check  runs the render after poll; started by request(), stopped by the
 *          render, so it costs nothing while clean.
 *   idle   an active idle handle makes uv's poll timeout zero. Without it a
 *          request made outside any callback (between two uv.run("once")
 *          calls) would wait in poll for an unrelated event before its check
 *          ran. uv_prepare cannot do this job: it runs just before poll but
 *          cannot shorten poll's timeout, which is all that is needed here.
 *   timer  min_ms throttling: a request inside the interval arms a one-shot
 *          timer for the remainder instead of spinning on idle; the timer
 *          wakes poll and the check renders in that same iteration.
 *
 * Handle .data is left NULL and the scheduler is recovered from the handle's
 * address, for the reason lworker.c gives: luv's loop_gc closes every handle
 * on the loop at shutdown with a callback that reads .data as its own type and
 * returns early only on NULL.
 *
 * Lua (require("frame")):
 *   frame.new(render_fn [, min_ms]) -> f
 *   f:request()        mark dirty; renders once at the end of this iteration
 *   f:stats() -> { requests, renders, checks }   checks = check callbacks run
 *   f:close()
 */
#include <stdlib.h>
#include <stddef.h>
#include <stdio.h>

#include "uv.h"
#include "lua.h"
#include "lauxlib.h"

extern uv_loop_t *luv_loop(lua_State *L);

#define FRAME_MT "boggart.frame"

typedef struct frame_s {
  uv_check_t check;
  uv_idle_t idle;
  uv_timer_t timer;
  lua_State *L;          /* the creating state's main thread */
  int fnref;
  uint64_t min_ms;
  uint64_t last_ms;
  int dirty, active, closing, closed_n;
  lua_Integer requests, renders, checks;
} frame_t;

typedef struct { frame_t *f; } frame_ud;

#define FROM(ptr, member) ((frame_t *)((char *)(ptr) - offsetof(frame_t, member)))

static void deactivate(frame_t *f) {
  if (!f->active) return;
  uv_check_stop(&f->check);
  uv_idle_stop(&f->idle);
  uv_timer_stop(&f->timer);
  f->active = 0;
}

static void idle_cb(uv_idle_t *h) { (void)h; /* its being active is the point */ }
static void timer_cb(uv_timer_t *h) { (void)h; /* waking poll is the point */ }

static void render(frame_t *f) {
  lua_State *L = f->L;
  f->dirty = 0;
  f->last_ms = uv_now(f->check.loop);
  f->renders++;
  deactivate(f);
  lua_rawgeti(L, LUA_REGISTRYINDEX, f->fnref);
  if (lua_pcall(L, 0, 0, 0) != LUA_OK) {
    /* A paint error must not unwind through uv_run into whoever is pumping the
     * loop; report it and keep the scheduler usable for the next frame. */
    fprintf(stderr, "frame render error: %s\n", lua_tostring(L, -1));
    lua_pop(L, 1);
  }
}

static void check_cb(uv_check_t *h) {
  frame_t *f = FROM(h, check);
  f->checks++;
  if (!f->dirty || f->closing) { deactivate(f); return; }
  uint64_t now = uv_now(h->loop);
  if (f->min_ms && f->renders > 0 && now - f->last_ms < f->min_ms) {
    /* Too soon: sleep until the interval is up rather than spin on idle. */
    uv_idle_stop(&f->idle);
    uv_timer_start(&f->timer, timer_cb, f->min_ms - (now - f->last_ms), 0);
    return;
  }
  render(f);
}

static void closed_cb(uv_handle_t *h) {
  /* Which handle it was does not matter: free after the third. The handles
   * are members of frame_t, so recover it from whichever this is. */
  frame_t *f;
  if (h->type == UV_CHECK) f = FROM(h, check);
  else if (h->type == UV_IDLE) f = FROM(h, idle);
  else f = FROM(h, timer);
  if (++f->closed_n == 3) free(f);
}

static void frame_close(lua_State *L, frame_t *f) {
  if (f->closing) return;
  f->closing = 1;
  deactivate(f);
  luaL_unref(L, LUA_REGISTRYINDEX, f->fnref);
  f->fnref = LUA_NOREF;
  if (uv_is_closing((uv_handle_t *)&f->check)) return; /* the loop got there first */
  uv_close((uv_handle_t *)&f->check, closed_cb);
  uv_close((uv_handle_t *)&f->idle, closed_cb);
  uv_close((uv_handle_t *)&f->timer, closed_cb);
}

static frame_t *check_frame(lua_State *L) {
  frame_ud *u = (frame_ud *)luaL_checkudata(L, 1, FRAME_MT);
  if (!u->f || u->f->closing) luaL_error(L, "frame: scheduler is closed");
  return u->f;
}

static int l_new(lua_State *L) {
  luaL_checktype(L, 1, LUA_TFUNCTION);
  lua_Integer min_ms = luaL_optinteger(L, 2, 0);
  luaL_argcheck(L, min_ms >= 0, 2, "min_ms must not be negative");
  /* The loop is luv's: make sure luv has bound one to this state. */
  lua_getglobal(L, "require");
  lua_pushliteral(L, "uv");
  lua_call(L, 1, 0);
  uv_loop_t *loop = luv_loop(L);
  frame_t *f = (frame_t *)calloc(1, sizeof *f);
  if (!f) return luaL_error(L, "frame: out of memory");
  uv_check_init(loop, &f->check);
  uv_idle_init(loop, &f->idle);
  uv_timer_init(loop, &f->timer);
  f->min_ms = (uint64_t)min_ms;
  lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_MAINTHREAD);
  f->L = lua_tothread(L, -1);
  lua_pop(L, 1);
  lua_pushvalue(L, 1);
  f->fnref = luaL_ref(L, LUA_REGISTRYINDEX);
  frame_ud *u = (frame_ud *)lua_newuserdatauv(L, sizeof *u, 0);
  u->f = f;
  luaL_setmetatable(L, FRAME_MT);
  return 1;
}

static int l_request(lua_State *L) {
  frame_t *f = check_frame(L);
  f->requests++;
  f->dirty = 1;
  if (!f->active) {
    f->active = 1;
    uv_check_start(&f->check, check_cb);
    uv_idle_start(&f->idle, idle_cb);
  }
  return 0;
}

static int l_stats(lua_State *L) {
  frame_ud *u = (frame_ud *)luaL_checkudata(L, 1, FRAME_MT);
  frame_t *f = u->f;
  lua_createtable(L, 0, 4);
  lua_pushinteger(L, f ? f->requests : 0); lua_setfield(L, -2, "requests");
  lua_pushinteger(L, f ? f->renders : 0);  lua_setfield(L, -2, "renders");
  lua_pushinteger(L, f ? f->checks : 0);   lua_setfield(L, -2, "checks");
  lua_pushboolean(L, f && f->active);      lua_setfield(L, -2, "active");
  return 1;
}

static int l_close(lua_State *L) {
  frame_ud *u = (frame_ud *)luaL_checkudata(L, 1, FRAME_MT);
  if (u->f) { frame_close(L, u->f); u->f = NULL; }
  return 0;
}

int luaopen_boggart_frame(lua_State *L) {
  static const luaL_Reg m[] = {
    { "request", l_request }, { "stats", l_stats }, { "close", l_close },
    { "__gc", l_close }, { NULL, NULL } };
  static const luaL_Reg f[] = { { "new", l_new }, { NULL, NULL } };
  if (luaL_newmetatable(L, FRAME_MT)) {
    luaL_setfuncs(L, m, 0);
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
  }
  lua_pop(L, 1);
  luaL_newlib(L, f);
  return 1;
}
