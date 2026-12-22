/* lplanner_obj.c -- the persistent planner object, planner_c.new()
 * (docs/planner.md §4).
 *
 * The per-call entry points in src/lplanner.c recompile the whole domain from
 * the Lua tables on every plan, and quietly intern any atom name they meet.
 * That suits lua/goap.lua and lua/htn.lua, whose registries change under
 * them. A caller that plans many times against one domain wants the opposite:
 * compile once, and have a misspelled atom fail loudly where it was written
 * rather than become a fresh atom that no action ever sets. So here the
 * vocabulary is declared up front (p:atoms), actions and tasks are compiled
 * into the planner when they are declared, and an undeclared atom or action
 * is an error at declaration time. Every name the planner keeps is copied
 * into storage it owns (plan_keep), never a pointer into a Lua string.
 *
 * The search is the shared core in src/plancore.c, the same code the
 * per-call path runs and tests/planner_c.lua holds to the Lua reference; this
 * file only compiles and reports. Definitions are append-only: redefining an
 * action or task is an error, because subtasks copy an action's conditions
 * when they are compiled and would silently keep the old ones. */
#include "plancore.h"

#define PLANNER_MT "boggart.planner"
/* lua/htn.lua's LIMITS, so a domain the Lua side accepts fits here too. */
#define PLAN_MAX_METHODS 16
#define PLAN_MAX_SUBTASKS 64
#define DEF_DEPTH 16
#define DEF_EXPANSIONS 2000
#define DEF_GOAP_EXPANSIONS 5000
#define DEF_PLAN_LEN 64

/* uservalues: name -> id maps, and the opaque dispatch values the caller
 * attached (the core never interprets them; it only hands them back). */
enum { UV_ATOMS = 1, UV_ACTS, UV_TASKS, UV_ACT_DISPATCH, UV_SUB_DISPATCH, UV_N = UV_SUB_DISPATCH };

typedef struct {
  Scratch x;                          /* the compiled domain and the search buffers */
  int natoms, max_atoms;
  const char *atom[PLAN_MAX_ATOMS];   /* owned by x.strs */
  const char **aname; size_t ancap;   /* action i's name, owned by x.strs */
} Planner;

static Planner *checkp(lua_State *L) { return luaL_checkudata(L, 1, PLANNER_MT); }

static int planner_gc(lua_State *L) {
  Planner *p = checkp(L);
  plan_scratch_free(&p->x);
  free(p->aname);
  p->aname = NULL; p->ancap = 0; p->natoms = 0;
  return 0;
}

static int lookup(lua_State *L, int uv, const char *name) {
  lua_getiuservalue(L, 1, uv);
  lua_getfield(L, -1, name);
  int id = lua_isinteger(L, -1) ? (int)lua_tointeger(L, -1) : -1;
  lua_pop(L, 2);
  return id;
}

static void declare_atoms(lua_State *L, Planner *p, int li) {
  luaL_checktype(L, li, LUA_TTABLE);
  lua_Integer n = luaL_len(L, li);
  for (lua_Integer i = 1; i <= n; i++) {
    if (lua_rawgeti(L, li, i) != LUA_TSTRING) luaL_error(L, "planner: atom %d is not a string", (int)i);
    const char *name = lua_tostring(L, -1);
    if (lookup(L, UV_ATOMS, name) < 0) {
      if (p->natoms >= p->max_atoms)
        luaL_error(L, "planner: atom budget of %d exceeded by '%s'", p->max_atoms, name);
      p->atom[p->natoms] = plan_keep(L, &p->x, name);
      lua_getiuservalue(L, 1, UV_ATOMS);
      lua_pushinteger(L, p->natoms++);
      lua_setfield(L, -2, name);
      lua_pop(L, 1);
    }
    lua_pop(L, 1);
  }
}

/* The table at idx (nil = empty) over declared atoms only. effect=1 reads an
 * effect (truthy sets, else clears) into e; otherwise a condition into c,
 * where only boolean true wants true, as in the Lua planner. */
