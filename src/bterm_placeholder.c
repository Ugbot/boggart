/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/kitty/graphics_unicode.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 *
 * Kitty Unicode placeholders: a cell holding U+10EEEE shows one cell of a
 * virtual placement (a=p,U=1). Its foreground colour carries the image id's
 * low 24 bits, its underline colour the placement id, and its combining marks
 * the grid row, the grid column and the id's high byte, each as an index into
 * the diacritic table below. A mark left out continues the cell to the left,
 * so a client may write one marked cell and plain ones after it.
 * https://sw.kovidgoyal.net/kitty/graphics-protocol/#unicode-placeholders
 */
#include "bterm_internal.h"

#define PLACEHOLDER 0x10EEEEu

/* kitty's rowcolumn-diacritics.txt: index i stands for the number i. */
static const uint32_t diacritics[] = {
  0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F, 0x0346, 0x034A, 0x034B, 0x034C,
  0x0350, 0x0351, 0x0352, 0x0357, 0x035B, 0x0363, 0x0364, 0x0365, 0x0366, 0x0367, 0x0368, 0x0369,
  0x036A, 0x036B, 0x036C, 0x036D, 0x036E, 0x036F, 0x0483, 0x0484, 0x0485, 0x0486, 0x0487, 0x0592,
  0x0593, 0x0594, 0x0595, 0x0597, 0x0598, 0x0599, 0x059C, 0x059D, 0x059E, 0x059F, 0x05A0, 0x05A1,
  0x05A8, 0x05A9, 0x05AB, 0x05AC, 0x05AF, 0x05C4, 0x0610, 0x0611, 0x0612, 0x0613, 0x0614, 0x0615,
  0x0616, 0x0617, 0x0657, 0x0658, 0x0659, 0x065A, 0x065B, 0x065D, 0x065E, 0x06D6, 0x06D7, 0x06D8,
  0x06D9, 0x06DA, 0x06DB, 0x06DC, 0x06DF, 0x06E0, 0x06E1, 0x06E2, 0x06E4, 0x06E7, 0x06E8, 0x06EB,
  0x06EC, 0x0730, 0x0732, 0x0733, 0x0735, 0x0736, 0x073A, 0x073D, 0x073F, 0x0740, 0x0741, 0x0743,
  0x0745, 0x0747, 0x0749, 0x074A, 0x07EB, 0x07EC, 0x07ED, 0x07EE, 0x07EF, 0x07F0, 0x07F1, 0x07F3,
  0x0816, 0x0817, 0x0818, 0x0819, 0x081B, 0x081C, 0x081D, 0x081E, 0x081F, 0x0820, 0x0821, 0x0822,
  0x0823, 0x0825, 0x0826, 0x0827, 0x0829, 0x082A, 0x082B, 0x082C, 0x082D, 0x0951, 0x0953, 0x0954,
  0x0F82, 0x0F83, 0x0F86, 0x0F87, 0x135D, 0x135E, 0x135F, 0x17DD, 0x193A, 0x1A17, 0x1A75, 0x1A76,
  0x1A77, 0x1A78, 0x1A79, 0x1A7A, 0x1A7B, 0x1A7C, 0x1B6B, 0x1B6D, 0x1B6E, 0x1B6F, 0x1B70, 0x1B71,
  0x1B72, 0x1B73, 0x1CD0, 0x1CD1, 0x1CD2, 0x1CDA, 0x1CDB, 0x1CE0, 0x1DC0, 0x1DC1, 0x1DC3, 0x1DC4,
  0x1DC5, 0x1DC6, 0x1DC7, 0x1DC8, 0x1DC9, 0x1DCB, 0x1DCC, 0x1DD1, 0x1DD2, 0x1DD3, 0x1DD4, 0x1DD5,
  0x1DD6, 0x1DD7, 0x1DD8, 0x1DD9, 0x1DDA, 0x1DDB, 0x1DDC, 0x1DDD, 0x1DDE, 0x1DDF, 0x1DE0, 0x1DE1,
  0x1DE2, 0x1DE3, 0x1DE4, 0x1DE5, 0x1DE6, 0x1DFE, 0x20D0, 0x20D1, 0x20D4, 0x20D5, 0x20D6, 0x20D7,
  0x20DB, 0x20DC, 0x20E1, 0x20E7, 0x20E9, 0x20F0, 0x2CEF, 0x2CF0, 0x2CF1, 0x2DE0, 0x2DE1, 0x2DE2,
  0x2DE3, 0x2DE4, 0x2DE5, 0x2DE6, 0x2DE7, 0x2DE8, 0x2DE9, 0x2DEA, 0x2DEB, 0x2DEC, 0x2DED, 0x2DEE,
  0x2DEF, 0x2DF0, 0x2DF1, 0x2DF2, 0x2DF3, 0x2DF4, 0x2DF5, 0x2DF6, 0x2DF7, 0x2DF8, 0x2DF9, 0x2DFA,
  0x2DFB, 0x2DFC, 0x2DFD, 0x2DFE, 0x2DFF, 0xA66F, 0xA67C, 0xA67D, 0xA6F0, 0xA6F1, 0xA8E0, 0xA8E1,
  0xA8E2, 0xA8E3, 0xA8E4, 0xA8E5, 0xA8E6, 0xA8E7, 0xA8E8, 0xA8E9, 0xA8EA, 0xA8EB, 0xA8EC, 0xA8ED,
  0xA8EE, 0xA8EF, 0xA8F0, 0xA8F1, 0xAAB0, 0xAAB2, 0xAAB3, 0xAAB7, 0xAAB8, 0xAABE, 0xAABF, 0xAAC1,
  0xFE20, 0xFE21, 0xFE22, 0xFE23, 0xFE24, 0xFE25, 0xFE26, 0x10A0F, 0x10A38, 0x1D185, 0x1D186, 0x1D187,
  0x1D188, 0x1D189, 0x1D1AA, 0x1D1AB, 0x1D1AC, 0x1D1AD, 0x1D242, 0x1D243, 0x1D244,
};
static int64_t diacritic(uint32_t cp) {
  size_t low = 0, high = sizeof diacritics / sizeof diacritics[0];
  while (low < high) {
    size_t mid = (low + high) / 2;
    if (diacritics[mid] == cp) return (int64_t)mid;
    if (diacritics[mid] < cp) low = mid + 1; else high = mid;
  }
  return -1;
}
/* Palette colours give their index, RGB ones the 24-bit value. */
static uint32_t colour_id(uint32_t colour) {
  if ((colour & 0xff000000u) == LP_COLOR_RGB) return colour & 0xffffffu;
  if ((colour & 0xff000000u) == LP_COLOR_INDEXED) return colour & 0xffu;
  return 0;
}
/* One cell's claim; -1 for a mark it left out. */
typedef struct { uint32_t low, placement; int64_t row, column, high; size_t x, width; } run;

