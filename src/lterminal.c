/* Lua owns the terminal lifetime; C owns parsing, grid storage and reply bytes.
 * Snapshot/row copies are made only on explicit calls, never while feeding. */
#if defined(__linux__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#include "bterm.h"
#include "lterminal.h"
#include "bpty.h"
#include "lchannel.h"
#include "btunicode.h"
#include "lua.h"
#include "lauxlib.h"
#include <string.h>
#include <stdlib.h>
#include <limits.h>
#include <stdio.h>
#if defined(__APPLE__)
#include <libproc.h>
#include <sys/types.h>
#include <sys/sysctl.h>
#elif defined(__linux__)
#include <unistd.h>
#include <fcntl.h>
#endif
#include "terminal-source.h"
#define TERMINAL_MT "boggart.terminal"
#define REPLY_CAPACITY 65536
#define EVENT_CAPACITY 256
#define EVENT_BYTES 65536
typedef struct { size_t count, used; bterm_event events[EVENT_CAPACITY]; uint8_t bytes[EVENT_BYTES]; } event_queue;
typedef struct terminal_watch terminal_watch;
typedef struct {
  bterm *term; bpty *process; size_t reply_length; uint8_t replies[REPLY_CAPACITY];
  event_queue *events; size_t dropped; lua_Integer clipboard_generation; bool clipboard_read, clipboard_write, checksums;
  terminal_watch *watch; uint64_t notifications; char watch_error[256];
} terminal;
static void dropped(terminal *t) { if (t->dropped < (size_t)LLONG_MAX) t->dropped++; }
static bosc_slice copy_slice(event_queue *q, bosc_slice s) {
  bosc_slice result = {q->bytes + q->used, s.length};
  if (s.length) memcpy(q->bytes + q->used, s.data, s.length);
  q->used += s.length; return result;
}
static void capture_event(void *context, const bterm_event *event) {
  terminal *t = context; bosc_command c = event->command;
  size_t n = 0;
  switch (c.type) {
    case BOSC_TITLE: case BOSC_CWD: n = c.value.text.length; break;
    case BOSC_HYPERLINK: n = c.value.link.id.length + c.value.link.uri.length; break;
    case BOSC_NOTIFY: n = c.value.notify.id.length + c.value.notify.title.length + c.value.notify.body.length; break;
    case BOSC_SHELL: n = c.value.shell.options.length; break;
    case BOSC_CLIPBOARD: n = c.value.clipboard.text.length; break;
    default: break;
  }
  if (!t->events) t->events = calloc(1, sizeof *t->events);
  event_queue *q = t->events;
  if (!q || q->count == EVENT_CAPACITY || n > EVENT_BYTES - q->used) { dropped(t); return; }
  switch (c.type) {
    case BOSC_TITLE: case BOSC_CWD: c.value.text = copy_slice(q,c.value.text); break;
    case BOSC_HYPERLINK: c.value.link.id = copy_slice(q,c.value.link.id); c.value.link.uri = copy_slice(q,c.value.link.uri); break;
    case BOSC_NOTIFY: c.value.notify.id = copy_slice(q,c.value.notify.id); c.value.notify.title = copy_slice(q,c.value.notify.title); c.value.notify.body = copy_slice(q,c.value.notify.body); break;
    case BOSC_SHELL: c.value.shell.options = copy_slice(q,c.value.shell.options); break;
    case BOSC_CLIPBOARD: c.value.clipboard.text = copy_slice(q,c.value.clipboard.text); break;
    default: break;
  }
  q->events[q->count] = *event; q->events[q->count++].command = c;
}
static terminal *check(lua_State *L) {
  terminal *t = luaL_checkudata(L, 1, TERMINAL_MT);
  luaL_argcheck(L, t->term != NULL, 1, "closed terminal"); return t;
}
bterm *boggart_terminal_borrow(lua_State *L,int index) {
  terminal *t=luaL_checkudata(L,index,TERMINAL_MT);
  luaL_argcheck(L,t->term!=NULL,index,"closed terminal");return t->term;
}
struct bpty *boggart_terminal_process_borrow(lua_State *L,int index) {
  terminal *t=luaL_checkudata(L,index,TERMINAL_MT);
  luaL_argcheck(L,t->term!=NULL && t->process!=NULL,index,"live PTY terminal required");return t->process;
}
static bool reply(void *ctx, const uint8_t *bytes, size_t n) {
  terminal *t = ctx;
  if (t->process) return bpty_write(t->process,bytes,n)==0;
  if (n > REPLY_CAPACITY - t->reply_length) return false;
  memcpy(t->replies + t->reply_length, bytes, n); t->reply_length += n; return true;
}
static void integer(lua_State *L, const char *key, lua_Integer n) { lua_pushinteger(L, n); lua_setfield(L, -2, key); }
static void boolean(lua_State *L, const char *key, bool b) { lua_pushboolean(L, b); lua_setfield(L, -2, key); }
static void style(lua_State *L, const lpage_style *s) {
  lua_createtable(L, 0, 4); integer(L, "fg", s->fg); integer(L, "bg", s->bg);
  integer(L, "underline", s->underline); integer(L, "attrs", s->attrs);
}
static void state(lua_State *L, bterm_status s) {
  lua_createtable(L, 0, 10);
  integer(L, "row", (lua_Integer)s.y + 1); integer(L, "col", (lua_Integer)s.x + 1);
  integer(L, "top", (lua_Integer)s.top + 1); integer(L, "bottom", (lua_Integer)s.bottom + 1);
  integer(L, "left", (lua_Integer)s.left + 1); integer(L, "right", (lua_Integer)s.right + 1);
  integer(L, "modes", s.modes); integer(L, "cursor_style", s.cursor_style);
  boolean(L, "alternate", s.alternate); boolean(L, "pending_wrap", s.pending_wrap);
  integer(L, "prompts", (lua_Integer)s.prompts);
  /* Present only while a program has set its own (OSC 12, 11). */
  if (s.cursor_color) integer(L, "cursor_color", s.cursor_color);
  if (s.background_color) integer(L, "background_color", s.background_color);
  style(L, &s.pen); lua_setfield(L, -2, "pen");
}
/* The userdata roots an immutable image before any table/string allocation.
 * Lua finalizers may close or mutate the terminal at allocation boundaries. */
