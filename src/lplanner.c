/* lplanner.c -- the planner core in C: GOAP A* and HTN decomposition with
 * backtracking (docs/planner.md), exposed to Lua as require("planner_c").
 *
 * lua/goap.lua and lua/htn.lua keep their APIs and their Lua implementations
 * (search_lua, plan_lua); they call into this core when it is present and fall
 * back when it says "not mine" (returns false). The Lua versions stay because
 * they are the specification: tests/planner_c.lua checks this core against
 * them on randomised domains, so "the same plan" is a tested claim, not a
 * hope. Equivalence includes the awkward parts -- tie-breaking, the expansion
 * counter, budget exhaustion and the exact failure reason -- because a caller
 * that sees "precondition of x does not hold" from one and "no method
 * applies" from the other is debugging the planner, not its domain.
 *
 * Why C at all: the Lua search copies a state table and a plan array per
 * generated node and scans the open list linearly; on a domain of a few
 * hundred actions that is the whole turn. Here a world-state is four machine
 * words, conditions are mask compares, the open list is a heap, the best-g map
 * is an open-addressed hash, and a plan is a parent chain.
 *
 * Bounded on every axis, after planner.md §2: PLAN_MAX_ATOMS is a hard cap
 * (a domain over it is handed back to Lua, not truncated), and the expansion,
 * depth and plan-length budgets come from the Lua side's LIMITS so the two
 * implementations give up at the same point. Decomposition runs on an
 * explicit choice stack, not C recursion. All scratch lives in one userdata
 * with a __gc, so a Lua error (out of memory while pushing a result) cannot
 * leak it. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include "lua.h"
#include "lauxlib.h"
#include "bogassert.h"

#define PLAN_MAX_ATOMS 256
#define PW (PLAN_MAX_ATOMS / 64)
#define SCRATCH_MT "boggart.planner.scratch"

typedef struct { uint64_t w[PW]; } Bits;
/* Satisfied iff (state & care) == val: care marks the atoms the condition
 * names, val the ones it wants true. Lua's satisfies() compares
 * (state[atom] == true) ~= (want == true), so only a boolean true wants true. */
typedef struct { Bits care, val; } Cond;
/* Lua's apply_effect sets an atom on a truthy value and clears it otherwise;
 * a table names each atom once, so set and clr are disjoint. */
typedef struct { Bits set, clr; } Effect;
/* isf: the cost was a Lua float. Lua's g is an integer until a float cost is
 * added into it, and the subtype shows (tostring 3 vs 3.0), so we track it. */
typedef struct { Cond pre; Effect eff; double cost; int isf; } Act;

static int cond_ok(const Bits *s, const Cond *c) {
  for (int i = 0; i < PW; i++) if ((s->w[i] & c->care.w[i]) != c->val.w[i]) return 0;
  return 1;
}
static void apply(Bits *s, const Effect *e) {
  for (int i = 0; i < PW; i++) s->w[i] = (s->w[i] & ~e->clr.w[i]) | e->set.w[i];
}
static int popcount64(uint64_t v) {
#if defined(__GNUC__) || defined(__clang__)
  return __builtin_popcountll(v);
#else
  int n = 0;
  while (v) { v &= v - 1; n++; }
  return n;
#endif
}
/* Lua's heuristic: the goal atoms the state gets wrong. */
static int heur(const Bits *s, const Cond *g) {
  int h = 0;
  for (int i = 0; i < PW; i++) h += popcount64((s->w[i] & g->care.w[i]) ^ g->val.w[i]);
  return h;
}
static void bit_set(Bits *b, int id) { b->w[id >> 6] |= (uint64_t)1 << (id & 63); }

/* ---- scratch: every growable buffer of one planner call ----------------- */

typedef struct { Bits s; double g, f; int32_t parent, act, len, isf; } Node;
typedef struct { Bits s; double g; int used; } Slot;

typedef struct { uint8_t kind; int32_t task; const char *name; Cond pre; Effect eff;
                 Cond goal; int32_t method, index; } Sub;
typedef struct { const char *key; Cond pre; int banned; int32_t task, mi, sub0, nsub; } Method;
typedef struct { const char *name; int32_t m0, nm; } Task;
typedef struct { int32_t sub, depth, next; } Cell;
typedef struct { Bits state; int32_t rest, task, next_m, depth, trail, plans; } Choice;
typedef struct { uint8_t kind; int32_t ref, plan0, nplan; } Rec;