static void read_atoms(lua_State *L, int idx, const char *where, Cond *c, Effect *e) {
  if (c) memset(c, 0, sizeof *c);
  if (e) memset(e, 0, sizeof *e);
  idx = lua_absindex(L, idx);
  if (lua_isnil(L, idx)) return;
  if (!lua_istable(L, idx)) luaL_error(L, "planner: %s must be a table", where);
  lua_pushnil(L);
  while (lua_next(L, idx)) {
    if (lua_type(L, -2) != LUA_TSTRING) luaL_error(L, "planner: %s has a non-string atom", where);
    int id = lookup(L, UV_ATOMS, lua_tostring(L, -2));
    if (id < 0) luaL_error(L, "planner: undeclared atom '%s' in %s", lua_tostring(L, -2), where);
    if (e) bit_set(lua_toboolean(L, -1) ? &e->set : &e->clr, id);
    else {
      bit_set(&c->care, id);
      if (lua_isboolean(L, -1) && lua_toboolean(L, -1)) bit_set(&c->val, id);
    }
    lua_pop(L, 1);
  }
}

static double read_cost(lua_State *L, int ti, const char *who, int *isf) {
  int ty = lua_getfield(L, ti, "cost");
  double cost = 1;
  *isf = 0;
  if (ty == LUA_TNUMBER) { *isf = !lua_isinteger(L, -1); cost = lua_tonumber(L, -1); }
  else if (ty != LUA_TNIL) luaL_error(L, "planner: %s cost must be a number", who);
  lua_pop(L, 1);
  return cost;
}

/* p:atoms{ names } -> p */
static int p_atoms(lua_State *L) {
  declare_atoms(L, checkp(L), 2);
  lua_settop(L, 1);
  return 1;
}

/* p:action(name, {pre=, effect=, cost=, dispatch=}) -> action index */
static int p_action(lua_State *L) {
  Planner *p = checkp(L);
  const char *name = luaL_checkstring(L, 2);
  luaL_checktype(L, 3, LUA_TTABLE);
  if (lookup(L, UV_ACTS, name) >= 0) return luaL_error(L, "planner: action '%s' is already declared", name);
  Act a;
  lua_getfield(L, 3, "pre");
  read_atoms(L, -1, name, &a.pre, NULL);
  lua_getfield(L, 3, "effect");
  read_atoms(L, -1, name, NULL, &a.eff);
  lua_pop(L, 2);
  a.cost = read_cost(L, 3, name, &a.isf);
  Scratch *x = &p->x;
  GROW(L, x->acts, x->acap, x->nacts + 1);
  GROW(L, p->aname, p->ancap, x->nacts + 1);
  size_t i = x->nacts;
  p->aname[i] = plan_keep(L, x, name);
  x->acts[i] = a;
  x->nacts++;
  lua_getiuservalue(L, 1, UV_ACTS);
  lua_pushinteger(L, (lua_Integer)i);
  lua_setfield(L, -2, name);
  lua_getiuservalue(L, 1, UV_ACT_DISPATCH);
  lua_getfield(L, 3, "dispatch");
  lua_rawseti(L, -2, (lua_Integer)i + 1);
  lua_pushinteger(L, (lua_Integer)i + 1);
  return 1;
}

/* The task named at the stack top, adding an undefined header on first
 * sight so a method may name a task defined later (or never: planning
 * through it then fails as "unknown task", as in Lua). */
static int32_t task_ref(lua_State *L, Planner *p, const char *name) {
  int t = lookup(L, UV_TASKS, name);
  if (t >= 0) return t;
  Scratch *x = &p->x;
  GROW(L, x->tasks, x->tkcap, x->ntasks + 1);
  t = (int)x->ntasks++;
  x->tasks[t] = (Task){ .name = plan_keep(L, x, name), .m0 = -1, .nm = 0 };
  lua_getiuservalue(L, 1, UV_TASKS);
  lua_pushinteger(L, t);
  lua_setfield(L, -2, name);
  lua_pop(L, 1);
  return t;
}

