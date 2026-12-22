/* Original optional parse/grid benchmark (BMUX-11). Neither product links it.
 * Built twice from this one file, against the native core and against the
 * pinned libghostty-vt, so both sides run the same loop, chunking, geometry,
 * history limit and clocks; only the feed call differs. */
#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE 1
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <time.h>
#ifdef BMUX_GHOSTTY
#include <ghostty/vt.h>
typedef GhosttyTerminal terminal;
#else
#include "bterm_internal.h"
typedef bterm *terminal;
#endif
#define MAX_CORPUS (64u * 1024u * 1024u)
#define MAX_SAMPLES 1000u
static void die(const char *why) { fprintf(stderr, "parse bench: %s\n", why); exit(2); }
static unsigned number(const char *s, unsigned max) {
  char *end; if (!s[0] || s[0] < '0' || s[0] > '9') die("invalid number");
  unsigned long n = strtoul(s, &end, 10);
  if (*end || !n || n > max) die("number out of range"); return (unsigned)n;
}
static uint64_t ns(clockid_t id) {
  struct timespec t; if (clock_gettime(id, &t)) die("clock failed");
  return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
}
static uint64_t digest;
static void hash(uint64_t v) { for (unsigned i = 0; i < 8; i++) { digest ^= (v >> (i * 8)) & 255; digest *= UINT64_C(1099511628211); } }
#ifdef BMUX_GHOSTTY
static void success(GhosttyResult r) { if (r != GHOSTTY_SUCCESS) die("SDK call failed"); }
static terminal create(unsigned cols, unsigned rows) {
  terminal t; success(ghostty_terminal_new(NULL, &t, (uint16_t)cols, (uint16_t)rows));
  size_t history = 2000; success(ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &history));
  /* The native core starts with grapheme clustering (mode 2027) on. */
  ghostty_terminal_vt_write(t, (const uint8_t *)"\033[?2027h", 8); return t;
}
static void feed(terminal t, const uint8_t *p, size_t n) { ghostty_terminal_vt_write(t, p, n); }
static void destroy(terminal t) { ghostty_terminal_free(t); }
static uint32_t color(GhosttyStyleColor c) {
  if (c.tag == GHOSTTY_STYLE_COLOR_NONE) return 0;
  if (c.tag == GHOSTTY_STYLE_COLOR_PALETTE) return 0x01000000u | c.value.palette;
  return 0x02000000u | ((uint32_t)c.value.rgb.r << 16) | ((uint32_t)c.value.rgb.g << 8) | c.value.rgb.b;
}
/* Visible text, widths, colours and cursor: enough to show both sides did the
 * same work. The differential suite is the cell-exact check. */
static uint64_t state(terminal t) {
  uint16_t cols, rows, x, y;
  success(ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_COLS, &cols)); success(ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_ROWS, &rows));
  success(ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x)); success(ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y));
  digest = UINT64_C(14695981039346656037); hash(x); hash(y);
  for (uint16_t r = 0; r < rows; r++) for (uint16_t c = 0; c < cols; c++) {
    GhosttyPoint p = {0}; p.tag = GHOSTTY_POINT_TAG_ACTIVE; p.value.coordinate.x = c; p.value.coordinate.y = r;
    GhosttyGridRef ref; GhosttyCell cell; GhosttyCellWide wide;
    success(ghostty_terminal_grid_ref(t, p, &ref)); success(ghostty_grid_ref_cell(&ref, &cell));
    success(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide));
    hash(wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ? 0 : 1);
    GhosttyStyle s = GHOSTTY_INIT_SIZED(GhosttyStyle); success(ghostty_grid_ref_style(&ref, &s));
    hash(color(s.fg_color)); hash(color(s.bg_color));
    uint32_t cps[65]; size_t n; success(ghostty_grid_ref_graphemes(&ref, cps, 65, &n));
    hash(n); for (size_t i = 0; i < n; i++) hash(cps[i]);
  }
  return digest;
}
#else
static terminal create(unsigned cols, unsigned rows) {
  terminal t = bterm_create(cols, rows, 2000, NULL, NULL); if (!t) die("native create failed"); return t;
}
static void feed(terminal t, const uint8_t *p, size_t n) { if (!bterm_feed(t, p, n)) die("native feed failed"); }
static void destroy(terminal t) { bterm_destroy(t); }
static uint64_t state(terminal t) {
  const lpage_screen *s = bterm_screen(t); bterm_status status = bterm_state(t);
  size_t cols = lpage_columns(s), rows = lpage_rows(s);
  digest = UINT64_C(14695981039346656037); hash(status.x); hash(status.y);
  for (size_t y = 0; y < rows; y++) {
    const lpage_row *row = lpage_visible(s, y);
    for (size_t x = 0; x < cols; x++) {
      const lpage_cell *c = &row->cells[x]; hash(c->width);
      const lpage_style *style = bterm_style(t, c->style); hash(style->fg); hash(style->bg);
      lgrapheme_value g = lpage_grapheme(s, c); hash(g.length);
      for (size_t i = 0; i < g.length; i++) hash(g.codepoints[i]);
    }
  }
  return digest;
}
#endif
int main(int argc, char **argv) {
  if (argc != 8) die("usage: samples warmups cols rows chunk corpus-file label");
  unsigned samples = number(argv[1], MAX_SAMPLES), warmups = number(argv[2], 100);
  unsigned cols = number(argv[3], 4096), rows = number(argv[4], 4096), chunk = number(argv[5], 1u << 24);
  FILE *f = fopen(argv[6], "rb"); if (!f || fseek(f, 0, SEEK_END)) die("corpus read failed");
  long length = ftell(f); if (length <= 0 || (unsigned long)length > MAX_CORPUS || fseek(f, 0, SEEK_SET)) die("corpus size out of range");
  uint8_t *corpus = malloc((size_t)length);
  if (!corpus || fread(corpus, 1, (size_t)length, f) != (size_t)length) die("corpus read failed"); fclose(f);
  /* One untimed run checks the end state; a parse that stops early would
   * otherwise look fast. */
  terminal t = create(cols, rows);
  for (size_t at = 0; at < (size_t)length; at += chunk) feed(t, corpus + at, (size_t)length - at < chunk ? (size_t)length - at : chunk);
  uint64_t end_state = state(t); destroy(t);
  printf("{\"label\":\"%s\",\"bytes\":%ld,\"state\":\"%016llx\",\"samples\":[", argv[7], length, (unsigned long long)end_state);
  for (unsigned sample = 0; sample < warmups + samples; sample++) {
    t = create(cols, rows);
    /* Thread CPU time is the primary clock: the parse is CPU-bound and the
     * wall clock on a shared machine mostly measures other work. */
    uint64_t cpu0 = ns(CLOCK_THREAD_CPUTIME_ID), wall0 = ns(CLOCK_MONOTONIC);
    for (size_t at = 0; at < (size_t)length; at += chunk) feed(t, corpus + at, (size_t)length - at < chunk ? (size_t)length - at : chunk);
    uint64_t cpu = ns(CLOCK_THREAD_CPUTIME_ID) - cpu0, wall = ns(CLOCK_MONOTONIC) - wall0;
    destroy(t);
    if (sample >= warmups) printf("%s{\"cpu_ns\":%llu,\"wall_ns\":%llu}", sample > warmups ? "," : "", (unsigned long long)cpu, (unsigned long long)wall);
  }
  printf("]}\n"); free(corpus); return 0;
}