typedef struct {
  Node *nodes; size_t nn, ncap;
  uint32_t *heap; size_t hn, hcap;
  Slot *tab; size_t tcap, tused;
  int32_t *path; size_t pcap;
  Act *acts; size_t nacts, acap;
  Sub *subs; size_t nsubs, scap;
  Method *meths; size_t nmeths, mcap;
  Task *tasks; size_t ntasks, tkcap;
  Cell *cells; size_t ncells, ccap;
  Choice *choices; size_t nchoices, chcap;
  Rec *trail; size_t ntrail, rcap;
  int32_t *plans; size_t nplans, plcap;
  char **strs; size_t nstrs, strcap;
  int32_t *work; size_t nwork, wcap;   /* tasks whose methods are not compiled yet */
} Scratch;

static void *grow(lua_State *L, void *p, size_t *cap, size_t need, size_t sz) {
  if (need <= *cap) return p;
  size_t n = *cap ? *cap : 64;
  while (n < need) n *= 2;
  void *q = realloc(p, n * sz);
  if (!q) luaL_error(L, "planner: out of memory");
  *cap = n;
  return q;
}
#define GROW(L, arr, cap, need) ((arr) = grow((L), (arr), &(cap), (need), sizeof *(arr)))

static int scratch_gc(lua_State *L) {
  Scratch *x = luaL_checkudata(L, 1, SCRATCH_MT);
  for (size_t i = 0; i < x->nstrs; i++) free(x->strs[i]);
  free(x->strs); free(x->nodes); free(x->heap); free(x->tab); free(x->path);
  free(x->acts); free(x->subs); free(x->meths); free(x->tasks); free(x->cells);
  free(x->choices); free(x->trail); free(x->plans); free(x->work);
  memset(x, 0, sizeof *x);
  return 0;
}

static Scratch *scratch_new(lua_State *L) {
  Scratch *x = lua_newuserdatauv(L, sizeof *x, 0);
  memset(x, 0, sizeof *x);
  luaL_setmetatable(L, SCRATCH_MT);
  return x;
}

/* Error strings are built only for the reason that is finally reported, but
 * the names they quote come from Lua tables that may be collected after we
 * return; the scratch owns copies. */
static const char *keep(lua_State *L, Scratch *x, const char *s) {
  GROW(L, x->strs, x->strcap, x->nstrs + 1);
  char *c = strdup(s ? s : "");
  if (!c) luaL_error(L, "planner: out of memory");
  x->strs[x->nstrs++] = c;
  return c;
}

/* ---- compiling Lua tables into bitsets ---------------------------------- */

/* Intern the key at the stack top into the atoms table at ai. -1: over the
 * atom cap, so the caller hands the domain back to Lua. */
static int intern(lua_State *L, int ai, int *natoms) {
  lua_pushvalue(L, -1);
  lua_rawget(L, ai);
  if (!lua_isnil(L, -1)) {
    int id = (int)lua_tointeger(L, -1);
    lua_pop(L, 1);
    return id;
  }
  lua_pop(L, 1);
  if (*natoms >= PLAN_MAX_ATOMS) return -1;
  int id = (*natoms)++;
  lua_pushvalue(L, -1);
  lua_pushinteger(L, id);
  lua_rawset(L, ai);
  return id;
}

/* The table at idx (nil = empty) as a condition. Returns 0 when unsupported. */
static int read_cond(lua_State *L, int idx, int ai, int *natoms, Cond *c) {
  memset(c, 0, sizeof *c);
  idx = lua_absindex(L, idx);
  if (lua_isnil(L, idx)) return 1;
  if (!lua_istable(L, idx)) return 0;
  lua_pushnil(L);
  while (lua_next(L, idx)) {
    lua_pushvalue(L, -2);
    int id = intern(L, ai, natoms);
    lua_pop(L, 1);
    if (id < 0) { lua_pop(L, 2); return 0; }
    bit_set(&c->care, id);
    if (lua_isboolean(L, -1) && lua_toboolean(L, -1)) bit_set(&c->val, id);
    lua_pop(L, 1);
  }
  return 1;
}

static int read_effect(lua_State *L, int idx, int ai, int *natoms, Effect *e) {
  memset(e, 0, sizeof *e);
  idx = lua_absindex(L, idx);
  if (lua_isnil(L, idx)) return 1;
  if (!lua_istable(L, idx)) return 0;
  lua_pushnil(L);
  while (lua_next(L, idx)) {
    lua_pushvalue(L, -2);
    int id = intern(L, ai, natoms);
    lua_pop(L, 1);
    if (id < 0) { lua_pop(L, 2); return 0; }
    bit_set(lua_toboolean(L, -1) ? &e->set : &e->clr, id);
    lua_pop(L, 1);
  }
  return 1;
}

/* A state table: only truthy atoms matter, and an atom no condition or effect
 * names can never change the search, so it is not interned at all. */
