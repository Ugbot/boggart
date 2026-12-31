#include "bterm.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
typedef struct { uint8_t bytes[16384]; size_t length, calls; bool fail; } replies;
static bool reply(void *ctx, const uint8_t *bytes, size_t length) {
  replies *r = ctx; r->calls++;
  if (r->fail || length > sizeof r->bytes - r->length) return false;
  memcpy(r->bytes + r->length, bytes, length); r->length += length; return true;
}
static void feed(bterm *t, const char *bytes) { CHECK(bterm_feed(t, (const uint8_t *)bytes, strlen(bytes))); }
static void row_text(bterm *t, size_t y, const char *expected) {
  const lpage_row *r = lpage_visible(bterm_screen(t), y);
  CHECK(r && strlen(expected) == r->columns);
  for (size_t x = 0; x < r->columns; x++) {
    uint32_t cp = r->cells[x].codepoint;
    if ((cp ? cp : ' ') != (uint8_t)expected[x]) {
      fprintf(stderr, "row %zu, column %zu: wanted '%s', got U+%04x\n", y, x, expected, cp);
      exit(1);
    }
  }
}
static void equal_style(const lpage_style *a, const lpage_style *b) {
  CHECK(a && b && a->fg == b->fg && a->bg == b->bg && a->underline == b->underline && a->attrs == b->attrs);
}
static void equal_row(bterm *a, bterm *b, const lpage_row *ra, const lpage_row *rb) {
  CHECK(ra && rb && ra->columns == rb->columns && ra->wrapped == rb->wrapped);
  for (size_t x = 0; x < ra->columns; x++) {
    const lpage_cell *ca = &ra->cells[x], *cb = &rb->cells[x];
    lgrapheme_value ga=lpage_grapheme(bterm_screen(a),ca),gb=lpage_grapheme(bterm_screen(b),cb);
    CHECK(ga.length==gb.length && (!ga.length || !memcmp(ga.codepoints,gb.codepoints,ga.length*sizeof(uint32_t))));
    CHECK(ca->width == cb->width && ca->flags == cb->flags && ca->hyperlink == cb->hyperlink);
    equal_style(bterm_style(a, ca->style), bterm_style(b, cb->style));
    const llink_value *la = bterm_link(a, ca->hyperlink), *lb = bterm_link(b, cb->hyperlink);
    CHECK((la != NULL) == (lb != NULL));
    if (la) CHECK(la->key_length == lb->key_length && la->uri_length == lb->uri_length
      && !memcmp(la->key, lb->key, la->key_length) && !memcmp(la->uri, lb->uri, la->uri_length));
  }
}
static void equal_terminal(bterm *a, bterm *b) {
  bterm_status sa = bterm_state(a), sb = bterm_state(b);
  CHECK(sa.x == sb.x && sa.y == sb.y && sa.top == sb.top && sa.bottom == sb.bottom && sa.modes == sb.modes);
  CHECK(sa.cursor_style == sb.cursor_style && sa.alternate == sb.alternate && sa.pending_wrap == sb.pending_wrap);
  equal_style(&sa.pen, &sb.pen);
  const lpage_screen *ga = bterm_screen(a), *gb = bterm_screen(b);
  CHECK(lpage_rows(ga) == lpage_rows(gb) && lpage_history_count(ga) == lpage_history_count(gb));
  for (size_t y = 0; y < lpage_rows(ga); y++) {
    equal_row(a, b, lpage_visible(ga, y), lpage_visible(gb, y));
    CHECK(lpage_dirty(ga, y) == lpage_dirty(gb, y));
  }
  for (size_t y = 0; y < lpage_history_count(ga); y++) equal_row(a, b, lpage_history(ga, y), lpage_history(gb, y));
}
static void basic(void) {
  bterm *t = bterm_create(5, 3, 4, NULL, NULL); CHECK(t);
  feed(t, "abcde"); row_text(t, 0, "abcde"); CHECK(bterm_state(t).pending_wrap && bterm_state(t).y == 0);
  feed(t, "f"); row_text(t, 1, "f    "); CHECK(lpage_visible(bterm_screen(t), 0)->wrapped);
  feed(t, "\r\n12345\r\n");
  CHECK(lpage_history_count(bterm_screen(t)) == 1);
  CHECK(lpage_history(bterm_screen(t), 0)->cells[0].codepoint == 'a');
  row_text(t, 0, "f    "); row_text(t, 1, "12345");
  CHECK(bterm_reset(t)); feed(t, "abcde\033[?7lfgh"); row_text(t, 0, "abcdh"); CHECK(bterm_state(t).pending_wrap);
  feed(t, "\033[H\033[?7hX\033[2;3HY\033[999;999HZ");
  row_text(t, 0, "Xbcdh"); row_text(t, 1, "  Y  "); row_text(t, 2, "    Z");
  feed(t, "\033[1;2;3H"); /* Invalid CUP is ignored. */
  row_text(t, 2, "    Z"); CHECK(bterm_state(t).y == 2);
  feed(t, "\033[?2J"); /* DECSED with nothing protected erases like ED. */
  row_text(t, 0, "     "); row_text(t, 2, "     "); CHECK(bterm_state(t).y == 2);
  feed(t, "\033[2J\033[H\033[4habcd\033[1;2HZ"); row_text(t, 0, "aZbcd");
  feed(t, "\033[4l\033[2P"); row_text(t, 0, "aZd  ");
  CHECK(bterm_reset(t)); feed(t, "abcde\033[1;2H\033[2@Q"); row_text(t, 0, "aQ bc");
  feed(t, "\033[2X"); row_text(t, 0, "aQ  c");
  feed(t, "\033[1K"); row_text(t, 0, "    c");
  feed(t, "\033[1;1HA\033[3b"); row_text(t, 0, "AAAAc");
  bterm_ack_damage(t); CHECK(!lpage_dirty(bterm_screen(t), 0));
  feed(t, "\033[2;1HB"); CHECK(lpage_dirty(bterm_screen(t), 1) && !lpage_dirty(bterm_screen(t), 0));
  feed(t, "\033[3J"); CHECK(!lpage_history_count(bterm_screen(t)));
  CHECK(bterm_reset(t)); feed(t, "\033[20hA\nB"); row_text(t, 0, "A    "); row_text(t, 1, "B    ");
  bterm_destroy(t);
}
static void regions(void) {
  bterm *t = bterm_create(5, 4, 10, NULL, NULL); CHECK(t);
  feed(t, "AAAAA\033[2;1HBBBBB\033[3;1HCCCCC\033[4;1HDDDDD\033[2;3r\033[3;1H\n");
  row_text(t, 0, "AAAAA"); row_text(t, 1, "CCCCC"); row_text(t, 2, "     "); row_text(t, 3, "DDDDD");
  CHECK(!lpage_history_count(bterm_screen(t)));
  feed(t, "\033[2;1H\033M"); row_text(t, 1, "     "); row_text(t, 2, "CCCCC");
  feed(t, "\033[?6hX\033[999;999HY"); row_text(t, 1, "X    "); row_text(t, 2, "CCCCY");
  CHECK(bterm_state(t).y == 2 && bterm_state(t).x == 4);
  feed(t, "\033[999AZ"); row_text(t, 1, "X   Z"); CHECK(bterm_state(t).y == 1);
  feed(t, "\033[?6l\033[4;1HX\nY"); row_text(t, 3, "XYDDD");
  feed(t, "\033[2;1H\033[L"); row_text(t, 1, "     "); row_text(t, 2, "X   Z"); row_text(t, 3, "XYDDD");
  feed(t, "\033[M"); row_text(t, 1, "X   Z"); row_text(t, 2, "     ");
  feed(t, "\033[4;2r"); CHECK(bterm_state(t).top == 1 && bterm_state(t).bottom == 2);
  feed(t, "\033[r"); CHECK(bterm_state(t).top == 0 && bterm_state(t).bottom == 3 && bterm_state(t).y == 0);
  bterm_destroy(t);
}
static void styles_and_saves(void) {
  bterm *t = bterm_create(12, 3, 2, NULL, NULL); CHECK(t);
  feed(t, "\033[1;2;3;4;5;7;8;9;53;31;104mA\033[38;5;200;48;2;1;2;3;58:2::4:5:6;4:3mB");
  const lpage_cell *a = lpage_get(bterm_screen(t), 0, 0), *b = lpage_get(bterm_screen(t), 0, 1);
  const lpage_style *sa = bterm_style(t, a->style), *sb = bterm_style(t, b->style);
  CHECK(sa->fg == (LP_COLOR_INDEXED | 1) && sa->bg == (LP_COLOR_INDEXED | 12));
  CHECK((sa->attrs & ~LP_UNDERLINE_MASK) == (LP_BOLD | LP_FAINT | LP_ITALIC | LP_BLINK | LP_INVERSE | LP_INVISIBLE | LP_STRIKE | LP_OVERLINE));
  CHECK(sb->fg == (LP_COLOR_INDEXED | 200) && sb->bg == (LP_COLOR_RGB | 0x010203));
  CHECK(sb->underline == (LP_COLOR_RGB | 0x040506) && (sb->attrs & LP_UNDERLINE_MASK) == (3u << LP_UNDERLINE_SHIFT));
  feed(t, "\033[22;23;24;25;27;28;29;55;39;49;59mC"); CHECK(lpage_get(bterm_screen(t), 0, 2)->style == 0);
  feed(t, "\033[38:2:7:8:9;48:5:12;4:5mD\033[38:2:1:2:3:4:5;4:2:3mE");
  bterm_status state = bterm_state(t);
  CHECK(state.pen.fg == (LP_COLOR_RGB | 0x070809) && state.pen.bg == (LP_COLOR_INDEXED | 12));
  CHECK((state.pen.attrs & LP_UNDERLINE_MASK) == (5u << LP_UNDERLINE_SHIFT));
  feed(t, "\033[38;2;257;258;259mF\0337\033[0m\033[3;4HG\0338H");
  CHECK(bterm_state(t).pen.fg == (LP_COLOR_RGB | 0x010203)); row_text(t, 0, "ABCDEFH     ");
  feed(t, "\033[44m\033[2K");
  for (size_t x = 0; x < 12; x++) {
    const lpage_style *s = bterm_style(t, lpage_get(bterm_screen(t), 0, x)->style);
    CHECK(s->bg == (LP_COLOR_INDEXED | 4) && !s->fg && !s->attrs);
  }
  uint32_t attrs = bterm_state(t).pen.attrs;
  feed(t, "\033[58:4:m"); CHECK(bterm_state(t).pen.attrs == attrs);
  bterm_destroy(t);
}
static void alternate_and_replies(void) {
  replies r = {0}; bterm *t = bterm_create(6, 3, 2, reply, &r); CHECK(t);
  feed(t, "normal\033[2;3H\033[32m\033[?1049hALT\r\n1\r\n2\r\n3");
  CHECK(bterm_state(t).alternate && !lpage_history_count(bterm_screen(t)));
  /* A repeated set clears the alternate screen again and saves into the
   * alternate screen's own slot, so the primary's save survives (xterm,
   * Ghostty; BMUX-23). */
  feed(t, "\033[?1049h"); row_text(t, 2, "      ");
  feed(t, "\033[?1049l"); row_text(t, 0, "normal"); CHECK(!bterm_state(t).alternate);
  CHECK(bterm_state(t).x == 2 && bterm_state(t).y == 1 && bterm_state(t).pen.fg == (LP_COLOR_INDEXED | 2));
  feed(t, "\033[?47h\0337\033[3;1H3\0338\033[?47l\033[?47h"); row_text(t, 2, "3     ");
  feed(t, "\033[?1047l\033[?47h"); row_text(t, 2, "      ");
  feed(t, "\033[?47l\033[?1048h\033[H\033[?1048l"); CHECK(bterm_state(t).x == 2 && bterm_state(t).y == 1);
  feed(t, "\033[c\033[>c\033[5n\033[6n\033[?6n\033[2;3r\033[?6h\033[6n");
  const char *expected = "\033[?62;4;22c\033[>0;1;0c\033[0n\033[2;3R\033[?2;3R\033[1;1R";
  CHECK(r.length == strlen(expected) && !memcmp(r.bytes, expected, r.length));
  feed(t, "\033[?1;25;1004;2004h\033=\033[5 q");
  CHECK((bterm_state(t).modes & (BT_APP_CURSOR | BT_CURSOR_VISIBLE | BT_FOCUS | BT_BRACKETED_PASTE | BT_APP_KEYPAD))
    == (BT_APP_CURSOR | BT_CURSOR_VISIBLE | BT_FOCUS | BT_BRACKETED_PASTE | BT_APP_KEYPAD));
  CHECK(bterm_state(t).cursor_style == 5);
  r.fail = true; CHECK(!bterm_feed(t, (const uint8_t *)"\033[6nX", 5));
  size_t calls = r.calls; CHECK(!bterm_feed(t, (const uint8_t *)"X", 1) && r.calls == calls);
  CHECK(bterm_reset(t)); row_text(t, 0, "      ");
  r.fail = false; feed(t, "\033[6n"); CHECK(r.calls == calls + 1);
  feed(t, "\033[?1049hX\033cY"); CHECK(!bterm_state(t).alternate); row_text(t, 0, "Y     ");
  bterm_destroy(t);
}
static void tabs(void) {
  bterm *t = bterm_create(20, 2, 0, NULL, NULL); CHECK(t);
  feed(t, "A\tB\tC"); row_text(t, 0, "A       B       C   ");
  feed(t, "\033[Zx"); row_text(t, 0, "A       B       x   ");
  feed(t, "\033[3g\033[H\tY"); CHECK(bterm_state(t).x == 19);
  feed(t, "\033[1;4H\033H\033[H\tZ"); CHECK(lpage_get(bterm_screen(t), 0, 3)->codepoint == 'Z');
  feed(t, "\033[g\033[65535I"); CHECK(bterm_state(t).x == 19);
  bterm_destroy(t);
}
static void fragmentation(void) {
  static const char stream[] = "hello\r\n\033[38;2;2;3;4mworld\033[0m\r\n"
    "\xe2\x82\xac\xf0\x9f\x99\x82\033[2;4r\033[?6h\033[2;3HZ\033[?6l"
    "\033[?1049hALT\033[48:2::5:6:7m\033[2J\033[6n\033[?1049l\033[6n"
    "\033[r\033[H\033[2@X\033[2P\033[3b\033[5 q\033[?2004h\033[999:1:2m"
    "\033]0;ignored title\007\033Pignored data\033\\"
    "\033)0\016lqk\017\033P$qm\033\\\033P+q544E\033\\\033_Gi=1;AAAA\033\\\033[1\"qP\033[0\"q\033[?1K"
    "\033]8;id=explicit;https://example.com/%C3%A9\aLINK\033]8;;\a"
    "\033]8;;https://implicit.com\aAB\033[2@\033[1P\033]8;;\a\xff\xe2";
  replies full_reply = {0}; bterm *full = bterm_create(9, 4, 3, reply, &full_reply); CHECK(full);
  CHECK(bterm_feed(full, (const uint8_t *)stream, sizeof stream - 1) && bterm_finish(full));
  for (size_t chunk = 1; chunk <= 17; chunk++) {
    replies r = {0}; bterm *t = bterm_create(9, 4, 3, reply, &r); CHECK(t);
    for (size_t offset = 0; offset < sizeof stream - 1; offset += chunk) {
      size_t n = sizeof stream - 1 - offset; if (n > chunk) n = chunk;
      CHECK(bterm_feed(t, (const uint8_t *)stream + offset, n));
    }
    CHECK(bterm_finish(t)); equal_terminal(full, t);
    CHECK(r.length == full_reply.length && !memcmp(r.bytes, full_reply.bytes, r.length));
    bterm_destroy(t);
  }
  bterm_destroy(full);
}
static void adversarial(void) {
  uint8_t bytes[131072]; uint32_t random = 0x72534;
  for (size_t i = 0; i < sizeof bytes; i++) {
    random ^= random << 13; random ^= random >> 17; random ^= random << 5;
    bytes[i] = (uint8_t)random;
  }
  bterm *a = bterm_create(13, 7, 17, NULL, NULL), *b = bterm_create(13, 7, 17, NULL, NULL);
  CHECK(a && b && bterm_feed(a, bytes, sizeof bytes) && bterm_finish(a));
  for (size_t i = 0; i < sizeof bytes; i++) CHECK(bterm_feed(b, bytes + i, 1));
  CHECK(bterm_finish(b)); equal_terminal(a, b);
  /* Returning through reset also releases history and non-default cell styles. */
  CHECK(bterm_reset(a) && bterm_reset(b)); equal_terminal(a, b);
  CHECK(lpage_usage(bterm_screen(a)).styles == 1);
  /* The same noise inside side margins drives the cell-by-cell rectangle
   * path through wide glyphs, graphemes, links and styles. */
  static const char margins[] = "\033[?69h\033[3;9s";
  CHECK(bterm_feed(a, (const uint8_t *)margins, sizeof margins - 1) && bterm_feed(a, bytes, sizeof bytes) && bterm_finish(a));
  CHECK(bterm_feed(b, (const uint8_t *)margins, sizeof margins - 1));
  for (size_t i = 0; i < sizeof bytes; i++) CHECK(bterm_feed(b, bytes + i, 1));
  CHECK(bterm_finish(b)); equal_terminal(a, b);
  bterm_destroy(a); bterm_destroy(b);
}
static void expect_replies(replies *r, const char *expected) {
  if (r->length != strlen(expected) || memcmp(r->bytes, expected, r->length)) {
    fprintf(stderr, "replies: wanted '%s', got '%.*s'\n", expected + 1, (int)r->length - 1, r->bytes + 1);
    exit(1);
  }
  r->length = 0;
}
/* BMUX-322: DEC 2026, general DECRQM and XTWINOPS reports. */
static void reports(void) {
  replies r = {0}; bterm *t = bterm_create(10, 5, 0, reply, &r); CHECK(t);
  feed(t, "\033[?2026$p\033[?2026h\033[?2026$p\033[?1049$p\033[4$p\033[4h\033[4$p\033[?9999$p\033[?2027$p\033[?1006h\033[?1006$p");
  expect_replies(&r, "\033[?2026;2$y\033[?2026;1$y\033[?1049;2$y\033[4;2$y\033[4;1$y\033[?9999;0$y\033[?2027;1$y\033[?1006;1$y");
  CHECK(bterm_state(t).modes & BT_SYNC);
  feed(t, "\033[?2026l"); CHECK(!(bterm_state(t).modes & BT_SYNC));
  feed(t, "\033[?2026h\033c"); CHECK(!(bterm_state(t).modes & BT_SYNC)); /* RIS ends a frame */
  feed(t, "\033[18t\033[19t\033[14t\033[16t\033[21t\033[22;0t\033[23;0t");
  expect_replies(&r, "\033[8;5;10t\033[9;5;10t"); /* no pixel size yet, no title report */
  bterm_set_cell_size(t, 8, 16); feed(t, "\033[14t\033[16t");
  expect_replies(&r, "\033[4;80;80t\033[6;16;8t");
  bterm_destroy(t);
}
/* BMUX-322: DECLRMM/DECSLRM. Expected grids follow xterm and the pinned
 * Ghostty Terminal tests (scrollUp/insertLines/insertBlanks with left/right
 * scroll regions). */
