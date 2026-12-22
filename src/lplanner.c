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
#include "plancore.h"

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

/* goap(start, goal, actions, expansions, plan_len)
 *   -> {names}, cost | nil, reason | false (not supported here: use Lua) */
static int l_goap(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  luaL_checktype(L, 2, LUA_TTABLE);
  luaL_checktype(L, 3, LUA_TTABLE);
  lua_Integer max_exp = luaL_checkinteger(L, 4), plan_len = luaL_checkinteger(L, 5);
  lua_settop(L, 5);
  Scratch *x = plan_scratch_new(L);               /* 6 */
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
  int r = plan_goap_run(L, x, &start, &goal, max_exp, plan_len, &cost, &isf, &len);
  if (r != G_FOUND) {
    lua_pushnil(L);
    lua_pushstring(L, plan_goap_why[r]);
    return 2;
  }
  lua_createtable(L, len, 0);
  for (int i = 0; i < len; i++) {
    lua_rawgeti(L, 3, x->path[i] + 1);
    lua_getfield(L, -1, "name");
    lua_rawseti(L, -3, i + 1);
    lua_pop(L, 1);
  }
  plan_push_cost(L, cost, isf);
  return 2;
}

/* ---- HTN: compiling a domain from the Lua tables ------------------------ */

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
  x->tasks[t] = (Task){ .name = plan_keep(L, x, lua_tostring(L, -1)), .m0 = -1, .nm = 0 };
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
    s->name = plan_keep(L, c->x, lua_tostring(L, -1));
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
    const char *an = plan_keep(L, c->x, lua_tostring(L, -1));
    lua_pop(L, 1);
    action_named(c, an);
    if (!lua_toboolean(L, -1)) { lua_pop(L, 1); s->kind = SK_UNKNOWN_ACTION; s->name = an; return 1; }
    if (!lua_istable(L, -1) || lua_getfield(L, -1, "name") != LUA_TSTRING) { lua_settop(L, si); return 0; }
    s->name = plan_keep(L, c->x, lua_tostring(L, -1));
    lua_pop(L, 1);
  } else {
    lua_pop(L, 1);
    if (lua_getfield(L, si, "tool") != LUA_TSTRING) { lua_settop(L, si); return 0; }
    s->name = plan_keep(L, c->x, lua_tostring(L, -1));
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
    me->key = plan_keep(L, x, lua_tostring(L, -1));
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
  Scratch *x = plan_scratch_new(L);          /* 12 */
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
  x->subs[0].name = plan_keep(L, x, lua_tostring(L, 1));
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
  if (!plan_htn_run(L, x, 0, &start, &lim, &why)) {
    lua_pushnil(L);
    plan_push_why(L, x, &why, &lim);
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
  static const luaL_Reg fns[] = {
    { "goap", l_goap },
    { "htn", l_htn },
    { "new", plan_obj_new },
    { NULL, NULL },
  };
  luaL_newlib(L, fns);
  lua_pushinteger(L, PLAN_MAX_ATOMS);
  lua_setfield(L, -2, "max_atoms");
  plan_obj_push_limits(L);
  lua_setfield(L, -2, "LIMITS");
  return 1;
}
