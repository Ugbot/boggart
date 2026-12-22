#include "bunicode.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

static void conformance(const char *path) {
  FILE *f = fopen(path, "rb"); CHECK(f);
  char line[4096]; size_t number = 0, cases = 0, boundaries = 0;
  while (fgets(line, sizeof line, f)) {
    number++; CHECK(strchr(line, '\n') || feof(f));
    char *comment = strchr(line, '#'); if (comment) *comment = 0;
    char *p = line; bunicode_grapheme_state state = {0}; size_t scalars = 0;
    while (*p) {
      while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
      if (!*p) break;
      bool expected;
      if (!strncmp(p, "\xc3\xb7", 2)) expected = true;
      else { CHECK(!strncmp(p, "\xc3\x97", 2)); expected = false; }
      p += 2;
      while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
      if (!*p) { CHECK(expected); break; }
      char *end; unsigned long cp = strtoul(p, &end, 16);
      CHECK(end != p && cp <= 0x10ffff); p = end;
      bool actual = bunicode_grapheme_break(&state, (uint32_t)cp);
      if (actual != expected) {
        fprintf(stderr, "%s:%zu: boundary before U+%04lX: expected %d got %d\n",
                path, number, cp, expected, actual); exit(1);
      }
      scalars++; boundaries++;
    }
    if (scalars) cases++;
  }
  CHECK(!ferror(f)); fclose(f); CHECK(cases > 1000);
  printf("Unicode %s: %zu official cases, %zu boundaries\n", BUNICODE_VERSION, cases, boundaries);
}

/* WordBreakTest.txt: same ÷/× notation; boundaries come from iterating
 * bunicode_word_next across the whole line, the way callers use it. */
static void word_conformance(const char *path) {
  FILE *f = fopen(path, "rb"); CHECK(f);
  char line[4096]; size_t number = 0, cases = 0, boundaries = 0;
  while (fgets(line, sizeof line, f)) {
    number++; CHECK(strchr(line, '\n') || feof(f));
    char *comment = strchr(line, '#'); if (comment) *comment = 0;
    uint32_t cps[256]; bool expected[257]; size_t n = 0; char *p = line;
    while (*p) {
      while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
      if (!*p) break;
      if (!strncmp(p, "\xc3\xb7", 2)) expected[n] = true;
      else { CHECK(!strncmp(p, "\xc3\x97", 2)); expected[n] = false; }
      p += 2;
      while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
      if (!*p) break;
      char *end; unsigned long cp = strtoul(p, &end, 16);
      CHECK(end != p && cp <= 0x10ffff && n < 256); p = end; cps[n++] = (uint32_t)cp;
    }
    if (!n) continue;
    CHECK(expected[0] && expected[n]);
    bool actual[257] = {0}; actual[0] = true;
    for (size_t at = 0; at < n;) {
      size_t next = bunicode_word_next(cps, n, at);
      CHECK(next > at && next <= n); actual[next] = true; at = next;
    }
    for (size_t i = 0; i <= n; i++) {
      if (actual[i] != expected[i]) {
        fprintf(stderr, "%s:%zu: word boundary at scalar %zu: expected %d got %d\n",
                path, number, i, expected[i], actual[i]); exit(1);
      }
    }
    cases++; boundaries += n + 1;
  }
  CHECK(!ferror(f)); fclose(f); CHECK(cases > 1800);
  printf("Unicode %s words: %zu official cases, %zu positions\n", BUNICODE_VERSION, cases, boundaries);
}