typedef struct {
  uint32_t codepoint, hyperlink; lpage_style style;
  uint8_t width, flags;
  size_t text, text_length, key, key_length, uri, uri_length;
} snapshot_cell;
typedef struct {
  bterm_status state; lvt_parser parser;
  size_t columns, rows, history, count;
  snapshot_cell cells[];
} snapshot_image;
static size_t utf8(uint32_t cp, char bytes[4]) {
  if (cp>0x10ffff || (cp>=0xd800 && cp<=0xdfff)) cp=0xfffd;
  if (cp<0x80) { bytes[0]=(char)cp; return 1; }
  if (cp<0x800) { bytes[0]=(char)(0xc0|(cp>>6)); bytes[1]=(char)(0x80|(cp&63)); return 2; }
  if (cp<0x10000) { bytes[0]=(char)(0xe0|(cp>>12)); bytes[1]=(char)(0x80|((cp>>6)&63)); bytes[2]=(char)(0x80|(cp&63)); return 3; }
  bytes[0]=(char)(0xf0|(cp>>18)); bytes[1]=(char)(0x80|((cp>>12)&63)); bytes[2]=(char)(0x80|((cp>>6)&63)); bytes[3]=(char)(0x80|(cp&63)); return 4;
}
static size_t snapshot_add(lua_State *L,size_t a,size_t b) {
  if (b>SIZE_MAX-a) luaL_error(L,"terminal snapshot too large"); return a+b;
}
static const lpage_row *snapshot_source(const lpage_screen *s,bool single,size_t index,bool history,size_t y) {
  return single ? (history ? lpage_history(s,index) : lpage_visible(s,index))
    : (y<lpage_rows(s) ? lpage_visible(s,y) : lpage_history(s,y-lpage_rows(s)));
}
static size_t snapshot_size(lua_State *L,bterm *t,bool single,size_t index,bool history) {
  const lpage_screen *s=bterm_screen(t);
  if (single) luaL_argcheck(L,index<(history ? lpage_history_count(s) : lpage_rows(s)),2,"row out of range");
  size_t rows=single ? 1 : snapshot_add(L,lpage_rows(s),history ? lpage_history_count(s) : 0);
  size_t columns=lpage_columns(s), n;
  if (rows>SIZE_MAX/columns) return (size_t)luaL_error(L,"terminal snapshot too large");
  n=rows*columns;
  if (n>(SIZE_MAX-sizeof(snapshot_image))/sizeof(snapshot_cell)) return (size_t)luaL_error(L,"terminal snapshot too large");
  size_t bytes=snapshot_add(L,sizeof(snapshot_image)+n*sizeof(snapshot_cell),rows);
  for (size_t y=0;y<rows;y++) {
    const lpage_row *r=snapshot_source(s,single,index,history,y);
    for (size_t x=0;x<columns;x++) {
      lgrapheme_value g=lpage_grapheme(s,&r->cells[x]); char encoded[4];
      for (size_t i=0;i<g.length;i++) bytes=snapshot_add(L,bytes,utf8(g.codepoints[i],encoded));
      const llink_value *link=lpage_link(s,r->cells[x].hyperlink);
      if (link) bytes=snapshot_add(L,snapshot_add(L,bytes,link->key_length),link->uri_length);
    }
  }
  return bytes;
}
static snapshot_image *snapshot_copy(lua_State *L,bool single,size_t index,bool history) {
  size_t capacity=snapshot_size(L,check(L)->term,single,index,history);
  snapshot_image *image=lua_newuserdatauv(L,capacity,0);
  /* Allocating the image can itself run finalizers. Revalidate lifetime and
   * size before copying. No Lua allocation occurs while the core is borrowed. */
  bterm *t=check(L)->term;
  if (snapshot_size(L,t,single,index,history)>capacity) luaL_error(L,"terminal changed while creating snapshot");
  const lpage_screen *s=bterm_screen(t);
  image->state=bterm_state(t); image->parser=*bterm_parser(t);
  image->columns=lpage_columns(s); image->rows=single ? 1 : lpage_rows(s);
  image->history=!single && history ? lpage_history_count(s) : 0;
  image->count=(image->rows+image->history)*image->columns;
  char *wrapped=(char *)(image->cells+image->count), *bytes=wrapped+image->rows+image->history;
  for (size_t y=0;y<image->rows+image->history;y++) {
    const lpage_row *r=snapshot_source(s,single,index,history,y); wrapped[y]=(char)((r->wrapped?1:0)|(r->mark<<1)); /* bit 0 wrapped, bits 1-2 the OSC 133 mark */
    for (size_t x=0;x<image->columns;x++) {
      const lpage_cell *c=&r->cells[x]; snapshot_cell *out=&image->cells[y*image->columns+x];
      *out=(snapshot_cell){0}; out->codepoint=lpage_codepoint(s,c);
      out->hyperlink=c->hyperlink; out->style=bterm_drawn_style(t,c->style);out->width=c->width;out->flags=c->flags;
      out->text=(size_t)(bytes-(char *)image);
      lgrapheme_value g=lpage_grapheme(s,c);
      for (size_t i=0;i<g.length;i++) bytes+=utf8(g.codepoints[i],bytes);
      out->text_length=(size_t)(bytes-(char *)image)-out->text;
      const llink_value *link=lpage_link(s,c->hyperlink);
      if (link) {
        out->key=(size_t)(bytes-(char *)image);out->key_length=link->key_length;
        memcpy(bytes,link->key,link->key_length);bytes+=link->key_length;
        out->uri=(size_t)(bytes-(char *)image);out->uri_length=link->uri_length;
        memcpy(bytes,link->uri,link->uri_length);bytes+=link->uri_length;
      }
    }
  }
  return image;
}
static void row(lua_State *L,const snapshot_image *image,size_t y) {
  const char *wrapped=(const char *)(image->cells+image->count), *bytes=(const char *)image;
  lua_createtable(L,0,3); boolean(L,"wrapped",wrapped[y]&1);
  /* BMUX-27: the row's OSC 133 mark, carried in the wire snapshot's row */
  int mark=(wrapped[y]>>1)&3;
  if (mark==LP_MARK_PROMPT) { lua_pushliteral(L,"prompt"); lua_setfield(L,-2,"mark"); }
  else if (mark==LP_MARK_OUTPUT) { lua_pushliteral(L,"output"); lua_setfield(L,-2,"mark"); }
  lua_createtable(L,(int)image->columns,0);
  for (size_t x=0;x<image->columns;x++) {
    const snapshot_cell *c=&image->cells[y*image->columns+x];
    lua_createtable(L,0,7);integer(L,"codepoint",c->codepoint);
    integer(L,"width",c->width);integer(L,"flags",c->flags);integer(L,"hyperlink",c->hyperlink);
    lua_pushlstring(L,bytes+c->text,c->text_length);lua_setfield(L,-2,"text");
    if (c->hyperlink) {
      lua_createtable(L,0,2);
      lua_pushlstring(L,bytes+c->key,c->key_length);lua_setfield(L,-2,"id");
      lua_pushlstring(L,bytes+c->uri,c->uri_length);lua_setfield(L,-2,"uri");lua_setfield(L,-2,"link");
    }
    style(L,&c->style);lua_setfield(L,-2,"style");lua_rawseti(L,-2,(lua_Integer)x+1);
  }
  lua_setfield(L,-2,"cells");
}
static void pending(lua_State *L, const lvt_parser *p) {
  lua_createtable(L, 0, 13);
  integer(L, "state", p->state); integer(L, "param_acc", p->param_acc);
  integer(L, "param_digits", p->param_digits); integer(L, "separators", p->separators);
  integer(L, "utf8_acc", p->utf8_acc); integer(L, "utf8_need", p->utf8_need);
  integer(L, "utf8_low", p->utf8_low); integer(L, "utf8_high", p->utf8_high);
  boolean(L, "osc_overflow", p->osc_overflow);
  /* Raw pending bytes are numeric arrays, so unfinished UTF-8/OSC payloads
   * remain JSON-compatible even if they contain invalid UTF-8 or NUL. */
  lua_createtable(L, p->nintermediates, 0);
  for (size_t i = 0; i < p->nintermediates; i++) { lua_pushinteger(L, p->intermediates[i]); lua_rawseti(L, -2, i + 1); }
  lua_setfield(L, -2, "intermediates");
  lua_createtable(L, p->nparams, 0);
  for (size_t i = 0; i < p->nparams; i++) { lua_pushinteger(L, p->params[i]); lua_rawseti(L, -2, i + 1); }
  lua_setfield(L, -2, "params");
  lua_createtable(L, (int)p->osc_length, 0);
  for (size_t i = 0; i < p->osc_length; i++) { lua_pushinteger(L, p->osc[i]); lua_rawseti(L, -2, i + 1); }
  lua_setfield(L, -2, "osc");
}
static terminal *create_terminal(lua_State *L,size_t cols,size_t rows,size_t history) {
  terminal *t=lua_newuserdatauv(L,sizeof *t,2); memset(t,0,sizeof *t);
  luaL_setmetatable(L,TERMINAL_MT);
  t->term=bterm_create(cols,rows,history,reply,t);
  if (!t->term) luaL_error(L,"cannot allocate terminal");
  bterm_set_event_sink(t->term,capture_event,t); return t;
}
static int l_new(lua_State *L) {
  lua_Integer cols = luaL_optinteger(L, 1, 80), rows = luaL_optinteger(L, 2, 24), history = luaL_optinteger(L, 3, 2000);
  luaL_argcheck(L, cols > 0 && cols <= 4096, 1, "columns must be in 1..4096");
  luaL_argcheck(L, rows > 0 && rows <= 4096, 2, "rows must be in 1..4096");
  luaL_argcheck(L, history >= 0 && history <= 1000000, 3, "history must be in 0..1000000");
  create_terminal(L,(size_t)cols,(size_t)rows,(size_t)history);
  return 1;
}
extern uv_loop_t *luv_loop(lua_State *L);
extern int luaopen_luv(lua_State *L);
static char process_loop_started,process_loop_shutdown;
struct terminal_watch {
  uv_async_t async; lua_State *L; terminal *owner; terminal_watch *next;
  bool closing,pending;
};
static _Thread_local terminal_watch *watches;
static char watch_owners;
static void watch_closed(uv_handle_t *handle) {
  terminal_watch *w=handle->data,**slot=&watches;
  while(*slot && *slot!=w)slot=&(*slot)->next;
  if(*slot)*slot=w->next;free(w);
}
static void watch_stop(terminal_watch *w) {
  if(!w || w->closing)return;
  w->closing=true;
  /* __gc stops an active watch before freeing its owner. The weak mapping
   * prevents a callback closure from rooting that owner forever. */
  if(w->owner && w->owner->watch==w) {
    bpty_set_notify(w->owner->process,NULL,NULL);w->owner->watch=NULL;
  }
  w->owner=NULL;
  lua_rawgetp(w->L,LUA_REGISTRYINDEX,&watch_owners);
  if(lua_istable(w->L,-1)){lua_pushnil(w->L);lua_rawsetp(w->L,-2,w);}
  lua_pop(w->L,1);uv_close((uv_handle_t *)&w->async,watch_closed);
}
static void watch_schedule(void *context) {
  terminal_watch *w=context;if(!w || w->closing)return;
  if(!w->pending){w->pending=true;uv_ref((uv_handle_t *)&w->async);}
  (void)uv_async_send(&w->async);
}
void boggart_terminal_changed(lua_State *L,int index) {
  terminal *t=luaL_checkudata(L,index,TERMINAL_MT);watch_schedule(t->watch);
}
static void watch_deliver(uv_async_t *async) {
  terminal_watch *w=async->data;if(w->closing)return;
  w->pending=false;uv_unref((uv_handle_t *)async);
  lua_State *L=w->L;int top=lua_gettop(L);
  if(!lua_checkstack(L,8)){watch_stop(w);return;}
  lua_rawgetp(L,LUA_REGISTRYINDEX,&watch_owners);lua_rawgetp(L,-1,w);lua_remove(L,-2);
  terminal *t=luaL_testudata(L,-1,TERMINAL_MT);
  if(!t || t->watch!=w || !t->term){watch_stop(w);lua_settop(L,top);return;}
  int owner=lua_gettop(L);lua_getiuservalue(L,owner,2);
  if(!lua_isfunction(L,-1)){watch_stop(w);lua_settop(L,top);return;}
  t->notifications++;lua_pushvalue(L,owner);
  if(lua_pcall(L,1,0,0)!=LUA_OK && t->watch==w) {
    const char *error=lua_tostring(L,-1);
    snprintf(t->watch_error,sizeof t->watch_error,"%s",error ? error : "terminal watch callback failed");
    watch_stop(w);lua_pushnil(L);lua_setiuservalue(L,owner,2);
  }
  lua_settop(L,top);
}
static int l_watch(lua_State *L) {
  terminal *t=luaL_checkudata(L,1,TERMINAL_MT);
  if(lua_isnoneornil(L,2)) {
    watch_stop(t->watch);lua_pushnil(L);lua_setiuservalue(L,1,2);lua_pushboolean(L,true);return 1;
  }
  luaL_checktype(L,2,LUA_TFUNCTION);(void)check(L);
  lua_rawgetp(L,LUA_REGISTRYINDEX,&process_loop_shutdown);bool shutdown=lua_toboolean(L,-1);lua_pop(L,1);
  if(shutdown)return luaL_error(L,"terminal process loop is shutting down");
  luaL_requiref(L,"uv",luaopen_luv,0);lua_pop(L,1);uv_loop_t *loop=luv_loop(L);
  lua_pushboolean(L,true);lua_rawsetp(L,LUA_REGISTRYINDEX,&process_loop_started);
  lua_rawgetp(L,LUA_REGISTRYINDEX,&watch_owners);
  if(!lua_istable(L,-1)) {
    lua_pop(L,1);lua_newtable(L);lua_newtable(L);lua_pushliteral(L,"v");lua_setfield(L,-2,"__mode");
    lua_setmetatable(L,-2);lua_pushvalue(L,-1);lua_rawsetp(L,LUA_REGISTRYINDEX,&watch_owners);
  }
  t=check(L);watch_stop(t->watch);
  terminal_watch *w=calloc(1,sizeof *w);if(!w)return luaL_error(L,"terminal watch allocation failed");
  int error=uv_async_init(loop,&w->async,watch_deliver);
  if(error){free(w);return luaL_error(L,"terminal watch: %s",uv_strerror(error));}
  lua_rawgeti(L,LUA_REGISTRYINDEX,LUA_RIDX_MAINTHREAD);w->L=lua_tothread(L,-1);lua_pop(L,1);
  w->owner=t;w->async.data=w;w->next=watches;watches=w;t->watch=w;
  uv_unref((uv_handle_t *)&w->async);lua_pushvalue(L,1);lua_rawsetp(L,-2,w);lua_pop(L,1);
  t=check(L);
  if(t->watch!=w)return luaL_error(L,"terminal watch replaced during setup");
  lua_pushvalue(L,2);lua_setiuservalue(L,1,2);t->watch_error[0]=0;
  bpty_set_notify(t->process,watch_schedule,w);watch_schedule(w);lua_pushboolean(L,true);return 1;
}
static int l_watch_state(lua_State *L) {
  terminal *t=luaL_checkudata(L,1,TERMINAL_MT);
  lua_createtable(L,0,3);boolean(L,"active",t->watch!=NULL);integer(L,"callbacks",(lua_Integer)t->notifications);
  if(t->watch_error[0]){lua_pushstring(L,t->watch_error);lua_setfield(L,-2,"error");}return 1;
}
void boggart_terminal_shutdown(lua_State *L) {
  lua_rawgetp(L,LUA_REGISTRYINDEX,&process_loop_started); bool started=lua_toboolean(L,-1); lua_pop(L,1);
  if (!started) return; /* Preserve lazy loop creation for parser-only users. */
  lua_pushboolean(L,true); lua_rawsetp(L,LUA_REGISTRYINDEX,&process_loop_shutdown);
  for(terminal_watch *w=watches;w;w=w->next)if(w->L==L)watch_stop(w);
  for(;;) {
    bool pending=false;for(terminal_watch *w=watches;w;w=w->next)if(w->L==L){pending=true;break;}
    if(!pending)break;uv_run(luv_loop(L),UV_RUN_NOWAIT);
  }
  bpty_shutdown(luv_loop(L));
}
static const char *spawn_string(lua_State *L,int index) {
  size_t length; luaL_checktype(L,index,LUA_TSTRING); const char *s=lua_tolstring(L,index,&length);
  if (memchr(s,0,length)) luaL_error(L,"terminal spawn strings must not contain NUL");
  return s;
}
static lua_Integer spawn_integer(lua_State *L,const char *field,lua_Integer fallback,lua_Integer low,lua_Integer high) {
  lua_getfield(L,1,field); lua_Integer n=luaL_optinteger(L,-1,fallback); lua_pop(L,1);
  if (n<low || n>high) luaL_error(L,"terminal %s out of range",field); return n;
}
static int l_open(lua_State *L) {
  luaL_checktype(L,1,LUA_TTABLE);
  lua_rawgetp(L,LUA_REGISTRYINDEX,&process_loop_shutdown); bool shutting_down=lua_toboolean(L,-1); lua_pop(L,1);
  if (shutting_down) return luaL_error(L,"terminal process loop is shutting down");
  luaL_requiref(L,"uv",luaopen_luv,0); lua_pop(L,1); uv_loop_t *loop=luv_loop(L);
  lua_pushboolean(L,true); lua_rawsetp(L,LUA_REGISTRYINDEX,&process_loop_started);
  size_t cols=(size_t)spawn_integer(L,"cols",80,1,4096),rows=(size_t)spawn_integer(L,"rows",24,1,4096);
  size_t history=(size_t)spawn_integer(L,"history",2000,0,1000000);
  /* Keep every command/cwd/argument string rooted on the stack throughout
   * validation and userdata allocation, including values from metamethods. */
  lua_getfield(L,1,"cmd");
#ifdef _WIN32
  if (lua_isnil(L,-1)) { lua_pop(L,1); const char *shell=getenv("COMSPEC"); lua_pushstring(L,shell && *shell ? shell : "cmd.exe"); }
#else
  if (lua_isnil(L,-1)) { lua_pop(L,1); const char *shell=getenv("SHELL"); lua_pushstring(L,shell && *shell ? shell : "/bin/sh"); }
#endif
  const char *command=spawn_string(L,-1); if (!*command) return luaL_error(L,"terminal command must not be empty");
  lua_getfield(L,1,"cwd"); const char *cwd=lua_isnil(L,-1) ? NULL : spawn_string(L,-1);
  lua_getfield(L,1,"args"); int args_index=lua_gettop(L); size_t count=0;
  if (!lua_isnil(L,args_index)) { luaL_checktype(L,args_index,LUA_TTABLE); count=lua_rawlen(L,args_index); }
  if (count>1024 || !lua_checkstack(L,(int)count+80)) return luaL_error(L,"terminal argv too large");
  char *argv[1026]; argv[0]=(char *)command;
  for (size_t i=0;i<count;i++) { lua_rawgeti(L,args_index,(lua_Integer)i+1); argv[i+1]=(char *)spawn_string(L,-1); }
  argv[count+1]=NULL;
  lua_getfield(L,1,"env");int env_index=lua_gettop(L);size_t env_count=0;
  if(!lua_isnil(L,env_index)){luaL_checktype(L,env_index,LUA_TTABLE);env_count=lua_rawlen(L,env_index);}
  if(env_count>64)return luaL_error(L,"too many terminal environment entries");
  if(env_count || !lua_isnil(L,env_index)) {
    size_t keys=0;lua_pushnil(L);
    while(lua_next(L,env_index)) {
      if(!lua_isinteger(L,-2) || lua_tointeger(L,-2)<1 || (lua_Unsigned)lua_tointeger(L,-2)>env_count)return luaL_error(L,"terminal environment must be a dense array");
      keys++;lua_pop(L,1);
    }
    if(keys!=env_count)return luaL_error(L,"terminal environment must be a dense array");
  }
  char *environment[65];size_t env_bytes=0;
  for(size_t i=0;i<env_count;i++) {
    lua_rawgeti(L,env_index,(lua_Integer)i+1);const char *value=spawn_string(L,-1);
    const char *equal=strchr(value,'=');
    if(!equal || equal==value || equal-value>128)return luaL_error(L,"invalid terminal environment key");
    for(const char *p=value;p<equal;p++)if(!((*p>='A' && *p<='Z') || (*p>='a' && *p<='z') || *p=='_' || (p>value && *p>='0' && *p<='9')))return luaL_error(L,"invalid terminal environment key");
    for(size_t j=0;j<i;j++)if(!strncmp(environment[j],value,(size_t)(equal-value)) && environment[j][equal-value]=='=')return luaL_error(L,"duplicate terminal environment key");
    env_bytes+=strlen(value);if(env_bytes>65536)return luaL_error(L,"terminal environment too large");
    environment[i]=(char *)value;
  }
  environment[env_count]=NULL;
  lua_getfield(L,1,"control");bool control=lua_toboolean(L,-1);lua_pop(L,1);
  terminal *t=create_terminal(L,cols,rows,history);int terminal_index=lua_gettop(L),error,child_fd=-1;
  if(control) {
    error=boggart_channel_pair(L,loop,&child_fd);
    lua_setiuservalue(L,terminal_index,1);t=luaL_checkudata(L,terminal_index,TERMINAL_MT);
    if(error){bterm_destroy(t->term);t->term=NULL;lua_pushnil(L);lua_pushstring(L,uv_strerror(error));return 2;}
  }
  t->process=bpty_open(loop,t->term,(bpty_options){command,cwd,argv,child_fd,environment},&error);
  bchannel_close_fd(child_fd);
  if(!t->process){lua_getiuservalue(L,terminal_index,1);boggart_channel_close(L,-1);lua_pop(L,1);}
  if (!t->process) { bterm_destroy(t->term); t->term=NULL; lua_pushnil(L); lua_pushstring(L,uv_strerror(error)); return 2; }
  return 1;
}
static int l_write(lua_State *L) {
  luaL_checktype(L,2,LUA_TSTRING); size_t length; const uint8_t *bytes=(const uint8_t *)lua_tolstring(L,2,&length);
  terminal *t=check(L); if (!t->process) return luaL_error(L,"terminal has no process");
  int error=bpty_write(t->process,bytes,length);
  if (error) { lua_pushnil(L); lua_pushstring(L,uv_strerror(error)); return 2; }
  lua_pushinteger(L,(lua_Integer)length); return 1;
}
static int l_process_state(lua_State *L) {
  terminal *t=check(L); if (!t->process) { lua_pushnil(L); return 1; }
  bpty_status s=bpty_state(t->process); /* No native borrow across Lua allocation. */
  lua_createtable(L,0,11); integer(L,"pid",s.pid); boolean(L,"exited",s.exited); boolean(L,"eof",s.eof);
  integer(L,"exit_status",s.exit_status); integer(L,"term_signal",s.term_signal); integer(L,"error_code",s.error);
  if (s.error) { lua_pushstring(L,uv_strerror(s.error)); lua_setfield(L,-2,"error"); }
  integer(L,"revision",(lua_Integer)s.revision); integer(L,"bytes_read",(lua_Integer)s.bytes_read);
  integer(L,"read_callbacks",(lua_Integer)s.read_callbacks); integer(L,"queued_bytes",(lua_Integer)s.queued_bytes); return 1;
}
static int l_working_directory(lua_State *L) {
  terminal *t=check(L);if(!t->process){lua_pushnil(L);return 1;}
  bpty_status p=bpty_state(t->process);if(p.exited){lua_pushnil(L);return 1;}
#if defined(__APPLE__)
  struct proc_vnodepathinfo info={0};
  int size=proc_pidinfo((int)p.pid,PROC_PIDVNODEPATHINFO,0,&info,sizeof info);
  const char *path=info.pvi_cdir.vip_path;
  if(size==(int)sizeof info && path[0] && memchr(path,0,sizeof info.pvi_cdir.vip_path)){lua_pushstring(L,path);return 1;}
#elif defined(__linux__)
  char link[64],path[PATH_MAX];snprintf(link,sizeof link,"/proc/%lld/cwd",(long long)p.pid);
  ssize_t n=readlink(link,path,sizeof path-1);
  if(n>0 && (size_t)n<sizeof path-1){lua_pushlstring(L,path,(size_t)n);return 1;}
#endif
  lua_pushnil(L);return 1;
}
static int l_foreground_group(lua_State *L) {
  terminal *t=check(L); int64_t group; int error=bpty_foreground_group(t->process,&group);
  if (error) { lua_pushnil(L); lua_pushstring(L,uv_strerror(error)); return 2; }
  lua_pushinteger(L,group); return 1;
}
/* The foreground job of the terminal: its process group leader's pid and the
 * first arguments of its command line, read from the kernel (macOS
 * KERN_PROCARGS2, Linux /proc/<pid>/cmdline). Fleet discovery (BMUX-337) uses
 * it to see a provider CLI started in a pane without a wrapper. Only this
 * terminal's own foreground is readable, never an arbitrary pid. nil when the
 * terminal has no live process or the platform cannot say. */
