/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/unicode/grapheme.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * Width effects follow Ghostty; segmentation is an independent UAX #29 implementation.
 */
#include "bunicode.h"
#include "bunicode_data.h"
#include "bunicode_word_data.h"
#include <limits.h>
#include <stdint.h>

static bool valid(uint32_t cp) {
  return cp <= 0x10ffff && !(cp >= 0xd800 && cp <= 0xdfff);
}

uint16_t bunicode_properties(uint32_t cp) {
  if (!valid(cp)) return 1;
  return bunicode_pages[bunicode_page_index[cp >> 8]][cp & 255];
}

int bunicode_width(uint32_t cp) {
  if (cp >= 0x20 && cp < 0x7f) return 1;
  return (int)(bunicode_properties(cp) & BU_WIDTH_MASK);
}

static unsigned gcb(uint16_t props) { return (props >> BU_GCB_SHIFT) & BU_GCB_MASK; }
static unsigned incb(uint16_t props) { return (props >> BU_INCB_SHIFT) & BU_INCB_MASK; }
static bool control(unsigned gb) { return gb == BU_CR || gb == BU_LF || gb == BU_CONTROL; }

bool bunicode_grapheme_break(bunicode_grapheme_state *s, uint32_t cp) {
  uint16_t props = bunicode_properties(cp);
  unsigned a = gcb(s->properties), b = gcb(props), in = incb(props);
  bool boundary = true;
  if (s->started && valid(s->previous) && valid(cp)) {
    if (a == BU_CR && b == BU_LF) boundary = false; /* GB3 */
    else if (control(a) || control(b)) boundary = true; /* GB4/5 */
    else if (a == BU_L && (b == BU_L || b == BU_V || b == BU_LV || b == BU_LVT)) boundary = false; /* GB6 */
    else if ((a == BU_LV || a == BU_V) && (b == BU_V || b == BU_T)) boundary = false; /* GB7 */
    else if ((a == BU_LVT || a == BU_T) && b == BU_T) boundary = false; /* GB8 */
    else if (b == BU_EXTEND || b == BU_ZWJ || b == BU_SPACING_MARK) boundary = false; /* GB9/9a */
    else if (a == BU_PREPEND) boundary = false; /* GB9b */
    else if (s->indic == 2 && in == BU_INCB_CONSONANT) boundary = false; /* GB9c */
    else if (s->ep_zwj && (props & BU_PICTOGRAPHIC)) boundary = false; /* GB11 */
    else if (a == BU_RI && b == BU_RI && s->regional_odd) boundary = false; /* GB12/13 */
  }
  if (boundary) {
    s->regional_odd = s->ep_extend = s->ep_zwj = s->indic = 0;
  }
  s->regional_odd = b == BU_RI ? (uint8_t)!s->regional_odd : 0;
  s->ep_zwj = (uint8_t)(b == BU_ZWJ && s->ep_extend);
  if (props & BU_PICTOGRAPHIC) s->ep_extend = 1;
  else if (b != BU_EXTEND) s->ep_extend = 0;
  if (in == BU_INCB_CONSONANT) s->indic = 1;
  else if (in == BU_INCB_LINKER) { if (s->indic) s->indic = 2; }
  else if (in != BU_INCB_EXTEND) s->indic = 0;
  s->started = true; s->previous = cp; s->properties = props;
  return boundary;
}

bunicode_width_effect bunicode_grapheme_width_effect(uint32_t previous, uint32_t cp) {
  if (cp == 0xfe0e || cp == 0xfe0f) {
    if (!(bunicode_properties(previous) & BU_EMOJI_VS_BASE)) return BU_WIDTH_IGNORE;
    return cp == 0xfe0f ? BU_WIDTH_WIDE : BU_WIDTH_NARROW;
  }
  if (!(bunicode_properties(cp) & BU_ZERO_IN_GRAPHEME)) return BU_WIDTH_WIDE;
  return BU_WIDTH_UNCHANGED;
}