static void words(void) {
  CHECK(bunicode_word_next(NULL, 0, 0) == 0);
  const uint32_t text[] = {'c','a','n','\'','t',' ',' ','3','.','5',',','x','_','y','!',0x65e5,0x672c};
  const size_t n = sizeof text / sizeof *text;
  const size_t want[] = {5, 7, 10, 11, 14, 15, 16, 17};
  size_t at = 0;
  for (size_t i = 0; i < sizeof want / sizeof *want; i++) {
    size_t next = bunicode_word_next(text, n, at); CHECK(next == want[i]); at = next;
  }
  CHECK(bunicode_word_next(text, n, n) == n);
  CHECK(bunicode_word_like(text, 0, 5) && !bunicode_word_like(text, 5, 7));
  CHECK(bunicode_word_like(text, 7, 10) && !bunicode_word_like(text, 10, 11));
  CHECK(bunicode_word_like(text, 11, 14) && !bunicode_word_like(text, 14, 15));
  CHECK(bunicode_word_like(text, 15, 16)); /* ideograph: WB Other, but Lo */
  const uint32_t emoji[] = {0x1f469, 0x200d, 0x1f4bb};
  CHECK(bunicode_word_next(emoji, 3, 0) == 3 && !bunicode_word_like(emoji, 0, 3));
  /* Invalid scalars stand alone even before an Extend. */
  const uint32_t bad[] = {'a', 0xd800, 0x301, 'b'};
  CHECK(bunicode_word_next(bad, 4, 0) == 1 && bunicode_word_next(bad, 4, 1) == 2);
  /* Flags pair up across a long run without quadratic rescans. */
  static uint32_t flags[20000];
  for (size_t i = 0; i < 20000; i++) flags[i] = 0x1f1ec;
  at = 0;
  for (size_t i = 0; i < 10000; i++) { at = bunicode_word_next(flags, 20000, at); CHECK(at == 2 * i + 2); }
  for (uint32_t cp = 0; cp <= 0x10ffff; cp++)
    CHECK((bunicode_word_properties(cp) & BU_WB_MASK) <= BU_WB_WSEGSPACE);
  CHECK(bunicode_word_properties(UINT32_MAX) == 0);
  /* vim's classes for w/b/e */
  CHECK(bunicode_word_class(' ') == BU_CLASS_BLANK && bunicode_word_class(0xa0) == BU_CLASS_BLANK);
  CHECK(bunicode_word_class(0x3000) == BU_CLASS_BLANK && bunicode_word_class(0x2003) == BU_CLASS_BLANK);
  CHECK(bunicode_word_class('a') == BU_CLASS_WORD && bunicode_word_class('_') == BU_CLASS_WORD);
  CHECK(bunicode_word_class(0xe9) == BU_CLASS_WORD && bunicode_word_class(0x3b1) == BU_CLASS_WORD); /* é, α */
  CHECK(bunicode_word_class(0x301) == BU_CLASS_WORD && bunicode_word_class(0x661) == BU_CLASS_WORD); /* mark, Arabic-Indic 1 */
  CHECK(bunicode_word_class('-') == BU_CLASS_PUNCT && bunicode_word_class(0x2014) == BU_CLASS_PUNCT);
  CHECK(bunicode_word_class(0xa9) == BU_CLASS_PUNCT && bunicode_word_class(0x1f642) == BU_CLASS_EMOJI);
  CHECK(bunicode_word_class(0x3042) == 0x3040 && bunicode_word_class(0x30c6) == 0x30a0);
  CHECK(bunicode_word_class(0x65e5) == 0x4e00 && bunicode_word_class(0x20000) == 0x4e00);
  CHECK(bunicode_word_class(0xd55c) == 0xac00);
}

/* NormalizationTest.txt: every line's five columns c1..c5 must satisfy the
 * file's invariants (NFC(c1..c3) == c2, NFC(c4..c5) == c4, and so on), and
 * every scalar not in Part 1 must be unchanged by all four forms. */