static void side_margins(void) {
  replies r = {0}; bterm *t = bterm_create(10, 5, 0, reply, &r); CHECK(t);
  feed(t, "\033[2;4sX"); CHECK(bterm_state(t).left == 0 && bterm_state(t).right == 9);
  feed(t, "\033[H\033[2;4s"); row_text(t, 0, "X         "); /* without 69, params make CSI s a no-op */
  feed(t, "ABC123\r\nDEF456\r\nGHI789\033[?69h\033[2;4s");
  CHECK(bterm_state(t).left == 1 && bterm_state(t).right == 3 && bterm_state(t).x == 0 && bterm_state(t).y == 0);
  feed(t, "\033[2;2H\033[S");
  row_text(t, 0, "AEF423    "); row_text(t, 1, "DHI756    "); row_text(t, 2, "G   89    ");
  feed(t, "\033[?69l"); CHECK(bterm_state(t).left == 0 && bterm_state(t).right == 9);

  CHECK(bterm_reset(t));
  feed(t, "\033[?69h\033[3;5s\033[1;3HABCDE");
  row_text(t, 0, "  ABC     "); row_text(t, 1, "  DE      ");
  CHECK(!lpage_visible(bterm_screen(t), 0)->wrapped); /* a margin wrap does not join rows */
  feed(t, "\r"); CHECK(bterm_state(t).x == 2);
  feed(t, "\033[2;1H\r"); CHECK(bterm_state(t).x == 0); /* left of the margin: column 0 */
  /* CUB ignores the left margin: without reverse wrap Ghostty's cursorLeft
   * stops only at column 0 (the BMUX-23 differential holds us to it). */
  feed(t, "\033[2;9H\033[9D"); CHECK(bterm_state(t).x == 0);
  feed(t, "\033[9C"); CHECK(bterm_state(t).x == 4);
  feed(t, "\033[2;9H\033[9C"); CHECK(bterm_state(t).x == 9); /* CUF beyond the right margin: screen edge */
  feed(t, "\033[?6h\033[1;1H\033[6n\033[1;9H"); expect_replies(&r, "\033[1;1R");
  CHECK(bterm_state(t).x == 4 && bterm_state(t).y == 0); /* origin CUP clamps to the margin */

  CHECK(bterm_reset(t));
  feed(t, "0123456789\033[?69h\033[3;6s\033[1;4H\033[2@"); row_text(t, 0, "012  36789");
  feed(t, "\033[1P"); row_text(t, 0, "012 3 6789");
  feed(t, "\033[1;8H\033[@"); row_text(t, 0, "012 3 6789"); /* outside the margins */

  CHECK(bterm_reset(t));
  feed(t, "AAAAAAAAAA\r\nBBBBBBBBBB\r\nCCCCCCCCCC\033[?69h\033[2;4s\033[1;3H\033[L");
  row_text(t, 0, "A   AAAAAA"); row_text(t, 1, "BAAABBBBBB"); row_text(t, 2, "CBBBCCCCCC"); row_text(t, 3, " CCC      ");
  CHECK(bterm_state(t).x == 1);
  feed(t, "\033[M"); row_text(t, 0, "AAAAAAAAAA"); row_text(t, 3, "          ");
  feed(t, "\033[5;3H\n"); row_text(t, 0, "ABBBAAAAAA"); /* IND at the bottom scrolls only the margins */
  CHECK(bterm_state(t).y == 4);
  feed(t, "\033[5;8H\n"); row_text(t, 0, "ABBBAAAAAA"); CHECK(bterm_state(t).y == 4);

  /* A wide glyph that would straddle the right margin wraps inside it. */
  CHECK(bterm_reset(t));
  feed(t, "\033[?69h\033[2;4s\033[1;4H\xe4\xb8\x80");
  CHECK(bterm_state(t).y == 1 && lpage_get(bterm_screen(t), 1, 1)->width == 2);
  bterm_destroy(t);
}
/* A cell's codepoint, for glyphs the ASCII row_text cannot spell. */
static uint32_t cell(bterm *t, size_t y, size_t x) { return lpage_get(bterm_screen(t), y, x)->codepoint; }
static void replied(replies *r, const char *expected) {
  if (r->length != strlen(expected) || memcmp(r->bytes, expected, r->length)) {
    fprintf(stderr, "reply: wanted '%s', got '%.*s'\n", expected + 1, (int)r->length, r->bytes);
    exit(1);
  }
  r->length = 0;
}
/* BMUX-321: charset designation, DECSTR, selective erase, DCS and APC.
 * Expected values follow the pinned Ghostty (charsets.zig, Terminal.zig
 * softReset/eraseLine, dcs.zig DECRQSS) behaviour. */
