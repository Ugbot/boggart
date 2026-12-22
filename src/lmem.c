/* Per-state Lua accounting and protected restricted execution. Allocator ceilings
 * are active only inside lua_resume, which protects allocation failures. Tokens
 * retain a conservative state-wide absolute ceiling across yields; host event
 * loop allocations occur after the previous active ceiling has been restored.
 * This bounds Lua allocations, not malloc performed privately by native modules.
 *
 * Per-subsystem tags (BOGGART_MEMTAGS=1 at launch): sys.memtag(name) names the
 * subsystem that owns allocations made from now on, and sys.memtags() reports
 * live/peak bytes per tag. A block keeps the tag it was born under for its whole
 * life, so its free is charged back to the right tag; that needs a header in
 * front of every block. The header costs memory on every Lua allocation, which
 * is why tagging is a launch-time choice and the default path has none. */
#include <stddef.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include "lua.h"
#include "lauxlib.h"

#define TAG_MAX 32       /* tag 0 is "untagged"; the last slot takes overflow */
#define TAG_NAME 24
typedef struct { size_t live, peak; char name[TAG_NAME]; } Tag;
/* max_align_t in the union keeps the block Lua sees as aligned as malloc's. */
typedef union { unsigned tag; max_align_t align; } Header;

typedef struct Limit Limit;
typedef struct {
  size_t live, peak;
  void *root;
  Limit *active;
  int creating;
  unsigned current, ntags; /* tagged states only */
  Tag tags[TAG_MAX];
} Memory;
struct Limit {
  Memory *memory;
  size_t ceiling;
  int failed;
  Limit *previous, *parent;
};
#define LIMIT_MT "boggart.memory.limit"

/* Whether growing by `growth` bytes would break any active ceiling. Every
 * ceiling it would break is marked failed, not just the first. */
static int denied_growth(Memory *m, size_t old, size_t nsize) {
  if (nsize<=old) return 0;
  size_t growth=nsize-old;
  int denied=0;
  for (Limit *s=m->active;s;s=s->previous) {
    if (m->live>s->ceiling || growth>s->ceiling-m->live) {
      s->failed=1; denied=1;
    }
  }
  return denied;
}
static void *counting_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
  Memory *m=ud;
  if (!nsize) {
    int last=ptr && ptr==m->root;
    if (ptr) m->live-=osize;
    free(ptr);
    if (last && !m->creating) free(m);
    return NULL;
  }
  size_t old=ptr ? osize : 0;
  if (denied_growth(m,old,nsize)) return NULL;
  void *np=realloc(ptr,nsize);
  if (!np) return NULL;
  if (!m->root) m->root=np;
  m->live=m->live-old+nsize;
  if (m->live>m->peak) m->peak=m->live;
  return np;
}
/* counting_alloc plus a per-block owner tag. The tag sums and m->live move in
 * the same step, so the tags always add up to the state's total. A realloc
 * keeps the block's birth tag: a table born in the TUI stays the TUI's even
 * when an agent's turn grows it. */
static void *tagged_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
  Memory *m=ud;
  Header *h=ptr ? (Header *)ptr-1 : NULL;
  if (!nsize) {
    int last=ptr && ptr==m->root;
    if (h) {m->live-=osize;m->tags[h->tag].live-=osize;}
    free(h);
    if (last && !m->creating) free(m);
    return NULL;
  }
  size_t old=ptr ? osize : 0;
  if (nsize>SIZE_MAX-sizeof(Header)) return NULL;
  if (denied_growth(m,old,nsize)) return NULL;
  unsigned tag=h ? h->tag : m->current;
  Header *nh=realloc(h,sizeof(Header)+nsize);
  if (!nh) return NULL;
  nh->tag=tag;
  void *np=nh+1;
  if (!m->root) m->root=np;
  m->live=m->live-old+nsize;
  if (m->live>m->peak) m->peak=m->live;
  Tag *t=&m->tags[tag];
  t->live=t->live-old+nsize;
  if (t->live>t->peak) t->peak=t->live;
  return np;
}
static int tagging_requested(void) {
  const char *v=getenv("BOGGART_MEMTAGS");
  return v && *v && strcmp(v,"0")!=0;
}
lua_State *boggart_newstate(void) {
  Memory *m=calloc(1,sizeof(*m));
  if (!m) return NULL;
  int tagged=tagging_requested();
  if (tagged) {strcpy(m->tags[0].name,"untagged");m->ntags=1;}
  m->creating=1;
  lua_State *L=lua_newstate(tagged ? tagged_alloc : counting_alloc,m,luaL_makeseed(NULL));
  m->creating=0;
  if (!L) free(m);
  return L;
}
static Memory *memory(lua_State *L) {
  void *ud=NULL;
  lua_Alloc f=lua_getallocf(L,&ud);
  if (f!=counting_alloc && f!=tagged_alloc) return NULL;
  return ud;
}
static int tagged(lua_State *L) {
  return lua_getallocf(L,NULL)==tagged_alloc;
}
/* The slot for `name`, interned on first use. Past TAG_MAX-1 names everything
 * shares the last slot, "other", so a caller inventing tags cannot fail. */