/* Compile the subtask table at si into s (index s_at in x->subs). */
static void compile_sub(lua_State *L, Planner *p, int si, Sub *s, int32_t s_at, const char *where) {
  Scratch *x = &p->x;
  if (!lua_istable(L, si)) luaL_error(L, "planner: %s: a subtask must be a table", where);
  if (lua_getfield(L, si, "task") == LUA_TSTRING) {
    s->kind = SK_TASK;
    s->task = task_ref(L, p, lua_tostring(L, -1));
    s->name = x->tasks[s->task].name;
    lua_pop(L, 1);
    return;
  }
  lua_pop(L, 1);
  if (lua_getfield(L, si, "achieve") == LUA_TTABLE) {
    s->kind = SK_ACHIEVE;
    read_atoms(L, -1, where, &s->goal, NULL);
    lua_pop(L, 1);
    return;
  }
  lua_pop(L, 1);
  lua_getiuservalue(L, 1, UV_SUB_DISPATCH);
  if (lua_getfield(L, si, "action") == LUA_TSTRING) {
    const char *an = lua_tostring(L, -1);
    int a = lookup(L, UV_ACTS, an);
    if (a < 0) luaL_error(L, "planner: %s names undeclared action '%s'", where, an);
    const Act *act = &x->acts[a];
    *s = (Sub){ .kind = SK_PRIM, .name = p->aname[a], .pre = act->pre, .eff = act->eff,
                .cost = act->cost, .isf = act->isf, .method = s->method, .index = s->index };
    lua_pop(L, 1);
    lua_getiuservalue(L, 1, UV_ACT_DISPATCH);
    lua_rawgeti(L, -1, a + 1);
    lua_rawseti(L, -3, s_at + 1);
    lua_pop(L, 2);
    return;
  }
  lua_pop(L, 1);
  if (lua_getfield(L, si, "tool") != LUA_TSTRING)
    luaL_error(L, "planner: %s: a subtask needs task, achieve, action or tool", where);
  s->kind = SK_PRIM;
  s->name = plan_keep(L, x, lua_tostring(L, -1));
  lua_pop(L, 1);
  lua_getfield(L, si, "pre");
  read_atoms(L, -1, where, &s->pre, NULL);
  lua_getfield(L, si, "effect");
  read_atoms(L, -1, where, NULL, &s->eff);
  lua_pop(L, 2);
  s->cost = read_cost(L, si, where, &s->isf);
  lua_getfield(L, si, "dispatch");
  lua_rawseti(L, -2, s_at + 1);
  lua_pop(L, 1);
}

/* p:task(name, methods | {methods = methods}) where each method is
 * {name=, pre=, subtasks={...}}. Methods and subtasks are written past the
 * committed ends of x->meths / x->subs and committed only when the whole task
 * compiled, so an error part-way leaves the planner as it was. */
static int p_task(lua_State *L) {
  Planner *p = checkp(L);
  Scratch *x = &p->x;
  const char *name = luaL_checkstring(L, 2);
  luaL_checktype(L, 3, LUA_TTABLE);
  lua_settop(L, 3);
  if (lua_getfield(L, 3, "methods") != LUA_TTABLE) { lua_pop(L, 1); lua_pushvalue(L, 3); }
  int mt = lua_gettop(L);
  int32_t t = task_ref(L, p, name);
  if (x->tasks[t].m0 >= 0) return luaL_error(L, "planner: task '%s' is already defined", name);
  lua_Integer nm = luaL_len(L, mt);
  if (nm < 1) return luaL_error(L, "planner: task '%s' needs at least one method", name);
  if (nm > PLAN_MAX_METHODS)
    return luaL_error(L, "planner: task '%s' has too many methods (%d > %d)", name, (int)nm, PLAN_MAX_METHODS);
  size_t m0 = x->nmeths, ns = x->nsubs;
  GROW(L, x->meths, x->mcap, m0 + (size_t)nm);
  for (lua_Integer i = 1; i <= nm; i++) {
    if (lua_rawgeti(L, mt, i) != LUA_TTABLE) luaL_error(L, "planner: %s method %d is not a table", name, (int)i);
    int me_i = lua_gettop(L);
    if (lua_getfield(L, me_i, "name") != LUA_TSTRING) luaL_error(L, "planner: %s method %d needs a name", name, (int)i);
    const char *key = plan_keep(L, x, lua_pushfstring(L, "%s/%s", name, lua_tostring(L, -1)));
    lua_pop(L, 2);
    Method *me = &x->meths[m0 + (size_t)i - 1];
    memset(me, 0, sizeof *me);
    me->key = key; me->task = t; me->mi = (int32_t)i;
    lua_getfield(L, me_i, "pre");
    read_atoms(L, -1, key, &me->pre, NULL);
    lua_pop(L, 1);
    if (lua_getfield(L, me_i, "subtasks") != LUA_TTABLE) luaL_error(L, "planner: %s needs subtasks", key);
    int st = lua_gettop(L);
    lua_Integer n = luaL_len(L, st);
    if (n > PLAN_MAX_SUBTASKS)
      luaL_error(L, "planner: %s has too many subtasks (%d > %d)", key, (int)n, PLAN_MAX_SUBTASKS);
    me->sub0 = (int32_t)ns; me->nsub = (int32_t)n;
    GROW(L, x->subs, x->scap, ns + (size_t)n);
    for (lua_Integer k = 1; k <= n; k++) {
      Sub *s = &x->subs[ns];
      memset(s, 0, sizeof *s);
      s->method = (int32_t)(m0 + (size_t)i - 1); s->index = (int32_t)k;
      lua_rawgeti(L, st, k);
      compile_sub(L, p, lua_gettop(L), s, (int32_t)ns, key);
      lua_pop(L, 1);
      ns++;
    }
    lua_settop(L, mt);
  }
  x->nmeths = m0 + (size_t)nm;
  x->nsubs = ns;
  x->tasks[t].m0 = (int32_t)m0;
  x->tasks[t].nm = (int32_t)nm;
  return 0;
}