static void read_state(lua_State *L, int idx, int ai, Bits *s) {
  memset(s, 0, sizeof *s);
  idx = lua_absindex(L, idx);
  if (!lua_istable(L, idx)) return;
  lua_pushnil(L);
  while (lua_next(L, idx)) {
    if (lua_toboolean(L, -1)) {
      lua_pushvalue(L, -2);
      lua_rawget(L, ai);
      if (lua_isinteger(L, -1)) bit_set(s, (int)lua_tointeger(L, -1));
      lua_pop(L, 1);
    }
    lua_pop(L, 1);
  }
}

/* Compile the action list at li (an array of action tables) into x->acts.
 * 0: unsupported. */
static int read_actions(lua_State *L, Scratch *x, int li, int ai, int *natoms) {
  lua_Integer n = luaL_len(L, li);
  x->nacts = 0;
  GROW(L, x->acts, x->acap, (size_t)n + 1);
  for (lua_Integer i = 1; i <= n; i++) {
    if (lua_rawgeti(L, li, i) != LUA_TTABLE) { lua_pop(L, 1); return 0; }
    Act *a = &x->acts[x->nacts++];
    if (lua_getfield(L, -1, "name") != LUA_TSTRING) { lua_pop(L, 2); return 0; }
    lua_pop(L, 1);
    lua_getfield(L, -1, "cost");
    a->isf = 0;
    if (lua_isnil(L, -1)) a->cost = 1;
    else if (lua_type(L, -1) == LUA_TNUMBER) {
      a->isf = !lua_isinteger(L, -1);
      a->cost = lua_tonumber(L, -1);
    } else { lua_pop(L, 2); return 0; }
    lua_pop(L, 1);
    lua_getfield(L, -1, "pre");
    int ok = read_cond(L, -1, ai, natoms, &a->pre);
    lua_pop(L, 1);
    lua_getfield(L, -1, "effect");
    ok = ok && read_effect(L, -1, ai, natoms, &a->eff);
    lua_pop(L, 2);
    if (!ok) return 0;
  }
  return 1;
}

/* ---- GOAP: A* over x->acts ---------------------------------------------- */

static uint64_t bits_hash(const Bits *b) {
  uint64_t h = 0x9E3779B97F4A7C15ull;
  for (int i = 0; i < PW; i++) { h ^= b->w[i]; h *= 0xBF58476D1CE4E5B9ull; h ^= h >> 31; }
  return h;
}

/* The best-g map. Returns the slot for s, claiming an empty one if absent. */
static Slot *best_slot(lua_State *L, Scratch *x, const Bits *s) {
  if ((x->tused + 1) * 2 > x->tcap) {
    size_t ncap = x->tcap ? x->tcap * 2 : 1024;
    Slot *nt = calloc(ncap, sizeof *nt);
    if (!nt) luaL_error(L, "planner: out of memory");
    for (size_t i = 0; i < x->tcap; i++) {
      if (!x->tab[i].used) continue;
      size_t j = bits_hash(&x->tab[i].s) & (ncap - 1);
      while (nt[j].used) j = (j + 1) & (ncap - 1);
      nt[j] = x->tab[i];
    }
    free(x->tab);
    x->tab = nt; x->tcap = ncap;
  }
  size_t j = bits_hash(s) & (x->tcap - 1);
  while (x->tab[j].used && memcmp(&x->tab[j].s, s, sizeof *s) != 0) j = (j + 1) & (x->tcap - 1);
  return &x->tab[j];
}

/* Lua scans for the lowest f, then the lowest g, and among equals takes the
 * earliest-inserted (table.remove keeps the rest in order). Node index is
 * insertion order, so (f, g, index) reproduces that choice exactly. */
static int node_less(const Scratch *x, uint32_t a, uint32_t b) {
  const Node *p = &x->nodes[a], *q = &x->nodes[b];
  if (p->f != q->f) return p->f < q->f;
  if (p->g != q->g) return p->g < q->g;
  return a < b;
}

static void heap_push(lua_State *L, Scratch *x, uint32_t v) {
  GROW(L, x->heap, x->hcap, x->hn + 1);
  size_t i = x->hn++;
  while (i > 0) {
    size_t p = (i - 1) / 2;
    if (!node_less(x, v, x->heap[p])) break;
    x->heap[i] = x->heap[p];
    i = p;
  }
  x->heap[i] = v;
}

static uint32_t heap_pop(Scratch *x) {
  BOG_ASSERT(x->hn > 0, "pop from an empty frontier");
  uint32_t top = x->heap[0], v = x->heap[--x->hn];
  size_t i = 0, n = x->hn;
  for (;;) {
    size_t c = 2 * i + 1;
    if (c >= n) break;
    if (c + 1 < n && node_less(x, x->heap[c + 1], x->heap[c])) c++;
    if (!node_less(x, x->heap[c], v)) break;
    x->heap[i] = x->heap[c];
    i = c;
  }
  if (n > 0) x->heap[i] = v;
  return top;
}