#define FOREGROUND_ARGS 4
#define FOREGROUND_ARG_BYTES 1024
static void push_args(lua_State *L,const char *at,const char *end) {
  lua_createtable(L,FOREGROUND_ARGS,0); int n=0;
  while (at<end && n<FOREGROUND_ARGS) {
    const char *stop=memchr(at,0,(size_t)(end-at)); size_t length=stop ? (size_t)(stop-at) : (size_t)(end-at);
    lua_pushlstring(L,at,length<FOREGROUND_ARG_BYTES ? length : FOREGROUND_ARG_BYTES); lua_rawseti(L,-2,++n);
    at+=length+1;
  }
}
static int l_foreground_process(lua_State *L) {
  terminal *t=check(L); int64_t group;
  if (!t->process || bpty_foreground_group(t->process,&group) || group<=0) { lua_pushnil(L); return 1; }
#if defined(__APPLE__)
  int mib[3]={CTL_KERN,KERN_PROCARGS2,(int)group}; size_t size=0;
  if (sysctl(mib,3,NULL,&size,NULL,0)<0 || size<sizeof(int) || size>(1u<<20)) { lua_pushnil(L); return 1; }
  char *buffer=malloc(size); if (!buffer) { lua_pushnil(L); return 1; }
  if (sysctl(mib,3,buffer,&size,NULL,0)<0 || size<sizeof(int)) { free(buffer); lua_pushnil(L); return 1; }
  int argc; memcpy(&argc,buffer,sizeof argc);
  /* argc, the exec path, NUL padding, then argv */
  const char *at=buffer+sizeof argc,*end=buffer+size;
  at=memchr(at,0,(size_t)(end-at)); if (!at) { free(buffer); lua_pushnil(L); return 1; }
  while (at<end && !*at) at++;
  /* argv ends after argc strings; the environment follows it */
  const char *last=at; for (int i=0;i<argc && last<end;i++) { const char *z=memchr(last,0,(size_t)(end-last)); last=z ? z+1 : end; }
  lua_createtable(L,0,2); lua_pushinteger(L,(lua_Integer)group); lua_setfield(L,-2,"pid");
  push_args(L,at,last); lua_setfield(L,-2,"argv"); free(buffer); return 1;
#elif defined(__linux__)
  char path[64],buffer[FOREGROUND_ARGS*FOREGROUND_ARG_BYTES]; snprintf(path,sizeof path,"/proc/%lld/cmdline",(long long)group);
  int fd=open(path,O_RDONLY|O_CLOEXEC); if (fd<0) { lua_pushnil(L); return 1; }
  ssize_t n=read(fd,buffer,sizeof buffer); close(fd);
  if (n<=0) { lua_pushnil(L); return 1; }
  lua_createtable(L,0,2); lua_pushinteger(L,(lua_Integer)group); lua_setfield(L,-2,"pid");
  push_args(L,buffer,buffer+n); lua_setfield(L,-2,"argv"); return 1;
#else
  lua_pushnil(L); return 1;
#endif
}
static int l_close(lua_State *L) {
  lua_getiuservalue(L,1,1);boggart_channel_close(L,-1);lua_pop(L,1);
  terminal *t = luaL_checkudata(L, 1, TERMINAL_MT);
  watch_stop(t->watch);lua_pushnil(L);lua_setiuservalue(L,1,2);
  bpty_destroy(t->process); t->process=NULL;
  bterm_destroy(t->term); t->term = NULL; t->reply_length = 0; free(t->events); t->events = NULL; t->dropped = 0; return 0;
}
static int l_channel(lua_State *L){check(L);lua_getiuservalue(L,1,1);return 1;}
static int l_feed(lua_State *L) {
  terminal *t = check(L); luaL_checktype(L, 2, LUA_TSTRING);
  size_t n; const char *bytes = lua_tolstring(L, 2, &n);
  if (!bterm_feed(t->term, (const uint8_t *)bytes, n)) return luaL_error(L, "terminal allocation or reply queue failure; drain replies and reset");
  watch_schedule(t->watch);
  return 0;
}
static int l_finish(lua_State *L) { terminal *t=check(L);if (!bterm_finish(t->term)) return luaL_error(L, "terminal failed; reset required");watch_schedule(t->watch);return 0; }
static int l_resize(lua_State *L) {
  lua_Integer columns=luaL_checkinteger(L,2),rows=luaL_checkinteger(L,3);
  luaL_argcheck(L,columns>0 && columns<=4096,2,"columns must be in 1..4096");
  luaL_argcheck(L,rows>0 && rows<=4096,3,"rows must be in 1..4096");
  terminal *t=check(L);
  if (t->process && !bpty_state(t->process).eof) {
    int error=bpty_resize(t->process,(unsigned)columns,(unsigned)rows);
    if (error) return luaL_error(L,"terminal/PTY resize failed: %s",uv_strerror(error));
    watch_schedule(t->watch);
    return 0;
  }
  if (!bterm_resize(t->term,(size_t)columns,(size_t)rows))
    return luaL_error(L,"terminal resize allocation failure; geometry preserved");
  watch_schedule(t->watch);
  return 0;
}
static int l_reset(lua_State *L) {
  terminal *t = check(L); t->reply_length = 0;
  if (t->events) t->events->count = t->events->used = 0; t->dropped = 0;
  if (!bterm_reset(t->term)) return luaL_error(L, "terminal reset failed");watch_schedule(t->watch);return 0;
}
static int l_state(lua_State *L) { state(L, bterm_state(check(L)->term)); return 1; }
static int l_geometry(lua_State *L) {
  const lpage_screen *s=bterm_screen(check(L)->term);
  size_t cols=lpage_columns(s),rows=lpage_rows(s),history=lpage_history_count(s);
  lua_pushinteger(L,(lua_Integer)cols); lua_pushinteger(L,(lua_Integer)rows); lua_pushinteger(L,(lua_Integer)history); return 3;
}
static int l_width(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,2,&length);
  bool grapheme=(bterm_state(check(L)->term).modes&BT_GRAPHEME)!=0;
  int width=btunicode_text_width(text,length,grapheme);
  lua_pushinteger(L,width);return 1;
}
static int l_take(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,2,&length);
  lua_Integer columns=luaL_checkinteger(L,3);
  if(columns<0)columns=0;else if(columns>INT_MAX)columns=INT_MAX;
  bool grapheme=(bterm_state(check(L)->term).modes&BT_GRAPHEME)!=0;
  int used;size_t bytes=btunicode_text_take(text,length,(int)columns,grapheme,&used);
  /* The source Lua string is rooted; the native borrow ended before allocation. */
  lua_pushlstring(L,text,bytes);lua_pushinteger(L,used);return 2;
}
static int l_process_revision(lua_State *L) {
  terminal *t=check(L); if (!t->process) { lua_pushnil(L); return 1; }
  lua_pushinteger(L,(lua_Integer)bpty_state(t->process).revision); return 1;
}
static int l_row(lua_State *L) {
  lua_Integer index=luaL_checkinteger(L,2);luaL_argcheck(L,index>0,2,"row out of range");
  snapshot_image *image=snapshot_copy(L,true,(size_t)index-1,lua_toboolean(L,3));
  row(L,image,0);lua_remove(L,-2);return 1;
}
/* Compact immutable plain text, not a Lua table per cell. Allocate first,
 * then borrow the parser only while copying; later GC cannot invalidate it. */