static lua_Integer opt_limit(lua_State *L, int oi, const char *k, lua_Integer def) {
  if (!oi) return def;
  lua_getfield(L, oi, k);
  lua_Integer v = lua_isnil(L, -1) ? def : lua_tointeger(L, -1);
  lua_pop(L, 1);
  if (v < 1) luaL_error(L, "planner: %s must be a positive integer", k);
  return v;
}

static void push_step(lua_State *L, const char *name, int dispatch_uv, lua_Integer key) {
  lua_createtable(L, 0, 2);
  lua_pushstring(L, name);
  lua_setfield(L, -2, "action");
  lua_getiuservalue(L, 1, dispatch_uv);
  lua_rawgeti(L, -1, key);
  lua_setfield(L, -3, "dispatch");
  lua_pop(L, 1);
}

static void push_state(lua_State *L, Planner *p, const Bits *s) {
  lua_newtable(L);
  for (int i = 0; i < p->natoms; i++) {
    if (!(s->w[i >> 6] & ((uint64_t)1 << (i & 63)))) continue;
    lua_pushboolean(L, 1);
    lua_setfield(L, -2, p->atom[i]);
  }
}

/* p:plan(start, goal, opts?) with goal = {task = name} | {state = {...}}
 *   -> { kind = "goap"|"htn", steps = {{action=, dispatch=}, ...}, cost =,
 *        state = {declared atoms true after the plan}, methods = {keys} (htn) }
 *    | nil, reason
 * Atoms in start that were never declared are ignored -- a blackboard holds
 * more than the planner reasons about -- but an undeclared goal atom is an
 * error, since no plan could ever set it. */
