/* ltermctl.c -- the Lua binding for termctl, boggart's full-screen terminal
 * layer (B0 in docs/cli-plan.md). Registered as the global `tc`. This is a
 * thin marshalling shim over src/termctl.c: the mechanism -- raw mode, the
 * cell grid, the diff-based flush, input decoding -- all lives in C already;
 * this file only translates between Lua values and the C ABI.
 *
 * Two translations are the whole point of the binding, and both keep the
 * termctl ABI simple while letting callers speak in the vocabulary they think
 * in:
 *
 *   colour   callers pass hex strings ("7fb77e") or nil; termctl wants a
 *            TC_RGB value or -1 for the terminal default. The full 24 bits go
 *            through: termctl itself emits truecolor or quantises to the
 *            xterm-256 palette at flush, depending on what the host takes.
 *
 *   event    tc_poll returns a flat C struct with overloaded fields (mx/my
 *            double as resize w/h); l_poll fans it out into the named Lua
 *            table the cTUI reads -- type/key/char/w/h/mx/my/button -- with the
 *            TCEV_ and TCK_ enums mapped to their string names.
 *
 * One interpreter, one thread, one terminal: termctl keeps process-global
 * state (the grid, the saved termios), so `tc` is a plain function library, not
 * a userdata handle -- there is only ever one terminal to talk to.
 */
#include <stdbool.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "lua.h"
#include "lauxlib.h"

#include "uv.h"
#include "termctl.h"

/* Each interpreter's libuv loop (defined in the uv binding; also used by
 * lhttp.c). Declared after lua.h so lua_State is a known type. */
extern uv_loop_t *luv_loop(lua_State *L);

/* ---- colour: hex "rrggbb" -> TC_RGB -------------------------------------- */