typedef struct { size_t count,used,start[256],length[256]; char bytes[]; } plain_image;
static int l_plain_tail(lua_State *L) {
  lua_Integer count=luaL_optinteger(L,2,256),budget=luaL_optinteger(L,3,65536);
  luaL_argcheck(L,count>=0 && count<=256,2,"line limit must be in 0..256");
  luaL_argcheck(L,budget>=0 && budget<=65536,3,"byte budget must be in 0..65536");
  plain_image *out=lua_newuserdatauv(L,sizeof *out+(size_t)budget,0);out->count=out->used=0;
  bterm *t=check(L)->term;const lpage_screen *s=bterm_screen(t);
  size_t history=lpage_history_count(s),total=history+lpage_rows(s);bool content=false;
  for(size_t at=total,scanned=0;at>0 && scanned<256 && out->count<(size_t)count && out->used<(size_t)budget;at--,scanned++) {
    const lpage_row *row=at-1<history ? lpage_history(s,at-1) : lpage_visible(s,at-1-history);
    char line[32768];size_t used=0,last=0,limit=(size_t)budget-out->used;
    if(limit>sizeof line)limit=sizeof line;
    for(size_t x=0;x<row->columns;x++) {
      const lpage_cell *cell=&row->cells[x];if(!cell->width)continue;
      lgrapheme_value g=lpage_grapheme(s,cell);char cluster[LG_LIMIT*4];size_t n=0;
      bool hidden=(bterm_style(t,cell->style)->attrs&LP_INVISIBLE)!=0;
      if(hidden){for(size_t i=0;i<cell->width;i++)cluster[n++]=' ';}
      else for(size_t i=0;i<g.length;i++) {
        uint32_t cp=g.codepoints[i];if(cp<32 || (cp>=127 && cp<=159))cp=0xfffd;
        n+=utf8(cp,cluster+n);
      }
      if(n>limit-used)break;
      memcpy(line+used,cluster,n);used+=n;
      if(!(n==1 && cluster[0]==' ') && !hidden)last=used;
    }
    if(!content && !last)continue;
    content=true;out->start[out->count]=out->used;out->length[out->count]=last;
    memcpy(out->bytes+out->used,line,last);out->used+=last;out->count++;
  }
  lua_createtable(L,(int)out->count,0);
  for(size_t i=0;i<out->count;i++) {
    size_t index=out->count-i-1;lua_pushlstring(L,out->bytes+out->start[index],out->length[index]);lua_rawseti(L,-2,(lua_Integer)i+1);
  }
  lua_remove(L,-2);return 1;
}
/* One row as plain text, the way plain_tail renders it: hidden cells as
 * spaces, controls as U+FFFD, trailing blanks trimmed. Returns the length. */