static size_t parse_scalars(char **p, uint32_t *out, size_t capacity) {
  size_t n = 0;
  while (**p && **p != ';') {
    while (**p == ' ') (*p)++;
    if (**p == ';') break;
    char *end; unsigned long cp = strtoul(*p, &end, 16);
    CHECK(end != *p && cp <= 0x10ffff && n < capacity); out[n++] = (uint32_t)cp; *p = end;
  }
  CHECK(**p == ';'); (*p)++;
  return n;
}
static void expect_form(bunicode_form form, const uint32_t *in, size_t n, const uint32_t *want, size_t wn,
                        const char *path, size_t number) {
  uint32_t out[256];
  size_t bound = bunicode_normalize_bound(form, in, n);
  CHECK(bound <= sizeof out / sizeof out[0]);
  CHECK(bound == 0 || bunicode_normalize(form, in, n, out, bound - 1) == SIZE_MAX);
  size_t got = bunicode_normalize(form, in, n, out, bound);
  if (got != wn || memcmp(out, want, wn * sizeof *want)) {
    fprintf(stderr, "%s:%zu: NF%s mismatch\n", path, number,
            form == BU_NFD ? "D" : form == BU_NFC ? "C" : form == BU_NFKD ? "KD" : "KC");
    exit(1);
  }
}
static void normalization_conformance(const char *path) {
  FILE *f = fopen(path, "rb"); CHECK(f);
  static bool part1[0x110000];
  char line[4096]; size_t number = 0, cases = 0; int part = -1;
  while (fgets(line, sizeof line, f)) {
    number++;
    if (line[0] == '@') { CHECK(sscanf(line, "@Part%d", &part) == 1); continue; }
    char *comment = strchr(line, '#'); if (comment) *comment = 0;
    char *p = line; while (*p == ' ') p++;
    if (!*p || *p == '\n') continue;
    uint32_t c[5][64]; size_t n[5];
    for (int i = 0; i < 5; i++) n[i] = parse_scalars(&p, c[i], 64);
    if (part == 1) { CHECK(n[0] == 1); part1[c[0][0]] = true; }
    for (int i = 0; i < 3; i++) {
      expect_form(BU_NFC, c[i], n[i], c[1], n[1], path, number);
      expect_form(BU_NFD, c[i], n[i], c[2], n[2], path, number);
    }
    for (int i = 3; i < 5; i++) {
      expect_form(BU_NFC, c[i], n[i], c[3], n[3], path, number);
      expect_form(BU_NFD, c[i], n[i], c[4], n[4], path, number);
    }
    for (int i = 0; i < 5; i++) {
      expect_form(BU_NFKC, c[i], n[i], c[3], n[3], path, number);
      expect_form(BU_NFKD, c[i], n[i], c[4], n[4], path, number);
    }
    cases++;
  }
  CHECK(!ferror(f)); fclose(f); CHECK(cases > 15000 && part1[0xe9]);
  size_t invariant = 0;
  for (uint32_t cp = 0; cp <= 0x10ffff; cp++) {
    if (part1[cp] || (cp >= 0xd800 && cp <= 0xdfff)) continue;
    for (bunicode_form form = BU_NFD; form <= BU_NFKC; form++) expect_form(form, &cp, 1, &cp, 1, path, 0);
    invariant++;
  }
  printf("Unicode %s: %zu normalization cases, %zu invariant scalars\n", BUNICODE_VERSION, cases, invariant);
}
static void normalization_edges(void) {
  /* a leading mark, marks out of order, a long run, Hangul, values past U+10FFFF */
  uint32_t out[4200];
  const uint32_t lead[] = {0x301, 'e', 0x301};
  CHECK(bunicode_normalize(BU_NFC, lead, 3, out, 3) == 2 && out[0] == 0x301 && out[1] == 0xe9);
  const uint32_t marks[] = {'a', 0x301, 0x316, 0x300};
  CHECK(bunicode_normalize(BU_NFD, marks, 4, out, 4) == 4 && out[1] == 0x316 && out[2] == 0x301 && out[3] == 0x300);
  CHECK(bunicode_normalize(BU_NFC, marks, 4, out, 4) == 3 && out[0] == 0xe1 && out[1] == 0x316 && out[2] == 0x300);
  static uint32_t run[4097];
  run[0] = 'a';
  for (size_t i = 1; i < 4097; i++) run[i] = i & 1 ? 0x301 : 0x316; /* 230 and 220 interleaved */
  CHECK(bunicode_normalize(BU_NFD, run, 4097, out, 4200) == 4097);
  for (size_t i = 1; i <= 2048; i++) CHECK(out[i] == 0x316);
  for (size_t i = 2049; i < 4097; i++) CHECK(out[i] == 0x301);
  const uint32_t hangul[] = {0x1100, 0x1161, 0x11a8, 0xd55c};
  CHECK(bunicode_normalize(BU_NFC, hangul, 4, out, 8) == 2 && out[0] == 0xac01 && out[1] == 0xd55c);
  CHECK(bunicode_normalize(BU_NFD, hangul + 3, 1, out, 8) == 3 && out[2] == 0x11ab);
  const uint32_t bad[] = {UINT32_MAX, 0x301};
  CHECK(bunicode_normalize(BU_NFC, bad, 2, out, 2) == 2 && out[0] == UINT32_MAX);
  CHECK(bunicode_ccc(0x301) == 230 && bunicode_ccc('a') == 0 && bunicode_ccc(UINT32_MAX) == 0);
  const uint32_t ligature[] = {0xfdfa};
  CHECK(bunicode_normalize_bound(BU_NFKC, ligature, 1) == 18 && bunicode_normalize_bound(BU_NFC, ligature, 1) == 1);
}
static void width(const uint32_t *cps, size_t length, int expected, size_t count) {
  size_t consumed = 999; CHECK(bunicode_grapheme_width(cps, length, &consumed) == expected);
  CHECK(consumed == count);
}
#define WIDTH(expected, count, ...) do { const uint32_t cps[] = {__VA_ARGS__}; width(cps, sizeof cps / sizeof *cps, expected, count); } while (0)
static void decoding(void) {
  const char *s = "aé日😀"; const char *p = s, *end = s + strlen(s);
  const uint32_t expected[] = {'a', 0xe9, 0x65e5, 0x1f600};
  for (size_t i = 0; i < 4; i++) {
    uint32_t bounded, terminated;
    const char *next = bunicode_utf8_next(p, end, &bounded);
    CHECK(next == bunicode_utf8_next(p, NULL, &terminated));
    CHECK(bounded == expected[i] && terminated == bounded); p = next;
  }
  uint32_t cp;
  CHECK(p == end && bunicode_utf8_next(p, end, &cp) == p && cp == 0);
  CHECK(bunicode_utf8_next(p, NULL, &cp) == p && cp == 0);
  const char *invalid[] = {"\x80", "\xc0\xaf", "\xc1\xbf", "\xe0\x80\xaf", "\xed\xa0\x80",
    "\xf0\x80\x80\xaf", "\xf4\x90\x80\x80", "\xf5\x80\x80\x80", "\xff", "\xe2", "\xe2\x82", "\xe2x"};
  for (size_t i = 0; i < sizeof invalid / sizeof *invalid; i++) {
    s = invalid[i];
    CHECK(bunicode_utf8_next(s, s + strlen(s), &cp) == s + 1 && cp == 0xfffd);
    CHECK(bunicode_utf8_next(s, NULL, &cp) == s + 1 && cp == 0xfffd);
  }
  /* A bounded unterminated tail must not read adjacent bytes. */
  for (size_t n = 1; n < 4; n++) {
    char *tail = malloc(n); CHECK(tail); memcpy(tail, "\xf0\x9f\x98", n);
    CHECK(bunicode_utf8_next(tail, tail + n, &cp) == tail + 1 && cp == 0xfffd); free(tail);
  }
  const char nul[] = {'a', 0, 'b'};
  CHECK(bunicode_str_width(nul, sizeof nul) == 2);
  CHECK(bunicode_str_width(NULL, 0) == 0);
  CHECK(bunicode_str_width("日本語", strlen("日本語")) == 6);
  CHECK(bunicode_str_width("e\xcc\x81", 3) == 1);
  CHECK(bunicode_str_width("👩‍💻", strlen("👩‍💻")) == 4); /* scalar compatibility */
  CHECK(bunicode_str_width("\x80\xe2\x82", 3) == 3);
  s = "日本語a"; int used;
  CHECK(bunicode_str_take(s, strlen(s), 3, &used) == strlen("日") && used == 2);
  CHECK(bunicode_str_take(s, strlen(s), INT_MAX, &used) == strlen(s) && used == 7);
  CHECK(bunicode_str_take(s, strlen(s), -1, &used) == 0 && used == 0);
  CHECK(bunicode_str_take(NULL, 0, 0, &used) == 0 && used == 0);
  CHECK(bunicode_str_take("e\xcc\x81x", 4, 1, &used) == 3 && used == 1);
}