enum { G_FOUND = 0, G_BUDGET = 1, G_NOPLAN = 2 };
static const char *const goap_why[] = { "", "search budget exhausted", "no plan reaches the goal" };

/* On G_FOUND, x->path[0..*len) holds the action indices in order. */
static int goap_run(lua_State *L, Scratch *x, const Bits *start, const Cond *goal,
                    lua_Integer max_exp, lua_Integer plan_len, double *cost, int *isf, int *len) {
  x->nn = x->hn = 0;
  if (x->tab) memset(x->tab, 0, x->tcap * sizeof *x->tab);
  x->tused = 0;
  GROW(L, x->nodes, x->ncap, 1);
  x->nodes[0] = (Node){ .s = *start, .g = 0, .f = heur(start, goal), .parent = -1, .act = -1, .len = 0, .isf = 0 };
  x->nn = 1;
  Slot *s0 = best_slot(L, x, start);
  s0->s = *start; s0->g = 0; s0->used = 1; x->tused++;
  heap_push(L, x, 0);
  lua_Integer expansions = 0;
  while (x->hn > 0) {
    uint32_t ni = heap_pop(x);
    Node node = x->nodes[ni];
    if (cond_ok(&node.s, goal)) {
      GROW(L, x->path, x->pcap, (size_t)node.len + 1);
      int32_t k = (int32_t)ni;
      for (int i = node.len - 1; i >= 0; i--) {
        BOG_ASSERT(k > 0, "plan chain shorter than its length");
        x->path[i] = x->nodes[k].act;
        k = x->nodes[k].parent;
      }
      *cost = node.g; *isf = node.isf; *len = node.len;
      return G_FOUND;
    }
    if (++expansions > max_exp) return G_BUDGET;
    if (node.len >= plan_len) continue;
    for (size_t a = 0; a < x->nacts; a++) {
      const Act *act = &x->acts[a];
      if (!cond_ok(&node.s, &act->pre)) continue;
      Bits ns = node.s;
      apply(&ns, &act->eff);
      double ng = node.g + act->cost;
      Slot *sl = best_slot(L, x, &ns);
      if (sl->used && !(ng < sl->g)) continue;
      if (!sl->used) { sl->used = 1; sl->s = ns; x->tused++; }
      sl->g = ng;
      GROW(L, x->nodes, x->ncap, x->nn + 1);
      x->nodes[x->nn] = (Node){ .s = ns, .g = ng, .f = ng + heur(&ns, goal),
                                .parent = (int32_t)ni, .act = (int32_t)a, .len = node.len + 1,
                                .isf = node.isf | act->isf };
      heap_push(L, x, (uint32_t)x->nn++);
    }
  }
  return G_NOPLAN;
}

static void push_cost(lua_State *L, double cost, int isf) {
  if (!isf) lua_pushinteger(L, (lua_Integer)cost);
  else lua_pushnumber(L, cost);
}

/* goap(start, goal, actions, expansions, plan_len)
 *   -> {names}, cost | nil, reason | false (not supported here: use Lua) */
static int l_goap(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  luaL_checktype(L, 2, LUA_TTABLE);
  luaL_checktype(L, 3, LUA_TTABLE);
  lua_Integer max_exp = luaL_checkinteger(L, 4), plan_len = luaL_checkinteger(L, 5);
  lua_settop(L, 5);
  Scratch *x = scratch_new(L);               /* 6 */
  lua_newtable(L);                           /* 7: atoms */
  int natoms = 0;
  Cond goal;
  if (!read_cond(L, 2, 7, &natoms, &goal) || !read_actions(L, x, 3, 7, &natoms)) {
    lua_pushboolean(L, 0);
    return 1;
  }
  Bits start;
  read_state(L, 1, 7, &start);
  double cost = 0;
  int len = 0, isf = 0;
  int r = goap_run(L, x, &start, &goal, max_exp, plan_len, &cost, &isf, &len);
  if (r != G_FOUND) {
    lua_pushnil(L);
    lua_pushstring(L, goap_why[r]);
    return 2;
  }
  lua_createtable(L, len, 0);
  for (int i = 0; i < len; i++) {
    lua_rawgeti(L, 3, x->path[i] + 1);
    lua_getfield(L, -1, "name");
    lua_rawseti(L, -3, i + 1);
    lua_pop(L, 1);
  }
  push_cost(L, cost, isf);
  return 2;
}

/* ---- HTN: total-order decomposition with chronological backtracking ----- */

enum { SK_TASK, SK_UNKNOWN_TASK, SK_PRIM, SK_UNKNOWN_ACTION, SK_ACHIEVE };

typedef struct {
  lua_State *L; Scratch *x;
  int tasks_i, banned_i, inline_i, registry_i, atoms_i, tmap_i;
  int natoms;
} Compiler;

