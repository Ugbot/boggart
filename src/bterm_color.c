/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/osc/parsers/color.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/color.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * Adaptation: colours a program sets are kept apart from the ones the host
 * draws with. Cells keep the index the program wrote; bterm_drawn_style
 * replaces it on the way out, so no renderer needs to know about OSC 4.
 *
 * OSC 4 and 104 (the 256-colour palette) and OSC 10, 11, 12, 110, 111, 112
 * (foreground, background, cursor). OSC 5 and 13-19 are recognised and do
 * nothing: Ghostty does not implement them either.
 */
#include "bterm_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { SLOT_FOREGROUND = 256, SLOT_BACKGROUND, SLOT_CURSOR, SLOTS };
/* 0 means unset, otherwise LP_COLOR_RGB | rgb. */
struct bt_colors { uint32_t host[SLOTS], program[SLOTS]; };

static bt_colors *colors(bterm *t) {
  if (!t->colors) t->colors = calloc(1, sizeof *t->colors);
  return t->colors;
}
static uint32_t rgb(unsigned r, unsigned g, unsigned b) { return LP_COLOR_RGB | r << 16 | g << 8 | b; }
/* The xterm palette, for an index neither the program nor the host set. */
static uint32_t standard(unsigned i) {
  static const uint32_t ansi[16] = {0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
    0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff};
  static const uint8_t cube[] = {0, 95, 135, 175, 215, 255};
  if (i < 16) return LP_COLOR_RGB | ansi[i];
  if (i >= 232) { unsigned v = 8 + (i - 232) * 10; return rgb(v, v, v); }
  i -= 16; return rgb(cube[i / 36], cube[i / 6 % 6], cube[i % 6]);
}
static uint32_t current(const bterm *t, unsigned slot) {
  const bt_colors *c = t->colors;
  if (c && c->program[slot]) return c->program[slot];
  if (c && c->host[slot]) return c->host[slot];
  if (slot < 256) return standard(slot);
  return slot == SLOT_CURSOR ? current(t, SLOT_FOREGROUND) : 0;
}
static void set(bterm *t, unsigned slot, uint32_t value) {
  if (!value && !t->colors) return;
  bt_colors *c = colors(t);
  if (!c) return; /* Colour pressure cannot freeze output. */
  if (c->program[slot] == value) return;
  c->program[slot] = value;
  if (slot != SLOT_CURSOR) t->colors_changed = true;
}
/* One to four hex digits, scaled so that the largest value is 255. */
static bool channel(const uint8_t *s, size_t n, unsigned *out) {
  unsigned v = 0;
  if (!n || n > 4) return false;
  for (size_t i = 0; i < n; i++) {
    uint8_t c = s[i];
    unsigned d = c >= '0' && c <= '9' ? c - '0' : (c | 32) >= 'a' && (c | 32) <= 'f' ? (c | 32) - 'a' + 10u : 16u;
    if (d > 15) return false;
    v = v << 4 | d;
  }
  *out = v * 255 / ((1u << 4 * n) - 1); return true;
}
/* #rgb to #rrrrggggbbbb, rgb:r/g/b with one to four digits each, and the plain
 * names. Ghostty also takes X11's 700 other names and rgbi:. */
static uint32_t specification(bosc_slice s) {
  static const struct { const char *name; uint32_t value; } names[] = {{"black", 0}, {"white", 0xffffff}, {"red", 0xff0000},
    {"green", 0x00ff00}, {"blue", 0x0000ff}, {"yellow", 0xffff00}, {"cyan", 0x00ffff}, {"magenta", 0xff00ff},
    {"gray", 0xbebebe}, {"grey", 0xbebebe}};
  while (s.length && (*s.data == ' ' || *s.data == '\t')) { s.data++; s.length--; }
  while (s.length && (s.data[s.length - 1] == ' ' || s.data[s.length - 1] == '\t')) s.length--;
  unsigned v[3];
  if (s.length && *s.data == '#') {
    size_t n = (s.length - 1) / 3;
    if ((s.length - 1) % 3) return 0;
    for (size_t i = 0; i < 3; i++) if (!channel(s.data + 1 + i * n, n, &v[i])) return 0;
    return rgb(v[0], v[1], v[2]);
  }
  for (size_t i = 0; i < sizeof names / sizeof *names; i++)
    if (strlen(names[i].name) == s.length && !memcmp(names[i].name, s.data, s.length)) return LP_COLOR_RGB | names[i].value;
  if (s.length < 9 || memcmp(s.data, "rgb:", 4)) return 0;
  size_t at = 4;
  for (size_t i = 0; i < 3; i++) {
    size_t end = at; while (end < s.length && s.data[end] != '/') end++;
    if ((i < 2) != (end < s.length) || !channel(s.data + at, end - at, &v[i])) return 0;
    at = end + 1;
  }
  return rgb(v[0], v[1], v[2]);
}
/* The next field that is not empty. */
static bool field(bosc_slice *s, bosc_slice *out) {
  while (s->length && *s->data == ';') { s->data++; s->length--; }
  if (!s->length) return false;
  size_t n = 0; while (n < s->length && s->data[n] != ';') n++;
  *out = (bosc_slice){s->data, n}; s->data += n; s->length -= n; return true;
}
static bool number(bosc_slice s, unsigned *out) {
  if (!s.length || s.length > 3) return false;
  unsigned v = 0;
  for (size_t i = 0; i < s.length; i++) { if (s.data[i] < '0' || s.data[i] > '9') return false; v = v * 10 + s.data[i] - '0'; }
  *out = v; return true;
}
/* A question is answered with the terminator it came with. One about the
 * foreground or background is left unanswered while nobody has said what they
 * are: a guess would send a program to the wrong theme. */