int bunicode_grapheme_width(const uint32_t *cps, size_t length, size_t *consumed) {
  if (consumed) *consumed = 0;
  if (!length) return 0;
  if (!valid(cps[0])) { if (consumed) *consumed = 1; return 1; }
  int width = bunicode_width(cps[0]);
  bunicode_grapheme_state state = {0};
  (void)bunicode_grapheme_break(&state, cps[0]);
  uint32_t previous = cps[0]; size_t n = 1;
  for (; n < length; n++) {
    bunicode_grapheme_state before = state;
    if (bunicode_grapheme_break(&state, cps[n])) break;
    switch (bunicode_grapheme_width_effect(previous, cps[n])) {
      case BU_WIDTH_IGNORE: state = before; break;
      case BU_WIDTH_UNCHANGED: previous = cps[n]; break;
      case BU_WIDTH_WIDE: width = 2; previous = cps[n]; break;
      case BU_WIDTH_NARROW: width = 1; previous = cps[n]; break;
    }
  }
  if (consumed) *consumed = n;
  return width;
}

const char *bunicode_utf8_next(const char *p, const char *end, uint32_t *cp) {
  *cp = 0;
  if ((end && p == end) || (!end && !*p)) return p;
  uint8_t first = (uint8_t)*p;
  if (first < 0x80) { *cp = first; return p + 1; }
  unsigned length;
  uint32_t value, minimum;
  if (first >= 0xc2 && first <= 0xdf) { length = 2; value = first & 0x1f; minimum = 0x80; }
  else if (first >= 0xe0 && first <= 0xef) { length = 3; value = first & 0x0f; minimum = 0x800; }
  else if (first >= 0xf0 && first <= 0xf4) { length = 4; value = first & 7; minimum = 0x10000; }
  else goto invalid;
  for (unsigned i = 1; i < length; i++) {
    if (end && (size_t)(end - p) <= i) goto invalid;
    uint8_t next = (uint8_t)p[i];
    if ((next & 0xc0) != 0x80) goto invalid;
    value = (value << 6) | (next & 0x3f);
  }
  if (value < minimum || !valid(value)) goto invalid;
  *cp = value; return p + length;
invalid:
  *cp = 0xfffd; return p + 1;
}

int bunicode_str_width(const char *s, size_t length) {
  if (!length) return 0;
  const char *p = s, *end = s + length; int width = 0;
  while (p < end) {
    uint32_t cp; p = bunicode_utf8_next(p, end, &cp);
    int cells = bunicode_width(cp);
    if (width > INT_MAX - cells) return INT_MAX;
    width += cells;
  }
  return width;
}

size_t bunicode_str_take(const char *s, size_t length, int columns, int *used) {
  if (used) *used = 0;
  if (!length || columns < 0) return 0;
  const char *p = s, *end = s + length; int width = 0;
  while (p < end) {
    uint32_t cp; const char *next = bunicode_utf8_next(p, end, &cp);
    int cells = bunicode_width(cp);
    if (cells > columns - width) break;
    width += cells; p = next;
  }
  if (used) *used = width;
  return (size_t)(p - s);
}
size_t bunicode_utf8_put(uint32_t cp,char *out) {
  if(!out)return 0;
  if(!valid(cp))cp=0xfffd;
  if(cp<0x80){out[0]=(char)cp;return 1;}
  if(cp<0x800){out[0]=(char)(0xc0|(cp>>6));out[1]=(char)(0x80|(cp&63));return 2;}
  if(cp<0x10000){out[0]=(char)(0xe0|(cp>>12));out[1]=(char)(0x80|((cp>>6)&63));out[2]=(char)(0x80|(cp&63));return 3;}
  out[0]=(char)(0xf0|(cp>>18));out[1]=(char)(0x80|((cp>>12)&63));out[2]=(char)(0x80|((cp>>6)&63));out[3]=(char)(0x80|(cp&63));return 4;
}


