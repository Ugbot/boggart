/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/Screen.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/charsets.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/stream.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/input/key_encode.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/modes.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/focus.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/Terminal.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * Adaptation: owned C cells and a generated pinned SDK Unicode profile.
 */
#include "bterm_internal.h"
#include "btunicode.h"
#include <stdlib.h>
#include <string.h>
static void require(bterm *t, bool ok) { if (!ok) t->failed = true; }
void bt_charset_default(bt_charset *c) { *c = (bt_charset){{BT_CS_UTF8, BT_CS_UTF8, BT_CS_UTF8, BT_CS_UTF8}, 0, 2, 0}; }
/* DEC Special Graphics replaces 0x60-0x7e with line-drawing and symbols. */
static const uint16_t dec_special[31] = {
  0x25C6, 0x2592, 0x2409, 0x240C, 0x240D, 0x240A, 0x00B0, 0x00B1, 0x2424, 0x240B, 0x2518, 0x2510,
  0x250C, 0x2514, 0x253C, 0x23BA, 0x23BB, 0x2500, 0x23BC, 0x23BD, 0x251C, 0x2524, 0x2534, 0x252C,
  0x2502, 0x2264, 0x2265, 0x03C0, 0x2260, 0x00A3, 0x00B7 };
/* Like xterm in UTF-8 mode, nothing above 0xff is remapped, so a glyph keeps
 * the width it was measured with. */
static uint32_t charset_map(uint8_t set, uint32_t cp) {
  if (set == BT_CS_BRITISH && cp == 0x23) return 0xa3;
  if (set == BT_CS_DEC_SPECIAL && cp >= 0x60 && cp <= 0x7e) return dec_special[cp - 0x60];
  return cp;
}
void bt_end_link(bterm *t) {
  bt_buffer *b = bt_active(t);
  if (b->hyperlink_id) llink_release(lpage_links(b->screen), b->hyperlink_id);
  b->hyperlink_id = 0;
}
void bt_set_link(bterm *t, llink_value value) {
  uint32_t id;
  if (!llink_acquire(lpage_links(bt_active(t)->screen), &value, &id)) { t->failed = true; return; }
  bt_end_link(t); bt_active(t)->hyperlink_id = id;
}
void bt_set_pen(bterm *t, lpage_style pen) {
  for (unsigned i = 0; i < 2; i++) {
    bt_buffer *b = &t->buffers[i];
    if (b->pen_valid) lstyle_release(lpage_styles(b->screen), b->pen_id);
    b->pen_valid = false;
  }
  t->pen = pen;
}
static bool pen_id(bterm *t, uint32_t *id) {
  bt_buffer *b = bt_active(t);
  if (!b->pen_valid) {
    if (!lstyle_acquire(lpage_styles(b->screen), &t->pen, &b->pen_id)) { t->failed = true; return false; }
    b->pen_valid = true;
  }
  *id = b->pen_id; return true;
}
static bool blank_id(bterm *t, uint32_t *id) {
  if (!t->pen.bg) { *id = 0; return true; }
  lpage_style blank = {0, t->pen.bg, 0, 0};
  bool ok = lstyle_acquire(lpage_styles(bt_active(t)->screen), &blank, id);
  require(t, ok); return ok;
}
static void erase(bterm *t, size_t y, size_t x, size_t n, bool reach) {
  uint32_t id; if (!blank_id(t, &id)) return;
  lpage_screen *s = bt_active(t)->screen;
  require(t, (reach ? lpage_erase : lpage_clear)(s, y, x, n, id)); lstyle_release(lpage_styles(s), id);
}
void bt_erase(bterm *t, size_t y, size_t x, size_t n) { erase(t, y, x, n, false); }
void bt_wipe_row(bterm *t, size_t y) {
  bt_erase(t, y, 0, t->columns);
  lpage_mark(bt_active(t)->screen, y, LP_MARK_NONE); lpage_continue(bt_active(t)->screen, y, false);
  bt_images_wipe_row(t, y);
}
bool bt_erase_protects(bterm *t, bool selective) {
  return selective || bt_active(t)->protect_mode == BT_PROTECT_ISO;
}
static bool cell_protected(const lpage_screen *s, size_t y, size_t x) {
  const lpage_cell *c = lpage_get(s, y, x);
  return ((c->flags & LP_CELL_WIDE_TAIL ? c - 1 : c)->flags & LP_CELL_PROTECTED) != 0;
}
/* reach: ECH, which also drops the previous row's spacer head when it breaks
 * a wide glyph at column 0; EL and ED stay in their rows (see lpage_clear). */
static void erase_cells(bterm *t, size_t y, size_t x, size_t n, bool selective, bool reach) {
  if (!bt_erase_protects(t, selective)) { erase(t, y, x, n, reach); return; }
  lpage_screen *s = bt_active(t)->screen;
  size_t end = n > t->columns - x ? t->columns : x + n;
  /* Erase each run of unprotected cells. The halves of a cluster that widened
   * may disagree about protection; the glyph's own half decides for both, so a
   * run never splits a pair. */
  while (x < end && !t->failed) {
    while (x < end && cell_protected(s, y, x)) x++;
    size_t start = x;
    while (x < end && !cell_protected(s, y, x)) x++;
    if (x > start) erase(t, y, start, x - start, reach);
  }
}
void bt_erase_cells(bterm *t, size_t y, size_t x, size_t n, bool selective) { erase_cells(t, y, x, n, selective, false); }
void bt_erase_chars(bterm *t, size_t y, size_t x, size_t n) { erase_cells(t, y, x, n, false, true); }
/* Shift the rectangle rows top..bottom x columns left..right by (dy,dx),
 * blanking what is vacated and dropping what leaves. Pages only move whole
 * rows, so DECSLRM margins take this cell-by-cell path: every kept cell is
 * held, the rectangle erased, then the holds are written back. A wide glyph
 * whose pair would straddle a margin becomes blank, as it does in xterm. */
