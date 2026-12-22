/* plancore.h -- the planner core shared by src/lplanner.c (domains compiled
 * from Lua tables per call) and src/lplanner_obj.c (the persistent planner
 * object with a declared vocabulary). The search itself lives in
 * src/plancore.c and knows nothing of how a domain was compiled: both front
 * ends fill the same Scratch arrays and run the same plan_goap_run /
 * plan_htn_run, so the persistent object cannot drift from the parity-tested
 * per-call path. */
#ifndef PLANCORE_H
#define PLANCORE_H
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


static inline int cond_ok(const Bits *s, const Cond *c) {
  for (int i = 0; i < PW; i++) if ((s->w[i] & c->care.w[i]) != c->val.w[i]) return 0;
  return 1;
}
static inline void apply(Bits *s, const Effect *e) {
  for (int i = 0; i < PW; i++) s->w[i] = (s->w[i] & ~e->clr.w[i]) | e->set.w[i];
}
static inline int popcount64(uint64_t v) {
#if defined(__GNUC__) || defined(__clang__)
  return __builtin_popcountll(v);
#else
  int n = 0;
  while (v) { v &= v - 1; n++; }
  return n;

/* src/lplanner_obj.c: planner_c.new(opts) and the LIMITS table it defaults to. */
int plan_obj_new(lua_State *L);
void plan_obj_push_limits(lua_State *L);

#endif
}
/* Lua's heuristic: the goal atoms the state gets wrong. */
static inline int heur(const Bits *s, const Cond *g) {
  int h = 0;
  for (int i = 0; i < PW; i++) h += popcount64((s->w[i] & g->care.w[i]) ^ g->val.w[i]);
  return h;
}
static inline void bit_set(Bits *b, int id) { b->w[id >> 6] |= (uint64_t)1 << (id & 63); }

/* ---- scratch: every growable buffer of one planner call ----------------- */

typedef struct { Bits s; double g, f; int32_t parent, act, len, isf; } Node;
typedef struct { Bits s; double g; int used; } Slot;

/* cost is read only by the persistent object (src/lplanner_obj.c), which
 * reports a plan's total; the per-call path leaves it zero. */
typedef struct { uint8_t kind; int32_t task; const char *name; Cond pre; Effect eff;
                 Cond goal; int32_t method, index; double cost; int isf; } Sub;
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

void *plan_grow(lua_State *L, void *p, size_t *cap, size_t need, size_t sz);
#define GROW(L, arr, cap, need) ((arr) = plan_grow((L), (arr), &(cap), (need), sizeof *(arr)))
/* Frees every buffer and owned string; the struct is left zeroed. */
void plan_scratch_free(Scratch *x);
Scratch *plan_scratch_new(lua_State *L);
const char *plan_keep(lua_State *L, Scratch *x, const char *s);

enum { G_FOUND = 0, G_BUDGET = 1, G_NOPLAN = 2 };
extern const char *const plan_goap_why[];
/* A* over x->acts[0..x->nacts). On G_FOUND, x->path[0..*len) holds the
 * action indices in order. */
int plan_goap_run(lua_State *L, Scratch *x, const Bits *start, const Cond *goal,
                  lua_Integer max_exp, lua_Integer plan_len, double *cost, int *isf, int *len);
void plan_push_cost(lua_State *L, double cost, int isf);

enum { SK_TASK, SK_UNKNOWN_TASK, SK_PRIM, SK_UNKNOWN_ACTION, SK_ACHIEVE };
enum { W_NONE, W_BUDGET, W_DEPTH, W_UNKNOWN_TASK, W_BANNED, W_PRE_METHOD,
       W_ACHIEVE, W_UNKNOWN_ACTION, W_PRE_PRIM };
typedef struct { int code; int32_t ref; int sub; } Why;
enum { R_TASK, R_PRIM, R_ACHIEVE };

typedef struct {
  lua_Integer depth, expansions, g_exp, g_len;
  int nach;               /* achieve actions in x->acts, compiled once */
} Limits;
void plan_push_why(lua_State *L, Scratch *x, const Why *w, const Limits *lim);
/* Decompose from subtask root. 1 found (x->trail holds the records), 0
 * failed (why set). A task whose methods were never defined (m0 < 0) fails
 * as an unknown task, so a front end may name a task before defining it. */
int plan_htn_run(lua_State *L, Scratch *x, int32_t root, const Bits *start,
                 const Limits *lim, Why *why);


/* src/lplanner_obj.c: planner_c.new(opts) and the LIMITS table it defaults to. */
int plan_obj_new(lua_State *L);
void plan_obj_push_limits(lua_State *L);

#endif