/* Index of task `name` (string at the stack top, not popped), compiling its
 * header on first sight. -1: no such task. -2: unsupported shape. */
static int32_t task_ref(Compiler *c) {
  lua_State *L = c->L;
  lua_pushvalue(L, -1);
  lua_rawget(L, c->tmap_i);
  if (lua_isinteger(L, -1)) { int32_t t = (int32_t)lua_tointeger(L, -1); lua_pop(L, 1); return t; }
  lua_pop(L, 1);
  lua_pushvalue(L, -1);
  lua_gettable(L, c->tasks_i);
  int ty = lua_type(L, -1);
  lua_pop(L, 1);
  if (ty == LUA_TNIL || ty == LUA_TBOOLEAN) return -1;   /* Lua tests `if not t` */
  if (ty != LUA_TTABLE) return -2;
  Scratch *x = c->x;
  GROW(L, x->tasks, x->tkcap, x->ntasks + 1);
  int32_t t = (int32_t)x->ntasks++;
  x->tasks[t] = (Task){ .name = keep(L, x, lua_tostring(L, -1)), .m0 = -1, .nm = 0 };
  lua_pushvalue(L, -1);
  lua_pushinteger(L, t);
  lua_rawset(L, c->tmap_i);
  GROW(L, x->work, x->wcap, x->nwork + 1);
  x->work[x->nwork++] = t;
  return t;
}

/* Lua's action_named: the inline list first (by .name), then the registry.
 * Leaves the action table (or nil) on the stack. */
static void action_named(Compiler *c, const char *name) {
  lua_State *L = c->L;
  if (c->inline_i) {
    lua_Integer n = luaL_len(L, c->inline_i);
    for (lua_Integer i = 1; i <= n; i++) {
      if (lua_rawgeti(L, c->inline_i, i) == LUA_TTABLE) {
        lua_getfield(L, -1, "name");
        int hit = lua_type(L, -1) == LUA_TSTRING && strcmp(lua_tostring(L, -1), name) == 0;
        lua_pop(L, 1);
        if (hit) return;
      }
      lua_pop(L, 1);
    }
  }
  lua_getfield(L, c->registry_i, name);
}

/* Compile the subtask table at the stack top. 0: unsupported. Mirrors dec's
 * dispatch order: task, then achieve, then action, else an inline tool. */
static int compile_sub(Compiler *c, Sub *s) {
  lua_State *L = c->L;
  int si = lua_gettop(L);
  if (!lua_istable(L, si)) return 0;
  if (lua_getfield(L, si, "task"), lua_toboolean(L, -1)) {
    if (lua_type(L, -1) != LUA_TSTRING) { lua_pop(L, 1); return 0; }
    int32_t t = task_ref(c);
    s->name = keep(L, c->x, lua_tostring(L, -1));
    lua_pop(L, 1);
    if (t == -2) return 0;
    s->kind = t < 0 ? SK_UNKNOWN_TASK : SK_TASK;
    s->task = t;
    return 1;
  }
  lua_pop(L, 1);
  if (lua_getfield(L, si, "achieve"), lua_toboolean(L, -1)) {
    s->kind = SK_ACHIEVE;
    int ok = read_cond(L, -1, c->atoms_i, &c->natoms, &s->goal);
    lua_pop(L, 1);
    return ok;
  }
  lua_pop(L, 1);
  int ok;
  if (lua_getfield(L, si, "action"), lua_toboolean(L, -1)) {
    if (lua_type(L, -1) != LUA_TSTRING) { lua_pop(L, 1); return 0; }
    const char *an = keep(L, c->x, lua_tostring(L, -1));
    lua_pop(L, 1);
    action_named(c, an);
    if (!lua_toboolean(L, -1)) { lua_pop(L, 1); s->kind = SK_UNKNOWN_ACTION; s->name = an; return 1; }
    if (!lua_istable(L, -1) || lua_getfield(L, -1, "name") != LUA_TSTRING) { lua_settop(L, si); return 0; }
    s->name = keep(L, c->x, lua_tostring(L, -1));
    lua_pop(L, 1);
  } else {
    lua_pop(L, 1);
    if (lua_getfield(L, si, "tool") != LUA_TSTRING) { lua_settop(L, si); return 0; }
    s->name = keep(L, c->x, lua_tostring(L, -1));
    lua_pop(L, 1);
    lua_pushvalue(L, si);
  }
  /* the table holding pre/effect (the action, or the subtask itself) is on top */
  s->kind = SK_PRIM;
  lua_getfield(L, -1, "pre");
  ok = read_cond(L, -1, c->atoms_i, &c->natoms, &s->pre);
  lua_pop(L, 1);
  lua_getfield(L, -1, "effect");
  ok = ok && read_effect(L, -1, c->atoms_i, &c->natoms, &s->eff);
  lua_settop(L, si);
  return ok;
}