static void rect_shift(bterm *t, size_t top, size_t bottom, size_t left, size_t right, int64_t dy, int64_t dx) {
  lpage_screen *s = bt_active(t)->screen;
  size_t w = right - left + 1, h = bottom - top + 1;
  lpage_cell *held = calloc(w * h, sizeof *held);
  if (!held) { t->failed = true; return; }
  for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++) {
    lpage_cell c = *lpage_get(s, top + y, left + x);
    if (c.flags & (LP_CELL_WIDE_TAIL | LP_CELL_WIDE_HEAD) || (c.width == 2 && x + 1 == w)) continue;
    int64_t ny = (int64_t)y + dy, nx = (int64_t)x + dx;
    if (ny < 0 || ny >= (int64_t)h || nx < 0 || nx + c.width > (int64_t)w) continue;
    if (!lpage_retain_cell(s, c)) { t->failed = true; break; }
    held[y * w + x] = c;
    if (c.width == 2) {
      /* The tail may have its own pen and link; hold it beside its glyph. */
      lpage_cell tail = *lpage_get(s, top + y, left + x + 1);
      if (!lpage_retain_cell(s, tail)) { t->failed = true; break; }
      held[y * w + x + 1] = tail;
    }
  }
  for (size_t y = 0; y < h && !t->failed; y++) bt_erase(t, top + y, left, w);
  for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++) {
    lpage_cell c = held[y * w + x];
    if (c.width && !t->failed) {
      size_t ny = (size_t)((int64_t)(top + y) + dy), nx = (size_t)((int64_t)(left + x) + dx);
      require(t, c.width == 2 ? lpage_put_pair(s, ny, nx, c, held[y * w + x + 1], c.style) : lpage_put(s, ny, nx, c));
    }
    lpage_release_cell(s, c);
  }
  free(held);
}
/* Before lines move inside side margins: a wide glyph lying across one would be
 * cut in two, so it becomes blanks first, in the colours it had (Ghostty's
 * rowWillBeShifted). A spacer head goes too when the region has the last column,
 * or one of the first two, where the glyph it stands for is. */
static void cut_at_margins(bterm *t, size_t top, size_t bottom) {
  lpage_screen *s = bt_active(t)->screen;
  for (size_t y = top; y <= bottom; y++) {
    if ((t->right + 1 == t->columns || t->left < 2) && lpage_get(s, y, t->columns - 1)->flags & LP_CELL_WIDE_HEAD)
      lpage_split(s, y, t->columns - 1);
    if (lpage_get(s, y, t->left)->flags & LP_CELL_WIDE_TAIL) lpage_split(s, y, t->left);
    if (lpage_get(s, y, t->right)->width == 2) lpage_split(s, y, t->right);
  }
}
void bt_scroll(bterm *t, size_t top, size_t bottom, int amount, bool history) {
  if (bt_side_margins(t)) {
    cut_at_margins(t, top, bottom); rect_shift(t, top, bottom, t->left, t->right, -(int64_t)amount, 0); return;
  }
  uint32_t id; if (!blank_id(t, &id)) return;
  lpage_screen *s = bt_active(t)->screen;
  require(t, lpage_scroll(s, top, bottom, amount, history && !t->active, id));
  if (id) lstyle_release(lpage_styles(s), id);
  if (t->images) bt_images_scroll(t, top, bottom, amount, history);
}
/* IL, DL, SD, RI at the top margin and an SU that cannot feed scrollback move
 * lines inside the region rather than scroll the page. A moved line no longer
 * continues onto its new neighbour, so the region's soft wraps go, as Ghostty's
 * insertLines/deleteLines drop them (BMUX-23). A side-margin shift edits cells
 * in rows that stay put, so their wraps stay too. */
void bt_shift_lines(bterm *t, size_t top, size_t bottom, int amount) {
  bt_scroll(t, top, bottom, amount, false);
  if (bt_side_margins(t) || !amount) return;
  lpage_screen *s = bt_active(t)->screen;
  for (size_t y = top; y <= bottom; y++) { lpage_wrap(s, y, false); lpage_continue(s, y, false); }
}
void bt_edit(bterm *t, size_t n, bool insert) {
  bt_buffer *b = bt_active(t);
  if (bt_side_margins(t)) {
    /* ICH/DCH outside the margins do nothing; inside they stop at the right one. */
    size_t x = b->cursor.x, y = b->cursor.y;
    if (x < t->left || x > t->right) return;
    if (n > t->right - x + 1) n = t->right - x + 1;
    rect_shift(t, y, y, x, t->right, 0, insert ? (int64_t)n : -(int64_t)n);
    return;
  }
  uint32_t id; if (!blank_id(t, &id)) return;
  require(t, insert ? lpage_insert_cells(b->screen, b->cursor.y, b->cursor.x, n, id)
    : lpage_delete_cells(b->screen, b->cursor.y, b->cursor.x, n, id));
  lstyle_release(lpage_styles(b->screen), id);
}
void bt_home(bterm *t) {
  bool origin = t->modes & BT_ORIGIN;
  bt_active(t)->cursor = (bt_cursor){origin ? t->left : 0, origin ? t->top : 0, false};
}
void bt_position(bterm *t, size_t y, size_t x) {
  bool origin = t->modes & BT_ORIGIN;
  size_t top = origin ? t->top : 0, bottom = origin ? t->bottom : t->rows - 1;
  size_t left = origin ? t->left : 0, right = origin ? t->right : t->columns - 1;
  if (y > bottom - top) y = bottom - top;
  if (x > right - left) x = right - left;
  bt_active(t)->cursor = (bt_cursor){ left + x, top + y, false };
}
/* Ghostty's cursorUp/Down/Right/Left: a margin stops the cursor only when it
 * starts on the margin's side (CUU from below the top margin stops there,
 * CUD from above the bottom one stops there, whatever origin mode says), and
 * without reverse wrap CUB and BS stop only at column 0, even inside a left
 * margin. bt_left adds reverse wrap. */
void bt_move(bterm *t, int dy, int dx) {
  bt_cursor *c = &bt_active(t)->cursor;
  int64_t y = (int64_t)c->y + dy, x = (int64_t)c->x + dx;
  if (dy < 0) { int64_t top = c->y >= t->top ? (int64_t)t->top : 0; if (y < top) y = top; }
  if (dy > 0) { int64_t bottom = c->y <= t->bottom ? (int64_t)t->bottom : (int64_t)t->rows - 1; if (y > bottom) y = bottom; }
  if (dx > 0) { int64_t right = c->x <= t->right ? (int64_t)t->right : (int64_t)t->columns - 1; if (x > right) x = right; }
  if (x < 0) x = 0;
  c->y = (size_t)y; c->x = (size_t)x;
  c->pending_wrap = false;
}
/* CUB and BS. With DECAWM and a reverse-wrap mode set the cursor goes on from
 * the left margin to the right margin of the row above: mode 45 (XTREVWRAP)
 * only while that row soft-wraps onto this one and never above the top margin,
 * mode 1045 (XTREVWRAP2) over any row and from the top margin round to the
 * bottom one. Ported from Ghostty's cursorLeft. */