static int p_plan(lua_State *L) {
  Planner *p = checkp(L);
  Scratch *x = &p->x;
  luaL_checktype(L, 3, LUA_TTABLE);
  lua_settop(L, 4);
  int oi = lua_istable(L, 4) ? 4 : 0;
  Bits state;
  memset(&state, 0, sizeof state);
  if (lua_istable(L, 2)) {
    lua_pushnil(L);
    while (lua_next(L, 2)) {
      int id = lua_type(L, -2) == LUA_TSTRING && lua_toboolean(L, -1)
             ? lookup(L, UV_ATOMS, lua_tostring(L, -2)) : -1;
      if (id >= 0) bit_set(&state, id);
      lua_pop(L, 1);
    }
  }
  double cost = 0;
  int isf = 0;
  if (lua_getfield(L, 3, "state") == LUA_TTABLE) {
    Cond goal;
    read_atoms(L, -1, "the goal", &goal, NULL);
    int len = 0;
    int r = plan_goap_run(L, x, &state, &goal, opt_limit(L, oi, "goap_expansions", DEF_GOAP_EXPANSIONS),
                          opt_limit(L, oi, "plan_len", DEF_PLAN_LEN), &cost, &isf, &len);
    if (r != G_FOUND) { lua_pushnil(L); lua_pushstring(L, plan_goap_why[r]); return 2; }
    lua_createtable(L, 0, 4);
    lua_pushliteral(L, "goap"); lua_setfield(L, -2, "kind");
    lua_createtable(L, len, 0);
    for (int i = 0; i < len; i++) {
      push_step(L, p->aname[x->path[i]], UV_ACT_DISPATCH, x->path[i] + 1);
      lua_rawseti(L, -2, i + 1);
      apply(&state, &x->acts[x->path[i]].eff);
    }
    lua_setfield(L, -2, "steps");
    plan_push_cost(L, cost, isf); lua_setfield(L, -2, "cost");
    push_state(L, p, &state); lua_setfield(L, -2, "state");
    return 1;
  }
  lua_pop(L, 1);
  if (lua_getfield(L, 3, "task") != LUA_TSTRING)
    return luaL_error(L, "planner: goal must be {task = name} or {state = {...}}");
  int32_t root = lookup(L, UV_TASKS, lua_tostring(L, -1));
  if (root < 0) {
    lua_pushnil(L);
    lua_pushfstring(L, "unknown task: %s", lua_tostring(L, -2));
    return 2;
  }
  lua_pop(L, 1);
  int bi = 0;
  if (oi && lua_getfield(L, oi, "banned") == LUA_TTABLE) bi = lua_gettop(L);
  for (size_t m = 0; m < x->nmeths; m++) {
    x->meths[m].banned = 0;
    if (bi) {
      lua_getfield(L, bi, x->meths[m].key);
      x->meths[m].banned = lua_toboolean(L, -1);
      lua_pop(L, 1);
    }
  }
  Limits lim = { opt_limit(L, oi, "depth", DEF_DEPTH), opt_limit(L, oi, "expansions", DEF_EXPANSIONS),
                 opt_limit(L, oi, "goap_expansions", DEF_GOAP_EXPANSIONS),
                 opt_limit(L, oi, "plan_len", DEF_PLAN_LEN), (int)x->nacts };
  /* the root is a synthetic {task = name}, popped again before returning */
  GROW(L, x->subs, x->scap, x->nsubs + 1);
  int32_t rs = (int32_t)x->nsubs++;
  x->subs[rs] = (Sub){ .kind = SK_TASK, .task = root, .name = x->tasks[root].name, .method = -1 };
  Why why;
  int found = plan_htn_run(L, x, rs, &state, &lim, &why);
  x->nsubs--;
  if (!found) { lua_pushnil(L); plan_push_why(L, x, &why, &lim); return 2; }
  lua_createtable(L, 0, 5);
  lua_pushliteral(L, "htn"); lua_setfield(L, -2, "kind");
  int ri = lua_gettop(L);
  lua_newtable(L);   /* steps */
  lua_newtable(L);   /* methods */
  int nstep = 0, nmeth = 0;
  for (size_t i = 0; i < x->ntrail; i++) {
    const Rec *r = &x->trail[i];
    if (r->kind == R_TASK) {
      lua_pushstring(L, x->meths[r->ref].key);
      lua_rawseti(L, ri + 2, ++nmeth);
    } else if (r->kind == R_PRIM) {
      const Sub *s = &x->subs[r->ref];
      push_step(L, s->name, UV_SUB_DISPATCH, r->ref + 1);
      lua_rawseti(L, ri + 1, ++nstep);
      apply(&state, &s->eff);
      cost += s->cost; isf |= s->isf;
    } else {
      for (int32_t k = 0; k < r->nplan; k++) {
        int32_t a = x->plans[r->plan0 + k];
        push_step(L, p->aname[a], UV_ACT_DISPATCH, a + 1);
        lua_rawseti(L, ri + 1, ++nstep);
        apply(&state, &x->acts[a].eff);
        cost += x->acts[a].cost; isf |= x->acts[a].isf;
      }
    }
  }
  lua_setfield(L, ri, "methods");
  lua_setfield(L, ri, "steps");
  plan_push_cost(L, cost, isf); lua_setfield(L, ri, "cost");
  push_state(L, p, &state); lua_setfield(L, ri, "state");
  return 1;
}

static void add_cond(luaL_Buffer *b, Planner *p, const Bits *care, const Bits *val, const char *on,
                     const char *off) {
  int first = 1;
  for (int i = 0; i < p->natoms; i++) {
    uint64_t bit = (uint64_t)1 << (i & 63);
    if (!(care->w[i >> 6] & bit)) continue;
    if (!first) luaL_addchar(b, ' ');
    first = 0;
    luaL_addstring(b, (val->w[i >> 6] & bit) ? on : off);
    luaL_addstring(b, p->atom[i]);
  }
  if (first) luaL_addchar(b, '-');
}

/* p:describe() -> text: the vocabulary, every action with its conditions,
 * and every task with its methods; for doctor and a library panel. Built in
 * one luaL_Buffer with nothing else pushed while it is open. */