static size_t plain_row(bterm *t,const lpage_screen *s,const lpage_row *row,char *line,size_t limit) {
  size_t used=0,last=0;
  for(size_t x=0;x<row->columns;x++) {
    const lpage_cell *cell=&row->cells[x];if(!cell->width)continue;
    lgrapheme_value g=lpage_grapheme(s,cell);char cluster[LG_LIMIT*4];size_t n=0;
    bool hidden=(bterm_style(t,cell->style)->attrs&LP_INVISIBLE)!=0;
    if(hidden){for(size_t i=0;i<cell->width;i++)cluster[n++]=' ';}
    else for(size_t i=0;i<g.length;i++) {
      uint32_t cp=g.codepoints[i];if(cp<32 || (cp>=127 && cp<=159))cp=0xfffd;
      n+=utf8(cp,cluster+n);
    }
    if(n>limit-used)break;
    memcpy(line+used,cluster,n);used+=n;
    if(!(n==1 && cluster[0]==' ') && !hidden)last=used;
  }
  return last;
}
static bool ascii_ifind(const char *hay,size_t n,const char *needle,size_t m) {
  if(!m || m>n)return m==0;
  for(size_t i=0;i+m<=n;i++) {
    size_t j=0;
    while(j<m) {
      unsigned char a=(unsigned char)hay[i+j],b=(unsigned char)needle[j];
      if(a>='A' && a<='Z')a=(unsigned char)(a+32);
      if(b>='A' && b<='Z')b=(unsigned char)(b+32);
      if(a!=b)break;j++;
    }
    if(j==m)return true;
  }
  return false;
}
/* find(needle, from, direction, limit) -> {total, history, matches={{line, text}}}
 * over the WHOLE retained history and the screen, not an attachment's tail
 * (BMUX-27). Lines count from the oldest history row (1) to the last screen
 * row (total). The scan starts next to `from` (exclusive; default: past the
 * newest row going up, before the oldest going down) and does not wrap.
 * Plain, ASCII case-insensitive text; a match never spans rows. */