/* Bidi (UAX #9): compare resolved levels, skipping X9-removed characters
 * ('x'), and the L2 visual order with those characters dropped. */
static const char *bidi_names[] = {
  "L", "R", "AL", "EN", "ES", "ET", "AN", "CS", "NSM", "BN", "B", "S", "WS", "ON",
  "LRE", "LRO", "RLE", "RLO", "PDF", "LRI", "RLI", "FSI", "PDI"};

/* Parses "1 x 2" into levels (255 for x); returns the count. */
static size_t parse_levels(char *p, uint8_t *out, size_t cap) {
  size_t n = 0;
  for (char *tok = strtok(p, " \t\r\n"); tok; tok = strtok(NULL, " \t\r\n")) {
    CHECK(n < cap); out[n++] = !strcmp(tok, "x") ? 255 : (uint8_t)atoi(tok);
  }
  return n;
}

static void bidi_check(const char *path, size_t number, const uint8_t *classes, const uint32_t *cps,
                       size_t n, bunicode_bidi_direction dir, int want_para,
                       const uint8_t *want, size_t nwant, const size_t *want_order, size_t norder) {
  uint8_t levels[256]; size_t order[256], visible[256], nvis = 0;
  int para = bunicode_bidi_levels(classes, cps, n, dir, levels);
  bool ok = (want_para < 0 || para == want_para) && nwant == n;
  for (size_t i = 0; ok && i < n; i++)
    if (want[i] != 255 && want[i] != levels[i]) ok = false;
  bunicode_bidi_reorder(levels, n, order);
  for (size_t v = 0; v < n; v++) if (!bunicode_bidi_removed(classes[order[v]])) visible[nvis++] = order[v];
  ok = ok && nvis == norder;
  for (size_t v = 0; ok && v < nvis; v++) if (visible[v] != want_order[v]) ok = false;
  if (!ok) {
    fprintf(stderr, "%s:%zu: direction %d: got para %d levels", path, number, dir, para);
    for (size_t i = 0; i < n; i++) fprintf(stderr, " %d", levels[i]);
    fprintf(stderr, " order");
    for (size_t v = 0; v < nvis; v++) fprintf(stderr, " %zu", visible[v]);
    fprintf(stderr, "\n"); exit(1);
  }
}