static unsigned tag_slot(Memory *m, const char *name) {
  for (unsigned i=0;i<m->ntags;i++) if (!strcmp(m->tags[i].name,name)) return i;
  if (m->ntags<TAG_MAX-1) {
    unsigned i=m->ntags++;
    strcpy(m->tags[i].name,name);
    return i;
  }
  if (m->ntags==TAG_MAX-1) {strcpy(m->tags[TAG_MAX-1].name,"other");m->ntags=TAG_MAX;}
  return TAG_MAX-1;
}
/* sys.memtag(name) -> previous tag name, or nil when tagging is off (so callers
 * can tag unconditionally at no cost). nil as the name returns to "untagged". */
static int l_memtag(lua_State *L) {
  if (!tagged(L)) return 0;
  Memory *m=memory(L);
  size_t len=0;
  const char *name=luaL_optlstring(L,1,"untagged",&len);
  luaL_argcheck(L,len>0 && len<TAG_NAME,1,"tag names are 1..23 bytes");
  lua_pushstring(L,m->tags[m->current].name);
  m->current=tag_slot(m,name);
  return 1;
}
/* sys.memtags() -> { [name] = { live =, peak = } }, total; nil when tagging is
 * off. The numbers are copied before the result table is built, so building it
 * cannot skew them: the live values add up to `total` exactly. */
static int l_memtags(lua_State *L) {
  if (!tagged(L)) return 0;
  Memory *m=memory(L);
  Tag snap[TAG_MAX];
  unsigned n=m->ntags;
  size_t total=m->live;
  memcpy(snap,m->tags,n*sizeof(Tag));
  lua_createtable(L,0,(int)n);
  for (unsigned i=0;i<n;i++) {
    lua_createtable(L,0,2);
    lua_pushinteger(L,(lua_Integer)snap[i].live);lua_setfield(L,-2,"live");
    lua_pushinteger(L,(lua_Integer)snap[i].peak);lua_setfield(L,-2,"peak");
    lua_setfield(L,-2,snap[i].name);
  }
  lua_pushinteger(L,(lua_Integer)total);
  return 2;
}
static int l_memcapable(lua_State *L) {
  lua_pushboolean(L,memory(L)!=NULL);return 1;
}
static int l_membytes(lua_State *L) {
  Memory *m=memory(L);
  if (!m) return luaL_error(L,"counting allocator unavailable");
  lua_pushinteger(L,(lua_Integer)m->live);
  lua_pushinteger(L,(lua_Integer)m->peak);
  return 2;
}
static int l_memlimit(lua_State *L) {
  Memory *m=memory(L);
  if (!m) return luaL_error(L,"restricted allocator unavailable on this host");
  lua_Integer bytes=luaL_checkinteger(L,1);
  luaL_argcheck(L,bytes>0 && (lua_Unsigned)bytes<=SIZE_MAX-m->live,1,"invalid memory budget");
  Limit *parent=lua_isnoneornil(L,2) ? NULL : luaL_checkudata(L,2,LIMIT_MT);
  int depth=0;
  for (Limit *p=parent;p;p=p->parent) if (++depth>=64) return luaL_error(L,"restricted memory nesting exceeded");
  Limit *s=lua_newuserdatauv(L,sizeof(*s),1);
  s->memory=m; s->ceiling=m->live+(size_t)bytes; s->failed=0;s->previous=NULL;s->parent=parent;
  if (parent) {lua_pushvalue(L,2);lua_setiuservalue(L,-2,1);}
  luaL_setmetatable(L,LIMIT_MT);
  return 1;
}
static int l_memfailed(lua_State *L) {
  Limit *s=luaL_checkudata(L,1,LIMIT_MT);
  int failed=0;
  for (Limit *p=s;p;p=p->parent) failed|=p->failed;
  lua_pushboolean(L,failed);
  return 1;
}
/* sys.memresume(limit, coroutine, ...) -> resume-style success/results.
 * Limits are private host userdata, never passed into generated environments.
 * Same-state children use the minimum of all currently active ceilings. */
