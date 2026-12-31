/* fetch() for Lua, polled so that nothing blocks a frame:
 *   webfetch.start(method, url, token|nil, body|nil) -> id
 *   webfetch.poll(id) -> status, chunk|nil, done, problem|nil
 *   webfetch.close(id)      abort it if it is still running
 * transport_web.lua builds Studio's control transport on it. */
#include <emscripten.h>
#include <stdlib.h>
#include "lauxlib.h"
#include "lua.h"

EM_JS(int, wf_start, (const char *method, const char *url, const char *token, const char *body, int n), {
  const all = globalThis.webfetch || (globalThis.webfetch = { next: 0, open: new Map() });
  const id = ++all.next, s = { status: 0, chunks: [], done: false, problem: null, abort: new AbortController() };
  all.open.set(id, s);
  const o = { method: UTF8ToString(method), headers: {}, signal: s.abort.signal, cache: 'no-store', redirect: 'error' };
  if (token) o.headers['Authorization'] = 'Bearer ' + UTF8ToString(token);
  if (body) { o.body = HEAPU8.slice(body, body + n); o.headers['Content-Type'] = 'application/json'; }
  (async () => {
    try {
      const r = await fetch(UTF8ToString(url), o); s.status = r.status;
      const reader = r.body.getReader();
      for (;;) { const { done, value } = await reader.read(); if (done) break; s.chunks.push(value); }
    } catch (e) { s.problem = String(e); }
    s.done = true;
  })();
  return id;
});
EM_JS(int, wf_status, (int id), { const s = globalThis.webfetch.open.get(id); return s ? s.status : 0; });
EM_JS(int, wf_size, (int id), { const s = globalThis.webfetch.open.get(id); return s && s.chunks.length ? s.chunks[0].length : 0; });
EM_JS(void, wf_take, (int id, char *to), { HEAPU8.set(globalThis.webfetch.open.get(id).chunks.shift(), to); });
EM_JS(int, wf_done, (int id), { const s = globalThis.webfetch.open.get(id); return !s || (s.done && !s.chunks.length) ? 1 : 0; });
EM_JS(char *, wf_problem, (int id), { const s = globalThis.webfetch.open.get(id); return s && s.problem ? stringToNewUTF8(s.problem) : 0; });
EM_JS(void, wf_close, (int id), {
  const s = globalThis.webfetch.open.get(id);
  if (s) { if (!s.done) s.abort.abort(); globalThis.webfetch.open.delete(id); }
});

static int l_start(lua_State *L) {
  size_t n = 0;
  const char *body = luaL_optlstring(L, 4, NULL, &n);
  lua_pushinteger(L, wf_start(luaL_checkstring(L, 1), luaL_checkstring(L, 2), luaL_optstring(L, 3, NULL), body, (int)n));
  return 1;
}
static int l_poll(lua_State *L) {
  int id = (int)luaL_checkinteger(L, 1), n = wf_size(id);
  lua_pushinteger(L, wf_status(id));
  if (n > 0) {
    luaL_Buffer b;
    wf_take(id, luaL_buffinitsize(L, &b, (size_t)n));
    luaL_pushresultsize(&b, (size_t)n);
  } else lua_pushnil(L);
  lua_pushboolean(L, wf_done(id));
  char *problem = wf_problem(id);
  lua_pushstring(L, problem);
  free(problem);
  return 4;
}
static int l_close(lua_State *L) { wf_close((int)luaL_checkinteger(L, 1)); return 0; }

int luaopen_webfetch(lua_State *L) {
  static const luaL_Reg lib[] = { {"start", l_start}, {"poll", l_poll}, {"close", l_close}, {NULL, NULL} };
  luaL_newlib(L, lib);
  return 1;
}
