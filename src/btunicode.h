/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/unicode/grapheme.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * SDK terminal profile, separate from the Unicode 16 string helper policy.
 */
#ifndef BOGGART_BTUNICODE_H
#define BOGGART_BTUNICODE_H
#include "bunicode.h"
#include "lgrapheme.h"
typedef struct {
  uint32_t previous;
  uint8_t machine;
  bool started;
} btunicode_state;
unsigned btunicode_width(uint32_t cp);
bool btunicode_break(btunicode_state *state, uint32_t cp);
/* btunicode_break between two scalars, for a cluster that is only previous. */
bool btunicode_boundary(uint32_t previous, uint32_t cp);
/* How many of the scalars print as a cell of their own: each has a width, set in
 * widths, and all but the first do not join the one before. The first is only
 * asked for its width. */
size_t btunicode_apart(const uint32_t *cps, size_t count, uint8_t *widths);
bool btunicode_pictographic(uint32_t cp);
bunicode_width_effect btunicode_effect(uint32_t previous, uint32_t cp);
/* Plain UTF-8 text, not VT cursor/escape interpretation. C0/DEL have no width;
 * malformed bytes each replace with U+FFFD. Mode and retention match printing.
 * Width saturates at INT_MAX. take never cuts an effective cluster. */
int btunicode_text_width(const char *text,size_t length,bool grapheme);
size_t btunicode_text_take(const char *text,size_t length,int columns,bool grapheme,int *used);
typedef struct {
  unsigned width;
  size_t length;
  char text[LG_LIMIT*4];
} btunicode_text_cluster;
/* Consume one effective cluster, copying exactly the native retained UTF-8.
 * Ignored/over-cap source bytes are consumed but not copied. A leading ignored
 * scalar consumes bytes with width/length zero. No allocations; empty => 0. */
size_t btunicode_text_next(const char *text,size_t length,bool grapheme,btunicode_text_cluster *out);
#endif