static void charsets(void) {
  bterm *t = bterm_create(8, 3, 0, NULL, NULL); CHECK(t);
  /* G0 = DEC Special Graphics: the box-drawing line every curses app draws. */
  feed(t, "\033(0lqkx~\033(Blq");
  CHECK(cell(t, 0, 0) == 0x250C && cell(t, 0, 1) == 0x2500 && cell(t, 0, 2) == 0x2510);
  CHECK(cell(t, 0, 3) == 0x2502 && cell(t, 0, 4) == 0x00B7 && cell(t, 0, 5) == 'l' && cell(t, 0, 6) == 'q');
  /* G1 via SO/SI; characters outside 0x60-0x7e and above 0xff pass through. */
  feed(t, "\r\n\033)0\016aA\xc3\xa9\017a");
  CHECK(cell(t, 1, 0) == 0x2592 && cell(t, 1, 1) == 'A' && cell(t, 1, 2) == 0xe9 && cell(t, 1, 3) == 'a');
  /* SS2 maps exactly one character; UK maps only '#'. LS2 locks G2 into GL. */
  feed(t, "\r\n\033*0\033Njj\033+A\033O##\033n" "j\033(B\017");
  CHECK(cell(t, 2, 0) == 0x2518 && cell(t, 2, 1) == 'j' && cell(t, 2, 2) == 0xa3 && cell(t, 2, 3) == '#');
  CHECK(cell(t, 2, 4) == 0x2518);
  feed(t, "\033[3;1H\033(0\0337\033(B\0338q\033(Bq");
  CHECK(cell(t, 2, 0) == 0x2500 && cell(t, 2, 1) == 'q'); /* DECSC/DECRC carry the designation. */
  feed(t, "\033(0\033cq"); CHECK(cell(t, 0, 0) == 'q'); /* RIS restores UTF-8. */
  /* Unknown designations and 96-set intermediates are ignored. */
  feed(t, "\033(Zq\033-0q"); CHECK(cell(t, 0, 1) == 'q' && cell(t, 0, 2) == 'q');
  bterm_destroy(t);
}
static void soft_reset(void) {
  replies r = {0}; bterm *t = bterm_create(10, 5, 0, reply, &r); CHECK(t);
  feed(t, "hello\033[2;3H\0337\033[4h\033[?6h\033[?7l\033[?25l\033[?1h\033=\033[?69h\033[2;4s\033[2;4r");
  feed(t, "\033[1;31m\033[1\"q\033(0\033[>4;2m\033[5 q");
  CHECK(bterm_state(t).modes & BT_ORIGIN);
  size_t x = bterm_state(t).x, y = bterm_state(t).y;
  feed(t, "\033[!p");
  bterm_status s = bterm_state(t);
  CHECK(s.x == x && s.y == y); row_text(t, 0, "hello     "); /* screen and cursor kept */
  CHECK(s.modes == (BT_AUTOWRAP | BT_CURSOR_VISIBLE | BT_GRAPHEME));
  CHECK(s.top == 0 && s.bottom == 4 && s.left == 0 && s.right == 9 && s.cursor_style == 0);
  CHECK(!s.pen.fg && !s.pen.attrs && !bterm_input_state(t).modify_other_keys_2);
  feed(t, "\033[5;1Hq"); CHECK(cell(t, 4, 0) == 'q' && !lpage_get(bterm_screen(t), 4, 0)->flags);
  /* The save made before DECSTR is gone: DECRC goes home with defaults. */
  feed(t, "\033[1m\0338"); CHECK(bterm_state(t).x == 0 && bterm_state(t).y == 0 && !bterm_state(t).pen.attrs);
  /* Modes DECSTR does not cover are left alone. */
  feed(t, "\033[?2004h\033[!p"); CHECK(bterm_state(t).modes & BT_BRACKETED_PASTE);
  CHECK(!r.length);
  bterm_destroy(t);
}
static void selective_erase(void) {
  bterm *t = bterm_create(6, 3, 0, NULL, NULL); CHECK(t);
  /* DECSCA-protected cells survive DECSEL/DECSED but not plain EL/ED. */
  feed(t, "ab\033[1\"qCD\033[2\"qef\033[?2K"); row_text(t, 0, "  CD  ");
  CHECK(lpage_get(bterm_screen(t), 0, 2)->flags & LP_CELL_PROTECTED);
  feed(t, "\033[2K"); row_text(t, 0, "      ");
  feed(t, "\033[H\033[1\"q\xe4\xb8\x80\033[0\"qxyz\033[2;1Hrow2\033[1;4H\033[?J");
  row_text(t, 1, "      "); CHECK(cell(t, 0, 0) == 0x4e00 && cell(t, 0, 2) == 'x' && cell(t, 0, 3) == 0);
  CHECK(lpage_get(bterm_screen(t), 0, 1)->flags & LP_CELL_PROTECTED); /* the wide tail stays too */
  feed(t, "\033[1;6H\033[?1K"); CHECK(cell(t, 0, 0) == 0x4e00 && cell(t, 0, 2) == 0);
  feed(t, "\033[J"); CHECK(cell(t, 0, 0) == 0x4e00); /* ED 0 from column 6 leaves column 1 */
  feed(t, "\033[2J"); CHECK(cell(t, 0, 0) == 0);
  /* ISO (SPA/EPA) protection also guards ED, EL and ECH, even after EPA. */
  feed(t, "\033[H\033VAB\033Wcd\033[1;1H\033[6X"); row_text(t, 0, "AB    ");
  feed(t, "\033[2K\033[2J"); row_text(t, 0, "AB    ");
  /* A DECSCA after it returns ED/EL to plain erasure; so does DECSTR. */
  feed(t, "\033[0\"q\033[1\"q\033[0\"q\033[2K"); row_text(t, 0, "      ");
  feed(t, "\033VZ\033W\033[!p\033[2K"); row_text(t, 0, "      ");
  bterm_destroy(t);
}
static void dcs_requests(void) {
  replies r = {0}; bterm *t = bterm_create(10, 5, 0, reply, &r); CHECK(t);
  feed(t, "\033P$qm\033\\"); replied(&r, "\033P1$r0m\033\\");
  feed(t, "\033[1;3;4:3;53;7;31;48;2;1;2;3m\033P$qm\033\\");
  replied(&r, "\033P1$r0;1;3;4:3;53;7;31;48:2::1:2:3m\033\\");
  feed(t, "\033[0;92;48;5;200m\033P$qm\033\\"); replied(&r, "\033P1$r0;92;48:5:200m\033\\");
  feed(t, "\033[0;38;5;9;44m\033P$qm\033\\"); replied(&r, "\033P1$r0;91;44m\033\\");
  feed(t, "\033P$q q\033\\\033[4 q\033P$q q\033\\"); replied(&r, "\033P1$r1 q\033\\\033P1$r4 q\033\\");
  feed(t, "\033[2;4r\033P$qr\033\\"); replied(&r, "\033P1$r2;4r\033\\");
  /* DECSLRM answers only with DECLRMM set; anything else is "invalid". */
  feed(t, "\033P$qs\033\\"); replied(&r, "\033P0$r\033\\");
  feed(t, "\033[?69h\033[3;7s\033P$qs\033\\"); replied(&r, "\033P1$r3;7s\033\\");
  feed(t, "\033P$q\"p\033\\\033P$q\033\\"); replied(&r, "\033P0$r\033\\\033P0$r\033\\");
  feed(t, "\033P$qmmm\033\\"); replied(&r, ""); /* over-long: dropped unanswered */
  /* XTGETTCAP: hex names, either case; unknown names get no reply. */
  feed(t, "\033P+q544e;436F;6E6F6E65;524742\033\\");
  replied(&r, "\033P1+r544E=787465726D2D323536636F6C6F72\033\\\033P1+r436F=323536\033\\\033P1+r524742\033\\");
  feed(t, "\033P+qzz;\033\\\033P1000p%begin\033\\\033Pq#0;2;0;0;0#0~~\033\\"); replied(&r, "");
  /* APC: a kitty graphics query is answered (BMUX-330) and leaves no cells;
   * any other APC string is consumed unanswered. */
  feed(t, "\033[H\033_Ga=q,i=1,s=1,v=1,f=24;AAAA\033\\X\033_ignored\x07still\033\\");
  CHECK(cell(t, 0, 0) == 'X' && cell(t, 0, 1) == 0); replied(&r, "\033_Gi=1;OK\033\\");
  feed(t, "\033_Ga=q,i=2;AAAA\033\\"); replied(&r, "\033_Gi=2;EINVAL:bad image size\033\\");
  bterm_destroy(t);
}
/* BMUX-341: ED 22 keeps what was on the screen, as far as the last used row. */
static void scroll_clear(void) {
  bterm *t = bterm_create(6, 4, 10, NULL, NULL); CHECK(t);
  feed(t, "\033[22J"); CHECK(lpage_history_count(bterm_screen(t)) == 0); /* nothing to keep */
  feed(t, "one\r\ntwo\033[22JX");
  CHECK(lpage_history_count(bterm_screen(t)) == 2 && lpage_history(bterm_screen(t), 1)->cells[0].codepoint == 't');
  row_text(t, 0, "X     "); /* the cursor's row left the screen, so it is home */
  feed(t, "\033[4;3H\033[22JY"); row_text(t, 0, "      "); row_text(t, 2, "  Y   "); /* its row moved up one */
  feed(t, "\033[?1049halt\033[22J"); CHECK(lpage_history_count(bterm_screen(t)) == 0); row_text(t, 0, "      ");
  bterm_destroy(t);
}
/* BMUX-23: what a fresh differential fuzz found where a wide glyph meets an edge. */
static void blank_at(bterm *t, size_t y, size_t x, const lpage_style *style) {
  const lpage_cell *c = lpage_get(bterm_screen(t), y, x);
  CHECK(!c->codepoint && c->width == 1 && !c->flags); equal_style(bterm_style(t, c->style), style);
}
static bool head_at(bterm *t, size_t y) {
  return lpage_get(bterm_screen(t), y, lpage_columns(bterm_screen(t)) - 1)->flags & LP_CELL_WIDE_HEAD;
}
static void glyphs_at_edges(void) {
  const lpage_style red = {LP_COLOR_INDEXED | 1, 0, 0, 0}, none = {0, 0, 0, 0};
  bterm *t = bterm_create(8, 3, 4, NULL, NULL); CHECK(t);
  /* Lines that move inside side margins cut a glyph lying across one. Each half
   * becomes a blank in the colours the glyph had, the one that moves too. */
  feed(t, "\033[31mZZ日\033[m"); equal_style(bterm_style(t, lpage_get(bterm_screen(t), 0, 2)->style), &red);
  feed(t, "\033[?69h\033[4s\033[42m\033[1;4H\033[L"); blank_at(t, 0, 2, &red); blank_at(t, 1, 3, &red);
  CHECK(bterm_style(t, lpage_get(bterm_screen(t), 0, 3)->style)->bg); /* the new line has the pen's background */
  feed(t, "\033c\033[31mZZ日\033[m\033[?69h\033[1;3s\033[L"); blank_at(t, 0, 3, &red); blank_at(t, 1, 2, &red); blank_at(t, 0, 2, &none);
  feed(t, "\033c\033[2;1H\033[31mZZ日\033[m\033[?69h\033[4s\033[1;4H\033[M"); blank_at(t, 1, 2, &red); blank_at(t, 0, 3, &red);
  feed(t, "\033c\033[1\"qZZ日\033[0\"q\033[?69h\033[4s\033[S"); CHECK(lpage_get(bterm_screen(t), 0, 2)->flags == LP_CELL_PROTECTED);
  /* A cluster goes with the glyph; the others on the line stay whole. */
  feed(t, "\033cé日❤️日\033[?69h\033[5s\033[2;5H\033[L");
  CHECK(lpage_get(bterm_screen(t), 0, 1)->width == 2 && lpage_usage(bterm_screen(t)).graphemes == 1);
  feed(t, "\033[1;5H\033[L"); CHECK(lpage_usage(bterm_screen(t)).graphemes == 0); blank_at(t, 0, 3, &none);
  /* The glyph a spacer head stands for moves when the region has the first columns. */
  feed(t, "\033c\033[1;8H日\033[?69h\033[3;5s\033[1;3H\033[L"); CHECK(head_at(t, 0));
  feed(t, "\033c\033[1;8H日\033[?69h\033[2;5s\033[1;2H\033[L"); CHECK(!head_at(t, 0));
  /* ECH and DCH on a glyph that wrapped take the spacer head above with it, and
   * leave one alone that belonged to another glyph. */
  feed(t, "\033c\033[2;8H日\033[3;1H\033[X"); CHECK(!head_at(t, 1));
  feed(t, "\033c\033[2;8H日\033[3;1H\033[P"); CHECK(!head_at(t, 1));
  feed(t, "\033c\033[2;8H日\033[3;1H\033[2K日\033[3;1H\033[X"); CHECK(!head_at(t, 1)); /* EL keeps the line joined */
  feed(t, "\033c\033[2;8H日\033[3;1H\033[L日\033[3;1H\033[X"); CHECK(head_at(t, 1));
  feed(t, "\033c\033[2;8H日\033[3;1H\033[L日\033[3;1H\033[P"); CHECK(head_at(t, 1));
  feed(t, "\033c\033[2;8H日\033[3;1H\033[J日\033[3;1H\033[X"); CHECK(!head_at(t, 1));
  feed(t, "\033c\033[1;8H日\033[3;1H\033[1J\033[2;1H日\033[2;1H\033[X"); CHECK(!head_at(t, 0));
  /* The join goes into history with its lines. */
  feed(t, "\033c\033[2;8H日\033[3;1H\n\n\033[1;1H\033[X");
  CHECK(!(lpage_history(bterm_screen(t), 1)->cells[7].flags & LP_CELL_WIDE_HEAD));
  /* A resize that wraps the glyph joins the lines, and one that does not keeps them joined. */
  feed(t, "\033cabcd日"); CHECK(bterm_resize(t, 5, 3) && head_at(t, 0));
  CHECK(bterm_resize(t, 5, 4) && head_at(t, 0)); feed(t, "\033[2;1H\033[X"); CHECK(!head_at(t, 0));
  bterm_destroy(t);
}
/* BMUX-23: the erases that come with 1047 and 1049 are ED 2, and what an ED keeps. */
static void screen_clears(void) {
  bterm *t = bterm_create(6, 3, 4, NULL, NULL); CHECK(t);
  /* ED 3 on the alternate screen leaves the primary screen's history alone. */
  feed(t, "1\r\n2\r\n3\r\n4\033[?1049h\033[3J\033[?1049l"); CHECK(lpage_history_count(bterm_screen(t)) == 1);
  feed(t, "\033[3J"); CHECK(lpage_history_count(bterm_screen(t)) == 0);
  /* A pending wrap ends with the text it was for. One that came from the primary
   * screen goes on to the new one. */
  feed(t, "\033c\033[?1049habcdef"); CHECK(bterm_state(t).pending_wrap);
  feed(t, "\033[?1049h"); CHECK(!bterm_state(t).pending_wrap && bterm_state(t).x == 5);
  feed(t, "\033c\033[?1047habcdef\033[?1047l"); CHECK(!bterm_state(t).pending_wrap && bterm_state(t).x == 5);
  feed(t, "\033cabcdef\033[?1049h"); CHECK(bterm_state(t).pending_wrap);
  /* Clearing the unprotected text of a line does not end it. */
  feed(t, "\033c\033Vabcdefgh\033W\033[1J"); CHECK(lpage_visible(bterm_screen(t), 0)->wrapped);
  feed(t, "\033cabcdefgh\033V\033W\033[2J"); CHECK(lpage_visible(bterm_screen(t), 0)->wrapped); row_text(t, 0, "      ");
  feed(t, "\033cabcdefgh\033V\033W\033[H\033[J"); CHECK(!lpage_visible(bterm_screen(t), 0)->wrapped);
  /* ECH leaves protected text whole, also from the second half of a wide glyph.
   * Ghostty erases that glyph, and says at the place that it should not. */
  feed(t, "\033c\033V日\033Wab\033[1;2H\033[3X"); CHECK(lpage_get(bterm_screen(t), 0, 0)->width == 2); row_text(t, 1, "      ");
  CHECK(!lpage_get(bterm_screen(t), 0, 2)->codepoint && !lpage_get(bterm_screen(t), 0, 3)->codepoint);
  /* A glyph that widens keeps the pending wrap a back-tab brought to it. */
  feed(t, "\033c\033[3g\033[3G\033H\033[Hab❤def\033[Z\uFE0F"); CHECK(bterm_state(t).pending_wrap && bterm_state(t).x == 4);
  /* Text that wraps back between the margins stays there. Ghostty still goes by
   * the edge it had outside them, and prints what follows past the region. */
  feed(t, "\033c\033[?69h\033[3;4s\033[1;6H日x"); CHECK(lpage_get(bterm_screen(t), 1, 2)->width == 2);
  CHECK(lpage_get(bterm_screen(t), 2, 2)->codepoint == 'x' && !lpage_get(bterm_screen(t), 1, 4)->codepoint);
  /* The background of the program that last used the alternate screen is not the
   * next one's. Ghostty has it come back. */
  feed(t, "\033c\033[?1049h\033[41m\033[?1049l\033[?1049h"); CHECK(!lpage_get(bterm_screen(t), 1, 1)->style);
  bterm_destroy(t);
}
/* BMUX-23: 47, 1047 and 1049 show one alternate screen, so a save holds which screen
 * was up whatever number put it there, as in xterm. Ghostty keeps a flag for each
 * number, and this restore would leave the program's screen. */