static int l_find(lua_State *L) {
  size_t m;const char *needle=luaL_checklstring(L,2,&m);
  luaL_argcheck(L,m>0 && m<=256,2,"needle must be 1..256 bytes");
  lua_Integer direction=luaL_optinteger(L,4,-1),limit=luaL_optinteger(L,5,16);
  luaL_argcheck(L,direction==-1 || direction==1,4,"direction must be -1 or 1");
  luaL_argcheck(L,limit>=1 && limit<=64,5,"limit must be in 1..64");
  bterm *t=check(L)->term;const lpage_screen *s=bterm_screen(t);
  size_t history=lpage_history_count(s),total=history+lpage_rows(s);
  lua_Integer from=luaL_optinteger(L,3,direction<0 ? (lua_Integer)total+1 : 0);
  luaL_argcheck(L,from>=0 && from<=(lua_Integer)total+1,3,"from out of range");
  /* copy each match's text before any Lua allocation: the core is borrowed */
  typedef struct { size_t line,length; char text[1024]; } hit;
  hit *hits=lua_newuserdatauv(L,sizeof(hit)*(size_t)limit,0);size_t found=0;
  s=bterm_screen(t);history=lpage_history_count(s);total=history+lpage_rows(s);
  if(from>(lua_Integer)total+1)from=(lua_Integer)total+1;
  for(lua_Integer at=from+direction;at>=1 && at<=(lua_Integer)total && found<(size_t)limit;at+=direction) {
    size_t i=(size_t)at-1;
    const lpage_row *row=i<history ? lpage_history(s,i) : lpage_visible(s,i-history);
    char line[32768];size_t n=plain_row(t,s,row,line,sizeof line);
    if(!ascii_ifind(line,n,needle,m))continue;
    hit *h=&hits[found++];h->line=(size_t)at;h->length=n<sizeof h->text ? n : sizeof h->text;
    memcpy(h->text,line,h->length);
    /* never cut a UTF-8 sequence in half */
    while(h->length>0 && h->length<n && ((unsigned char)h->text[h->length]&0xC0)==0x80)h->length--;
  }
  lua_createtable(L,0,3);integer(L,"total",(lua_Integer)total);integer(L,"history",(lua_Integer)history);
  lua_createtable(L,(int)found,0);
  for(size_t k=0;k<found;k++) {
    lua_createtable(L,0,2);integer(L,"line",(lua_Integer)hits[k].line);
    lua_pushlstring(L,hits[k].text,hits[k].length);lua_setfield(L,-2,"text");lua_rawseti(L,-2,(lua_Integer)k+1);
  }
  lua_setfield(L,-2,"matches");lua_remove(L,-2);return 1;
}
/* prompts(from, direction, limit) -> {total, history, lines={...}}: the rows
 * an OSC 133 prompt mark starts (BMUX-27), numbered like find (1 = the oldest
 * history row), scanning next to `from` (exclusive) without wrapping. */
static int l_prompts(lua_State *L) {
  lua_Integer direction=luaL_optinteger(L,3,-1),limit=luaL_optinteger(L,4,1);
  luaL_argcheck(L,direction==-1 || direction==1,3,"direction must be -1 or 1");
  luaL_argcheck(L,limit>=1 && limit<=256,4,"limit must be in 1..256");
  check(L);
  lua_Integer *lines=lua_newuserdatauv(L,sizeof(lua_Integer)*(size_t)limit,0);size_t found=0;
  /* the allocation may run finalizers: borrow the core only after it */
  const lpage_screen *s=bterm_screen(check(L)->term);
  size_t history=lpage_history_count(s),total=history+lpage_rows(s);
  lua_Integer from=luaL_optinteger(L,2,direction<0 ? (lua_Integer)total+1 : 0);
  luaL_argcheck(L,from>=0,2,"from out of range");
  if(from>(lua_Integer)total+1)from=(lua_Integer)total+1;
  for(lua_Integer at=from+direction;at>=1 && at<=(lua_Integer)total && found<(size_t)limit;at+=direction) {
    size_t i=(size_t)at-1;
    const lpage_row *row=i<history ? lpage_history(s,i) : lpage_visible(s,i-history);
    if(row && row->mark==LP_MARK_PROMPT)lines[found++]=at;
  }
  lua_createtable(L,0,3);integer(L,"total",(lua_Integer)total);integer(L,"history",(lua_Integer)history);
  lua_createtable(L,(int)found,0);
  for(size_t k=0;k<found;k++){lua_pushinteger(L,lines[k]);lua_rawseti(L,-2,(lua_Integer)k+1);}
  lua_setfield(L,-2,"lines");lua_remove(L,-2);return 1;
}
static int l_clear_history(lua_State *L) {
  terminal *t=check(L);bterm_clear_history(t->term);watch_schedule(t->watch);return 0;
}
/* Non-consuming generations for independent attached readers. Copy every
 * borrowed row before constructing Lua tables (which may run finalizers). */
static int l_row_versions(lua_State *L) {
  lua_Integer requested=luaL_optinteger(L,2,32);
  luaL_argcheck(L,requested>=0 && requested<=256,2,"history tail must be in 0..256");
  const lpage_screen *s=bterm_screen(check(L)->term);
  size_t cols=lpage_columns(s),rows=lpage_rows(s),history=lpage_history_count(s);
  size_t tail=history<(size_t)requested ? history : (size_t)requested;
  uint64_t versions[4096+256];
  for(size_t y=0;y<rows;y++)versions[y]=lpage_visible(s,y)->revision;
  for(size_t y=0;y<tail;y++)versions[rows+y]=lpage_history(s,history-tail+y)->revision;
  lua_createtable(L,0,5);integer(L,"cols",(lua_Integer)cols);integer(L,"rows",(lua_Integer)rows);
  integer(L,"history",(lua_Integer)history);
  lua_createtable(L,(int)rows,0);
  for(size_t y=0;y<rows;y++){lua_pushinteger(L,(lua_Integer)versions[y]);lua_rawseti(L,-2,(lua_Integer)y+1);}
  lua_setfield(L,-2,"screen");lua_createtable(L,(int)tail,0);
  for(size_t y=0;y<tail;y++){lua_pushinteger(L,(lua_Integer)versions[rows+y]);lua_rawseti(L,-2,(lua_Integer)y+1);}
  lua_setfield(L,-2,"scrollback");return 1;
}
static int l_snapshot(lua_State *L) {
  snapshot_image *image=snapshot_copy(L,false,0,lua_toboolean(L,2));
  lua_createtable(L,0,6);integer(L,"cols",(lua_Integer)image->columns);integer(L,"rows",(lua_Integer)image->rows);
  state(L,image->state);lua_setfield(L,-2,"state");pending(L,&image->parser);lua_setfield(L,-2,"pending");
  lua_createtable(L,(int)image->rows,0);
  for(size_t y=0;y<image->rows;y++){row(L,image,y);lua_rawseti(L,-2,y+1);}lua_setfield(L,-2,"screen");
  lua_createtable(L,(int)image->history,0);
  for(size_t y=0;y<image->history;y++){row(L,image,image->rows+y);lua_rawseti(L,-2,y+1);}lua_setfield(L,-2,"scrollback");
  lua_remove(L,-2);return 1;
}
static int l_damage(lua_State *L) {
  const lpage_screen *s=bterm_screen(check(L)->term);lua_Integer rows[4096],count=0;
  for(size_t y=0;y<lpage_rows(s);y++)if(lpage_dirty(s,y))rows[count++]=(lua_Integer)y+1;
  lua_createtable(L,(int)count,0);
  for(lua_Integer i=0;i<count;i++){lua_pushinteger(L,rows[i]);lua_rawseti(L,-2,i+1);}return 1;
}
static int l_ack(lua_State *L) { bterm_ack_damage(check(L)->term); return 0; }
static int l_replies(lua_State *L) {
  terminal *t = check(L); lua_pushlstring(L, (const char *)t->replies, t->reply_length);
  t->reply_length = 0; return 1;
}
static int l_usage(lua_State *L) {
  terminal *t = check(L); lpage_stats s = lpage_usage(bterm_screen(t->term));
  lua_createtable(L, 0, 7); integer(L, "pages", s.pages); integer(L, "row_capacity", s.row_capacity);
  integer(L, "history_rows", s.history_rows); integer(L, "styles", s.styles); integer(L, "screen_bytes", s.bytes);
  integer(L, "links", s.links); integer(L, "link_bytes", s.link_bytes);
  integer(L, "graphemes", s.graphemes); integer(L, "grapheme_bytes", s.grapheme_bytes);
  integer(L, "reply_bytes", t->reply_length); integer(L, "reply_capacity", REPLY_CAPACITY);
  integer(L, "event_count", t->events ? t->events->count : 0); integer(L, "event_bytes", t->events ? t->events->used : 0);
  integer(L, "event_capacity", EVENT_CAPACITY); integer(L, "event_byte_capacity", EVENT_BYTES);
  integer(L, "events_dropped", t->dropped); return 1;
}
static void string(lua_State *L, const char *key, bosc_slice s) {
  lua_pushlstring(L, (const char *)s.data, s.length); lua_setfield(L,-2,key);
}
/* t:checksum_policy([allow [, flags]]): DECRQCRA lets the program read the
 * screen back, so it answers only when the host says so. flags is the default
 * XTCHECKSUM variant, 0..31. Returns whether it is allowed. */