/* Compile task t's methods and their subtasks. 0: unsupported. */
static int compile_task(Compiler *c, int32_t t) {
  lua_State *L = c->L;
  Scratch *x = c->x;
  int top = lua_gettop(L);
  lua_getfield(L, c->tasks_i, x->tasks[t].name);
  if (lua_getfield(L, -1, "methods") != LUA_TTABLE) { lua_settop(L, top); return 0; }
  int mi_tab = lua_gettop(L);
  lua_Integer nm = luaL_len(L, mi_tab);
  x->tasks[t].m0 = (int32_t)x->nmeths;
  x->tasks[t].nm = (int32_t)nm;
  GROW(L, x->meths, x->mcap, x->nmeths + (size_t)nm);
  x->nmeths += (size_t)nm;
  for (lua_Integer i = 1; i <= nm; i++) {
    int32_t m = x->tasks[t].m0 + (int32_t)(i - 1);
    if (lua_rawgeti(L, mi_tab, i) != LUA_TTABLE) { lua_settop(L, top); return 0; }
    int mt = lua_gettop(L);
    if (lua_getfield(L, mt, "name") != LUA_TSTRING) { lua_settop(L, top); return 0; }
    lua_pushfstring(L, "%s/%s", x->tasks[t].name, lua_tostring(L, -1));
    Method *me = &x->meths[m];
    memset(me, 0, sizeof *me);
    me->key = keep(L, x, lua_tostring(L, -1));
    me->task = t; me->mi = (int32_t)i;
    if (c->banned_i) {
      lua_gettable(L, c->banned_i);
      me->banned = lua_toboolean(L, -1);
    }
    lua_settop(L, mt);
    lua_getfield(L, mt, "pre");
    int ok = read_cond(L, -1, c->atoms_i, &c->natoms, &me->pre);
    lua_pop(L, 1);
    if (!ok || lua_getfield(L, mt, "subtasks") != LUA_TTABLE) { lua_settop(L, top); return 0; }
    int st = lua_gettop(L);
    lua_Integer ns = luaL_len(L, st);
    me->sub0 = (int32_t)x->nsubs; me->nsub = (int32_t)ns;
    GROW(L, x->subs, x->scap, x->nsubs + (size_t)ns);
    x->nsubs += (size_t)ns;
    for (lua_Integer k = 1; k <= ns; k++) {
      Sub *s = &x->subs[x->meths[m].sub0 + k - 1];
      memset(s, 0, sizeof *s);
      s->method = m; s->index = (int32_t)k;
      lua_rawgeti(L, st, k);
      ok = compile_sub(c, s);
      lua_pop(L, 1);
      if (!ok) { lua_settop(L, top); return 0; }
    }
    lua_settop(L, mi_tab);
  }
  lua_settop(L, top);
  return 1;
}

enum { W_NONE, W_BUDGET, W_DEPTH, W_UNKNOWN_TASK, W_BANNED, W_PRE_METHOD,
       W_ACHIEVE, W_UNKNOWN_ACTION, W_PRE_PRIM };
typedef struct { int code; int32_t ref; int sub; } Why;
enum { R_TASK, R_PRIM, R_ACHIEVE };

typedef struct {
  lua_Integer depth, expansions, g_exp, g_len;
  int nach;               /* achieve actions in x->acts, compiled once */
} Limits;

static void push_why(lua_State *L, Scratch *x, const Why *w, const Limits *lim) {
  switch (w->code) {
  case W_BUDGET: lua_pushfstring(L, "planner budget exhausted (%d expansions)", (int)lim->expansions); break;
  case W_DEPTH: lua_pushfstring(L, "decomposition depth exceeded %d (cycle?)", (int)lim->depth); break;
  case W_UNKNOWN_TASK: lua_pushfstring(L, "unknown task: %s", x->subs[w->ref].name); break;
  case W_BANNED: lua_pushfstring(L, "method %s failed earlier in this run", x->meths[w->ref].key); break;
  case W_PRE_METHOD: lua_pushfstring(L, "method %s precondition does not hold", x->meths[w->ref].key); break;
  case W_ACHIEVE: lua_pushfstring(L, "cannot achieve goal: %s", goap_why[w->sub]); break;
  case W_UNKNOWN_ACTION: lua_pushfstring(L, "unknown action: %s", x->subs[w->ref].name); break;
  case W_PRE_PRIM: lua_pushfstring(L, "precondition of %s does not hold", x->subs[w->ref].name); break;
  default: lua_pushliteral(L, "no method applies");
  }
}

/* Try task choice ch's methods from ch->next_m. Returns the new agenda head
 * (>= -1, -1 = empty) when a method is taken, or -2 when none is left. */