static void bidi_conformance(const char *path) {
  FILE *f = fopen(path, "rb"); CHECK(f);
  static char line[8192];
  uint8_t want[256]; size_t nwant = 0, want_order[256], norder = 0, number = 0, cases = 0;
  while (fgets(line, sizeof line, f)) {
    number++; CHECK(strchr(line, '\n') || feof(f));
    char *comment = strchr(line, '#'); if (comment) *comment = 0;
    if (!strncmp(line, "@Levels:", 8)) { nwant = parse_levels(line + 8, want, 256); continue; }
    if (!strncmp(line, "@Reorder:", 9)) {
      uint8_t tmp[256]; norder = parse_levels(line + 9, tmp, 256);
      for (size_t i = 0; i < norder; i++) want_order[i] = tmp[i];
      continue;
    }
    if (line[0] == '@') continue;
    char *semi = strchr(line, ';'); if (!semi) continue;
    *semi = 0; unsigned bits = (unsigned)strtoul(semi + 1, NULL, 16);
    uint8_t classes[256]; size_t n = 0;
    for (char *tok = strtok(line, " \t"); tok; tok = strtok(NULL, " \t")) {
      size_t k = 0;
      while (k < sizeof bidi_names / sizeof *bidi_names && strcmp(bidi_names[k], tok)) k++;
      CHECK(k < sizeof bidi_names / sizeof *bidi_names && n < 256); classes[n++] = (uint8_t)k;
    }
    if (!n) continue;
    static const bunicode_bidi_direction dirs[] = {BU_BIDI_AUTO, BU_BIDI_LTR, BU_BIDI_RTL};
    for (int b = 0; b < 3; b++)
      if (bits & (1u << b)) { bidi_check(path, number, classes, NULL, n, dirs[b], -1, want, nwant, want_order, norder); cases++; }
  }
  CHECK(!ferror(f)); fclose(f); CHECK(cases > 400000);
  printf("Unicode %s BidiTest: %zu cases\n", BUNICODE_VERSION, cases);
}