uint8_t bunicode_word_properties(uint32_t cp) {
  if (!valid(cp)) return 0;
  return bunicode_word_pages[bunicode_word_page_index[cp >> 8]][cp & 255];
}
static unsigned wb(uint32_t cp) { return bunicode_word_properties(cp) & BU_WB_MASK; }
/* WB4 makes Extend/Format/ZWJ invisible to every later rule. */
static bool wb_ignored(unsigned c) { return c == BU_WB_EXTEND || c == BU_WB_FORMAT || c == BU_WB_ZWJ; }
static bool wb_newline(unsigned c) { return c == BU_WB_CR || c == BU_WB_LF || c == BU_WB_NEWLINE; }
static bool ahletter(unsigned c) { return c == BU_WB_ALETTER || c == BU_WB_HEBREW_LETTER; }
static bool midnumletq(unsigned c) { return c == BU_WB_MIDNUMLET || c == BU_WB_SINGLE_QUOTE; }

/* Effective class of the scalar ending just before i: WB4 skips ignorables
 * back to their base, whose index goes to *at (SIZE_MAX at start of text).
 * After start of text or a newline, which WB4 does not extend, an ignorable
 * run has no base and keeps its own class. */
static unsigned wb_before(const uint32_t *cps, size_t i, size_t *at) {
  size_t j = i;
  while (j > 0 && wb_ignored(wb(cps[j - 1]))) j--;
  if (j == i) {
    if (!i) { *at = SIZE_MAX; return BU_WB_OTHER; }
    *at = i - 1; return wb(cps[i - 1]);
  }
  if (j > 0 && !wb_newline(wb(cps[j - 1]))) { *at = j - 1; return wb(cps[j - 1]); }
  *at = j; return wb(cps[j]);
}
/* Effective class of the first non-ignorable scalar at or after i. */
static unsigned wb_after(const uint32_t *cps, size_t length, size_t i) {
  while (i < length && wb_ignored(wb(cps[i]))) i++;
  return i < length ? wb(cps[i]) : BU_WB_OTHER;
}

/* Boundary before cps[i], 0 < i < length. ri_odd: an odd number of effective
 * Regional_Indicators precede i since the last boundary (WB15/16). */
static bool word_break_at(const uint32_t *cps, size_t length, size_t i, bool ri_odd) {
  uint32_t left = cps[i - 1], right = cps[i];
  if (!valid(left) || !valid(right)) return true;
  unsigned rawa = wb(left), b = wb(right);
  if (rawa == BU_WB_CR && b == BU_WB_LF) return false; /* WB3 */
  if (wb_newline(rawa) || wb_newline(b)) return true; /* WB3a/3b */
  if (rawa == BU_WB_ZWJ && (bunicode_properties(right) & BU_PICTOGRAPHIC)) return false; /* WB3c */
  if (rawa == BU_WB_WSEGSPACE && b == BU_WB_WSEGSPACE) return false; /* WB3d */
  if (wb_ignored(b)) return false; /* WB4 */
  size_t at; unsigned a = wb_before(cps, i, &at);
  if (ahletter(a) && ahletter(b)) return false; /* WB5 */
  unsigned c = wb_after(cps, length, i + 1);
  if (ahletter(a) && (b == BU_WB_MIDLETTER || midnumletq(b)) && ahletter(c)) return false; /* WB6 */
  if (a == BU_WB_HEBREW_LETTER && b == BU_WB_SINGLE_QUOTE) return false; /* WB7a */
  if (a == BU_WB_HEBREW_LETTER && b == BU_WB_DOUBLE_QUOTE && c == BU_WB_HEBREW_LETTER) return false; /* WB7b */
  if (a == BU_WB_NUMERIC && b == BU_WB_NUMERIC) return false; /* WB8 */
  if (ahletter(a) && b == BU_WB_NUMERIC) return false; /* WB9 */
  if (a == BU_WB_NUMERIC && ahletter(b)) return false; /* WB10 */
  if (a == BU_WB_NUMERIC && (b == BU_WB_MIDNUM || midnumletq(b)) && c == BU_WB_NUMERIC) return false; /* WB12 */
  if (at != SIZE_MAX && at > 0) {
    size_t before; unsigned z = wb_before(cps, at, &before);
    if (ahletter(z) && (a == BU_WB_MIDLETTER || midnumletq(a)) && ahletter(b)) return false; /* WB7 */
    if (z == BU_WB_HEBREW_LETTER && a == BU_WB_DOUBLE_QUOTE && b == BU_WB_HEBREW_LETTER) return false; /* WB7c */
    if (z == BU_WB_NUMERIC && (a == BU_WB_MIDNUM || midnumletq(a)) && b == BU_WB_NUMERIC) return false; /* WB11 */
  }
  if (a == BU_WB_KATAKANA && b == BU_WB_KATAKANA) return false; /* WB13 */
  if ((ahletter(a) || a == BU_WB_NUMERIC || a == BU_WB_KATAKANA || a == BU_WB_EXTENDNUMLET)
      && b == BU_WB_EXTENDNUMLET) return false; /* WB13a */
  if (a == BU_WB_EXTENDNUMLET && (ahletter(b) || b == BU_WB_NUMERIC || b == BU_WB_KATAKANA)) return false; /* WB13b */
  if (a == BU_WB_RI && b == BU_WB_RI && ri_odd) return false; /* WB15/16 */
  return true; /* WB999 */
}