void bt_left(bterm *t, size_t n) {
  bt_cursor *c = &bt_active(t)->cursor;
  bool extended = t->modes & BT_REVERSE_WRAP_EXTENDED;
  if (!(t->modes & BT_AUTOWRAP) || !(t->modes & (BT_REVERSE_WRAP | BT_REVERSE_WRAP_EXTENDED))) {
    bt_move(t, 0, -(int)n); return;
  }
  /* A pending wrap is the column past the edge, so leaving it is one step. */
  if (c->pending_wrap) { c->pending_wrap = false; if (!--n) return; }
  size_t left = c->x < t->left ? 0 : t->left;
  if (c->x == left && !extended && c->y <= t->top) { c->y = t->top; return; }
  /* Every lap of the region is the same walk, and a parameter can ask for far
   * more columns than a lap has, so whole laps are dropped. */
  while (true) {
    size_t step = c->x - left < n ? c->x - left : n;
    c->x -= step; n -= step;
    if (!n) return;
    if (c->y == t->top) {
      if (!extended) return;
      c->y = t->bottom;
      size_t lap = (t->bottom - t->top + 1) * (t->right - left + 1);
      n = (n - 1) % lap + 1;
    } else {
      /* Above the region there is no margin to turn at: stop at the top. */
      if (!c->y || (!extended && !lpage_visible(bt_active(t)->screen, c->y - 1)->wrapped)) return;
      c->y--;
    }
    c->x = t->right; n--;
  }
}
void bt_carriage_return(bterm *t) {
  bt_cursor *c = &bt_active(t)->cursor;
  c->x = t->modes & BT_ORIGIN || c->x >= t->left ? t->left : 0;
  c->pending_wrap = false;
}
/* One past the last column a glyph may use: the right margin from inside it,
 * the screen edge from beyond it. */
static size_t edge(const bterm *t, size_t x) { return x > t->right ? t->columns : t->right + 1; }
void bt_index(bterm *t, bool reverse) {
  bt_cursor *c = &bt_active(t)->cursor;
  bool wrap = c->pending_wrap;
  c->pending_wrap = false;
  if (reverse) {
    /* RI is SD 1 at the top margin inside the side margins, and like SD it
     * keeps a pending wrap; anywhere else it is CUU 1 (Ghostty). */
    if (c->y == t->top && c->x >= t->left && c->x <= t->right) {
      bt_shift_lines(t, t->top, t->bottom, -1); c->pending_wrap = wrap;
    } else bt_move(t, -1, 0);
  } else {
    /* At the bottom margin but outside the side margins IND neither scrolls nor moves. */
    if (c->y == t->bottom) { if (c->x >= t->left && c->x <= t->right) bt_scroll(t, t->top, t->bottom, 1, true); }
    else if (c->y + 1 < t->rows) c->y++;
  }
}
static const lpage_cell *previous_cell(bterm *t, size_t *x, bool legacy) {
  bt_buffer *b = bt_active(t); bt_cursor c = b->cursor;
  size_t left = (t->modes & BT_AUTOWRAP) && c.pending_wrap ? 0 : 1;
  if (!legacy && !(t->modes & BT_AUTOWRAP) && c.x + 1 == edge(t, c.x)
      && lpage_codepoint(b->screen, lpage_get(b->screen,c.y,c.x))) left = 0;
  if (c.x < left) return NULL;
  *x = c.x - left;
  const lpage_cell *cell = lpage_get(b->screen,c.y,*x);
  if (cell->flags & LP_CELL_WIDE_TAIL) {
    if (!*x) return NULL;
    cell = lpage_get(b->screen,c.y,--*x);
  }
  return lpage_codepoint(b->screen,cell) ? cell : NULL;
}
static void after_glyph(bterm *t, size_t x, unsigned width, size_t limit) {
  bt_cursor *c = &bt_active(t)->cursor;
  c->x = x + width < limit ? x + width : limit - 1;
  /* Pending wrap records the last printed cell even in nowrap mode. The next
   * print consults AUTOWRAP before deciding whether to advance a row. */
  c->pending_wrap = x + width >= limit;
}
/* A row continues on the next only when the wrap is at the screen edge; a
 * wrap at a side margin leaves the row's own text unjoined for reflow/copy,
 * and so does a pending wrap carried away from the edge (CBT keeps it). */
static void wrap_row(bterm *t) {
  bt_buffer *b = bt_active(t);
  if (b->cursor.x + 1 == t->columns) lpage_wrap(b->screen, b->cursor.y, true);
}
/* The line feed of an autowrap lands on the left margin whatever column the
 * cursor was in (Ghostty's printWrap), unlike CR's rule for a cursor left of it. */
static void wrap_down(bterm *t) {
  bt_buffer *b = bt_active(t); bool joined = b->cursor.x + 1 == t->columns;
  bt_index(t, false); b->cursor.x = t->left;
  if (joined) lpage_continue(b->screen, b->cursor.y, true);
}
/* What fills the last cell before a wide glyph wraps: a spacer head at the
 * screen edge (the page joins it to the next row), a plain blank at a margin.
 * A fresh print writes it with the cursor's pen and open hyperlink, as Ghostty
 * does, so a link spans the cell the wrap skipped. */
