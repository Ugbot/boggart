/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/stream.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/termio/stream_handler.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/dcs.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/kitty/key.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/modes.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * Adaptation: focused CSI commands, C screen operations and an explicit reply
 * sink. Unimplemented extensions do not reach the application or renderer.
 */
#include "bterm_internal.h"
#include <ctype.h>
#include <stdio.h>
#include <string.h>
static size_t parameter(const lvt_event *e, size_t i, size_t fallback) {
  return i < e->nparams && e->params[i] ? e->params[i] : fallback;
}
static void mode(bterm *t, unsigned p, bool private_mode, bool enabled) {
  uint32_t bit = 0;
  if (private_mode) switch (p) {
    case 9: case 1000: case 1002: case 1003:
      t->mouse_mode = enabled ? (p == 9 ? BM_X10 : p == 1000 ? BM_NORMAL : p == 1002 ? BM_BUTTON : BM_ANY) : BM_NONE;
      t->mouse_motion.valid = false; return;
    case 1005: case 1006: case 1015: case 1016:
      t->mouse_format = enabled ? (p == 1005 ? BM_UTF8 : p == 1006 ? BM_SGR : p == 1015 ? BM_URXVT : BM_PIXELS) : BM_FORMAT_X10;
      t->mouse_motion.valid = false; return;
    case 1: bit = BT_APP_CURSOR; break;
    case 66: bit = BT_APP_KEYPAD; break;
    case 67: t->backarrow = enabled; return;
    case 1035: t->ignore_keypad_numlock = enabled; return;
    case 1036: t->alt_prefix = enabled; return;
    case 5: bit = BT_REVERSE_VIDEO; lpage_damage_all(bt_active(t)->screen); break;
    case 6: bit = BT_ORIGIN; break;
    /* DECAWM leaves a pending wrap alone: text printed up to the edge with
     * wrap off still wraps on the next glyph once it is back on (Ghostty,
     * xterm; BMUX-23 decawm_off). */
    case 7: bit = BT_AUTOWRAP; break;
    case 45: bit = BT_REVERSE_WRAP; break;
    case 1045: bit = BT_REVERSE_WRAP_EXTENDED; break;
    case 25: bit = BT_CURSOR_VISIBLE; break;
    case 47: case 1047: case 1049: bt_alternate(t, enabled, p); return;
    case 1048: if (enabled) bt_save(t); else bt_restore(t); return;
    case 1004: bit = BT_FOCUS; break;
    case 2004: bit = BT_BRACKETED_PASTE; break;
    case 2026: bit = BT_SYNC; break;
    case 2027: bit = BT_GRAPHEME; break;
    case 69: bit = BT_LR_MARGINS; if (!enabled) { t->left = 0; t->right = t->columns - 1; } break;
    default: return;
  } else switch (p) {
    case 4: bit = BT_INSERT; break;
    case 20: bit = BT_NEWLINE; break;
    default: return;
  }
  if (enabled) t->modes |= bit; else t->modes &= ~bit;
  if (bit == BT_FOCUS && enabled) bt_reply(t, t->focused ? "\033[I" : "\033[O", 3);
  if (bit == BT_ORIGIN) bt_home(t);
}
/* Erase the first n cells of a row that still runs on to the next. */
static void erase_joined(bterm *t, size_t y, size_t n, bool selective) {
  lpage_screen *s = bt_active(t)->screen;
  bool wrapped = lpage_visible(s, y)->wrapped;
  bt_erase_cells(t, y, 0, n, selective);
  if (wrapped) lpage_wrap(s, y, true);
}
/* Rows an ED wipes lose their prompt marks (BMUX-27). The cursor row of ED 0
 * or ED 1 keeps its mark, like EL, because line editors redraw a prompt with
 * "\r\e[J"; only when that ED wipes the whole screen (ED 0 from home, ED 1
 * from the last cell) does the cursor row go too. */
static void wipe(bterm *t, size_t y, bool selective) {
  /* A protected row keeps its mark and its soft wrap: its protected text is
   * still there. */
  if (bt_erase_protects(t, selective)) erase_joined(t, y, t->columns, selective);
  else bt_wipe_row(t, y);
}
/* An erase that reaches the right edge ends the line there: the row no longer
 * continues onto the next, or a later resize would reflow erased space into
 * it. Ghostty resets the soft wrap for EL 0/2, ECH, DCH and ED 0's cursor row,
 * protected cells or not, and the differential corpus (BMUX-23) holds us to
 * it. EL 1 keeps it: the row's tail still runs on. */