static int p_describe(lua_State *L) {
  Planner *p = checkp(L);
  Scratch *x = &p->x;
  char num[64];
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  snprintf(num, sizeof num, "planner: %d/%d atoms, %d actions, %d tasks\natoms:",
           p->natoms, p->max_atoms, (int)x->nacts, (int)x->ntasks);
  luaL_addstring(&b, num);
  for (int i = 0; i < p->natoms; i++) { luaL_addchar(&b, ' '); luaL_addstring(&b, p->atom[i]); }
  luaL_addchar(&b, '\n');
  for (size_t a = 0; a < x->nacts; a++) {
    const Act *act = &x->acts[a];
    luaL_addstring(&b, "action ");
    luaL_addstring(&b, p->aname[a]);
    snprintf(num, sizeof num, " (cost %g): pre ", act->cost);
    luaL_addstring(&b, num);
    add_cond(&b, p, &act->pre.care, &act->pre.val, "", "!");
    luaL_addstring(&b, " => ");
    Bits care;
    for (int w = 0; w < PW; w++) care.w[w] = act->eff.set.w[w] | act->eff.clr.w[w];
    add_cond(&b, p, &care, &act->eff.set, "+", "-");
    luaL_addchar(&b, '\n');
  }
  for (size_t t = 0; t < x->ntasks; t++) {
    const Task *tk = &x->tasks[t];
    luaL_addstring(&b, "task ");
    luaL_addstring(&b, tk->name);
    if (tk->m0 < 0) { luaL_addstring(&b, ": named but not defined\n"); continue; }
    luaL_addstring(&b, ":");
    for (int32_t m = 0; m < tk->nm; m++) {
      const Method *me = &x->meths[tk->m0 + m];
      luaL_addchar(&b, ' ');
      luaL_addstring(&b, me->key + strlen(tk->name) + 1);
      snprintf(num, sizeof num, "(%d steps)", (int)me->nsub);
      luaL_addstring(&b, num);
    }
    luaL_addchar(&b, '\n');
  }
  luaL_pushresult(&b);
  return 1;
}

void plan_obj_push_limits(lua_State *L) {
  lua_createtable(L, 0, 7);
  lua_pushinteger(L, PLAN_MAX_ATOMS); lua_setfield(L, -2, "max_atoms");
  lua_pushinteger(L, PLAN_MAX_METHODS); lua_setfield(L, -2, "methods");
  lua_pushinteger(L, PLAN_MAX_SUBTASKS); lua_setfield(L, -2, "subtasks");
  lua_pushinteger(L, DEF_DEPTH); lua_setfield(L, -2, "depth");
  lua_pushinteger(L, DEF_EXPANSIONS); lua_setfield(L, -2, "expansions");
  lua_pushinteger(L, DEF_GOAP_EXPANSIONS); lua_setfield(L, -2, "goap_expansions");
  lua_pushinteger(L, DEF_PLAN_LEN); lua_setfield(L, -2, "plan_len");
}

/* planner_c.new{ max_atoms = n?, atoms = {names}? } -> p */
int plan_obj_new(lua_State *L) {
  lua_settop(L, 1);
  int max_atoms = PLAN_MAX_ATOMS;
  if (lua_istable(L, 1)) {
    lua_getfield(L, 1, "max_atoms");
    if (!lua_isnil(L, -1)) max_atoms = (int)luaL_checkinteger(L, -1);
    lua_pop(L, 1);
  } else if (!lua_isnil(L, 1)) luaL_argerror(L, 1, "options table expected");
  if (max_atoms < 1 || max_atoms > PLAN_MAX_ATOMS)
    return luaL_error(L, "planner: max_atoms must be 1..%d", PLAN_MAX_ATOMS);
  Planner *p = lua_newuserdatauv(L, sizeof *p, UV_N);
  memset(p, 0, sizeof *p);
  p->max_atoms = max_atoms;
  if (luaL_newmetatable(L, PLANNER_MT)) {
    static const luaL_Reg m[] = {
      { "atoms", p_atoms }, { "action", p_action }, { "task", p_task },
      { "plan", p_plan }, { "describe", p_describe }, { NULL, NULL },
    };
    luaL_newlib(L, m);
    lua_setfield(L, -2, "__index");
    lua_pushcfunction(L, planner_gc);
    lua_setfield(L, -2, "__gc");
  }
  lua_setmetatable(L, -2);
  for (int uv = 1; uv <= UV_N; uv++) { lua_newtable(L); lua_setiuservalue(L, -2, uv); }
  /* the helpers address the planner as stack slot 1, as they do in methods */
  lua_insert(L, 1);
  if (lua_istable(L, 2) && lua_getfield(L, 2, "atoms") != LUA_TNIL) declare_atoms(L, p, 3);
  lua_settop(L, 1);
  return 1;
}