static lpage_cell spacer(const bterm *t, size_t x, uint32_t style, uint32_t link) {
  /* Ghostty writes it like any cell, so it carries the cursor's DECSCA/SPA
   * protection too. */
  return (lpage_cell){0, style, link, 1,
    (uint8_t)((x + 1 == t->columns ? LP_CELL_WIDE_HEAD : 0) | (t->protect ? LP_CELL_PROTECTED : 0)), 0};
}
static bool append_cluster(bterm *t, uint32_t cp) {
  /* At column 0 there is nothing to join, not even with a pending wrap that a
   * CBT carried there from the edge (Ghostty). */
  if (!bt_active(t)->cursor.x) return false;
  size_t x; const lpage_cell *previous = previous_cell(t,&x,false);
  if (!previous) return false;
  if (!(previous->flags & LP_CELL_GRAPHEME) && btunicode_boundary(previous->codepoint,cp)) return false;
  bt_buffer *b = bt_active(t); bt_cursor *c = &b->cursor;
  lgrapheme_value v = lpage_grapheme(b->screen,previous);
  btunicode_state state = {0};
  for (size_t i=0; i<v.length; i++) (void)btunicode_break(&state,v.codepoints[i]);
  if (btunicode_break(&state,cp)) return false;
  bunicode_width_effect effect = btunicode_effect(v.codepoints[v.length-1],cp);
  if (effect == BU_WIDTH_IGNORE) return true;
  unsigned old_width=previous->width, width=old_width;
  if (effect == BU_WIDTH_WIDE) width=2;
  else if (effect == BU_WIDTH_NARROW) width=1;
  /* Where the cursor is decides the edge, not where the glyph is: a cursor past
   * the right margin has the rest of the screen. */
  size_t limit = edge(t, c->x);
  if (width != 2 || old_width == 2) {
    require(t,lpage_append_grapheme(b->screen,c->y,x,cp,width));
    /* A narrowed glyph always leaves room for the next one. */
    if (width != old_width) { after_glyph(t,x,width,limit); c->pending_wrap=false; }
    return true;
  }
  /* Widening is a print of its own (Ghostty): whatever it writes, the new
   * second half and, after a wrap, the glyph it moves and the spacer it leaves,
   * takes the pen, link and protection of now. A glyph that widens where it
   * stands keeps the ones it was printed with. */
  bool wraps = x + 1 == limit;
  if (wraps && (t->columns == 1 || !(t->modes & BT_AUTOWRAP))) return true;
  uint32_t id, blank;
  if (!pen_id(t,&id) || !blank_id(t,&blank)) return true;
  lpage_cell tail={0,id,b->hyperlink_id,0,t->protect ? LP_CELL_PROTECTED : 0,0};
  if (wraps) {
    /* Keep the text alive even if scrolling evicts the source row. */
    lpage_cell held={previous->codepoint,id,b->hyperlink_id,2,
      (uint8_t)((previous->flags & LP_CELL_GRAPHEME) | (t->protect ? LP_CELL_PROTECTED : 0)),0};
    if (!lpage_retain_cell(b->screen,held)) t->failed=true;
    else {
      wrap_row(t);
      require(t,lpage_put_over(b->screen,c->y,x,spacer(t,x,id,b->hyperlink_id),blank));
      if (!t->failed) {
        wrap_down(t); x=c->x;
        if (!t->failed) require(t,lpage_put_over(b->screen,c->y,x,held,blank));
      }
      lpage_release_cell(b->screen,held);
    }
  }
  if (!t->failed) require(t,lpage_widen_grapheme(b->screen,c->y,x,cp,tail,blank));
  lstyle_release(lpage_styles(b->screen),blank);
  after_glyph(t,x,2,limit);
  return true;
}
static void place(bterm *t, uint8_t set, uint32_t cp, unsigned width);
void bt_print(bterm *t, uint32_t cp) {
  bt_buffer *b = bt_active(t); bt_cursor *c = &b->cursor;
  /* A single shift covers exactly one character, even one that joins the
   * previous cell, so it is spent before anything else is decided. */
  uint8_t set = t->charset.g[t->charset.single ? t->charset.single - 1 : t->charset.gl];
  t->charset.single = 0;
  if (cp > 255 && (t->modes & BT_GRAPHEME) && append_cluster(t,cp)) return;
  unsigned width=btunicode_width(cp);
  if (!width) {
    if (t->modes & BT_GRAPHEME) return;
    size_t x; const lpage_cell *previous=previous_cell(t,&x,true);
    if (!previous) return;
    if ((cp==0xfe0e || cp==0xfe0f) && !btunicode_pictographic(lpage_codepoint(b->screen,previous))) return;
    require(t,lpage_append_grapheme(b->screen,c->y,x,cp,previous->width)); return;
  }
  place(t,set,cp,width);
}
/* The part of a print that writes a glyph of its own. */
static void place(bterm *t, uint8_t set, uint32_t cp, unsigned width) {
  bt_buffer *b = bt_active(t); bt_cursor *c = &b->cursor;
  t->last_printed = cp;
  if (c->pending_wrap) {
    if (t->modes & BT_AUTOWRAP) {
      wrap_row(t); wrap_down(t);
    } else c->pending_wrap = false;
  }
  /* Insert mode makes room only when the glyph does not reach the last
   * column; at the edge it simply overwrites. The room is made where the
   * cursor is now, before a wide glyph wraps (Ghostty's print). */
  if ((t->modes & BT_INSERT) && c->x + width < t->columns) bt_edit(t,width,true);
  uint32_t id; if (t->failed || !pen_id(t, &id)) return;
  size_t limit = edge(t, c->x);
  if (width==2 && t->columns==1) { cp=0; width=1; }
  if (width==1 || c->x+1!=limit) {
    size_t written; uint8_t flags=t->protect ? LP_CELL_PROTECTED : 0;
    lpage_cell cells[]={{charset_map(set,cp),id,b->hyperlink_id,(uint8_t)width,flags,0},
      {0,id,b->hyperlink_id,0,(uint8_t)(flags|LP_CELL_WIDE_TAIL),0}};
    require(t,lpage_put_cells(b->screen,c->y,c->x,cells,width,&written));
    if (written) after_glyph(t,c->x,width,limit);
    if (written || t->failed) return;
  }
  /* Half of a wide glyph left behind by this print (or by the spacer it
   * leaves at the edge) is cleared with the pen's background only, as an
   * erase would (Ghostty's clearCells/blankCell), not with the bold or
   * underline of the glyph that broke it. */
  uint32_t blank; if (t->failed || !blank_id(t, &blank)) return;
  if (width==2 && c->x+1==limit) {
    if (!(t->modes & BT_AUTOWRAP)) { lstyle_release(lpage_styles(b->screen), blank); return; }
    wrap_row(t);
    require(t,lpage_put_over(b->screen,c->y,c->x,spacer(t,c->x,id,b->hyperlink_id),blank));
    if (!t->failed) wrap_down(t);
  }
  if (!t->failed) require(t, lpage_put_over(b->screen, c->y, c->x, (lpage_cell){charset_map(set, cp), id, b->hyperlink_id, (uint8_t)width,
    t->protect ? LP_CELL_PROTECTED : 0, 0}, blank));
  lstyle_release(lpage_styles(b->screen), blank);
  after_glyph(t,c->x,width,edge(t,c->x));
}
static bool one_by_one(const bterm *t) {
  uint8_t set = t->charset.g[t->charset.gl];
  return t->charset.single || set == BT_CS_BRITISH || set == BT_CS_DEC_SPECIAL || t->modes & BT_INSERT;
}
/* Writes whole row stretches. What a run cannot say goes through bt_print one
 * character at a time: a single shift, a mapped set, insert mode's shifting and
 * a cell whose old wide glyph or cluster has to be taken apart. */