static void end_line(bterm *t, size_t y) {
  /* A spacer head left at the edge is erased with the pen's background, as
   * Ghostty's cursorResetWrap clears it, not just unflagged. */
  if (lpage_get(bt_active(t)->screen, y, t->columns - 1)->flags & LP_CELL_WIDE_HEAD) bt_erase(t, y, t->columns - 1, 1);
  if (lpage_visible(bt_active(t)->screen, y)->wrapped) lpage_continue(bt_active(t)->screen, y + 1, false);
  lpage_wrap(bt_active(t)->screen, y, false);
  bt_active(t)->cursor.pending_wrap = false;
}
/* ED 22 (kitty): move what is on the screen into history, then clear. Only the
 * rows down to the last one that holds something move, so a nearly empty screen
 * does not push blank lines. It ignores the margins, the pen and protection.
 * The cursor goes with its row, or home when that row left the screen, as in
 * Ghostty. The alternate screen has no history to keep. */
static bool row_empty(lpage_screen *s, size_t y, size_t columns) {
  for (size_t x = 0; x < columns; x++) {
    const lpage_cell *cell = lpage_get(s, y, x);
    if (lpage_codepoint(s, cell) || cell->flags & (LP_CELL_WIDE_TAIL | LP_CELL_WIDE_HEAD)) return false;
    const lpage_style *style = cell->style ? lstyle_get(lpage_styles(s), cell->style) : NULL;
    if (style && style->bg) return false;
  }
  return true;
}
static void scroll_clear(bterm *t) {
  lpage_screen *s = bt_active(t)->screen; size_t used = t->rows;
  while (used && row_empty(s, used - 1, t->columns)) used--;
  if (used) {
    if (!lpage_scroll(s, 0, t->rows - 1, (int)used, !t->active, 0)) { t->failed = true; return; }
    bt_images_scroll(t, 0, t->rows - 1, (int)used, true);
    bt_cursor *c = &bt_active(t)->cursor;
    if (c->y >= used) c->y -= used; else c->x = c->y = 0;
  }
  for (size_t y = 0; y < t->rows; y++) bt_images_wipe_row(t, y);
  bt_active(t)->cursor.pending_wrap = false;
}
/* selective: DECSED (CSI ? J), which leaves DECSCA-protected cells alone. */
static void display_erase(bterm *t, unsigned p, bool selective) {
  bt_cursor c = bt_active(t)->cursor;
  /* The alternate screen has no history, and a program there must not lose the
   * person the primary screen's. */
  if (p == 3) { if (!t->active) { lpage_clear_history(t->buffers[0].screen); bt_images_clear_history(t); } return; }
  if (p == 22) { scroll_clear(t); return; }
  if (p > 2) return;
  bool whole = false;
  if (p == 0) {
    end_line(t, c.y);
    bt_erase_cells(t, c.y, c.x, t->columns - c.x, selective);
    for (size_t y = c.y + 1; y < t->rows; y++) wipe(t, y, selective);
    whole = c.y == 0 && c.x == 0;
  } else if (p == 1) {
    for (size_t y = 0; y < c.y; y++) wipe(t, y, selective);
    erase_joined(t, c.y, c.x + 1, selective); /* up to and including the cursor */
    whole = c.y + 1 >= t->rows && c.x + 1 >= t->columns;
  } else for (size_t y = 0; y < t->rows; y++) wipe(t, y, selective);
  if (whole && !bt_erase_protects(t, selective)) {
    lpage_mark(bt_active(t)->screen, c.y, LP_MARK_NONE); bt_images_wipe_row(t, c.y);
  }
  /* Every ED and EL ends a pending wrap, the ones that leave the text at the
   * edge included: what comes next prints there. */
  bt_active(t)->cursor.pending_wrap = false;
}
void bt_erase_display(bterm *t) { display_erase(t, 2, false); }
/* selective: DECSEL (CSI ? K). */
static void line_erase(bterm *t, unsigned p, bool selective) {
  bt_cursor *c = &bt_active(t)->cursor;
  if (p > 2) return;
  if (p != 1) end_line(t, c->y);
  if (p == 0) bt_erase_cells(t, c->y, c->x, t->columns - c->x, selective);
  else if (p == 1) erase_joined(t, c->y, c->x + 1, selective);
  else bt_erase_cells(t, c->y, 0, t->columns, selective);
  c->pending_wrap = false;
}
/* DECSTR: undo the modes and state a program may have left behind without
 * touching the screen (nor its rows' prompt marks), the cursor position or
 * host-owned settings. Ghostty
 * (like xterm) resets autowrap to its default, on, rather than VT510's off,
 * and also clears side margins, cursor style and modifyOtherKeys. */