static int l_memresume(lua_State *L) {
  Limit *s=luaL_checkudata(L,1,LIMIT_MT);
  Memory *m=memory(L);
  lua_State *co=lua_tothread(L,2);
  luaL_argcheck(L,co!=NULL,2,"coroutine required");
  luaL_argcheck(L,m && s->memory==m,1,"foreign memory budget");
  int failed=0;
  for (Limit *p=s;p;p=p->parent) failed|=p->failed;
  if (failed) {
    lua_pushboolean(L,0);lua_pushliteral(L,"restricted allocation budget exhausted");return 2;
  }

  int nargs=lua_gettop(L)-2;
  if (!lua_checkstack(co,nargs)) return luaL_error(L,"coroutine stack exhausted");
  lua_xmove(L,co,nargs);
  Limit *saved=m->active;
  for (Limit *p=s;p;p=p->parent) {
    int present=0;
    for (Limit *a=m->active;a;a=a->previous) if (a==p) present=1;
    if (!present) {p->previous=m->active;m->active=p;}
  }
  int nresults=0;
  int status=lua_resume(co,L,nargs,&nresults);
  while (m->active!=saved) {Limit *p=m->active;m->active=p->previous;p->previous=NULL;}
  for (Limit *p=s;p;p=p->parent) failed|=p->failed;
  if (status!=LUA_OK && status!=LUA_YIELD) nresults=1;
  if (!lua_checkstack(L,nresults+1)) return luaL_error(L,"result stack exhausted");
  lua_pushboolean(L,(status==LUA_OK || status==LUA_YIELD) && !failed);
  if (failed) {
    lua_pushliteral(L,"restricted allocation budget exhausted");return 2;
  }
  lua_xmove(co,L,nresults);
  return nresults+1;
}
static int l_memclose(lua_State *L) {
  Limit *s=luaL_checkudata(L,1,LIMIT_MT);
  Memory *m=memory(L);
  lua_State *co=lua_tothread(L,2);
  luaL_argcheck(L,co!=NULL,2,"coroutine required");
  luaL_argcheck(L,m && s->memory==m,1,"foreign memory budget");
  Limit *saved=m->active;
  for (Limit *p=s;p;p=p->parent) {
    int present=0;
    for (Limit *a=m->active;a;a=a->previous) if (a==p) present=1;
    if (!present) {p->previous=m->active;m->active=p;}
  }
  int status=lua_closethread(co,L);
  while (m->active!=saved) {Limit *p=m->active;m->active=p->previous;p->previous=NULL;}
  lua_pushboolean(L,status==LUA_OK);
  if (status!=LUA_OK) {lua_xmove(co,L,1);return 2;}
  return 1;
}
void boggart_open_mem(lua_State *L) {
  luaL_newmetatable(L,LIMIT_MT);lua_pop(L,1);
  lua_getglobal(L,"sys");
  if (lua_istable(L,-1)) {
    const luaL_Reg functions[]={{"memcapable",l_memcapable},{"memlimit",l_memlimit},{"memresume",l_memresume},
      {"memclose",l_memclose},{"memfailed",l_memfailed},{"memtag",l_memtag},{"memtags",l_memtags},{NULL,NULL}};
    luaL_setfuncs(L,functions,0);
    if (memory(L)) {lua_pushcfunction(L,l_membytes);lua_setfield(L,-2,"membytes");}
  }
  lua_pop(L,1);
}
