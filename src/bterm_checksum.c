/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/xt_checksum.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * DECRQCRA (checksum of a rectangle) and XTCHECKSUM (which checksum). The sum
 * of one cell gives away its character, so a program could read text it did not
 * print: neither does anything until the host opts in, as in Ghostty.
 * Conformance suites need it, because it is how they look at the screen.
 */
#include "bterm_internal.h"
#include <stdio.h>
/* XTCHECKSUM bits. Zero is the DEC checksum. */
enum { POSITIVE = 1, NO_ATTRIBUTES = 2, NO_TRIM = 4, UNDRAWN = 8, FULL = 16 };
void bterm_checksum_policy(bterm *t, bool allow, unsigned flags) {
  t->checksum_report = allow; t->checksum_flags = t->checksum_default = (uint8_t)(flags & 31);
}
/* The DEC 8-bit value xterm derives for the ASCII set; everything outside eight
 * bits counts as ESC. */
static uint32_t dec_value(uint32_t cp) {
  if (cp == 0x7f || cp == 0xff) return 0;
  if ((cp >= 0x20 && cp <= 0x7e) || (cp >= 0x80 && cp <= 0x9f) || (cp >= 0xa1 && cp <= 0xfe)) return cp & 0x7f;
  return 0x1b;
}
static uint32_t attributes(const lpage_cell *c, const lpage_style *s) {
  return (c->flags & LP_CELL_PROTECTED ? 0x04u : 0) | (s->attrs & LP_INVISIBLE ? 0x08u : 0)
    | (s->attrs & LP_UNDERLINE_MASK ? 0x10u : 0) | (s->attrs & LP_INVERSE ? 0x20u : 0)
    | (s->attrs & LP_BLINK ? 0x40u : 0) | (s->attrs & LP_BOLD ? 0x80u : 0);
}
/* Attributes that add nothing to the sum but keep a space from being trimmed. */
static bool extended(const lpage_style *s) {
  return s->attrs & (LP_FAINT | LP_ITALIC | LP_STRIKE) || (s->attrs & LP_UNDERLINE_MASK) >> LP_UNDERLINE_SHIFT == 2;
}
static size_t limit(const lvt_event *e, size_t i, size_t fallback, size_t margin, size_t max) {
  size_t n = (i < e->nparams && e->params[i] ? e->params[i] : fallback) + margin;
  return n > max ? max : n;
}
static uint16_t checksum(const bterm *t, size_t top, size_t left, size_t bottom, size_t right) {
  const lpage_screen *s = bterm_screen(t);
  unsigned flags = t->checksum_flags;
  uint32_t sum = 0;
  bool first = true; /* the DEC checksum counts a plain space only as its first cell */
  for (size_t y = top; y <= bottom; y++) {
    for (size_t x = left; x <= right; x++) {
      const lpage_cell *c = lpage_get(s, y - 1, x - 1);
      uint32_t cp = lpage_codepoint(s, c), ch;
      if (c->flags & LP_CELL_WIDE_TAIL) { if (flags & FULL) continue; ch = 0x1b; }
      else if (cp) ch = flags & FULL ? cp : dec_value(cp);
      else if (flags & (NO_TRIM | UNDRAWN)) ch = ' ';
      else continue;
      const lpage_style *style = bterm_style(t, c->style);
      if (!(flags & NO_ATTRIBUTES)) ch += attributes(c, style);
      if (flags & NO_TRIM) {
        sum += ch;
        lgrapheme_value v = lpage_grapheme(s, c);
        if (!(flags & FULL)) for (size_t i = 1; i < v.length; i++) sum += v.codepoints[i];
      } else if (first || (ch & 0xffff) != ' ' || extended(style)) sum += ch;
      first = flags & NO_TRIM;
    }
    if (!(flags & NO_TRIM)) first = false;
  }
  return (uint16_t)(flags & POSITIVE ? sum : 0u - sum);
}
/* CSI Pi ; Pg ; Pt ; Pl ; Pb ; Pr * y. There is one page, so Pg is ignored.
 * An empty rectangle is answered with a sum of zero. */
void bt_checksum(bterm *t, const lvt_event *e) {
  if (!t->checksum_report || e->separators) return;
  if (e->intermediates[0] == '#') {
    if (e->nparams <= 1) t->checksum_flags = (uint8_t)((e->nparams ? e->params[0] : 0) & 31);
    return;
  }
  if (e->nparams > 6) return;
  bool origin = t->modes & BT_ORIGIN;
  size_t down = origin ? t->top : 0, across = origin ? t->left : 0;
  size_t top = limit(e, 2, 1, down, t->rows), left = limit(e, 3, 1, across, t->columns);
  size_t bottom = limit(e, 4, t->rows, down, t->rows), right = limit(e, 5, t->columns, across, t->columns);
  char reply[32];
  int n = snprintf(reply, sizeof reply, "\033P%u!~%04X\033\\", e->nparams ? (unsigned)e->params[0] : 0u,
    (unsigned)(top <= bottom && left <= right ? checksum(t, top, left, bottom, right) : 0));
  if (n > 0 && (size_t)n < sizeof reply) bt_reply(t, reply, (size_t)n);
}