size_t bunicode_word_next(const uint32_t *cps, size_t length, size_t start) {
  if (start >= length) return start;
  /* At a boundary the RI count since the previous one is even, so parity
   * restarts here; carrying it forward keeps long flag runs linear. */
  bool ri_odd = valid(cps[start]) && wb(cps[start]) == BU_WB_RI;
  for (size_t i = start + 1; i < length; i++) {
    if (word_break_at(cps, length, i, ri_odd)) return i;
    unsigned c = wb(cps[i]);
    if (c == BU_WB_RI) ri_odd = !ri_odd;
    else if (!wb_ignored(c)) ri_odd = false;
  }
  return length;
}

bool bunicode_word_like(const uint32_t *cps, size_t from, size_t to) {
  for (size_t i = from; i < to; i++) {
    uint8_t p = bunicode_word_properties(cps[i]); unsigned c = p & BU_WB_MASK;
    if ((p & BU_WB_ALNUM) || ahletter(c) || c == BU_WB_NUMERIC || c == BU_WB_KATAKANA
        || c == BU_WB_EXTENDNUMLET) return true;
  }
  return false;
}

int bunicode_word_class(uint32_t cp) {
  if (cp == 0 || cp == ' ' || cp == '\t' || cp == 0xa0 || cp == 0x3000) return BU_CLASS_BLANK;
  uint8_t p = bunicode_word_properties(cp); unsigned c = p & BU_WB_MASK;
  if (c == BU_WB_WSEGSPACE || c == BU_WB_CR || c == BU_WB_LF || c == BU_WB_NEWLINE) return BU_CLASS_BLANK;
  /* Scripts written without spaces: each is a word of its own kind, so a
   * motion stops where the script changes, as in vim. */
  if (cp >= 0x3040 && cp <= 0x309f) return 0x3040;
  if (c == BU_WB_KATAKANA || (cp >= 0x30a0 && cp <= 0x30ff)) return 0x30a0;
  if (cp >= 0xac00 && cp <= 0xd7a3) return 0xac00;
  if ((cp >= 0x3400 && cp <= 0x4dbf) || (cp >= 0x4e00 && cp <= 0x9fff) || (cp >= 0xf900 && cp <= 0xfaff)
      || (cp >= 0x20000 && cp <= 0x3ffff)) return 0x4e00;
  /* Latin-1 pictographs (U+00A9, U+00AE) stay punctuation, as in vim. */
  if (cp > 0xff && (bunicode_properties(cp) & BU_PICTOGRAPHIC)) return BU_CLASS_EMOJI;
  /* Marks and joiners belong to the letter they follow. */
  if ((p & BU_WB_ALNUM) || ahletter(c) || c == BU_WB_NUMERIC || c == BU_WB_EXTENDNUMLET || c == BU_WB_EXTEND
      || c == BU_WB_ZWJ || c == BU_WB_FORMAT) return BU_CLASS_WORD;
  return BU_CLASS_PUNCT;
}