void bt_soft_reset(bterm *t) {
  uint32_t reset = BT_CURSOR_VISIBLE | BT_INSERT | BT_ORIGIN | BT_AUTOWRAP | BT_APP_CURSOR | BT_APP_KEYPAD | BT_LR_MARGINS
    | BT_REVERSE_WRAP | BT_REVERSE_WRAP_EXTENDED;
  t->modes = (t->modes & ~reset) | BT_CURSOR_VISIBLE | BT_AUTOWRAP;
  t->top = 0; t->bottom = t->rows - 1; t->left = 0; t->right = t->columns - 1;
  bt_set_pen(t, (lpage_style){0, 0, 0, 0});
  t->protect = false; bt_active(t)->protect_mode = BT_PROTECT_OFF;
  bt_charset_default(&t->charset);
  bt_active(t)->saved.valid = false;
  t->modify_other_keys_2 = false; t->cursor_style = 0; t->checksum_flags = t->checksum_default;
}
/* DECRPSS body for SGR: "0" then each set attribute and color, the form
 * Ghostty's printAttributes writes. */
static int sgr_report(const lpage_style *s, char *out, size_t capacity) {
  size_t n = 0;
#define PUT(...) do { int w = snprintf(out + n, capacity - n, __VA_ARGS__); if (w < 0 || (size_t)w >= capacity - n) return -1; n += (size_t)w; } while (0)
  PUT("0");
  unsigned underline = (s->attrs & LP_UNDERLINE_MASK) >> LP_UNDERLINE_SHIFT;
  if (s->attrs & LP_BOLD) PUT(";1");
  if (s->attrs & LP_FAINT) PUT(";2");
  if (s->attrs & LP_ITALIC) PUT(";3");
  if (underline == 1) PUT(";4"); else if (underline) PUT(";4:%u", underline);
  if (s->attrs & LP_OVERLINE) PUT(";53");
  if (s->attrs & LP_BLINK) PUT(";5");
  if (s->attrs & LP_INVERSE) PUT(";7");
  if (s->attrs & LP_INVISIBLE) PUT(";8");
  if (s->attrs & LP_STRIKE) PUT(";9");
  for (int bg = 0; bg < 2; bg++) {
    uint32_t c = bg ? s->bg : s->fg, v = c & 0xffffff;
    if (c & LP_COLOR_RGB) PUT(";%d8:2::%u:%u:%u", bg ? 4 : 3, v >> 16, (v >> 8) & 255, v & 255);
    else if (c & LP_COLOR_INDEXED) {
      if (v >= 16) PUT(";%d8:5:%u", bg ? 4 : 3, v);
      else if (v >= 8) PUT(bg ? ";10%u" : ";9%u", v - 8);
      else PUT(";%d%u", bg ? 4 : 3, v);
    }
  }
#undef PUT
  return (int)n;
}
/* DECRQSS answers SGR, DECSCUSR, DECSTBM and (with DECLRMM) DECSLRM; any
 * other request gets the "invalid" DECRPSS, ESC P 0 $ r ST. */
static void decrqss(bterm *t) {
  char body[192]; int n = -1;
  const uint8_t *d = t->dcs_data; size_t len = t->dcs_length;
  if (len == 1 && d[0] == 'm') {
    n = sgr_report(&t->pen, body, sizeof body - 1);
    if (n >= 0) body[n++] = 'm';
  } else if (len == 2 && d[0] == ' ' && d[1] == 'q')
    n = snprintf(body, sizeof body, "%u q", t->cursor_style ? t->cursor_style : 1u);
  else if (len == 1 && d[0] == 'r')
    n = snprintf(body, sizeof body, "%zu;%zur", t->top + 1, t->bottom + 1);
  else if (len == 1 && d[0] == 's' && (t->modes & BT_LR_MARGINS))
    n = snprintf(body, sizeof body, "%zu;%zus", t->left + 1, t->right + 1);
  char reply[224];
  int m = n > 0 ? snprintf(reply, sizeof reply, "\033P1$r%.*s\033\\", n, body) : snprintf(reply, sizeof reply, "\033P0$r\033\\");
  if (m > 0 && (size_t)m < sizeof reply) bt_reply(t, reply, (size_t)m);
}
/* XTGETTCAP answers the capabilities a client probes to pick features; the
 * values describe what this terminal does under TERM=xterm-256color. Unknown
 * names get no reply, as in Ghostty, so a client falls back to terminfo. */
