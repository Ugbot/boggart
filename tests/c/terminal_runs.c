/* The core prints text a run at a time. Each stream here goes through three
 * terminals: one takes it whole, one in two or in random pieces, and one a byte
 * at a time without runs, a cell per character. All three must end up alike. */
#include "bterm_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s: line %d: %s\n", doing, __LINE__, #x); exit(1); } } while (0)
static const char *doing = "";
static uint32_t random_state = 7;
static uint32_t below(uint32_t n) {
  random_state ^= random_state << 13; random_state ^= random_state >> 17; random_state ^= random_state << 5;
  return (random_state >> 8) % n;
}
static void equal_rows(bterm *a, bterm *b, const lpage_row *ra, const lpage_row *rb) {
  CHECK(ra && rb && ra->columns == rb->columns && ra->wrapped == rb->wrapped && ra->mark == rb->mark);
  for (size_t x = 0; x < ra->columns; x++) {
    const lpage_cell *ca = &ra->cells[x], *cb = &rb->cells[x];
    lgrapheme_value ga = lpage_grapheme(bterm_screen(a), ca), gb = lpage_grapheme(bterm_screen(b), cb);
    CHECK(ga.length == gb.length && (!ga.length || !memcmp(ga.codepoints, gb.codepoints, ga.length * sizeof(uint32_t))));
    CHECK(ca->width == cb->width && ca->flags == cb->flags);
    const lpage_style *sa = bterm_style(a, ca->style), *sb = bterm_style(b, cb->style);
    CHECK(sa && sb && !memcmp(sa, sb, sizeof *sa));
    const llink_value *la = bterm_link(a, ca->hyperlink), *lb = bterm_link(b, cb->hyperlink);
    CHECK((la != NULL) == (lb != NULL));
    if (la) CHECK(la->uri_length == lb->uri_length && !memcmp(la->uri, lb->uri, la->uri_length));
  }
}
static void equal(bterm *a, bterm *b) {
  bterm_status sa = bterm_state(a), sb = bterm_state(b);
  CHECK(sa.x == sb.x && sa.y == sb.y && sa.pending_wrap == sb.pending_wrap && sa.modes == sb.modes);
  CHECK(sa.top == sb.top && sa.bottom == sb.bottom && sa.left == sb.left && sa.right == sb.right);
  CHECK(sa.alternate == sb.alternate && !memcmp(&sa.pen, &sb.pen, sizeof sa.pen));
  CHECK(a->last_printed == b->last_printed && !memcmp(&a->charset, &b->charset, sizeof a->charset));
  CHECK(a->parser.state == b->parser.state && a->parser.utf8_need == b->parser.utf8_need);
  const lpage_screen *ga = bterm_screen(a), *gb = bterm_screen(b);
  lpage_stats ua = lpage_usage(ga), ub = lpage_usage(gb);
  CHECK(ua.styles == ub.styles && ua.links == ub.links && ua.graphemes == ub.graphemes && ua.history_rows == ub.history_rows);
  for (size_t y = 0; y < lpage_rows(ga); y++) {
    equal_rows(a, b, lpage_visible(ga, y), lpage_visible(gb, y));
    CHECK(lpage_dirty(ga, y) == lpage_dirty(gb, y));
  }
  for (size_t y = 0; y < lpage_history_count(ga); y++) equal_rows(a, b, lpage_history(ga, y), lpage_history(gb, y));
}
static void feed(bterm *t, const char *bytes, size_t n) { CHECK(bterm_feed(t, (const uint8_t *)bytes, n)); }
static void feed_slowly(bterm *t, const char *bytes, size_t n) {
  /* A reset turns runs back on, so they are turned off before every byte. */
  for (size_t i = 0; i < n; i++) { t->parser.text_runs = false; feed(t, bytes + i, 1); }
}
static bterm *make(unsigned columns, unsigned rows, unsigned history) {
  bterm *t = bterm_create(columns, rows, history, NULL, NULL); CHECK(t); return t;
}
static void row_is(bterm *t, const lpage_row *r, const char *expected) {
  for (size_t x = 0; x < r->columns; x++) {
    uint32_t cp = lpage_codepoint(bterm_screen(t), &r->cells[x]); char want = *expected ? *expected++ : ' ';
    if ((cp ? cp : ' ') != (uint8_t)want) {
      fprintf(stderr, "%s: column %zu: wanted '%c', got U+%04x\n", doing, x, want, cp); exit(1);
    }
  }
}
/* expected: the visible rows, '\n' between them; NULL when they are not ASCII. */
static void check(const char *name, unsigned columns, unsigned rows, unsigned history, const char *stream, const char *expected) {
  size_t n = strlen(stream); doing = name;
  bterm *whole = make(columns, rows, history), *slow = make(columns, rows, history);
  feed(whole, stream, n); feed_slowly(slow, stream, n); equal(whole, slow);
  for (size_t cut = 1; cut < n; cut++) {
    bterm *t = make(columns, rows, history);
    feed(t, stream, cut); feed(t, stream + cut, n - cut); equal(t, slow); bterm_destroy(t);
  }
  for (size_t y = 0; expected && y < rows; y++) {
    char line[128]; size_t length = strcspn(expected, "\n"); CHECK(length < sizeof line);
    memcpy(line, expected, length); line[length] = 0; expected += length + (expected[length] == '\n');
    row_is(whole, lpage_visible(bterm_screen(whole), y), line);
  }
  bterm_destroy(whole); bterm_destroy(slow);
}
static void cases(void) {
  check("a run ends on the last column", 5, 3, 4, "abcde", "abcde");
  check("a run wraps", 5, 3, 4, "abcdefgh", "abcde\nfgh");
  check("a run scrolls", 5, 2, 4, "abcdefghijklmnopqrstuvwxyz", "uvwxy\nz");
  check("history keeps its limit", 5, 2, 2, "aaaaabbbbbcccccdddddeeeeefffff", "eeeee\nfffff");
  check("a pending wrap, then a return", 5, 3, 4, "abcde\rX\r\nfghijk", "Xbcde\nfghij\nk");
  check("a pending wrap, then a backspace", 5, 3, 4, "abcde\bXY", "abcXY");
  check("no autowrap", 5, 3, 4, "\033[?7labcdefgh", "abcdh");
  check("no autowrap, a pending wrap carried off the edge", 2, 3, 4, "\033[?7ls4\033[Z2x", "2x");
  check("autowrap back on at the edge", 5, 3, 4, "\033[?7labcdefg\033[?7hhi", "abcdg\nhi");
  check("side margins", 10, 4, 4, "\033[?69h\033[3;6s\033[1;3Habcdefghij", "  abcd\n  efgh\n  ij");
  check("past the right margin", 10, 4, 4, "\033[?69h\033[3;6s\033[1;8Habcdef", "       abc\n  def");
  check("left of the left margin", 10, 4, 4, "\033[?69h\033[4;7s\033[1;1Habcdefghij", "abcdefg\n   hij");
  check("side margins scroll", 8, 3, 4, "0000000011111111222222\033[?69h\033[3;6s\033[2;3r\033[3;3Habcdefgh",
        "00000000\n11abcd11\n22efgh");
  check("insert mode", 8, 2, 4, "abcdef\r\033[4hXYZ\033[4lW", "XYZWbcde");
  check("insert mode at the edge", 4, 2, 4, "abcd\r\033[4hWXYZV", "WXYZ\nV");
  check("a drawing set", 8, 2, 4, "ab\033(0q\033(Bcd", NULL);
  check("a drawing set over a run", 8, 2, 4, "\033(0lqqk\016lq\017x\033(Bx", NULL);
  check("a single shift", 8, 2, 4, "\033*0ab\033Nqqcd", NULL);
  check("a single shift before a wide glyph", 8, 2, 4, "\033*0\033N\xe6\x97\xa5qq", NULL);
  check("protected cells", 8, 2, 4, "\033[1\"qabc\033[0\"qdef\r\033[?K", "abc");
  check("a protected run is overwritten", 8, 2, 4, "\033[1\"qabcdef\r\033[0\"qxyz\033[?2K", "   def");
  check("over the second half of a wide glyph", 8, 2, 4, "\xe6\x97\xa5\xe6\x9c\xac\033[1;2Habc", " abc");
  check("up to the first half of a wide glyph", 8, 2, 4, "\xe6\x97\xa5\xe6\x9c\xac\033[1;1Habc", "abc");
  check("over a cluster", 8, 2, 4, "e\xcc\x81" "e\xcc\x81" "e\xcc\x81\rabcd", "abcd");
  check("over a wide cluster", 8, 2, 4, "x\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x92\xbby\r\033[1;3Habc", "x abc");
  check("a wide run over text", 8, 2, 4, "abcdefgh\033[1;2H\xe6\x97\xa5\xe6\x9c\xac", NULL);
  check("a wide run over wide halves", 8, 2, 4, "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e\033[1;2H\xe6\x97\xa5\xe6\x9c\xac", NULL);
  check("a wide glyph wraps", 5, 3, 4, "ab\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", NULL);
  check("a run over the spacer it left", 5, 3, 4, "abcd\xe6\x97\xa5\033[1;1Hvwxyz", NULL);
  check("a run over the glyph that wrapped", 5, 3, 4, "abcd\xe6\x97\xa5\033[2;1Hvw", "abcd\nvw");
  check("a wide glyph without autowrap", 5, 3, 4, "\033[?7labcd\xe6\x97\xa5\xe6\x9c\xac" "e", "abcde");
  check("a wide glyph on one column", 1, 3, 4, "\xe6\x97\xa5\xe6\x9c\xac" "a", NULL);
  check("a mark joins the end of a run", 8, 2, 4, "abc\xcc\x81" "d\xcc\x81\xcc\x88", NULL);
  check("a mark after a pending wrap", 4, 2, 4, "abcd\xcc\x81" "e", NULL);
  check("a mark at the edge without autowrap", 4, 2, 4, "abcd\r\033[?7labc\xcc\x81", NULL);
  check("a run joins what is on the edge without autowrap", 4, 2, 4,
        "\033[?7l\033[1;4H\xe0\xb5\x8e\r\xce\xb1\xce\xb2\xce\xb3\xce\xb4", NULL);
  check("a mark in another run than its base", 8, 2, 4, "\xce\xb1\033[1m\xcc\x81\xce\xb2\xcc\x81", NULL);
  check("joiners and flags", 12, 2, 4, "\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x92\xbb\xf0\x9f\x87\xac\xf0\x9f\x87\xa7\xf0\x9f\x87\xac", NULL);
  check("a selector widens at the edge", 3, 3, 4, "ab\xe2\x9d\xa4\xef\xb8\x8f\xce\xb1", NULL);
  check("no clusters", 8, 2, 4, "\033[?2027l\xce\xb1\xcc\x81\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x92\xbb", NULL);
  check("malformed bytes in a run", 12, 2, 4, "\xce\xb1\xc3\xce\xb2\xed\xa0\x80\xf4\x90\x80\x80\xce\xb3\xc2\x9b\xce\xb4\xff", NULL);
  check("repeat after a run", 12, 2, 4, "abc\033[3b\xce\xb1\xce\xb2\033[2bd", NULL);
  check("a gap in a row", 8, 2, 4, "ab\033[3Ccd\033[1;4HX", "ab X cd");
  check("a styled gap", 8, 2, 4, "\033[41mab\033[K\033[mcd\033[1;7Hef", NULL);
  check("a short row again", 8, 3, 4, "abcdefgh\033[1;3H\033[K\033[1;6Hx\033[1;4H\033[2@y", "ab y   x");
  check("a cleared row again", 8, 2, 4, "abcdefgh\033[2J\033[1;5Hxy\033[1;1H\033[2Pz", "z xy");
  check("a recycled row", 6, 2, 0, "aaaaaa\r\nbbbbbb\r\n\033[3Cx\r\ny", "   x\ny");
  check("a reverse scroll", 6, 3, 4, "aaaaaa\r\nbbb\r\ncc\033[1;1H\033M\033[2Cx", "  x\naaaaaa\nbbb");
  check("a region", 6, 4, 4, "111111222222333333444444\033[2;3r\033[3;1H\nab\ncd", "111111\nab\n  cd\n444444");
  check("a link", 8, 2, 4, "a\033]8;;https://a.example/\033\\bcdefghij\033]8;;\033\\kl", "abcdefgh\nijkl");
  check("line drawing by codepoint", 6, 2, 4, "\xe2\x94\x8c\xe2\x94\x80\xe2\x94\x80\xe2\x94\x90 \xe2\x94\x82 \xe2\x94\x82", NULL);
  check("a reset", 6, 2, 4, "\033(0ab\033c\xce\xb1" "ab", NULL);
}
/* Runs longer than one step of any scan or store, at every start column. */
static void lengths(void) {
  char stream[600]; doing = "run lengths";
  for (unsigned columns = 1; columns <= 40; columns++) for (unsigned start = 0; start < columns; start += 3) {
    int n = snprintf(stream, sizeof stream, "\033[7m0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJ\033[m\r\033[1;%uH", start + 1);
    for (unsigned i = 0; i < 90; i++) stream[n++] = (char)(' ' + (i * 7 + start) % 95);
    bterm *a = make(columns, 4, 8), *b = make(columns, 4, 8);
    feed(a, stream, (size_t)n); feed_slowly(b, stream, (size_t)n); equal(a, b);
    bterm_destroy(a); bterm_destroy(b);
  }
}
static size_t random_stream(char *out, size_t room, unsigned columns, unsigned rows) {
  static const char *const text[] = {"\xc3\xa9", "\xce\xb1", "\xe6\x97\xa5", "\xe6\x9c\xac", "\xed\x95\x9c", "\xf0\x9f\x91\xa9",
    "\xe2\x80\x8d", "\xf0\x9f\x92\xbb", "\xcc\x81", "\xef\xb8\x8f", "\xef\xb8\x8e", "\xe2\x9d\xa4", "\xf0\x9f\x87\xac", "\xe2\x94\x80", "\xc3", "\xc2\x9b"};
  static const char *const control[] = {"\r\n", "\r\n", "\r", "\n", "\b", "\t", "\033[K", "\033[1K", "\033[J", "\033[2J", "\033[m", "\033[1;31m",
    "\033[48;5;9m", "\033[4:3m", "\033[?7l", "\033[?7h", "\033[?7h", "\033[4h", "\033[4l", "\033[4l", "\033[?69h", "\033[?69l", "\033[1\"q", "\033[0\"q",
    "\033(0", "\033(B", "\033(B", "\033*0", "\033N", "\016", "\017", "\033M", "\033D", "\0337", "\0338", "\033[?1049h", "\033[?1049l", "\033[?1049l",
    "\033[Z", "\033[3b", "\033[?2027l", "\033[?2027h", "\033]8;;https://a.example/\033\\", "\033]8;;\033\\", "\033#8", "\033[!p", "\033[?K", "\033[3X"};
  static const char finals[] = "ABCDLMPSTX@Gdb";
  size_t n = 0;
  while (n + 300 < room) {
    char piece[64]; size_t length = 0;
    switch (below(8)) {
      case 0: case 1: case 2: for (uint32_t i = below(2 * columns + 20); i; i--) out[n++] = (char)(0x20 + below(95)); break;
      case 3: for (uint32_t i = below(12); i; i--) { const char *s = text[below(16)]; memcpy(out + n, s, strlen(s)); n += strlen(s); } break;
      case 4: case 5: length = (size_t)snprintf(piece, sizeof piece, "%s", control[below(sizeof control / sizeof *control)]); break;
      case 6: length = (size_t)snprintf(piece, sizeof piece, "\033[%u;%uH", 1 + below(rows), 1 + below(columns)); break;
      default:
        if (below(3)) length = (size_t)snprintf(piece, sizeof piece, "\033[%u%c", below(columns), finals[below(14)]);
        else { uint32_t from = below(columns); length = (size_t)snprintf(piece, sizeof piece, "\033[%u;%u%c", from, from + below(columns), below(2) ? 's' : 'r'); }
    }
    memcpy(out + n, piece, length); n += length;
  }
  return n;
}
static void random_streams(void) {
  static char stream[4096]; doing = "random streams";
  for (unsigned round = 0; round < 1500; round++) {
    unsigned columns = 1 + below(round % 3 ? 14 : 90), rows = 1 + below(7), history = below(12);
    size_t n = random_stream(stream, 600 + below(3000), columns, rows), most = 1 + below(below(2) ? 4 : 200);
    bterm *whole = make(columns, rows, history), *pieces = make(columns, rows, history), *slow = make(columns, rows, history);
    feed(whole, stream, n); feed_slowly(slow, stream, n);
    for (size_t i = 0, m; i < n; i += m) { m = 1 + below((uint32_t)most); if (m > n - i) m = n - i; feed(pieces, stream + i, m); }
    equal(whole, slow); equal(pieces, slow);
    /* What a row does not show must not come back with a wider screen. */
    unsigned wider = 1 + below(100), taller = 1 + below(9);
    CHECK(bterm_resize(whole, wider, taller) && bterm_resize(slow, wider, taller)); equal(whole, slow);
    bterm_destroy(whole); bterm_destroy(pieces); bterm_destroy(slow);
  }
}
/* The stores themselves: where they stop, and what they hold. */
static void stores(void) {
  doing = "stores";
  lpage_screen *s = lpage_create(10, 2, 0); CHECK(s);
  lstyle_pool *styles = lpage_styles(s); lpage_style red = {LP_COLOR_INDEXED | 1, 0, 0, 0}, blue = {LP_COLOR_INDEXED | 4, 0, 0, 0};
  uint32_t r, b; size_t written = 9;
  CHECK(lstyle_acquire(styles, &red, &r) && lstyle_acquire(styles, &blue, &b));
  const lpage_cell plain = {0, 0, 0, 1, 0, 0}, in_red = {0, r, 0, 1, 0, 0}, in_blue = {0, b, 0, 1, 0, 0};
  const uint8_t *text = (const uint8_t *)"abcdefghij";
  CHECK(!lpage_put_text(s, 2, 0, text, 1, &plain, &written) && !written);
  CHECK(!lpage_put_text(s, 0, 4, text, 7, &plain, &written) && !lpage_put_text(s, 0, 11, text, 0, &plain, &written));
  CHECK(!lpage_put_text(s, 0, 0, text, 1, &(lpage_cell){0, 0, 0, 2, 0, 0}, &written));
  CHECK(!lpage_put_text(s, 0, 0, text, 1, &(lpage_cell){0, 999, 0, 1, 0, 0}, &written) && !lpage_get(s, 0, 0)->codepoint);
  CHECK(lpage_put_text(s, 0, 0, text, 10, &in_red, &written) && written == 10 && lstyle_refs(styles, r) == 11);
  uint64_t revision = lpage_visible(s, 0)->revision;
  CHECK(lpage_put_text(s, 0, 2, text, 4, &in_blue, &written) && written == 4);
  CHECK(lstyle_refs(styles, r) == 7 && lstyle_refs(styles, b) == 5 && lpage_visible(s, 0)->revision != revision);
  CHECK(lpage_get(s, 0, 2)->codepoint == 'a' && lpage_get(s, 0, 6)->codepoint == 'g');
  /* A wide pair at 4 and 5 stops a run at its first half or its second. */
  const lpage_cell pair[] = {{0x65e5, b, 0, 2, 0, 0}, {0, b, 0, 0, LP_CELL_WIDE_TAIL, 0}, {'x', b, 0, 1, 0, 0}};
  CHECK(lpage_put_cells(s, 0, 4, pair, 3, &written) && written == 3 && lpage_get(s, 0, 6)->codepoint == 'x');
  CHECK(lpage_put_text(s, 0, 0, text, 10, &plain, &written) && written == 4);
  CHECK(lpage_put_text(s, 0, 5, text, 5, &plain, &written) && written == 0);
  /* A pair is written whole or not at all. */
  CHECK(lpage_put_cells(s, 0, 3, pair, 3, &written) && written == 0 && lpage_get(s, 0, 3)->codepoint == 'd');
  CHECK(lpage_put_cells(s, 1, 8, pair, 2, &written) && written == 2 && !lpage_put_cells(s, 1, 9, pair, 2, &written));
  CHECK(lpage_append_grapheme(s, 0, 1, 0x301, 1) && lpage_put_text(s, 0, 0, text, 3, &plain, &written) && written == 1);
  lpage_stats usage = lpage_usage(s); CHECK(usage.graphemes == 1);
  /* A cleared row reads as blanks, whether or not it is written again. */
  CHECK(lpage_erase(s, 0, 0, 10, 0) && lpage_usage(s).graphemes == 0 && lpage_put_text(s, 0, 3, text, 1, &plain, &written));
  const lpage_cell *cells = lpage_visible(s, 0)->cells;
  for (size_t x = 0; x < 10; x++) CHECK(!memcmp(&cells[x], &(lpage_cell){x == 3 ? 'a' : 0, 0, 0, 1, 0, 0}, sizeof *cells));
  CHECK(lpage_erase(s, 1, 0, 10, 0) && lstyle_refs(styles, r) == 1 && lstyle_refs(styles, b) == 1);
  lpage_destroy(s);
}
int main(void) {
  cases(); lengths(); random_streams(); stores();
  puts("terminal runs: whole, split and byte by byte agree"); return 0;
}