static void bidi_character_conformance(const char *path) {
  FILE *f = fopen(path, "rb"); CHECK(f);
  static char line[8192]; size_t number = 0, cases = 0;
  while (fgets(line, sizeof line, f)) {
    number++; CHECK(strchr(line, '\n') || feof(f));
    if (line[0] == '#' || line[0] == '\n' || line[0] == '\r') continue;
    char *field[5]; char *p = line;
    for (int k = 0; k < 5; k++) { field[k] = p; p = strchr(p, ';'); if (k < 4) { CHECK(p); *p++ = 0; } }
    uint32_t cps[256]; uint8_t classes[256]; size_t n = 0;
    for (char *tok = strtok(field[0], " "); tok; tok = strtok(NULL, " ")) {
      CHECK(n < 256); cps[n] = (uint32_t)strtoul(tok, NULL, 16); classes[n] = bunicode_bidi_class(cps[n]); n++;
    }
    int dir = atoi(field[1]), para = atoi(field[2]);
    uint8_t want[256], tmp[256]; size_t want_order[256];
    size_t nwant = parse_levels(field[3], want, 256);
    size_t norder = parse_levels(field[4], tmp, 256);
    for (size_t i = 0; i < norder; i++) want_order[i] = tmp[i];
    bidi_check(path, number, classes, cps, n, dir == 2 ? BU_BIDI_AUTO : dir ? BU_BIDI_RTL : BU_BIDI_LTR,
               para, want, nwant, want_order, norder);
    cases++;
  }
  CHECK(!ferror(f)); fclose(f); CHECK(cases > 90000);
  printf("Unicode %s BidiCharacterTest: %zu cases\n", BUNICODE_VERSION, cases);
}