static int32_t take_method(lua_State *L, Scratch *x, Choice *ch, Bits *state, Why *why) {
  const Task *t = &x->tasks[ch->task];
  while (ch->next_m < t->nm) {
    int32_t m = t->m0 + ch->next_m++;
    const Method *me = &x->meths[m];
    if (me->banned) { *why = (Why){ W_BANNED, m, 0 }; continue; }
    if (!cond_ok(&ch->state, &me->pre)) { *why = (Why){ W_PRE_METHOD, m, 0 }; continue; }
    *state = ch->state;
    x->ntrail = (size_t)ch->trail;
    x->nplans = (size_t)ch->plans;
    GROW(L, x->trail, x->rcap, x->ntrail + 1);
    x->trail[x->ntrail++] = (Rec){ R_TASK, m, 0, 0 };
    int32_t head = ch->rest;
    GROW(L, x->cells, x->ccap, x->ncells + (size_t)me->nsub);
    for (int32_t k = me->nsub - 1; k >= 0; k--) {
      x->cells[x->ncells] = (Cell){ me->sub0 + k, ch->depth + 1, head };
      head = (int32_t)x->ncells++;
    }
    return head;
  }
  return -2;
}

/* The decomposition loop. Each agenda cell is one call of Lua's dec(); a task
 * cell pushes a choice point, and any failure resumes the newest choice --
 * exactly where the continuation-passing Lua version's innermost pending
 * method loop would pick up. Returns 1 found, 0 failed (why set). */
static int htn_run(lua_State *L, Scratch *x, int32_t root, const Bits *start,
                   const Limits *lim, Why *why) {
  Bits state = *start;
  x->ncells = x->nchoices = x->ntrail = x->nplans = 0;
  GROW(L, x->cells, x->ccap, 1);
  x->cells[x->ncells++] = (Cell){ root, 0, -1 };
  int32_t cur = 0;
  lua_Integer expansions = 0;
  *why = (Why){ W_NONE, 0, 0 };
  for (;;) {
    int failed = 0;
    if (cur == -1) return 1;
    BOG_ASSERT_BOUNDS(cur, (long long)x->ncells);
    Cell cell = x->cells[cur];
    const Sub *s = &x->subs[cell.sub];
    if (++expansions > lim->expansions) { *why = (Why){ W_BUDGET, 0, 0 }; return 0; }
    if (cell.depth > lim->depth) { *why = (Why){ W_DEPTH, 0, 0 }; failed = 1; }
    else if (s->kind == SK_UNKNOWN_TASK) { *why = (Why){ W_UNKNOWN_TASK, cell.sub, 0 }; failed = 1; }
    else if (s->kind == SK_TASK) {
      GROW(L, x->choices, x->chcap, x->nchoices + 1);
      x->choices[x->nchoices++] = (Choice){ state, cell.next, s->task, 0, cell.depth,
                                            (int32_t)x->ntrail, (int32_t)x->nplans };
      failed = 1;   /* not a failure: falls into the method loop below */
    } else if (s->kind == SK_ACHIEVE) {
      double cost; int len, isf;
      size_t keep_n = x->nacts;
      x->nacts = (size_t)lim->nach;
      int r = goap_run(L, x, &state, &s->goal, lim->g_exp, lim->g_len, &cost, &isf, &len);
      x->nacts = keep_n;
      if (r != G_FOUND) { *why = (Why){ W_ACHIEVE, cell.sub, r }; failed = 1; }
      else {
        GROW(L, x->plans, x->plcap, x->nplans + (size_t)len);
        for (int i = 0; i < len; i++) {
          x->plans[x->nplans + i] = x->path[i];
          apply(&state, &x->acts[x->path[i]].eff);
        }
        GROW(L, x->trail, x->rcap, x->ntrail + 1);
        x->trail[x->ntrail++] = (Rec){ R_ACHIEVE, cell.sub, (int32_t)x->nplans, len };
        x->nplans += (size_t)len;
        cur = cell.next;
        continue;
      }
    } else if (s->kind == SK_UNKNOWN_ACTION) { *why = (Why){ W_UNKNOWN_ACTION, cell.sub, 0 }; failed = 1; }
    else if (!cond_ok(&state, &s->pre)) { *why = (Why){ W_PRE_PRIM, cell.sub, 0 }; failed = 1; }
    else {
      apply(&state, &s->eff);
      GROW(L, x->trail, x->rcap, x->ntrail + 1);
      x->trail[x->ntrail++] = (Rec){ R_PRIM, cell.sub, 0, 0 };
      cur = cell.next;
      continue;
    }
    BOG_ASSERT(failed, "fell through the dispatch");
    /* backtrack: the newest choice with a method left takes it */
    for (;;) {
      if (x->nchoices == 0) return 0;
      int32_t head = take_method(L, x, &x->choices[x->nchoices - 1], &state, why);
      if (head != -2) { cur = head; break; }
      x->nchoices--;
    }
  }
}