static const struct { const char *name, *value; } caps[] = {
  {"TN", "xterm-256color"}, {"Co", "256"}, {"colors", "256"}, {"RGB", NULL},
};
static void hex(const char *s, size_t n, char *out) {
  static const char digits[] = "0123456789ABCDEF";
  for (size_t i = 0; i < n; i++) { out[2 * i] = digits[(uint8_t)s[i] >> 4]; out[2 * i + 1] = digits[(uint8_t)s[i] & 15]; }
}
static void xtgettcap(bterm *t) {
  size_t i = 0;
  while (i <= t->dcs_length) {
    size_t end = i;
    while (end < t->dcs_length && t->dcs_data[end] != ';') end++;
    char name[64]; size_t len = 0; bool ok = (end - i) % 2 == 0 && end - i <= 2 * sizeof name;
    for (size_t k = i; ok && k < end; k += 2) {
      int hi = toupper(t->dcs_data[k]), lo = toupper(t->dcs_data[k + 1]);
      if (!isxdigit(hi) || !isxdigit(lo)) { ok = false; break; }
      name[len++] = (char)(((hi <= '9' ? hi - '0' : hi - 'A' + 10) << 4) | (lo <= '9' ? lo - '0' : lo - 'A' + 10));
    }
    for (size_t c = 0; ok && len && c < sizeof caps / sizeof *caps; c++) {
      if (strlen(caps[c].name) != len || memcmp(caps[c].name, name, len)) continue;
      char reply[160]; size_t n = 0;
      memcpy(reply, "\033P1+r", 5); n = 5;
      hex(name, len, reply + n); n += 2 * len;
      if (caps[c].value) { reply[n++] = '='; hex(caps[c].value, strlen(caps[c].value), reply + n); n += 2 * strlen(caps[c].value); }
      memcpy(reply + n, "\033\\", 2); n += 2;
      bt_reply(t, reply, n);
      break;
    }
    i = end + 1;
  }
}
void bt_dcs_hook(bterm *t, const lvt_event *e) {
  t->dcs = BT_DCS_NONE; t->dcs_length = 0; t->dcs_overflow = false;
  if (!e->nintermediates && e->final == 'q') { t->dcs = BT_DCS_SIXEL; bt_sixel_start(t, e); return; }
  if (e->nintermediates != 1 || e->final != 'q') return;
  if (e->intermediates[0] == '$') t->dcs = BT_DCS_DECRQSS;
  else if (e->intermediates[0] == '+') t->dcs = BT_DCS_XTGETTCAP;
}
void bt_dcs_put(bterm *t, uint8_t byte) {
  if (t->dcs == BT_DCS_NONE) return;
  if (t->dcs == BT_DCS_SIXEL) { bt_sixel_put(t, byte); return; }
  /* DECRQSS requests are at most two bytes; Ghostty drops a longer one. */
  size_t limit = t->dcs == BT_DCS_DECRQSS ? 2 : BT_DCS_CAPACITY;
  if (t->dcs_length >= limit) { t->dcs_overflow = true; return; }
  t->dcs_data[t->dcs_length++] = byte;
}
void bt_dcs_unhook(bterm *t) {
  if (t->dcs == BT_DCS_SIXEL) bt_sixel_end(t);
  else if (!t->dcs_overflow) {
    if (t->dcs == BT_DCS_DECRQSS) decrqss(t);
    else if (t->dcs == BT_DCS_XTGETTCAP) xtgettcap(t);
  }
  t->dcs = BT_DCS_NONE; t->dcs_length = 0;
}
/* DA1. VT220 with sixel (4) and ANSI colour (22): image tools look for the 4. */
void bt_primary_attributes(bterm *t) { bt_reply(t, "\033[?62;4;22c", 11); }
static void device_reply(bterm *t, const lvt_event *e, uint8_t prefix) {
  unsigned p = e->nparams ? e->params[0] : 0;
  if (e->final == 'c') {
    if (p) return;
    if (!prefix) bt_primary_attributes(t);
    else if (prefix == '>') bt_reply(t, "\033[>0;1;0c", 9);
  } else if (p == 5 && !prefix) bt_reply(t, "\033[0n", 4);
  else if (p == 6 && (!prefix || prefix == '?')) {
    bt_cursor c = bt_active(t)->cursor;
    size_t row = c.y + 1, column = c.x + 1;
    if (t->modes & BT_ORIGIN) { row -= t->top; column -= t->left; }
    char bytes[64];
    int n = snprintf(bytes, sizeof bytes, "\033[%s%zu;%zuR", prefix ? "?" : "", row, column);
    if (n > 0 && (size_t)n < sizeof bytes) bt_reply(t, bytes, (size_t)n);
  }
}
/* DECRQM state of a mode: 1 set, 2 reset, 0 not recognised. Every mode
 * mode() accepts is answered, so an application can probe before it relies on
 * one (e.g. 2026 before bracketing frames). */