static void bidi_edges(void) {
  CHECK(bunicode_bidi_class('a') == BU_BIDI_L && bunicode_bidi_class(0x5d0) == BU_BIDI_R);
  CHECK(bunicode_bidi_class(0x627) == BU_BIDI_AL && bunicode_bidi_class(0x2029) == BU_BIDI_B);
  CHECK(bunicode_bidi_class(UINT32_MAX) == BU_BIDI_L);
  CHECK(bunicode_bidi_mirror('(') == ')' && bunicode_bidi_mirror('a') == 'a');
  CHECK(bunicode_bidi_mirror(0x2329) == 0x232a);
  CHECK(bunicode_bidi_levels(NULL, NULL, 0, BU_BIDI_RTL, NULL) == 1);
  /* P1: each paragraph finds its own direction under AUTO. */
  uint8_t classes[] = {BU_BIDI_R, BU_BIDI_B, BU_BIDI_L, BU_BIDI_R}, levels[4]; size_t order[4];
  CHECK(bunicode_bidi_levels(classes, NULL, 4, BU_BIDI_AUTO, levels) == 1);
  CHECK(levels[0] == 1 && levels[1] == 1 && levels[2] == 0 && levels[3] == 1);
  bunicode_bidi_reorder(levels + 2, 2, order);
  CHECK(order[0] == 0 && order[1] == 1);
}
int main(int argc, char **argv) {
  for(uint32_t cp=0;cp<=0x10ffff;cp++) {
    if(cp>=0xd800 && cp<=0xdfff)continue;
    char encoded[4];size_t n=bunicode_utf8_put(cp,encoded);uint32_t decoded;
    CHECK(n>=1 && n<=4 && bunicode_utf8_next(encoded,encoded+n,&decoded)==encoded+n && decoded==cp);
  }
  CHECK(argc == 6); conformance(argv[1]); word_conformance(argv[2]); words();
  normalization_conformance(argv[3]); normalization_edges();
  bidi_edges(); bidi_conformance(argv[4]); bidi_character_conformance(argv[5]);
  CHECK(bunicode_width('a') == 1 && bunicode_width(0) == 0);
  CHECK(bunicode_width(0x301) == 0 && bunicode_width(0x200d) == 0);
  CHECK(bunicode_width(0xad) == 1 && bunicode_width(0x4e00) == 2);
  CHECK(bunicode_width(0x1160) == 0 && bunicode_width(0x1fae9) == 2);
  CHECK(bunicode_width(0xd800) == 1 && bunicode_width(UINT32_MAX) == 1);
  for (uint32_t cp = 0; cp <= 0x10ffff; cp++) {
    uint16_t props = bunicode_properties(cp);
    CHECK((props & BU_WIDTH_MASK) <= 2);
    CHECK(((props >> BU_GCB_SHIFT) & BU_GCB_MASK) <= BU_LVT);
    CHECK(bunicode_width(cp) == (props & BU_WIDTH_MASK));
  }
  width(NULL, 0, 0, 0);
  WIDTH(1, 2, 'e', 0x301, 'x');
  WIDTH(2, 3, 0x1f469, 0x200d, 0x1f4bb, 'x');
  WIDTH(2, 2, 0x1f1ec, 0x1f1e7, 0x1f1fa, 0x1f1f8);
  WIDTH(2, 2, 0x1f44d, 0x1f3ff, 'x');
  WIDTH(2, 3, 0x1100, 0x1161, 0x11a8, 'x');
  WIDTH(2, 2, 0x2764, 0xfe0f, 'x');
  WIDTH(1, 2, 0x231a, 0xfe0e, 'x');
  WIDTH(1, 3, 'a', 0xfe0f, 0xfe0f, 'x');
  WIDTH(0, 2, '\r', '\n', 'x');
  WIDTH(1, 1, UINT32_MAX, 0x301);
  WIDTH(1, 1, 'a', UINT32_MAX);
  WIDTH(2, 3, 0x915, 0x94d, 0x915, 'x');
  CHECK(bunicode_grapheme_width_effect('a', 0xfe0f) == BU_WIDTH_IGNORE);
  CHECK(bunicode_grapheme_width_effect(0x2764, 0xfe0f) == BU_WIDTH_WIDE);
  CHECK(bunicode_grapheme_width_effect(0x231a, 0xfe0e) == BU_WIDTH_NARROW);
  CHECK(bunicode_grapheme_width_effect('e', 0x301) == BU_WIDTH_UNCHANGED);
  /* More than a byte of RI pairs must not overflow state or flip parity. */
  bunicode_grapheme_state state = {0};
  for (unsigned i = 0; i < 10000; i++) CHECK(bunicode_grapheme_break(&state, 0x1f1ec) == !(i & 1));
  decoding();
  puts("Unicode scalar properties, terminal widths and bounded UTF-8 passed"); return 0;
}