/* htn(root, start, tasks, banned, inline_actions|nil, registry, achieve_actions,
 *     depth, expansions, goap_expansions, goap_plan_len)
 *   -> true, records | nil, reason | false (unsupported)
 * records, in preorder: {"task", task, method_index}, {"prim", task,
 * method_index, subtask_index}, {"achieve", task, method_index,
 * subtask_index, {action names}}. lua/htn.lua rebuilds its tree from them. */
static int l_htn(lua_State *L) {
  luaL_checkstring(L, 1);
  luaL_checktype(L, 3, LUA_TTABLE);
  luaL_checktype(L, 6, LUA_TTABLE);
  luaL_checktype(L, 7, LUA_TTABLE);
  Limits lim = { luaL_checkinteger(L, 8), luaL_checkinteger(L, 9),
                 luaL_checkinteger(L, 10), luaL_checkinteger(L, 11), 0 };
  lua_settop(L, 11);
  Scratch *x = scratch_new(L);          /* 12 */
  lua_newtable(L);                      /* 13: atoms */
  lua_newtable(L);                      /* 14: task name -> index */
  Compiler c = { L, x, 3, lua_istable(L, 4) ? 4 : 0, lua_istable(L, 5) ? 5 : 0, 6, 13, 14, 0 };
  int ok = read_actions(L, x, 7, 13, &c.natoms);
  lim.nach = (int)x->nacts;
  /* the root is a synthetic subtask {task = root}, the one Lua's plan() decs */
  GROW(L, x->subs, x->scap, 1);
  x->nsubs = 1;
  memset(&x->subs[0], 0, sizeof x->subs[0]);
  lua_pushvalue(L, 1);
  int32_t rt = ok ? task_ref(&c) : -2;
  x->subs[0].name = keep(L, x, lua_tostring(L, 1));
  lua_pop(L, 1);
  x->subs[0].kind = rt < 0 ? SK_UNKNOWN_TASK : SK_TASK;
  x->subs[0].task = rt;
  x->subs[0].method = -1;
  ok = ok && rt != -2;
  /* compile_task may discover more tasks, so nwork grows under the loop */
  for (size_t w = 0; ok && w < x->nwork; w++) ok = compile_task(&c, x->work[w]);
  if (!ok) { lua_pushboolean(L, 0); return 1; }
  Bits start;
  read_state(L, 2, 13, &start);
  Why why;
  if (!htn_run(L, x, 0, &start, &lim, &why)) {
    lua_pushnil(L);
    push_why(L, x, &why, &lim);
    return 2;
  }
  lua_pushboolean(L, 1);
  lua_createtable(L, (int)x->ntrail, 0);
  for (size_t i = 0; i < x->ntrail; i++) {
    const Rec *r = &x->trail[i];
    if (r->kind == R_TASK) {
      const Method *me = &x->meths[r->ref];
      lua_createtable(L, 3, 0);
      lua_pushliteral(L, "task"); lua_rawseti(L, -2, 1);
      lua_pushstring(L, x->tasks[me->task].name); lua_rawseti(L, -2, 2);
      lua_pushinteger(L, me->mi); lua_rawseti(L, -2, 3);
    } else {
      const Sub *s = &x->subs[r->ref];
      const Method *me = &x->meths[s->method];
      lua_createtable(L, 5, 0);
      lua_pushstring(L, r->kind == R_PRIM ? "prim" : "achieve"); lua_rawseti(L, -2, 1);
      lua_pushstring(L, x->tasks[me->task].name); lua_rawseti(L, -2, 2);
      lua_pushinteger(L, me->mi); lua_rawseti(L, -2, 3);
      lua_pushinteger(L, s->index); lua_rawseti(L, -2, 4);
      if (r->kind == R_ACHIEVE) {
        lua_createtable(L, r->nplan, 0);
        for (int32_t k = 0; k < r->nplan; k++) {
          lua_rawgeti(L, 7, x->plans[r->plan0 + k] + 1);
          lua_getfield(L, -1, "name");
          lua_rawseti(L, -3, k + 1);
          lua_pop(L, 1);
        }
        lua_rawseti(L, -2, 5);
      }
    }
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  return 2;
}

int luaopen_boggart_planner(lua_State *L) {
  if (luaL_newmetatable(L, SCRATCH_MT)) {
    lua_pushcfunction(L, scratch_gc);
    lua_setfield(L, -2, "__gc");
  }
  lua_pop(L, 1);
  static const luaL_Reg fns[] = {
    { "goap", l_goap },
    { "htn", l_htn },
    { NULL, NULL },
  };
  luaL_newlib(L, fns);
  lua_pushinteger(L, PLAN_MAX_ATOMS);
  lua_setfield(L, -2, "max_atoms");
  return 1;
}