static unsigned mode_state(const bterm *t, unsigned p, bool private_mode) {
  uint32_t bit = 0;
  if (private_mode) switch (p) {
    case 9: return t->mouse_mode == BM_X10 ? 1 : 2;
    case 1000: return t->mouse_mode == BM_NORMAL ? 1 : 2;
    case 1002: return t->mouse_mode == BM_BUTTON ? 1 : 2;
    case 1003: return t->mouse_mode == BM_ANY ? 1 : 2;
    case 1005: return t->mouse_format == BM_UTF8 ? 1 : 2;
    case 1006: return t->mouse_format == BM_SGR ? 1 : 2;
    case 1015: return t->mouse_format == BM_URXVT ? 1 : 2;
    case 1016: return t->mouse_format == BM_PIXELS ? 1 : 2;
    case 67: return t->backarrow ? 1 : 2;
    case 1035: return t->ignore_keypad_numlock ? 1 : 2;
    case 1036: return t->alt_prefix ? 1 : 2;
    case 47: case 1047: case 1049: return t->active ? 1 : 2;
    case 1: bit = BT_APP_CURSOR; break;
    case 5: bit = BT_REVERSE_VIDEO; break;
    case 6: bit = BT_ORIGIN; break;
    case 7: bit = BT_AUTOWRAP; break;
    case 45: bit = BT_REVERSE_WRAP; break;
    case 1045: bit = BT_REVERSE_WRAP_EXTENDED; break;
    case 25: bit = BT_CURSOR_VISIBLE; break;
    case 66: bit = BT_APP_KEYPAD; break;
    case 69: bit = BT_LR_MARGINS; break;
    case 1004: bit = BT_FOCUS; break;
    case 2004: bit = BT_BRACKETED_PASTE; break;
    case 2026: bit = BT_SYNC; break;
    case 2027: bit = BT_GRAPHEME; break;
    default: return 0;
  } else switch (p) {
    case 4: bit = BT_INSERT; break;
    case 20: bit = BT_NEWLINE; break;
    default: return 0;
  }
  return t->modes & bit ? 1 : 2;
}
/* XTSAVE and XTRESTORE (CSI ? Pm s, CSI ? Pm r): one saved value per private
 * mode, not a stack. A mode restored without a save goes to its default, as in
 * Ghostty. Two things follow xterm instead. The mouse modes are one setting
 * here, so any of them saves and restores the whole setting: restoring 1000,
 * 1002 and 1003 one after the other would otherwise end with the mouse off.
 * And 1048 saves and restores the cursor, which is all that mode is. */
static const uint16_t saved_modes[] = {1, 5, 6, 7, 25, 45, 47, 66, 67, 69, 1004, 1035, 1036, 1045, 1047, 1049, 2004, 2026, 2027};
/* Its bit, 0 for a mode that is not saved. Found first and used once: with the
 * bit tested inside the search loop, GCC 13 at -O3 restored the wrong value. */