void bt_print_text(bterm *t, const uint8_t *text, size_t length) {
  bt_buffer *b = bt_active(t); bt_cursor *c = &b->cursor;
  for (size_t i = 0; i < length && !t->failed;) {
    if (one_by_one(t)) { bt_print(t, text[i++]); continue; }
    if (c->pending_wrap) {
      if (t->modes & BT_AUTOWRAP) { wrap_row(t); wrap_down(t); }
      else {
        c->pending_wrap = false;
        /* At the edge without autowrap the rest of the run lands on this one
         * cell. A pending wrap that CBT carried away from it just prints on. */
        if (c->x + 1 == edge(t, c->x)) i = length - 1;
      }
    }
    uint32_t id; if (t->failed || !pen_id(t, &id)) return;
    size_t limit = edge(t, c->x), n = limit - c->x < length - i ? limit - c->x : length - i, written;
    lpage_cell cell = {0, id, b->hyperlink_id, 1, t->protect ? LP_CELL_PROTECTED : 0, 0};
    require(t, lpage_put_text(b->screen, c->y, c->x, text + i, n, &cell, &written));
    if (written) after_glyph(t, c->x + written - 1, 1, limit);
    i += written;
    if (written < n && !t->failed) bt_print(t, text[i++]);
  }
  t->last_printed = text[length - 1];
}
/* The same for scalars. What joins a cluster, has no width or wraps because it is
 * wide goes one at a time too. */
void bt_print_scalars(bterm *t, const uint32_t *cps, size_t length) {
  bt_buffer *b = bt_active(t); bt_cursor *c = &b->cursor;
  enum { MOST = 64 };
  for (size_t i = 0; i < length && !t->failed;) {
    if (one_by_one(t) || !(t->modes & BT_GRAPHEME)) { bt_print(t, cps[i++]); continue; }
    if (cps[i] > 255 && append_cluster(t, cps[i])) { i++; continue; }
    uint8_t widths[MOST]; size_t apart = btunicode_apart(cps + i, length - i < MOST ? length - i : MOST, widths);
    if (!apart) { bt_print(t, cps[i++]); continue; }
    if (c->pending_wrap) {
      if (t->modes & BT_AUTOWRAP) { wrap_row(t); wrap_down(t); }
      else c->pending_wrap = false;
    }
    uint32_t id; if (t->failed || !pen_id(t, &id)) return;
    size_t limit = edge(t, c->x), room = limit - c->x, n = 0, k = 0, written = 0;
    /* Without autowrap a scalar that finds the cursor on the edge may join what
     * is already there (previous_cell), so only the first may land on it. */
    bool stop = !(t->modes & BT_AUTOWRAP);
    const uint8_t flags = t->protect ? LP_CELL_PROTECTED : 0;
    lpage_cell cells[MOST * 2];
    for (; k < apart && n + widths[k] <= room && !(stop && k && n + 1 == room); k++) {
      cells[n++] = (lpage_cell){cps[i + k], id, b->hyperlink_id, widths[k], flags, 0};
      if (widths[k] == 2) cells[n++] = (lpage_cell){0, id, b->hyperlink_id, 0, (uint8_t)(flags | LP_CELL_WIDE_TAIL), 0};
    }
    if (n) require(t, lpage_put_cells(b->screen, c->y, c->x, cells, n, &written));
    if (written) {
      size_t done = 0; unsigned width = 0;
      for (k = 0; done < written; k++) done += width = widths[k];
      i += k; t->last_printed = cps[i - 1]; after_glyph(t, c->x + written - width, width, limit);
    } else if (!t->failed) { place(t, 0, cps[i], widths[0]); i++; }
  }
}
/* Tabs move the cursor and nothing else: a pending wrap survives, even CBT's
 * jump back from the right edge (Ghostty's horizontalTab/horizontalTabBack).
 * Forward stops at the right margin, and does not move from beyond it;
 * backward stops at column 0, or the left margin in origin mode. */
void bt_tab(bterm *t, size_t n, bool backward) {
  bt_cursor *c = &bt_active(t)->cursor;
  size_t left = t->modes & BT_ORIGIN ? t->left : 0;
  /* At most columns traversals, even for a saturated repeat parameter. */
  while (n--) {
    size_t x = c->x;
    if (backward) { while (x > left) if (t->tabs[--x]) break; }
    else { while (x < t->right) if (t->tabs[++x]) break; }
    if (x == c->x) break;
    c->x = x;
  }
}
void bt_save(bterm *t) {
  bt_buffer *b = bt_active(t);
  b->saved = (bt_saved){ b->cursor, t->pen, t->charset, (t->modes & BT_ORIGIN) != 0, t->protect, true };
}
/* The saved cursor holds no hyperlink, and restoring it leaves the open one
 * open: text printed after DECRC/SCORC is still linked (Ghostty). */
void bt_restore(bterm *t) {
  bt_buffer *b = bt_active(t);
  if (!b->saved.valid) {
    /* Nothing saved (or DECSTR forgot it): the VT defaults, not the current state. */
    bt_set_pen(t, (lpage_style){0, 0, 0, 0}); bt_charset_default(&t->charset); t->protect = false;
    t->modes &= ~BT_ORIGIN; bt_home(t); return;
  }
  b->cursor = b->saved.cursor; bt_set_pen(t, b->saved.pen);
  t->charset = b->saved.charset; t->protect = b->saved.protect;
  if (b->saved.origin) t->modes |= BT_ORIGIN; else t->modes &= ~BT_ORIGIN;
}
/* xterm's srm_ALTBUF family, as Ghostty's switchScreenMode has it: 1049 saves
 * the cursor and clears the alternate screen on every set, even one already
 * there, and restores the cursor on every reset, even from the primary
 * screen; 47 and 1047 copy the cursor only when the screen really changes. */