static void saved_alternate(void) {
  bterm *t = bterm_create(6, 3, 4, NULL, NULL); CHECK(t);
  feed(t, "main\033[?47h\033[?1049s\033[?1049r"); CHECK(bterm_state(t).alternate);
  feed(t, "\033[?47l\033[?1047s\033[?1049h\033[?1047r"); CHECK(!bterm_state(t).alternate); row_text(t, 0, "main  ");
  bterm_destroy(t);
}
/* BMUX-341: XTSAVE and XTRESTORE. */
static void saved_modes(void) {
  replies r = {0}; bterm *t = bterm_create(10, 5, 0, reply, &r); CHECK(t);
  feed(t, "\033[?2004h\033[?2004;25s\033[?2004l\033[?25l\033[?2004;25r\033[?2004$p\033[?25$p");
  expect_replies(&r, "\033[?2004;1$y\033[?25;1$y");
  /* Never saved: the default, on for autowrap and off for bracketed paste. */
  feed(t, "\033c\033[?7l\033[?2004h\033[?7;2004r\033[?7$p\033[?2004$p");
  expect_replies(&r, "\033[?7;1$y\033[?2004;2$y");
  /* The whole mouse setting comes back, whichever modes are named and in any order. */
  feed(t, "\033[?1000h\033[?1006h\033[?1000;1002;1003;1006s\033[?1003h\033[?1006l\033[?1000;1002;1003;1006r");
  CHECK(bterm_input_state(t).mouse_mode == BM_NORMAL && bterm_input_state(t).mouse_format == BM_SGR);
  feed(t, "\033[?1000l\033[?1000;1002s\033[?1002h\033[?1000;1002r"); CHECK(bterm_input_state(t).mouse_mode == BM_NONE);
  feed(t, "\033[3;4H\033[?1048s\033[H\033[?1048r"); CHECK(bterm_state(t).y == 2 && bterm_state(t).x == 3);
  bterm_destroy(t);
}
/* BMUX-342: OSC 4, 10, 11, 12 and their resets. */
static uint32_t drawn_fg(bterm *t, size_t x) { return bterm_drawn_style(t, lpage_get(bterm_screen(t), 0, x)->style).fg; }
static uint32_t drawn_bg(bterm *t, size_t x) { return bterm_drawn_style(t, lpage_get(bterm_screen(t), 0, x)->style).bg; }
static void program_colors(void) {
  replies r = {0}; bterm *t = bterm_create(10, 2, 5, reply, &r); CHECK(t);
  /* Unknown foreground and background are not guessed; the palette is known. */
  feed(t, "\033]10;?\033\\\033]11;?\a\033]12;?\a"); replied(&r, "");
  feed(t, "\033]4;1;?;196;?\a"); replied(&r, "\033]4;1;rgb:cdcd/0000/0000\a\033]4;196;rgb:ffff/0000/0000\a");
  bterm_theme theme = {.foreground = 0x112233, .background = 0x202028, .cursor = 0xffcc00, .palette_set = true};
  theme.palette[1] = 0xf77483; bterm_set_theme(t, &theme);
  feed(t, "\033]10;?;?;?\033\\"); /* one value each for 10, 11 and 12 */
  replied(&r, "\033]10;rgb:1111/2222/3333\033\\\033]11;rgb:2020/2020/2828\033\\\033]12;rgb:ffff/cccc/0000\033\\");
  feed(t, "\033]4;1;?\a"); replied(&r, "\033]4;1;rgb:f7f7/7474/8383\a");
  /* The host's own colours change no cell. */
  feed(t, "\033[31mA\033[1mB\033[0mC\033[38;2;1;2;3mD\033[0m");
  CHECK(drawn_fg(t, 0) == (LP_COLOR_INDEXED | 1) && drawn_fg(t, 2) == 0 && bterm_state(t).background_color == 0);
  uint64_t before = lpage_visible(bterm_screen(t), 0)->revision;
  feed(t, "\033]4;1;#010203;9;rgb:a/b/c;bad;red\a"); /* stops at the pair it cannot read */
  CHECK(lpage_visible(bterm_screen(t), 0)->revision != before);
  CHECK(drawn_fg(t, 0) == (LP_COLOR_RGB | 0x010203) && drawn_fg(t, 1) == (LP_COLOR_RGB | 0xaabbcc)); /* bold red is 9 */
  CHECK(bterm_style(t, lpage_get(bterm_screen(t), 0, 0)->style)->fg == (LP_COLOR_INDEXED | 1)); /* the cell keeps its index */
  feed(t, "\033]10;white;#000;rgb:12/34/56\a");
  CHECK(drawn_fg(t, 2) == (LP_COLOR_RGB | 0xffffff) && drawn_bg(t, 2) == LP_COLOR_RGB && drawn_fg(t, 3) == (LP_COLOR_RGB | 0x010203));
  CHECK(bterm_state(t).background_color == LP_COLOR_RGB && bterm_state(t).cursor_color == (LP_COLOR_RGB | 0x123456));
  feed(t, "\033]11;?\a"); replied(&r, "\033]11;rgb:0000/0000/0000\a");
  /* A colour set twice to the same value is not a change. */
  before = lpage_visible(bterm_screen(t), 0)->revision; feed(t, "\033]4;1;#010203\a");
  CHECK(lpage_visible(bterm_screen(t), 0)->revision == before);
  feed(t, "\033]104;1\a\033]110\a\033]111;\a\033]112\033\\");
  CHECK(drawn_fg(t, 0) == (LP_COLOR_INDEXED | 1) && drawn_fg(t, 1) == (LP_COLOR_RGB | 0xaabbcc) && drawn_fg(t, 2) == 0);
  CHECK(bterm_state(t).background_color == 0 && bterm_state(t).cursor_color == 0);
  feed(t, "\033]104\a"); CHECK(drawn_fg(t, 1) == (LP_COLOR_INDEXED | 1));
  feed(t, "\033]11;?\a"); replied(&r, "\033]11;rgb:2020/2020/2828\a"); /* back to the host's */
  feed(t, "\033]11;#fff\a\033c"); CHECK(bterm_state(t).background_color == 0); /* RIS forgets the program's */
  feed(t, "\033]11;?\a"); replied(&r, "\033]11;rgb:2020/2020/2828\a"); /* and keeps the host's */
  feed(t, "\033]11;\a\033]11;#12345\a\033]11;rgb:1/2\a\033]11;rgb:1/2/3/4\a\033]11;rgb:12345/1/1\a\033]4;999;red\a\033]13;red\a\033]5;0;?\a");
  CHECK(bterm_state(t).background_color == 0); replied(&r, "");
  bterm_destroy(t);
}
int main(void) {
  CHECK(!bterm_create(0, 3, 0, NULL, NULL));
  basic(); regions(); styles_and_saves(); alternate_and_replies(); tabs(); fragmentation(); adversarial();
  reports(); side_margins(); charsets(); soft_reset(); selective_erase(); dcs_requests();
  scroll_clear(); glyphs_at_edges(); screen_clears(); saved_alternate(); saved_modes(); program_colors();
  bterm *tiny = bterm_create(1, 1, 1, NULL, NULL); CHECK(tiny);
  feed(tiny, "abc\033[999S\033[999T\033[0;0H\033[0mX"); CHECK(bterm_state(tiny).x == 0);
  CHECK(lpage_history_count(bterm_screen(tiny)) == 1); bterm_destroy(tiny);
  /* BMUX-38: the prompt counter grows on every OSC 133 prompt start, even on
   * the same row of a 0-history screen, and survives a full reset. */
  bterm *shell = bterm_create(10, 2, 0, NULL, NULL); CHECK(shell && bterm_state(shell).prompts == 0);
  feed(shell, "\033]133;A\007$ \r\n\033]133;A\007$ \r\n\033]133;A\007$ ");
  feed(shell, "\033]133;C\007\033]133;P;k=c\007"); CHECK(bterm_state(shell).prompts == 3);
  feed(shell, "\033c\033]133;N\007"); CHECK(bterm_state(shell).prompts == 4); bterm_destroy(shell);
  puts("Terminal dispatch: grids, margins, SGR, modes, replies and fragmentation passed");
  return 0;
}