static int l_checksum_policy(lua_State *L) {
  terminal *t=check(L);
  if (lua_gettop(L)>1) {
    luaL_checktype(L,2,LUA_TBOOLEAN); lua_Integer flags=luaL_optinteger(L,3,0);
    luaL_argcheck(L,flags>=0 && flags<=31,3,"checksum flags must be in 0..31");
    t->checksums=lua_toboolean(L,2); bterm_checksum_policy(t->term,t->checksums,(unsigned)flags);
  }
  lua_pushboolean(L,t->checksums); return 1;
}
static int l_clipboard_policy(lua_State *L) {
  terminal *t = check(L);
  if (lua_gettop(L) == 1) {
    lua_createtable(L,0,3); boolean(L,"read",t->clipboard_read); boolean(L,"write",t->clipboard_write);
    integer(L,"generation",t->clipboard_generation); return 1;
  }
  luaL_checktype(L,2,LUA_TBOOLEAN); luaL_checktype(L,3,LUA_TBOOLEAN);
  if (t->clipboard_generation == LUA_MAXINTEGER) return luaL_error(L,"clipboard policy generation exhausted");
  t->clipboard_generation++;
  t->clipboard_read = lua_toboolean(L,2); t->clipboard_write = lua_toboolean(L,3);
  /* Revoke queued requests now, so granting later cannot resurrect them. */
  if (t->events) for (size_t i=0; i<t->events->count; i++) {
    bosc_command *c = &t->events->events[i].command;
    if (c->type == BOSC_CLIPBOARD && !(c->value.clipboard.query ? t->clipboard_read : t->clipboard_write)) c->type = BOSC_NONE;
  }
  bterm_clipboard_policy(t->term,t->clipboard_read,t->clipboard_write); return 0;
}
static int l_clipboard_reply(lua_State *L) {
  terminal *t = check(L); size_t n, selection_length;
  const char *selection = luaL_checklstring(L,2,&selection_length);
  luaL_argcheck(L,selection_length == 1,2,"single clipboard selection required");
  luaL_checktype(L,3,LUA_TBOOLEAN); luaL_checktype(L,4,LUA_TSTRING);
  const char *text = lua_tolstring(L,4,&n);
  lua_pushboolean(L,bterm_clipboard_reply(t->term,selection[0],lua_toboolean(L,3),(const uint8_t *)text,n)); return 1;
}
static bosc_slice rebase_slice(const event_queue *source,event_queue *copy,bosc_slice s) {
  return (bosc_slice){copy->bytes+(s.data-source->bytes),s.length};
}
static int l_events(lua_State *L) {
  terminal *t=check(L); size_t output=0;
  if ((!t->events || !t->events->count) && !t->dropped) { lua_newtable(L); lua_pushinteger(L,0); return 2; }
  /* Root an immutable copy before building any tables/strings. Finalizers can
   * close/feed the terminal or run uv, so no queue/terminal pointer may be
   * borrowed across a subsequent Lua allocation. */
  event_queue *q=lua_newuserdatauv(L,sizeof *q,0); t=check(L);
  const event_queue *source=t->events;
  if (source) memcpy(q,source,sizeof *q); else memset(q,0,sizeof *q);
  bool clipboard_read=t->clipboard_read,clipboard_write=t->clipboard_write;
  lua_Integer generation=t->clipboard_generation; size_t dropped_count=t->dropped;
  for (size_t i=0;i<q->count;i++) {
    bosc_command *c=&q->events[i].command;
    switch (c->type) {
      case BOSC_TITLE: case BOSC_CWD: c->value.text=rebase_slice(source,q,c->value.text); break;
      case BOSC_HYPERLINK: c->value.link.id=rebase_slice(source,q,c->value.link.id); c->value.link.uri=rebase_slice(source,q,c->value.link.uri); break;
      case BOSC_NOTIFY: c->value.notify.id=rebase_slice(source,q,c->value.notify.id); c->value.notify.title=rebase_slice(source,q,c->value.notify.title); c->value.notify.body=rebase_slice(source,q,c->value.notify.body); break;
      case BOSC_SHELL: c->value.shell.options=rebase_slice(source,q,c->value.shell.options); break;
      case BOSC_CLIPBOARD: c->value.clipboard.text=rebase_slice(source,q,c->value.clipboard.text); break;
      default: break;
    }
  }
  if (t->events) t->events->count=t->events->used=0; t->dropped=0;
  static const char *names[] = {"none","title","cwd","hyperlink","notification","shell","clipboard","bell"};
  lua_createtable(L,q ? (int)q->count : 0,0);
  if (q) for (size_t i=0;i<q->count;i++) {
    bterm_event *e=&q->events[i]; bosc_command *c=&e->command;
    if (c->type == BOSC_NONE || (c->type == BOSC_CLIPBOARD && !(c->value.clipboard.query ? clipboard_read : clipboard_write))) continue;
    lua_createtable(L,0,10); lua_pushstring(L,names[c->type]); lua_setfield(L,-2,"type");
    integer(L,"code",c->code); integer(L,"row",e->y+1); integer(L,"col",e->x+1); boolean(L,"alternate",e->alternate);
    switch (c->type) {
      case BOSC_TITLE: case BOSC_CWD: string(L,"text",c->value.text); break;
      case BOSC_HYPERLINK: string(L,"id",c->value.link.id); string(L,"uri",c->value.link.uri); break;
      case BOSC_NOTIFY:
        string(L,"id",c->value.notify.id); string(L,"title",c->value.notify.title); string(L,"body",c->value.notify.body);
        integer(L,"urgency",c->value.notify.urgency);
        lua_pushstring(L,c->value.notify.payload == BOSC_NOTIFY_CLOSE ? "close" : c->value.notify.payload == BOSC_NOTIFY_QUERY ? "query" : "notify"); lua_setfield(L,-2,"action"); break;
      case BOSC_SHELL:
        string(L,"mark",(bosc_slice){(const uint8_t *)&c->value.shell.mark,1}); string(L,"options",c->value.shell.options);
        if (c->value.shell.has_status) integer(L,"status",c->value.shell.status); break;
      case BOSC_CLIPBOARD:
        string(L,"selection",(bosc_slice){(const uint8_t *)&c->value.clipboard.selection,1});
        integer(L,"clipboard_generation",generation);
        boolean(L,"query",c->value.clipboard.query); boolean(L,"bel",c->value.clipboard.bel); string(L,"text",c->value.clipboard.text); break;
      default: break;
    }
    lua_rawseti(L,-2,++output);
  }
  lua_pushinteger(L,(lua_Integer)dropped_count); return 2;
}
/* images() -> {placement...}, generation. Metadata only: the bytes come from
 * image_data(serial), so a renderer that cached a texture copies nothing. The
 * placements are copied into a rooted userdata before any table is built,
 * since a finalizer run by allocation may feed or close the terminal. */
static int l_images(lua_State *L) {
  terminal *t=check(L); size_t n=bterm_images(t->term,NULL,0);
  bterm_image *copy=lua_newuserdatauv(L,(n ? n : 1)*sizeof *copy,0);
  t=check(L); size_t now=bterm_images(t->term,copy,n); if (now<n) n=now;
  uint64_t generation=bterm_images_generation(t->term);
  static const char *formats[]={"","rgba","png","jpeg","gif"};
  lua_createtable(L,(int)n,0);
  for (size_t i=0;i<n;i++) {
    const bterm_image *g=&copy[i];
    lua_createtable(L,0,16);
    integer(L,"serial",(lua_Integer)g->serial); integer(L,"id",g->id); integer(L,"placement",g->placement);
    lua_pushstring(L,formats[g->format]); lua_setfield(L,-2,"format");
    integer(L,"width",g->width); integer(L,"height",g->height); integer(L,"size",(lua_Integer)g->size);
    integer(L,"row",(lua_Integer)g->row+1); integer(L,"col",(lua_Integer)g->column+1);
    integer(L,"columns",(lua_Integer)g->columns); integer(L,"rows",(lua_Integer)g->rows);
    integer(L,"display_width",g->display_width); integer(L,"display_height",g->display_height);
    integer(L,"cell_width",g->cell_width); integer(L,"cell_height",g->cell_height); integer(L,"z",g->z);
    integer(L,"frame",g->frame); integer(L,"frames",g->frames); integer(L,"version",(lua_Integer)g->version);
    lua_rawseti(L,-2,(lua_Integer)i+1);
  }
  lua_remove(L,-2); lua_pushinteger(L,(lua_Integer)generation); return 2;
}
/* image_data(serial) -> bytes | nil: what the image shows now (an
 * animation's current frame), placed or only virtually placed. The buffer is
 * allocated first and the image looked up again after, so a finalizer that
 * dropped it yields nil. */
static int l_image_data(lua_State *L) {
  lua_Integer serial=luaL_checkinteger(L,2); bterm_image g;
  if (!bterm_image_lookup(check(L)->term,(uint64_t)serial,&g)) { lua_pushnil(L); return 1; }
  size_t size=g.size; luaL_Buffer b; char *dst=luaL_buffinitsize(L,&b,size);
  if (!bterm_image_lookup(check(L)->term,(uint64_t)serial,&g) || g.size!=size) { lua_pushnil(L); return 1; }
  memcpy(dst,g.data,size); luaL_pushresultsize(&b,size); return 1;
}
/* image(serial) -> {serial,id,format,width,height,frame,frames,version,size} | nil:
 * a stored image's metadata, for one shown only through placeholders. */
static int l_image(lua_State *L) {
  lua_Integer serial=luaL_checkinteger(L,2); bterm_image g;
  if (!bterm_image_lookup(check(L)->term,(uint64_t)serial,&g)) { lua_pushnil(L); return 1; }
  static const char *formats[]={"","rgba","png","jpeg","gif"};
  lua_createtable(L,0,9);
  integer(L,"serial",(lua_Integer)g.serial); integer(L,"id",g.id);
  lua_pushstring(L,formats[g.format]); lua_setfield(L,-2,"format");
  integer(L,"width",g.width); integer(L,"height",g.height); integer(L,"size",(lua_Integer)g.size);
  integer(L,"frame",g.frame); integer(L,"frames",g.frames); integer(L,"version",(lua_Integer)g.version);
  return 1;
}
/* placeholders(first, last) -> {run...}: kitty Unicode placeholder runs on
 * rows first..last, numbered as images() rows are (1 is the screen's top,
 * 0 and below are history). */