void bt_alternate(bterm *t, bool enabled, unsigned mode) {
  if (mode == 1049 && enabled) bt_save(t);
  if (mode == 1047 && !enabled && t->active) for (size_t y = 0; y < t->rows; y++) bt_wipe_row(t, y);
  bool switching = enabled != (t->active != 0);
  bt_cursor previous=bt_active(t)->cursor;
  if (switching) {
    if (enabled && !t->buffers[1].screen) {
      t->buffers[1].screen = lpage_create(t->columns, t->rows, 0);
      if (!t->buffers[1].screen) { t->failed = true; return; }
    }
    bt_end_link(t);
    t->active = enabled ? 1 : 0;
  }
  if (mode == 1049 && enabled) for (size_t y = 0; y < t->rows && !t->failed; y++) {
    /* Ghostty erases before the cursor (and its pen) follows onto the newly
     * entered screen, so that clear carries no background colour; a repeat
     * on the alternate screen erases with the pen like ED 2. */
    if (switching) {
      require(t, lpage_clear(bt_active(t)->screen, y, 0, t->columns, 0));
      lpage_mark(bt_active(t)->screen, y, LP_MARK_NONE); lpage_continue(bt_active(t)->screen, y, false);
      bt_images_wipe_row(t, y);
    } else bt_wipe_row(t, y);
  }
  if (mode == 1049 && !enabled) bt_restore(t);
  else if (switching) bt_active(t)->cursor=previous;
  /* Motion de-duplication restarts only on a real screen change. */
  if (switching) { lpage_damage_all(bt_active(t)->screen); t->mouse_motion.valid = false; }
}
void bt_reply(bterm *t, const char *bytes, size_t length) {
  if (t->reply) require(t, t->reply(t->reply_context, (const uint8_t *)bytes, length));
}
/* ESC ( ) * + F designates a set into G0-G3. Only the sets Ghostty knows are
 * accepted; an unknown final leaves the slot as it was. */
static void designate(bterm *t, const lvt_event *e) {
  uint8_t slot, set;
  switch (e->intermediates[0]) {
    case '(': slot = 0; break; case ')': slot = 1; break;
    case '*': slot = 2; break; case '+': slot = 3; break;
    default: return;
  }
  switch (e->final) {
    case 'B': set = BT_CS_ASCII; break;
    case 'A': set = BT_CS_BRITISH; break;
    case '0': set = BT_CS_DEC_SPECIAL; break;
    default: return;
  }
  t->charset.g[slot] = set;
}
static void protect(bterm *t, uint8_t mode) {
  t->protect = mode != BT_PROTECT_OFF;
  /* The mode is never set back to off: ED/EL/ECH keep honouring ISO
   * protection after EPA, until a DECSCA or soft/hard reset changes it. */
  if (mode != BT_PROTECT_OFF) bt_active(t)->protect_mode = mode;
}
/* DECALN (ESC # 8), the screen alignment test: margins reset, origin mode
 * off, every cell of the active screen an 'E' in the pen's colours with its
 * attributes cleared, protection ignored, cursor home. Ported from Ghostty's
 * decaln: the pen keeps only fg/bg afterwards, as it does there. */