static void answer(bterm *t, unsigned slot, bool bel) {
  uint32_t v = current(t, slot);
  if (!v) return;
  unsigned r = v >> 16 & 255, g = v >> 8 & 255, b = v & 255;
  char name[16], reply[64];
  if (slot < 256) snprintf(name, sizeof name, "4;%u", slot); else snprintf(name, sizeof name, "%u", slot - SLOT_FOREGROUND + 10);
  int n = snprintf(reply, sizeof reply, "\033]%s;rgb:%04x/%04x/%04x%s", name, r * 257, g * 257, b * 257, bel ? "\a" : "\033\\");
  if (n > 0 && (size_t)n < sizeof reply) bt_reply(t, reply, (size_t)n);
}
static bool question(bosc_slice s) { return s.length == 1 && *s.data == '?'; }
bool bt_osc_color(bterm *t, const uint8_t *data, size_t length, bool bel) {
  size_t digits = 0; while (digits < length && data[digits] != ';') digits++;
  unsigned code;
  if (!number((bosc_slice){data, digits}, &code)) return false;
  bosc_slice rest = {data + digits, length - digits}, item, spec;
  if (code == 4) {
    /* A pair that cannot be read ends the list; what came before it stands. */
    while (!t->failed && field(&rest, &item) && field(&rest, &spec)) {
      unsigned index; if (!number(item, &index) || index > 260) break;
      if (question(spec)) { if (index < 256) answer(t, index, bel); continue; }
      uint32_t value = specification(spec); if (!value) break;
      if (index < 256) set(t, index, value);
    }
    return true;
  }
  if (code >= 10 && code <= 19) {
    /* Each further value is for the next colour: 10;fg;bg;cursor. */
    for (unsigned slot = code - 10 + SLOT_FOREGROUND; !t->failed && slot < SLOTS && field(&rest, &spec); slot++) {
      if (question(spec)) { answer(t, slot, bel); continue; }
      uint32_t value = specification(spec); if (!value) break;
      set(t, slot, value);
    }
    return true;
  }
  if (code == 104) {
    bool any = false; unsigned index;
    while (field(&rest, &item)) { any = true; if (number(item, &index) && index < 256) set(t, index, 0); }
    if (!any) for (index = 0; index < 256; index++) set(t, index, 0);
    return true;
  }
  if (code >= 110 && code <= 119) {
    if (code <= 112 && !field(&rest, &item)) set(t, code - 110 + SLOT_FOREGROUND, 0);
    return true;
  }
  return code == 5 || code == 105;
}
void bt_colors_reset(bterm *t) {
  for (unsigned i = 0; t->colors && i < SLOTS; i++) set(t, i, 0);
}
/* Cells are cached by row revision, so a colour change is a change to every
 * row. Done once per feed: a theme script sets all 256 in one write. */
void bt_colors_flush(bterm *t) {
  if (!t->colors_changed) return;
  t->colors_changed = false;
  for (unsigned i = 0; i < 2; i++) if (t->buffers[i].screen) lpage_touch(t->buffers[i].screen);
}
void bterm_set_theme(bterm *t, const bterm_theme *theme) {
  bt_colors *c = colors(t);
  if (!c) return;
  for (unsigned i = 0; i < 16; i++) c->host[i] = theme->palette_set ? LP_COLOR_RGB | (theme->palette[i] & 0xffffff) : 0;
  c->host[SLOT_FOREGROUND] = LP_COLOR_RGB | (theme->foreground & 0xffffff);
  c->host[SLOT_BACKGROUND] = LP_COLOR_RGB | (theme->background & 0xffffff);
  c->host[SLOT_CURSOR] = LP_COLOR_RGB | (theme->cursor & 0xffffff);
}
uint32_t bt_cursor_color(const bterm *t) { return t->colors ? t->colors->program[SLOT_CURSOR] : 0; }
uint32_t bt_background_color(const bterm *t) { return t->colors ? t->colors->program[SLOT_BACKGROUND] : 0; }
static uint32_t drawn(const bt_colors *c, uint32_t value, unsigned unset, bool bold) {
  if (!value) return unset < SLOTS ? c->program[unset] : 0;
  if (!(value & LP_COLOR_INDEXED)) return value;
  unsigned index = value & 255;
  /* Renderers draw bold text in the bright half of the first 16. */
  uint32_t set_to = c->program[bold && index < 8 ? index + 8 : index];
  return set_to ? set_to : value;
}
lpage_style bterm_drawn_style(const bterm *t, uint32_t id) {
  const lpage_style *source = bterm_style(t, id);
  lpage_style style = source ? *source : (lpage_style){0, 0, 0, 0};
  if (!t->colors) return style;
  style.fg = drawn(t->colors, style.fg, SLOT_FOREGROUND, (style.attrs & LP_BOLD) != 0);
  style.bg = drawn(t->colors, style.bg, SLOT_BACKGROUND, false);
  style.underline = drawn(t->colors, style.underline, SLOTS, false);
  return style;
}