static uint32_t saved_bit(unsigned p) {
  for (size_t i = 0; i < sizeof saved_modes / sizeof *saved_modes; i++)
    if (saved_modes[i] == p) return UINT32_C(1) << i;
  return 0;
}
static bool mouse_event_mode(unsigned p) { return p == 9 || p == 1000 || p == 1002 || p == 1003; }
static bool mouse_format_mode(unsigned p) { return p == 1005 || p == 1006 || p == 1015 || p == 1016; }
static void save_mode(bterm *t, unsigned p) {
  if (mouse_event_mode(p)) { t->saved_mouse_mode = t->mouse_mode; return; }
  if (mouse_format_mode(p)) { t->saved_mouse_format = t->mouse_format; return; }
  if (p == 1048) { bt_save(t); return; }
  uint32_t bit = saved_bit(p);
  if (mode_state(t, p, true) == 1) t->saved_modes |= bit; else t->saved_modes &= ~bit;
}
static void restore_mode(bterm *t, unsigned p) {
  if (mouse_event_mode(p)) { t->mouse_mode = t->saved_mouse_mode; t->mouse_motion.valid = false; return; }
  if (mouse_format_mode(p)) { t->mouse_format = t->saved_mouse_format; t->mouse_motion.valid = false; return; }
  if (p == 1048) { bt_restore(t); return; }
  uint32_t bit = saved_bit(p);
  if (bit) mode(t, p, true, (t->saved_modes & bit) != 0);
}
/* What a restore without a save goes to: the modes a reset leaves. */
void bt_default_saved_modes(bterm *t) {
  t->saved_mouse_mode = t->mouse_mode; t->saved_mouse_format = t->mouse_format;
  for (size_t i = 0; i < sizeof saved_modes / sizeof *saved_modes; i++) save_mode(t, saved_modes[i]);
}
static void report_mode(bterm *t, unsigned p, bool private_mode) {
  char reply[32];
  int n = snprintf(reply, sizeof reply, "\033[%s%u;%u$y", private_mode ? "?" : "", p, mode_state(t, p, private_mode));
  if (n > 0 && (size_t)n < sizeof reply) bt_reply(t, reply, (size_t)n);
}
/* XTWINOPS reports only. Window manipulation (move, resize, raise) is the
 * host's business, and the title report (21) is a known way to inject input,
 * so neither reaches the application. Title push/pop (22/23) is accepted and
 * ignored: the host keeps the title. */
static void window_op(bterm *t, const lvt_event *e) {
  unsigned op = e->nparams ? e->params[0] : 0;
  char reply[64]; int n = 0;
  if (op == 18 || op == 19)
    n = snprintf(reply, sizeof reply, "\033[%u;%zu;%zut", op == 18 ? 8u : 9u, t->rows, t->columns);
  else if (op == 14 && t->cell_width && t->cell_height)
    n = snprintf(reply, sizeof reply, "\033[4;%zu;%zut", t->rows * t->cell_height, t->columns * t->cell_width);
  else if (op == 16 && t->cell_width && t->cell_height)
    n = snprintf(reply, sizeof reply, "\033[6;%u;%ut", t->cell_height, t->cell_width);
  if (n > 0 && (size_t)n < sizeof reply) bt_reply(t, reply, (size_t)n);
}
/* XTSMGRAPHICS (CSI ? Pi ; Pa ; Pv S), which sixel programs ask before
 * drawing: item 1 is the number of colour registers, 2 the largest sixel
 * image. Both are fixed here (bterm_image.c's 256 registers and 4096-pixel
 * side, the latter also capped to the screen when the cell size is known), so
 * read, reset and read-maximum all answer the same and a set fails with
 * status 3. Status 1 rejects other items (ReGIS), 2 other actions. */