static run cell_run(const lpage_screen *screen, const lpage_cell *cell, const lpage_style *style, size_t x) {
  run r = {colour_id(style ? style->fg : 0), colour_id(style ? style->underline : 0), -1, -1, -1, x, 1};
  lgrapheme_value marks = lpage_grapheme(screen, cell);
  /* an unknown mark counts as absent, as kitty treats it */
  if (marks.length > 1) r.row = diacritic(marks.codepoints[1]);
  if (marks.length > 2) r.column = diacritic(marks.codepoints[2]);
  if (marks.length > 3) { r.high = diacritic(marks.codepoints[3]); if (r.high > 255) r.high = -1; }
  return r;
}
static bool continues(const run *r, const run *next) {
  return r->low == next->low && r->placement == next->placement
      && (next->row < 0 || next->row == r->row)
      && (next->column < 0 || next->column == r->column + (int64_t)r->width)
      && (next->high < 0 || next->high == r->high);
}
static void finish(const bterm *t, const run *r, int64_t row, bterm_placeholder *out, size_t capacity, size_t *n) {
  uint32_t id = r->low | (uint32_t)(r->high < 0 ? 0 : r->high) << 24, columns, rows; uint64_t serial;
  /* a run naming no virtual placement shows nothing, as in kitty */
  if (!id || !bt_virtual_grid(t, id, r->placement, &serial, &columns, &rows)) return;
  if (r->row >= rows || r->column >= columns) return;
  if ((*n)++ >= capacity) return;
  out[*n - 1] = (bterm_placeholder){serial, id, r->placement, row, r->x, r->width,
    (uint32_t)r->row, (uint32_t)r->column, columns, rows};
}
size_t bterm_image_placeholders(const bterm *t, int64_t first, int64_t last, bterm_placeholder *out, size_t capacity) {
  if (!bt_has_virtual(t)) return 0;
  const bt_buffer *b = &t->buffers[t->active]; lpage_screen *screen = b->screen;
  int64_t kept = (int64_t)lpage_history_count(screen), rows = (int64_t)lpage_rows(screen);
  if (first < -kept) first = -kept;
  if (last >= rows) last = rows - 1;
  size_t n = 0;
  for (int64_t y = first; y <= last; y++) {
    const lpage_row *row = y < 0 ? lpage_history(screen, (size_t)(kept + y)) : lpage_visible(screen, (size_t)y);
    if (!row) continue;
    run current; bool open = false;
    for (size_t x = 0; x < row->columns; x++) {
      const lpage_cell *cell = &row->cells[x];
      if (lpage_codepoint(screen, cell) != PLACEHOLDER) {
        if (open) { finish(t, &current, y, out, capacity, &n); open = false; }
        continue;
      }
      run next = cell_run(screen, cell, lstyle_get(lpage_styles(screen), cell->style), x);
      if (open && continues(&current, &next)) { current.width++; continue; }
      if (open) finish(t, &current, y, out, capacity, &n);
      current = next; open = true;
      if (current.row < 0) current.row = 0;
      if (current.column < 0) current.column = 0;
    }
    if (open) finish(t, &current, y, out, capacity, &n);
  }
  return n;
}