static int hexnib(int c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

/* A colour argument: nil -> TC_DEFAULT (-1); "rrggbb" (optional leading '#')
 * -> TC_RGB. A malformed string also degrades to the default
 * rather than raising -- a paint call must not blow up the frame. */
static int check_colour(lua_State *L, int idx) {
  if (lua_isnoneornil(L, idx)) return TC_DEFAULT;
  size_t len = 0;
  const char *s = lua_tolstring(L, idx, &len);
  if (!s) return TC_DEFAULT;
  if (len == 7 && s[0] == '#') { s++; len = 6; }
  if (len != 6) return TC_DEFAULT;
  int v[6];
  for (int i = 0; i < 6; i++) {
    v[i] = hexnib((unsigned char) s[i]);
    if (v[i] < 0) return TC_DEFAULT;
  }
  int r = v[0] * 16 + v[1];
  int g = v[2] * 16 + v[3];
  int b = v[4] * 16 + v[5];
  return TC_RGB(r, g, b);
}

/* An attribute argument: nil -> 0; { bold=, dim=, italic=, underline=,
 * reverse=, strike= } -> the TC_* bitflags. Any truthy field sets its flag. */
static int check_attr(lua_State *L, int idx) {
  if (lua_isnoneornil(L, idx)) return 0;
  luaL_checktype(L, idx, LUA_TTABLE);
  int a = 0;
  lua_getfield(L, idx, "bold");      if (lua_toboolean(L, -1)) a |= TC_BOLD;      lua_pop(L, 1);
  lua_getfield(L, idx, "dim");       if (lua_toboolean(L, -1)) a |= TC_DIM;       lua_pop(L, 1);
  lua_getfield(L, idx, "underline"); if (lua_toboolean(L, -1)) a |= TC_UNDERLINE; lua_pop(L, 1);
  lua_getfield(L, idx, "reverse");   if (lua_toboolean(L, -1)) a |= TC_REVERSE;   lua_pop(L, 1);
  lua_getfield(L, idx, "italic");    if (lua_toboolean(L, -1)) a |= TC_ITALIC;    lua_pop(L, 1);
  lua_getfield(L, idx, "strike");    if (lua_toboolean(L, -1)) a |= TC_STRIKE;    lua_pop(L, 1);
  return a;
}

/* ---- utf8 <-> codepoint (only the first scalar; termctl draws one cell) -- */

static uint32_t utf8_first(const char *s, size_t len) {
  if (len == 0) return 0;
  unsigned char c = (unsigned char) s[0];
  if (c < 0x80) return c;
  int n; uint32_t cp;
  if      ((c & 0xE0) == 0xC0) { n = 1; cp = c & 0x1F; }
  else if ((c & 0xF0) == 0xE0) { n = 2; cp = c & 0x0F; }
  else if ((c & 0xF8) == 0xF0) { n = 3; cp = c & 0x07; }
  else return 0xFFFD;
  for (int i = 1; i <= n; i++) {
    if ((size_t) i >= len || ((unsigned char) s[i] & 0xC0) != 0x80) return 0xFFFD;
    cp = (cp << 6) | ((unsigned char) s[i] & 0x3F);
  }
  return cp;
}

static void push_utf8(lua_State *L, uint32_t cp) {
  char b[4];
  int n = 0;
  if (cp < 0x80) {
    b[n++] = (char) cp;
  } else if (cp < 0x800) {
    b[n++] = (char) (0xC0 | (cp >> 6));
    b[n++] = (char) (0x80 | (cp & 0x3F));
  } else if (cp < 0x10000) {
    b[n++] = (char) (0xE0 | (cp >> 12));
    b[n++] = (char) (0x80 | ((cp >> 6) & 0x3F));
    b[n++] = (char) (0x80 | (cp & 0x3F));
  } else {
    b[n++] = (char) (0xF0 | (cp >> 18));
    b[n++] = (char) (0x80 | ((cp >> 12) & 0x3F));
    b[n++] = (char) (0x80 | ((cp >> 6) & 0x3F));
    b[n++] = (char) (0x80 | (cp & 0x3F));
  }
  lua_pushlstring(L, b, (size_t) n);
}

/* ch may be a codepoint integer or a 1-char / UTF-8 string; either way we want
 * the single scalar termctl's tc_set draws into one cell. */
static uint32_t check_codepoint(lua_State *L, int idx) {
  if (lua_type(L, idx) == LUA_TNUMBER)
    return (uint32_t) lua_tointeger(L, idx);
  size_t len = 0;
  const char *s = luaL_checklstring(L, idx, &len);
  return utf8_first(s, len);
}

/* ---- the library -------------------------------------------------------- */

/* tc.init() -> ok:boolean
 * Enter full-screen mode. tc_init itself degrades gracefully with no tty
 * (returns 0 having changed nothing), so we AND its success with an actual tty
 * check: the caller wants a hard false when there is no terminal to render to,
 * which is exactly the piped / </dev/null case. Never wedges. */
static int l_init(lua_State *L) {
  bool tty = isatty(STDIN_FILENO) && isatty(STDOUT_FILENO);
  bool ok = (tc_init() == 0) && tty;
  lua_pushboolean(L, ok);
  return 1;
}

static int l_shutdown(lua_State *L) {
  (void) L;
  tc_shutdown();
  return 0;
}

/* tc.mouse(on) -- enable/disable mouse tracking. Off (default) keeps native text
 * selection; on gives wheel-scroll events. */
static int l_mouse(lua_State *L) {
  tc_mouse(lua_toboolean(L, 1));
  return 0;
}

/* tc.focus(on) -- ask for "focus" events when the terminal window gains or
 * loses focus. Off by default. */
static int l_focus(lua_State *L) {
  tc_focus(lua_toboolean(L, 1));
  return 0;
}

/* tc.title(text): the window/tab title (BMUX-223) */
static int l_title(lua_State *L) {
  size_t n;
  const char *s = luaL_checklstring(L, 1, &n);
  tc_title(s, n);
  return 0;
}

/* tc.clipboard(base64) -> ok: OSC 52 to the outer terminal (BMUX-323) */
static int l_clipboard(lua_State *L) {
  size_t n;
  const char *s = luaL_checklstring(L, 1, &n);
  lua_pushboolean(L, tc_clipboard(s, n));
  return 1;
}

/* tc.truecolor([on]) -> on: query, or force truecolor output on/off. */
static int l_truecolor(lua_State *L) {
  int on = lua_isnoneornil(L, 1) ? -1 : lua_toboolean(L, 1);
  lua_pushboolean(L, tc_truecolor(on));
  return 1;
}

/* tc.size() -> w, h */
static int l_size(lua_State *L) {
  int w = 0, h = 0;
  tc_size(&w, &h);
  lua_pushinteger(L, w);
  lua_pushinteger(L, h);
  return 2;
}

static int l_request_resize(lua_State *L) {
  (void)L;
  tc_request_resize();
  return 0;
}

static int l_clear(lua_State *L) {
  (void) L;
  tc_clear();
  return 0;
}

/* tc.set(x, y, ch, fg, bg, attr) */
static int l_set(lua_State *L) {
  int x = (int) luaL_checkinteger(L, 1);
  int y = (int) luaL_checkinteger(L, 2);
  uint32_t cp = check_codepoint(L, 3);
  int fg = check_colour(L, 4);
  int bg = check_colour(L, 5);
  int attr = check_attr(L, 6);
  tc_set(x, y, cp, fg, bg, attr);
  return 0;
}

/* tc.cluster(x, y, text, width, fg, bg, attr) -> written:boolean */
static int l_cluster(lua_State *L) {
  lua_Integer x = luaL_checkinteger(L, 1);
  lua_Integer y = luaL_checkinteger(L, 2);
  size_t length;
  const char *text = luaL_checklstring(L, 3, &length);
  lua_Integer width = luaL_checkinteger(L, 4);
  int fg = check_colour(L, 5);
  int bg = check_colour(L, 6);
  int attr = check_attr(L, 7);
  int valid = x >= 0 && x <= INT_MAX && y >= 0 && y <= INT_MAX &&
              (width == 1 || width == 2);
  lua_pushboolean(L, valid && tc_put_cluster((int)x, (int)y, text, length,
                                            (int)width, fg, bg, attr));
  return 1;
}

/* tc.puts(x, y, s, fg, bg, attr) -> x2 */
static int l_puts(lua_State *L) {
  int x = (int) luaL_checkinteger(L, 1);
  int y = (int) luaL_checkinteger(L, 2);
  const char *s = luaL_checkstring(L, 3);
  int fg = check_colour(L, 4);
  int bg = check_colour(L, 5);
  int attr = check_attr(L, 6);
  int x2 = tc_puts(x, y, s, fg, bg, attr);
  lua_pushinteger(L, x2);
  return 1;
}

static int l_flush(lua_State *L) {
  (void) L;
  tc_flush();
  return 0;
}

/* The logical-key enum, as the string names the cTUI matches on. */
static const char *key_name(int key) {
  switch (key) {
    case TCK_CHAR:      return "char";
    case TCK_ENTER:     return "enter";
    case TCK_TAB:       return "tab";
    case TCK_BACKSPACE: return "backspace";
    case TCK_ESC:       return "esc";
    case TCK_UP:        return "up";
    case TCK_DOWN:      return "down";
    case TCK_LEFT:      return "left";
    case TCK_RIGHT:     return "right";
    case TCK_HOME:      return "home";
    case TCK_END:       return "end";
    case TCK_PAGEUP:    return "pageup";
    case TCK_PAGEDOWN:  return "pagedown";
    case TCK_INSERT:    return "insert";
    case TCK_DELETE:    return "delete";
    case TCK_CTRL:      return "ctrl";
    case TCK_F1:        return "f1";
    case TCK_F2:        return "f2";
    case TCK_F3:        return "f3";
    case TCK_F4:        return "f4";
    case TCK_F5:        return "f5";
    case TCK_F6:        return "f6";
    case TCK_F7:        return "f7";
    case TCK_F8:        return "f8";
    case TCK_F9:        return "f9";
    case TCK_F10:       return "f10";
    case TCK_F11:       return "f11";
    case TCK_F12:       return "f12";
    default:            return "none";
  }
}

/* tc.poll(timeout_ms) -> ev
 * Marshal the flat tc_event into the named table the cTUI reads. Every event
 * carries `type`; the rest are filled per variant:
 *   key    -> key (string), and char (the UTF-8 scalar) for TCK_CHAR/TCK_CTRL
 *   resize -> w, h        (termctl stows these in mx/my)
 *   mouse  -> mx, my, button
 *   focus  -> focused (boolean)
 * A NONE (timed-out) poll still returns a table, so the caller can always read
 * ev.type without a nil check. */
static int l_poll(lua_State *L) {
  int timeout = (int) luaL_optinteger(L, 1, 0);
  tc_event ev = tc_poll(timeout);

  lua_createtable(L, 0, 6);

  const char *type =
      ev.type == TCEV_KEY    ? "key"    :
      ev.type == TCEV_RESIZE ? "resize" :
      ev.type == TCEV_MOUSE  ? "mouse"  :
      ev.type == TCEV_PASTE  ? "paste"  :
      ev.type == TCEV_FOCUS  ? "focus"  : "none";
  lua_pushstring(L, type);
  lua_setfield(L, -2, "type");

  if (ev.type == TCEV_KEY) {
    lua_pushstring(L, key_name(ev.key));
    lua_setfield(L, -2, "key");
    if (ev.key == TCK_CHAR || ev.key == TCK_CTRL) {
      push_utf8(L, ev.codepoint);
      lua_setfield(L, -2, "char");
    }
    if (ev.mods & TC_MOD_SHIFT) { lua_pushboolean(L, 1); lua_setfield(L, -2, "shift"); }
    if (ev.mods & TC_MOD_ALT)   { lua_pushboolean(L, 1); lua_setfield(L, -2, "alt"); }
    if (ev.mods & TC_MOD_CTRL)  { lua_pushboolean(L, 1); lua_setfield(L, -2, "ctrl"); }
  } else if (ev.type == TCEV_RESIZE) {
    lua_pushinteger(L, ev.mx);   /* termctl: width in mx  */
    lua_setfield(L, -2, "w");
    lua_pushinteger(L, ev.my);   /* termctl: height in my */
    lua_setfield(L, -2, "h");
  } else if (ev.type == TCEV_MOUSE) {
    lua_pushinteger(L, ev.mx);
    lua_setfield(L, -2, "mx");
    lua_pushinteger(L, ev.my);
    lua_setfield(L, -2, "my");
    lua_pushinteger(L, ev.mbutton);
    lua_setfield(L, -2, "button");
  } else if (ev.type == TCEV_PASTE) {
    lua_pushlstring(L, tc_paste_text(), tc_paste_len());
    lua_setfield(L, -2, "text");
  } else if (ev.type == TCEV_FOCUS) {
    lua_pushboolean(L, ev.focused);
    lua_setfield(L, -2, "focused");
  }
  return 1;
}

/* tc.snapshot() -> string. The on-screen buffer as UTF-8 rows -- exactly what
 * the terminal is showing, for tests. */
static int l_snapshot(lua_State *L) {
  size_t cap = tc_snapshot_size() + 1;
  char *buf = (char *) malloc(cap);
  if (!buf) { lua_pushliteral(L, ""); return 1; }
  size_t n = tc_snapshot(buf, cap);
  lua_pushlstring(L, buf, n);
  free(buf);
  return 1;
}

/* tc.attach() -> ok: put stdin on this interpreter's uv loop, so a caller can
 * sleep in uv.run for keyboard, http and timers at once (see termctl.h). */
static int l_attach(lua_State *L) {
  int ok = tc_attach_loop(luv_loop(L)) == 0;
  lua_pushboolean(L, ok);
  return 1;
}
static int l_detach(lua_State *L) {
  (void) L;
  tc_detach_loop();
  return 0;
}

/* tc.input() -> "uv_tty" | "uv_poll" | nil: how stdin is on the loop. */
static int l_input(lua_State *L) {
  const char *k = tc_input_kind();
  if (k) lua_pushstring(L, k); else lua_pushnil(L);
  return 1;
}

static const luaL_Reg tc_lib[] = {
  {"init",     l_init},
  {"shutdown", l_shutdown},
  {"mouse",    l_mouse},
  {"focus",    l_focus},
  {"title",    l_title},
  {"clipboard", l_clipboard},
  {"snapshot", l_snapshot},
  {"size",     l_size},
  {"truecolor", l_truecolor},
  {"request_resize", l_request_resize},
  {"clear",    l_clear},
  {"set",      l_set},
  {"cluster",  l_cluster},
  {"puts",     l_puts},
  {"flush",    l_flush},
  {"poll",     l_poll},
  {"attach",   l_attach},
  {"detach",   l_detach},
  {"input",    l_input},
  {NULL, NULL},
};

int luaopen_boggart_termctl(lua_State *L) {
  luaL_newlib(L, tc_lib);
  return 1;
}