static void graphics_attributes(bterm *t, const lvt_event *e) {
  if (e->nparams < 2) return;
  unsigned item = e->params[0], action = e->params[1], status = 0;
  char reply[64]; int n;
  if (item != 1 && item != 2) status = 1;
  else if (action < 1 || action > 4) status = 2;
  else if (action == 3) status = 3;
  if (status == 1 || status == 2) n = snprintf(reply, sizeof reply, "\033[?%u;%u;0S", item, status);
  else if (item == 1) n = snprintf(reply, sizeof reply, "\033[?1;%u;256S", status);
  else {
    size_t w = 4096, h = 4096;
    if (t->cell_width && t->cell_height) {
      if (t->columns * t->cell_width < w) w = t->columns * t->cell_width;
      if (t->rows * t->cell_height < h) h = t->rows * t->cell_height;
    }
    n = snprintf(reply, sizeof reply, "\033[?2;%u;%zu;%zuS", status, w, h);
  }
  if (n > 0 && (size_t)n < sizeof reply) bt_reply(t, reply, (size_t)n);
}
void bt_csi(bterm *t, const lvt_event *e) {
  if (e->final == 'p' && e->nparams == 1 && !e->separators) {
    if (e->nintermediates == 2 && e->intermediates[0] == '?' && e->intermediates[1] == '$') {
      report_mode(t, e->params[0], true); return;
    }
    if (e->nintermediates == 1 && e->intermediates[0] == '$') { report_mode(t, e->params[0], false); return; }
  }
  uint8_t prefix = e->nintermediates == 1 ? e->intermediates[0] : 0;
  if (e->nintermediates > 1) return;
  if (e->final == 'u' && prefix) {
    if (e->separators) return;
    bt_buffer *b=bt_active(t); unsigned p=e->nparams ? e->params[0] : 0;
    if (prefix=='?' && !e->nparams) {
      char reply[16]; int n=snprintf(reply,sizeof reply,"\033[?%uu",b->kitty_flags[b->kitty_index]);
      if(n>0 && (size_t)n<sizeof reply)bt_reply(t,reply,(size_t)n);
    } else if (prefix=='>' && e->nparams<=1 && p<=31) {
      b->kitty_index=(uint8_t)((b->kitty_index+1)&7);b->kitty_flags[b->kitty_index]=(uint8_t)p;
    } else if (prefix=='<' && e->nparams<=1) {
      size_t n=e->nparams ? p : 1;
      if(n>=8){memset(b->kitty_flags,0,sizeof b->kitty_flags);b->kitty_index=0;}
      else while(n--){b->kitty_flags[b->kitty_index]=0;b->kitty_index=(uint8_t)((b->kitty_index+7)&7);}
    } else if (prefix=='=' && e->nparams<=2 && p<=31) {
      unsigned action=e->nparams>=2 ? e->params[1] : 1;uint8_t *f=&b->kitty_flags[b->kitty_index];
      if(action==1)*f=(uint8_t)p;else if(action==2)*f|=(uint8_t)p;else if(action==3)*f&=(uint8_t)~p;
    }
    return;
  }
  if (e->final == 'h' || e->final == 'l') {
    if (e->nintermediates && prefix != '?') return;
    for (size_t i = 0; i < e->nparams && !t->failed; i++) mode(t, e->params[i], prefix == '?', e->final == 'h');
    return;
  }
  if ((e->final == 's' || e->final == 'r') && prefix == '?') {
    if (e->separators) return;
    for (size_t i = 0; i < e->nparams && !t->failed; i++)
      if (e->final == 's') save_mode(t, e->params[i]); else restore_mode(t, e->params[i]);
    return;
  }
  if (e->final == 'm') {
    if (!e->nintermediates) bt_sgr(t, e);
    else if(prefix=='>' && !e->separators && e->nparams>=1 && e->nparams<=2 && e->params[0]==4 && (e->nparams==1 || e->params[1]<=2))t->modify_other_keys_2=e->nparams==2 && e->params[1]==2;
    return;
  }
  if (e->final == 'c' || e->final == 'n') {
    if (e->nparams <= 1 && (!e->nintermediates || prefix == '?' || prefix == '>')) device_reply(t, e, prefix);
    return;
  }
  if (e->final == 'p' && prefix == '!' && !e->nparams) { bt_soft_reset(t); return; }
  if (e->final == 'q' && prefix == '"' && e->nparams <= 1) {
    unsigned p = e->nparams ? e->params[0] : 0;
    if (p == 1) {
      t->protect = true; bt_active(t)->protect_mode = BT_PROTECT_DEC;
    } else if (p == 0 || p == 2) t->protect = false;
    return;
  }
  if ((e->final == 'J' || e->final == 'K') && prefix == '?' && e->nparams <= 1) {
    unsigned p = e->nparams ? e->params[0] : 0;
    if (e->final == 'J') display_erase(t, p, true); else line_erase(t, p, true);
    return;
  }
  if (e->final == 'q' && prefix == ' ' && e->nparams <= 1) {
    unsigned style = e->nparams ? e->params[0] : 0;
    if (style <= 6) t->cursor_style = style;
    return;
  }
  if (e->final == 'S' && prefix == '?' && !e->separators) { graphics_attributes(t, e); return; }
  if (e->final == 'y' && (prefix == '*' || prefix == '#')) { bt_checksum(t, e); return; }
  if (e->nintermediates) return;
  if (e->final == 't') { if (!e->separators) window_op(t, e); return; }
  /* SCORC ignores its parameters, however many: Ghostty restores for any
   * CSI u with no intermediate (the kitty forms all carry one, handled above),
   * so "CSI ; 4 u" restores too and must not fall to the count check below. */
  if (e->final == 'u') { bt_restore(t); return; }
  bt_cursor *c = &bt_active(t)->cursor;
  int n = (int)parameter(e, 0, 1);
  /* An explicit 0 is not always 1. Ghostty clamps it up for cursor motion,
   * ICH and ECH, but passes it through to IL, DL, SU, SD, DCH, CHT, CBT, HPR
   * and VPR, where it does nothing (BMUX-23 differential fuzz). */
  size_t raw = e->nparams ? e->params[0] : 1;
  /* CUP/margins take at most two values, other commands at most one. */
  bool pair = e->final == 'H' || e->final == 'f' || e->final == 'r' || e->final == 's';
  if (e->nparams > (pair ? 2u : 1u)) return;
  switch (e->final) {
    case 'A': case 'k': bt_move(t, -n, 0); break;
    case 'B': bt_move(t, n, 0); break;
    case 'C': bt_move(t, 0, n); break;
    case 'D': case 'j': bt_left(t, (size_t)n); break;
    /* CNL and CPL end with a CR, which knows the left margin. */
    case 'E': bt_move(t, n, 0); bt_carriage_return(t); break;
    case 'F': bt_move(t, -n, 0); bt_carriage_return(t); break;
    /* CHA, HPA, HPR, VPR and VPA all go through Ghostty's setCursorPos with
     * the cursor's absolute row or column as the other coordinate, so in
     * origin mode that coordinate is offset by the margin again, and VPR/HPR
     * are clamped to the screen (or the origin region), not the scroll
     * region the cursor is in. Odd, but it is what the reference does. */
    case 'G': case '`': bt_position(t, c->y, (size_t)n - 1); break;
    case 'a': bt_position(t, c->y, c->x + raw); break;
    case 'e': bt_position(t, c->y + raw, c->x); break;
    case 'd': bt_position(t, (size_t)n - 1, c->x); break;
    case 'H': case 'f': bt_position(t, parameter(e, 0, 1) - 1, parameter(e, 1, 1) - 1); break;
    case 'J': display_erase(t, e->nparams ? e->params[0] : 0, false); break;
    case 'K': line_erase(t, e->nparams ? e->params[0] : 0, false); break;
    case 'X': end_line(t, c->y); bt_erase_chars(t, c->y, c->x, (size_t)n); break;
    case '@': c->pending_wrap = false; bt_edit(t, (size_t)n, true); break;
    /* DCH outside the side margins leaves even a pending wrap alone. */
    case 'P':
      if (raw && c->x >= t->left && c->x <= t->right) { end_line(t, c->y); bt_edit(t, raw, false); }
      break;
    case 'L': case 'M':
      if (raw && c->y >= t->top && c->y <= t->bottom && c->x >= t->left && c->x <= t->right) {
        bt_shift_lines(t, c->y, t->bottom, e->final == 'L' ? -(int)raw : (int)raw);
        c->x = t->left; c->pending_wrap = false;
      }
      break;
    /* SU and SD restore the cursor afterwards, pending wrap included. */
    case 'S':
      if (!raw) break;
      /* Only a region starting at the top on the primary screen, or a full
       * alternate screen, scrolls into history like LF; anything else moves
       * lines in place. */
      if (t->top == 0 && (!t->active || t->bottom + 1 == t->rows)) bt_scroll(t, t->top, t->bottom, (int)raw, true);
      else bt_shift_lines(t, t->top, t->bottom, (int)raw);
      break;
    case 'T': if (raw) bt_shift_lines(t, t->top, t->bottom, -(int)raw); break;
    case 'I': bt_tab(t, raw, false); break;
    case 'Z': bt_tab(t, raw, true); break;
    case 'g': {
      unsigned p = e->nparams ? e->params[0] : 0;
      if (p == 0) t->tabs[c->x] = false;
      else if (p == 3) for (size_t x = 0; x < t->columns; x++) t->tabs[x] = false;
      break;
    }
    case 'r': {
      size_t top = parameter(e, 0, 1), bottom = parameter(e, 1, t->rows);
      if (top < bottom && bottom <= t->rows) { t->top = top - 1; t->bottom = bottom - 1; bt_home(t); }
      break;
    }
    case 's':
      /* With DECLRMM set, CSI s is DECSLRM; otherwise it is SCOSC. */
      if (t->modes & BT_LR_MARGINS) {
        size_t left = parameter(e, 0, 1), right = parameter(e, 1, t->columns);
        if (right > t->columns) right = t->columns;
        if (left < right) { t->left = left - 1; t->right = right - 1; bt_home(t); }
      } else if (!e->nparams) bt_save(t);
      break;
    case 'b': if (t->last_printed) for (int i = 0; i < n && !t->failed; i++) bt_print(t, t->last_printed); break;
    default: break;
  }
}