static void decaln(bterm *t) {
  bt_set_pen(t, (lpage_style){t->pen.fg, t->pen.bg, 0, 0});
  t->top = 0; t->bottom = t->rows - 1; t->left = 0; t->right = t->columns - 1;
  t->modes &= ~BT_ORIGIN;
  bt_buffer *b = bt_active(t);
  uint32_t id; if (!pen_id(t, &id)) return;
  /* Every cell is overwritten in place rather than erased first: like
   * Ghostty's clearRows, DECALN stays inside the screen and leaves a spacer
   * head on the scrollback row above alone (BMUX-23 fuzz). */
  for (size_t y = 0; y < t->rows && !t->failed; y++) {
    lpage_mark(b->screen, y, LP_MARK_NONE);
    lpage_wrap(b->screen, y, false); lpage_continue(b->screen, y, false);
    for (size_t x = 0; x < t->columns && !t->failed; x++)
      require(t, lpage_put(b->screen, y, x, (lpage_cell){'E', id, 0, 1, 0, 0}));
  }
  b->cursor = (bt_cursor){0, 0, false};
}
static void escape(bterm *t, const lvt_event *e) {
  if (e->nintermediates == 1 && e->intermediates[0] == '#') {
    if (e->final == '8') decaln(t);
    return;
  }
  if (e->nintermediates == 1) { designate(t, e); return; }
  if (e->nintermediates) return;
  switch (e->final) {
    case 'N': t->charset.single = 3; break; /* SS2 */
    case 'O': t->charset.single = 4; break; /* SS3 */
    case 'n': t->charset.gl = 2; break; /* LS2 */
    case 'o': t->charset.gl = 3; break; /* LS3 */
    case '~': t->charset.gr = 1; break; /* LS1R */
    case '}': t->charset.gr = 2; break; /* LS2R */
    case '|': t->charset.gr = 3; break; /* LS3R */
    case 'V': protect(t, BT_PROTECT_ISO); break; /* SPA */
    case 'W': t->protect = false; break; /* EPA */
    case 'D': bt_index(t, false); break;
    case 'E': bt_index(t, false); bt_carriage_return(t); break;
    case 'M': bt_index(t, true); break;
    case 'H': t->tabs[bt_active(t)->cursor.x] = true; break;
    case '7': bt_save(t); break;
    case '8': bt_restore(t); break;
    case '=': t->modes |= BT_APP_KEYPAD; break;
    case '>': t->modes &= ~BT_APP_KEYPAD; break;
    case 'Z': bt_primary_attributes(t); break; /* DECID */
    case 'c': require(t, bterm_reset(t)); break;
    default: break;
  }
}
static void event(void *context, const lvt_event *e) {
  bterm *t = context;
  if (t->failed) return;
  switch (e->type) {
    case LVT_PRINT: bt_print(t, e->codepoint); break;
    case LVT_TEXT: bt_print_text(t, e->data, e->length); break;
    case LVT_SCALARS: bt_print_scalars(t, e->scalars, e->length); break;
    case LVT_ESC: escape(t, e); break;
    case LVT_CSI: bt_csi(t, e); break;
    case LVT_OSC: bt_osc(t, e); break;
    case LVT_EXECUTE:
      switch (e->codepoint) {
        case 0x07: { bosc_command c = {0}; c.type = BOSC_BELL; bt_emit(t, &c); break; }
        case 0x08: bt_left(t, 1); break;
        case 0x09: bt_tab(t, 1, false); break;
        case 0x0a: case 0x0b: case 0x0c:
          bt_index(t, false); if (t->modes & BT_NEWLINE) bt_carriage_return(t); break;
        case 0x0d: bt_carriage_return(t); break;
        case 0x0e: t->charset.gl = 1; break; /* SO */
        case 0x0f: t->charset.gl = 0; break; /* SI */
        default:
          /* A raw C1 byte only executes outside ground (in ground it is
           * UTF-8). Ghostty treats each as its 7-bit form, ESC plus
           * (c - 0x40), so ESC 0x96 is SPA and 0x8d is RI (BMUX-23 fuzz). */
          if (e->codepoint >= 0x80 && e->codepoint <= 0x9f) {
            lvt_event c1 = {0}; c1.type = LVT_ESC; c1.final = (uint8_t)(e->codepoint - 0x40);
            escape(t, &c1);
          }
          break;
      }
      break;
    case LVT_DCS_HOOK: bt_dcs_hook(t, e); break;
    case LVT_DCS_PUT: bt_dcs_put(t, (uint8_t)e->codepoint); break;
    case LVT_DCS_UNHOOK: bt_dcs_unhook(t); break;
    /* APC: kitty graphics. Other APC strings (the glyph protocol) are
     * consumed unanswered, which is how their clients learn they are off. */
    case LVT_APC_START: bt_apc_start(t); break;
    case LVT_APC_PUT: bt_apc_put(t, (uint8_t)e->codepoint); break;
    case LVT_APC_END: bt_apc_end(t); break;
    case LVT_OSC_PUT: bt_osc_long_put(t, e); break;
    case LVT_OSC_END: bt_osc_long_end(t, e); break;
    default: break;
  }
}
static void init_parser(bterm *t) {
  lvt_init(&t->parser);
  /* iTerm2 inline images are OSC strings far longer than the parser buffers. */
  t->parser.osc_stream = true; t->parser.text_runs = true;
}
bterm *bterm_create(size_t columns, size_t rows, size_t history_limit, bterm_reply reply, void *context) {
  bterm *t = calloc(1, sizeof *t);
  if (!t) return NULL;
  t->buffers[0].screen = lpage_create(columns, rows, history_limit);
  if (!t->buffers[0].screen) { free(t); return NULL; }
  t->columns = columns; t->rows = rows; t->reply = reply; t->reply_context = context;
  t->bottom = rows - 1; t->right = columns - 1; t->modes = BT_AUTOWRAP | BT_CURSOR_VISIBLE | BT_GRAPHEME;
  t->ignore_keypad_numlock = t->alt_prefix = true;
  bt_default_saved_modes(t);
  t->focused = true; bt_charset_default(&t->charset);
  for (size_t x = 8; x < columns; x += 8) t->tabs[x] = true;
  init_parser(t); return t;
}
void bterm_destroy(bterm *t) {
  if (t) { lpage_destroy(t->buffers[0].screen); lpage_destroy(t->buffers[1].screen); free(t->notifications); free(t->colors); bt_images_free(t); free(t); }
}
bool bterm_feed(bterm *t, const uint8_t *bytes, size_t length) {
  if (t->failed) return false;
  lvt_feed(&t->parser, bytes, length, event, t); bt_colors_flush(t); return !t->failed;
}
bool bterm_finish(bterm *t) { if (t->failed) return false; lvt_finish(&t->parser, event, t); bt_colors_flush(t); return !t->failed; }
void bterm_clear_history(bterm *t) {
  if (t->buffers[0].screen) lpage_clear_history(t->buffers[0].screen);
  bt_images_clear_history(t);
}
bool bterm_reset(bterm *t) {
  free(t->notifications); t->notifications = NULL;
  t->failed = false; bt_set_pen(t, (lpage_style){0, 0, 0, 0});
  for (unsigned i = 0; i < 2; i++) {
    bt_buffer *b = &t->buffers[i];
    memset(b->kitty_flags, 0, sizeof b->kitty_flags); b->kitty_index = 0; b->protect_mode = BT_PROTECT_OFF;
    if (!b->screen) continue;
    if (b->hyperlink_id) llink_release(lpage_links(b->screen), b->hyperlink_id);
    b->hyperlink_id = 0;
    b->cursor = (bt_cursor){0, 0, false}; b->saved.valid = false;
    lpage_clear_history(b->screen);
    for (size_t y = 0; y < t->rows; y++) {
      require(t, lpage_erase(b->screen, y, 0, t->columns, 0));
      lpage_mark(b->screen, y, LP_MARK_NONE); lpage_continue(b->screen, y, false);
    }
    lpage_damage_all(b->screen);
  }
  t->active = 0; t->top = 0; t->bottom = t->rows - 1; t->left = 0; t->right = t->columns - 1;
  t->modes = BT_AUTOWRAP | BT_CURSOR_VISIBLE | BT_GRAPHEME; t->last_printed = t->cursor_style = 0;
  t->mouse_mode = BM_NONE; t->mouse_format = BM_FORMAT_X10;
  t->mouse_motion.valid = false; t->mouse_cell_width = t->mouse_cell_height = 0;
  t->backarrow = t->modify_other_keys_2 = false;
  t->ignore_keypad_numlock = t->alt_prefix = true;
  bt_default_saved_modes(t); bt_colors_reset(t);
  bt_charset_default(&t->charset); t->protect = false; t->checksum_flags = t->checksum_default; t->dcs = BT_DCS_NONE; t->dcs_length = 0;
  memset(t->tabs, 0, sizeof t->tabs);
  for (size_t x = 8; x < t->columns; x += 8) t->tabs[x] = true;
  bt_images_reset(t);
  init_parser(t); return !t->failed;
}
bterm_status bterm_state(const bterm *t) {
  const bt_cursor *c = &t->buffers[t->active].cursor;
  return (bterm_status){ c->x, c->y, t->top, t->bottom, t->modes, t->cursor_style, t->active != 0, c->pending_wrap, t->pen, t->prompts,
    t->left, t->right, bt_cursor_color(t), bt_background_color(t) };
}
bool bterm_resize_guarded(bterm *t,size_t columns,size_t rows,bool (*check)(void *),void *context) {
  if (!t || !columns || !rows || columns>4096 || rows>4096) return false;
  if (columns==t->columns && rows==t->rows) return !check || check(context);
  lpage_resize *plans[2]={NULL,NULL};
  for (unsigned i=0;i<2;i++) {
    bt_buffer *b=&t->buffers[i]; if (!b->screen) continue;
    lpage_resize_options opts={columns,rows,i==0 && (t->modes&BT_AUTOWRAP),i==0,
      {b->cursor.x,b->cursor.y,b->cursor.pending_wrap},
      {b->saved.cursor.x,b->saved.cursor.y,b->saved.cursor.pending_wrap},b->saved.valid};
    if (!(plans[i]=lpage_resize_prepare(b->screen,opts))) {
      for (unsigned n=0;n<2;n++) lpage_resize_abort(plans[n]);
      return false;
    }
  }
  if (check && !check(context)) {
    for (unsigned i=0;i<2;i++) lpage_resize_abort(plans[i]);
    return false;
  }
  int64_t moved[2]={0,0};
  for (unsigned i=0;i<2;i++) if (plans[i]) {
    bt_buffer *b=&t->buffers[i]; lpage_position p=lpage_resize_cursor(plans[i]);
    moved[i]=(int64_t)p.y-(int64_t)b->cursor.y;
    b->cursor=(bt_cursor){p.x,p.y,p.pending_wrap};
    if (b->saved.valid) {
      p=lpage_resize_saved(plans[i]); b->saved.cursor=(bt_cursor){p.x,p.y,p.pending_wrap};
    }
    lpage_resize_commit(plans[i]);
  }
  if (columns!=t->columns) {
    memset(t->tabs,0,sizeof t->tabs);
    for (size_t x=8;x<columns;x+=8) t->tabs[x]=true;
  }
  t->columns=columns; t->rows=rows; t->top=0; t->bottom=rows-1; t->left=0; t->right=columns-1;
  t->mouse_motion.valid=false; t->mouse_cell_width=t->mouse_cell_height=0;
  /* Images ride with their text, which moved as the cursor row did. */
  for (unsigned i=0;i<2;i++) bt_images_shift(t,i,moved[i]);
  return true;
}
bool bterm_resize(bterm *t,size_t columns,size_t rows) { return bterm_resize_guarded(t,columns,rows,NULL,NULL); }
void bterm_set_cell_size(bterm *t, uint32_t width, uint32_t height) { t->cell_width = width; t->cell_height = height; }
const lpage_screen *bterm_screen(const bterm *t) { return t->buffers[t->active].screen; }
const llink_value *bterm_link(const bterm *t, uint32_t id) { return lpage_link(bterm_screen(t), id); }
const lpage_style *bterm_style(const bterm *t, uint32_t id) { return lstyle_get(lpage_styles(t->buffers[t->active].screen), id); }
void bterm_ack_damage(bterm *t) { lpage_ack_damage(bt_active(t)->screen); }
const lvt_parser *bterm_parser(const bterm *t) { return &t->parser; }
bterm_input_status bterm_input_state(const bterm *t) {
  const bt_buffer *b=&t->buffers[t->active];
  return (bterm_input_status){t->mouse_mode,t->mouse_format,b->kitty_flags[b->kitty_index],t->backarrow,t->ignore_keypad_numlock,t->alt_prefix,t->modify_other_keys_2,(t->modes&BT_BRACKETED_PASTE)!=0,(t->modes&BT_FOCUS)!=0,t->focused};
}
bkey_options bterm_key_options(const bterm *t, bool macos, bkey_option option) {
  bterm_input_status s=bterm_input_state(t);
  return (bkey_options){(t->modes&BT_APP_CURSOR)!=0,(t->modes&BT_APP_KEYPAD)!=0,s.backarrow,s.ignore_keypad_numlock,s.alt_prefix,s.modify_other_keys_2,macos,option,s.kitty_flags};
}
bool bterm_key(const bterm *t,const bkey_event *event,bool macos,bkey_option option,uint8_t *output,size_t capacity,size_t *length){
  bkey_options o=bterm_key_options(t,macos,option);return bkey_encode(event,&o,output,capacity,length);
}
bool bterm_paste(const bterm *t,const uint8_t *data,size_t size,uint8_t *output,size_t capacity,size_t *length) {
  if(!size){*length=0;return true;}
  return bpaste_encode(data,size,(t->modes&BT_BRACKETED_PASTE)!=0,output,capacity,length);
}
bool bterm_paste_safe(const bterm *t,const uint8_t *data,size_t size) {
  return bpaste_safe(data,size,(t->modes&BT_BRACKETED_PASTE)!=0);
}
bool bterm_focus(bterm *t,bool focused,uint8_t *output,size_t capacity,size_t *length) {
  *length=0;
  if(t->modes&BT_FOCUS) {
    if(!output || capacity<3)return false;
    memcpy(output,focused ? "\033[I" : "\033[O",3);*length=3;
  }
  t->focused=focused;return true;
}
bool bterm_mouse(bterm *t, const bmouse_event *event, uint32_t width, uint32_t height,
                  uint8_t *output, size_t capacity, size_t *length) {
  bmouse_options options = { t->mouse_mode, t->mouse_format, (uint32_t)t->columns, (uint32_t)t->rows, width, height };
  bmouse_motion last = t->mouse_motion;
  if (width != t->mouse_cell_width || height != t->mouse_cell_height) last.valid = false;
  if (!bmouse_encode(event, &options, &last, output, capacity, length)) return false;
  t->mouse_motion = last; t->mouse_cell_width = width; t->mouse_cell_height = height;
  return true;
}
