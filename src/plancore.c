/* plancore.c -- the planner core: GOAP A* and HTN decomposition with
 * chronological backtracking over compiled bitset domains (docs/planner.md).
 * The front ends (src/lplanner.c, src/lplanner_obj.c) compile domains into a
 * Scratch; everything here is search. See src/lplanner.c for why it is in C
 * and how it is held to the Lua reference. */
#include "plancore.h"

void *plan_grow(lua_State *L, void *p, size_t *cap, size_t need, size_t sz) {
  if (need <= *cap) return p;
  size_t n = *cap ? *cap : 64;
  while (n < need) n *= 2;
  void *q = realloc(p, n * sz);
  if (!q) luaL_error(L, "planner: out of memory");
  *cap = n;
  return q;
}

void plan_scratch_free(Scratch *x) {
  for (size_t i = 0; i < x->nstrs; i++) free(x->strs[i]);
  free(x->strs); free(x->nodes); free(x->heap); free(x->tab); free(x->path);
  free(x->acts); free(x->subs); free(x->meths); free(x->tasks); free(x->cells);
  free(x->choices); free(x->trail); free(x->plans); free(x->work);
  memset(x, 0, sizeof *x);
}

static int scratch_gc(lua_State *L) {
  plan_scratch_free(luaL_checkudata(L, 1, SCRATCH_MT));
  return 0;
}

Scratch *plan_scratch_new(lua_State *L) {
  if (luaL_newmetatable(L, SCRATCH_MT)) {
    lua_pushcfunction(L, scratch_gc);
    lua_setfield(L, -2, "__gc");
  }
  lua_pop(L, 1);
  Scratch *x = lua_newuserdatauv(L, sizeof *x, 0);
  memset(x, 0, sizeof *x);
  luaL_setmetatable(L, SCRATCH_MT);
  return x;
}

/* Error strings are built only for the reason that is finally reported, but
 * the names they quote come from Lua tables that may be collected after we
 * return; the scratch owns copies. */
const char *plan_keep(lua_State *L, Scratch *x, const char *s) {
  GROW(L, x->strs, x->strcap, x->nstrs + 1);
  char *c = strdup(s ? s : "");
  if (!c) luaL_error(L, "planner: out of memory");
  x->strs[x->nstrs++] = c;
  return c;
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

const char *const plan_goap_why[] = { "", "search budget exhausted", "no plan reaches the goal" };

/* On G_FOUND, x->path[0..*len) holds the action indices in order. */
int plan_goap_run(lua_State *L, Scratch *x, const Bits *start, const Cond *goal,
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

void plan_push_cost(lua_State *L, double cost, int isf) {
  if (!isf) lua_pushinteger(L, (lua_Integer)cost);
  else lua_pushnumber(L, cost);
}

/* ---- HTN: total-order decomposition with chronological backtracking ----- */

void plan_push_why(lua_State *L, Scratch *x, const Why *w, const Limits *lim) {
  switch (w->code) {
  case W_BUDGET: lua_pushfstring(L, "planner budget exhausted (%d expansions)", (int)lim->expansions); break;
  case W_DEPTH: lua_pushfstring(L, "decomposition depth exceeded %d (cycle?)", (int)lim->depth); break;
  case W_UNKNOWN_TASK: lua_pushfstring(L, "unknown task: %s", x->subs[w->ref].name); break;
  case W_BANNED: lua_pushfstring(L, "method %s failed earlier in this run", x->meths[w->ref].key); break;
  case W_PRE_METHOD: lua_pushfstring(L, "method %s precondition does not hold", x->meths[w->ref].key); break;
  case W_ACHIEVE: lua_pushfstring(L, "cannot achieve goal: %s", plan_goap_why[w->sub]); break;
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
int plan_htn_run(lua_State *L, Scratch *x, int32_t root, const Bits *start,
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
    else if (s->kind == SK_UNKNOWN_TASK || (s->kind == SK_TASK && x->tasks[s->task].m0 < 0)) { *why = (Why){ W_UNKNOWN_TASK, cell.sub, 0 }; failed = 1; }
    else if (s->kind == SK_TASK) {
      GROW(L, x->choices, x->chcap, x->nchoices + 1);
      x->choices[x->nchoices++] = (Choice){ state, cell.next, s->task, 0, cell.depth,
                                            (int32_t)x->ntrail, (int32_t)x->nplans };
      failed = 1;   /* not a failure: falls into the method loop below */
    } else if (s->kind == SK_ACHIEVE) {
      double cost; int len, isf;
      size_t keep_n = x->nacts;
      x->nacts = (size_t)lim->nach;
      int r = plan_goap_run(L, x, &state, &s->goal, lim->g_exp, lim->g_len, &cost, &isf, &len);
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