static int l_placeholders(lua_State *L) {
  lua_Integer first=luaL_checkinteger(L,2),last=luaL_checkinteger(L,3);
  terminal *t=check(L); size_t n=last<first ? 0 : bterm_image_placeholders(t->term,first-1,last-1,NULL,0);
  bterm_placeholder *copy=lua_newuserdatauv(L,(n ? n : 1)*sizeof *copy,0);
  t=check(L); if (n) { size_t now=bterm_image_placeholders(t->term,first-1,last-1,copy,n); if (now<n) n=now; }
  lua_createtable(L,(int)n,0);
  for (size_t i=0;i<n;i++) {
    const bterm_placeholder *r=&copy[i];
    lua_createtable(L,0,10);
    integer(L,"serial",(lua_Integer)r->serial); integer(L,"id",r->id); integer(L,"placement",r->placement);
    integer(L,"row",(lua_Integer)r->row+1); integer(L,"col",(lua_Integer)r->column+1); integer(L,"columns",(lua_Integer)r->columns);
    integer(L,"source_row",r->source_row+1); integer(L,"source_col",r->source_column+1);
    integer(L,"grid_columns",r->grid_columns); integer(L,"grid_rows",r->grid_rows);
    lua_rawseti(L,-2,(lua_Integer)i+1);
  }
  lua_remove(L,-2); return 1;
}
/* animate(now_ms) -> due_ms | nil: advance kitty animations to now on any
 * monotonic millisecond clock; due_ms is when the next frame is. */
static int l_animate(lua_State *L) {
  lua_Integer now=luaL_checkinteger(L,2); luaL_argcheck(L,now>=0,2,"time must not be negative");
  uint64_t due=bterm_images_animate(check(L)->term,(uint64_t)now);
  if (due) lua_pushinteger(L,(lua_Integer)due); else lua_pushnil(L);
  return 1;
}
/* cell_size(width, height): the host's cell in pixels, for image footprints
 * and XTWINOPS pixel reports. */
static int l_cell_size(lua_State *L) {
  lua_Integer w=luaL_checkinteger(L,2),h=luaL_checkinteger(L,3);
  luaL_argcheck(L,w>=0 && w<=4096,2,"cell width must be in 0..4096");
  luaL_argcheck(L,h>=0 && h<=4096,3,"cell height must be in 0..4096");
  bterm_set_cell_size(check(L)->term,(uint32_t)w,(uint32_t)h); return 0;
}
/* theme{foreground=,background=,cursor=,palette={[0..15]=}}: the 0xRRGGBB
 * colours the host draws with, so a program that asks (OSC 4, 10, 11, 12) is
 * told the truth. The palette may be left out. */
static uint32_t theme_color(lua_State *L,const char *name) {
  int is_number;lua_Integer v=lua_tointegerx(L,-1,&is_number);lua_pop(L,1);
  if (!is_number || v<0 || v>0xffffff) luaL_error(L,"theme %s must be a colour in 0..0xffffff",name);
  return (uint32_t)v;
}
static int l_theme(lua_State *L) {
  check(L);luaL_checktype(L,2,LUA_TTABLE);bterm_theme theme={0};
  lua_getfield(L,2,"foreground");theme.foreground=theme_color(L,"foreground");
  lua_getfield(L,2,"background");theme.background=theme_color(L,"background");
  lua_getfield(L,2,"cursor");theme.cursor=theme_color(L,"cursor");
  if (lua_getfield(L,2,"palette")==LUA_TTABLE) {
    theme.palette_set=true;
    for (int i=0;i<16;i++) { lua_geti(L,-1,i);theme.palette[i]=theme_color(L,"palette entry"); }
  }
  bterm_set_theme(check(L)->term,&theme);return 0;
}
static int l_source(lua_State *L) {
  lua_createtable(L, 0, 1);
  lua_createtable(L, (int)(sizeof terminal_source_files / sizeof terminal_source_files[0]), 0);
  for (size_t i = 0; i < sizeof terminal_source_files / sizeof terminal_source_files[0]; i++) {
    lua_createtable(L, 0, 2);
    lua_pushstring(L, terminal_source_files[i].path); lua_setfield(L, -2, "path");
    lua_pushstring(L, terminal_source_files[i].sha256); lua_setfield(L, -2, "sha256");
    lua_rawseti(L, -2, i + 1);
  }
  lua_setfield(L, -2, "files"); return 1;
}
int luaopen_boggart_terminal(lua_State *L) {
  const luaL_Reg methods[] = { {"feed", l_feed}, {"finish", l_finish}, {"reset", l_reset}, {"resize", l_resize}, {"state", l_state},
    {"row", l_row}, {"plain_tail",l_plain_tail}, {"find",l_find}, {"prompts",l_prompts}, {"clear_history",l_clear_history}, {"row_versions",l_row_versions}, {"snapshot", l_snapshot}, {"damage", l_damage}, {"ack_damage", l_ack},
    {"replies", l_replies}, {"events", l_events}, {"clipboard_policy", l_clipboard_policy}, {"checksum_policy", l_checksum_policy},
    {"write",l_write}, {"process_state",l_process_state}, {"working_directory",l_working_directory}, {"foreground_group",l_foreground_group}, {"foreground_process",l_foreground_process}, {"channel",l_channel},
    {"geometry",l_geometry}, {"process_revision",l_process_revision},
    {"watch",l_watch},{"watch_state",l_watch_state},
    {"width",l_width}, {"take",l_take},
    {"images",l_images}, {"image_data",l_image_data}, {"image",l_image}, {"placeholders",l_placeholders}, {"animate",l_animate}, {"cell_size",l_cell_size}, {"theme",l_theme},
    {"clipboard_reply", l_clipboard_reply}, {"usage", l_usage}, {"close", l_close}, {"__gc", l_close}, {"__close", l_close}, {NULL, NULL} };
  luaL_newmetatable(L, TERMINAL_MT); luaL_setfuncs(L, methods, 0); boggart_terminal_input_methods(L); lua_pushvalue(L, -1); lua_setfield(L, -2, "__index"); lua_pop(L, 1);
  lua_newtable(L); lua_pushcfunction(L, l_new); lua_setfield(L, -2, "new");
  lua_pushcfunction(L,l_open); lua_setfield(L,-2,"open");
  lua_pushcfunction(L, l_source); lua_setfield(L, -2, "source");
  integer(L, "COLOR_INDEXED", LP_COLOR_INDEXED); integer(L, "COLOR_RGB", LP_COLOR_RGB);
  integer(L,"BOLD",LP_BOLD); integer(L,"ITALIC",LP_ITALIC); integer(L,"FAINT",LP_FAINT); integer(L,"INVERSE",LP_INVERSE);
  integer(L,"INVISIBLE",LP_INVISIBLE); integer(L,"STRIKE",LP_STRIKE); integer(L,"OVERLINE",LP_OVERLINE);
  integer(L,"UNDERLINE_MASK",LP_UNDERLINE_MASK); integer(L,"UNDERLINE_SHIFT",LP_UNDERLINE_SHIFT);
  integer(L, "GRAPHEME", BT_GRAPHEME); integer(L, "AUTOWRAP", BT_AUTOWRAP); integer(L, "ORIGIN", BT_ORIGIN); integer(L, "CURSOR_VISIBLE", BT_CURSOR_VISIBLE);
  integer(L, "BRACKETED_PASTE", BT_BRACKETED_PASTE); integer(L, "FOCUS", BT_FOCUS);
  integer(L, "SYNC", BT_SYNC); integer(L, "LR_MARGINS", BT_LR_MARGINS);
  integer(L, "REVERSE_WRAP", BT_REVERSE_WRAP); integer(L, "REVERSE_WRAP_EXTENDED", BT_REVERSE_WRAP_EXTENDED);
  integer(L, "SHIFT", BI_SHIFT); integer(L, "ALT", BI_ALT); integer(L, "CTRL", BI_CTRL);
  integer(L, "SUPER", BI_SUPER); integer(L, "HYPER", BI_HYPER); integer(L, "META", BI_META);
  integer(L, "CAPS_LOCK", BI_CAPS_LOCK); integer(L, "NUM_LOCK", BI_NUM_LOCK);
  integer(L, "KITTY_DISAMBIGUATE", BK_DISAMBIGUATE); integer(L, "KITTY_EVENTS", BK_EVENTS);
  integer(L, "KITTY_ALTERNATES", BK_ALTERNATES); integer(L, "KITTY_ALL", BK_ALL); integer(L, "KITTY_ASSOCIATED", BK_ASSOCIATED);
  return 1;
}
