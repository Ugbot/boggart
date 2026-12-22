/* Unicode Bidirectional Algorithm (UAX #9, Unicode 16), an independent
 * implementation of the rules as numbered in the standard. Conformance is
 * checked against every case of BidiTest.txt and BidiCharacterTest.txt by
 * tests/c/unicode.c.
 */
#include "bunicode.h"
#include "bunicode_bidi_data.h"
#include <stdlib.h>
#include <string.h>

#define MAX_DEPTH 125
#define NONE SIZE_MAX

uint8_t bunicode_bidi_class(uint32_t cp) {
  if (cp > 0x10ffff) return BU_BIDI_L;
  return bunicode_bidi_pages[bunicode_bidi_page_index[cp >> 8]][cp & 255];
}

uint32_t bunicode_bidi_mirror(uint32_t cp) {
  size_t lo = 0, hi = sizeof bunicode_bidi_mirrors / sizeof bunicode_bidi_mirrors[0];
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (bunicode_bidi_mirrors[mid].cp < cp) lo = mid + 1; else hi = mid;
  }
  size_t count = sizeof bunicode_bidi_mirrors / sizeof bunicode_bidi_mirrors[0];
  return lo < count && bunicode_bidi_mirrors[lo].cp == cp ? bunicode_bidi_mirrors[lo].mirror : cp;
}

/* 1 opening, 2 closing, 0 not a paired bracket; *key identifies the pair. */
static int bracket(uint32_t cp, uint32_t *key) {
  size_t count = sizeof bunicode_bidi_brackets / sizeof bunicode_bidi_brackets[0], lo = 0, hi = count;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (bunicode_bidi_brackets[mid].cp < cp) lo = mid + 1; else hi = mid;
  }
  if (lo == count || bunicode_bidi_brackets[lo].cp != cp) return 0;
  *key = bunicode_bidi_brackets[lo].key;
  return bunicode_bidi_brackets[lo].type;
}

bool bunicode_bidi_removed(uint8_t c) {
  return c == BU_BIDI_BN || (c >= BU_BIDI_LRE && c <= BU_BIDI_PDF);
}

static bool isolate_initiator(uint8_t c) { return c == BU_BIDI_LRI || c == BU_BIDI_RLI || c == BU_BIDI_FSI; }

/* N1/N2 treat EN and AN as R. Returns L, R, or ON for anything else. */
static uint8_t strong_dir(uint8_t t) {
  if (t == BU_BIDI_L) return BU_BIDI_L;
  if (t == BU_BIDI_R || t == BU_BIDI_EN || t == BU_BIDI_AN) return BU_BIDI_R;
  return BU_BIDI_ON;
}

static bool neutral_or_isolate(uint8_t t) {
  return t == BU_BIDI_B || t == BU_BIDI_S || t == BU_BIDI_WS || t == BU_BIDI_ON ||
         t == BU_BIDI_LRI || t == BU_BIDI_RLI || t == BU_BIDI_FSI || t == BU_BIDI_PDI;
}

typedef struct {
  const uint8_t *classes;
  const uint32_t *cps;
  uint8_t *types;  /* working Bidi_Class, rewritten by the X, W and N rules */
  uint8_t *after_x; /* types as X1-X8 left them, for N0's NSM clause */
  uint8_t *levels;
  size_t *match;   /* BD9: initiator <-> matching PDI, NONE when unmatched */
  size_t *run_start, *run_end, *run_of, *seq;
  size_t *pair_open, *pair_close;
} bidi_ctx;

/* P2/P3 over [from, to): 0 for L, 1 for R/AL, -1 when no strong character
 * precedes the end; text inside isolates is skipped. */
static int first_strong(const bidi_ctx *c, size_t from, size_t to) {
  for (size_t i = from; i < to; i++) {
    uint8_t t = c->classes[i];
    if (t == BU_BIDI_L) return 0;
    if (t == BU_BIDI_R || t == BU_BIDI_AL) return 1;
    if (isolate_initiator(t)) {
      if (c->match[i] == NONE) return -1;
      i = c->match[i];
    }
  }
  return -1;
}

/* X1-X8 for one paragraph [start, end). */
static void explicit_levels(bidi_ctx *c, size_t start, size_t end, uint8_t para) {
  struct { uint8_t level, override; bool isolate; } stack[MAX_DEPTH + 2];
  size_t depth = 1, overflow_isolate = 0, overflow_embedding = 0, valid_isolate = 0;
  stack[0].level = para; stack[0].override = BU_BIDI_ON; stack[0].isolate = false;
  for (size_t i = start; i < end; i++) {
    uint8_t t = c->classes[i];
    c->types[i] = t;
    c->levels[i] = stack[depth - 1].level;
    switch (t) {
    case BU_BIDI_RLE: case BU_BIDI_LRE: case BU_BIDI_RLO: case BU_BIDI_LRO: {
      bool rtl = t == BU_BIDI_RLE || t == BU_BIDI_RLO;
      unsigned cur = stack[depth - 1].level;
      unsigned next = rtl ? (cur + 1) | 1 : (cur + 2) & ~1u;
      if (next <= MAX_DEPTH && !overflow_isolate && !overflow_embedding) {
        stack[depth].level = (uint8_t)next;
        stack[depth].override = t == BU_BIDI_RLO ? BU_BIDI_R : t == BU_BIDI_LRO ? BU_BIDI_L : BU_BIDI_ON;
        stack[depth].isolate = false;
        depth++;
      } else if (!overflow_isolate) {
        overflow_embedding++;
      }
      break;
    }
    case BU_BIDI_RLI: case BU_BIDI_LRI: case BU_BIDI_FSI: {
      if (stack[depth - 1].override != BU_BIDI_ON) c->types[i] = stack[depth - 1].override;
      bool rtl = t == BU_BIDI_RLI;
      if (t == BU_BIDI_FSI) rtl = first_strong(c, i + 1, c->match[i] == NONE ? end : c->match[i]) == 1;
      unsigned cur = stack[depth - 1].level;
      unsigned next = rtl ? (cur + 1) | 1 : (cur + 2) & ~1u;
      if (next <= MAX_DEPTH && !overflow_isolate && !overflow_embedding) {
        valid_isolate++;
        stack[depth].level = (uint8_t)next;
        stack[depth].override = BU_BIDI_ON;
        stack[depth].isolate = true;
        depth++;
      } else {
        overflow_isolate++;
      }
      break;
    }
    case BU_BIDI_PDI:
      if (overflow_isolate) {
        overflow_isolate--;
      } else if (valid_isolate) {
        overflow_embedding = 0;
        while (!stack[depth - 1].isolate) depth--;
        depth--;
        valid_isolate--;
      }
      c->levels[i] = stack[depth - 1].level;
      if (stack[depth - 1].override != BU_BIDI_ON) c->types[i] = stack[depth - 1].override;
      break;
    case BU_BIDI_PDF:
      if (overflow_isolate) {
      } else if (overflow_embedding) {
        overflow_embedding--;
      } else if (!stack[depth - 1].isolate && depth >= 2) {
        depth--;
      }
      break;
    case BU_BIDI_B:
      c->levels[i] = para;
      break;
    case BU_BIDI_BN:
      break;
    default:
      if (stack[depth - 1].override != BU_BIDI_ON) c->types[i] = stack[depth - 1].override;
    }
  }
}

/* Previous or next character not removed by X9 within [start, end). */
static size_t prev_kept(const bidi_ctx *c, size_t i, size_t start) {
  while (i > start) { i--; if (!bunicode_bidi_removed(c->classes[i])) return i; }
  return NONE;
}
static size_t next_kept(const bidi_ctx *c, size_t i, size_t end) {
  for (i++; i < end; i++) if (!bunicode_bidi_removed(c->classes[i])) return i;
  return NONE;
}

static void sort_pairs(size_t *open, size_t *close, size_t count) {
  for (size_t i = 1; i < count; i++) {
    size_t o = open[i], cl = close[i], j = i;
    while (j > 0 && open[j - 1] > o) { open[j] = open[j - 1]; close[j] = close[j - 1]; j--; }
    open[j] = o; close[j] = cl;
  }
}

/* N0 over one isolating run sequence (seq holds sequence indices). */
static void brackets(bidi_ctx *c, const size_t *seq, size_t n, uint8_t sos, uint8_t e) {
  if (!c->cps) return;
  /* BD16 with its fixed 63-entry stack; pairs are indices into seq. */
  struct { uint32_t key; size_t at; } stack[63];
  size_t depth = 0, pairs = 0;
  for (size_t k = 0; k < n; k++) {
    size_t i = seq[k];
    if (c->types[i] != BU_BIDI_ON) continue;
    uint32_t key;
    int kind = bracket(c->cps[i], &key);
    if (kind == 1) {
      if (depth == 63) break;
      stack[depth].key = key; stack[depth].at = k; depth++;
    } else if (kind == 2) {
      for (size_t d = depth; d > 0; d--) {
        if (stack[d - 1].key == key) {
          c->pair_open[pairs] = stack[d - 1].at; c->pair_close[pairs] = k; pairs++;
          depth = d - 1;
          break;
        }
      }
    }
  }
  sort_pairs(c->pair_open, c->pair_close, pairs);
  uint8_t opposite = e == BU_BIDI_L ? BU_BIDI_R : BU_BIDI_L;
  for (size_t p = 0; p < pairs; p++) {
    size_t o = c->pair_open[p], cl = c->pair_close[p];
    bool found_e = false, found_opposite = false;
    for (size_t k = o + 1; k < cl; k++) {
      uint8_t d = strong_dir(c->types[seq[k]]);
      if (d == e) { found_e = true; break; }
      if (d == opposite) found_opposite = true;
    }
    uint8_t set;
    if (found_e) {
      set = e;
    } else if (found_opposite) {
      uint8_t before = sos;
      for (size_t k = o; k > 0; k--) {
        uint8_t d = strong_dir(c->types[seq[k - 1]]);
        if (d != BU_BIDI_ON) { before = d; break; }
      }
      set = before == opposite ? opposite : e;
    } else {
      continue;
    }
    c->types[seq[o]] = c->types[seq[cl]] = set;
    /* NSMs that W1 folded into a bracket follow it to its new direction. */
    for (size_t k = o + 1; k < n && c->after_x[seq[k]] == BU_BIDI_NSM; k++) c->types[seq[k]] = set;
    for (size_t k = cl + 1; k < n && c->after_x[seq[k]] == BU_BIDI_NSM; k++) c->types[seq[k]] = set;
  }
}

/* W1-W7, N0-N2 on one isolating run sequence. */
static void resolve_sequence(bidi_ctx *c, const size_t *seq, size_t n, uint8_t sos, uint8_t eos, uint8_t level) {
  uint8_t *t = c->types;
#define T(k) t[seq[k]]
  for (size_t k = 0; k < n; k++) c->after_x[seq[k]] = T(k);
  for (size_t k = 0; k < n; k++) { /* W1 */
    if (T(k) != BU_BIDI_NSM) continue;
    if (!k) { T(k) = sos; continue; }
    uint8_t prev = T(k - 1);
    T(k) = isolate_initiator(prev) || prev == BU_BIDI_PDI ? BU_BIDI_ON : prev;
  }
  uint8_t last = sos;
  for (size_t k = 0; k < n; k++) { /* W2, W3 */
    uint8_t x = T(k);
    if (x == BU_BIDI_L || x == BU_BIDI_R || x == BU_BIDI_AL) last = x;
    else if (x == BU_BIDI_EN && last == BU_BIDI_AL) T(k) = BU_BIDI_AN;
  }
  for (size_t k = 0; k < n; k++) if (T(k) == BU_BIDI_AL) T(k) = BU_BIDI_R;
  for (size_t k = 1; k + 1 < n; k++) { /* W4 */
    uint8_t x = T(k), a = T(k - 1), b = T(k + 1);
    if (x == BU_BIDI_ES && a == BU_BIDI_EN && b == BU_BIDI_EN) T(k) = BU_BIDI_EN;
    else if (x == BU_BIDI_CS && a == b && (a == BU_BIDI_EN || a == BU_BIDI_AN)) T(k) = a;
  }
  for (size_t k = 0; k < n;) { /* W5 */
    if (T(k) != BU_BIDI_ET) { k++; continue; }
    size_t j = k;
    while (j < n && T(j) == BU_BIDI_ET) j++;
    if ((k > 0 && T(k - 1) == BU_BIDI_EN) || (j < n && T(j) == BU_BIDI_EN))
      for (size_t m = k; m < j; m++) T(m) = BU_BIDI_EN;
    k = j;
  }
  for (size_t k = 0; k < n; k++) { /* W6 */
    uint8_t x = T(k);
    if (x == BU_BIDI_ES || x == BU_BIDI_ET || x == BU_BIDI_CS) T(k) = BU_BIDI_ON;
  }
  last = sos;
  for (size_t k = 0; k < n; k++) { /* W7 */
    uint8_t x = T(k);
    if (x == BU_BIDI_L || x == BU_BIDI_R) last = x;
    else if (x == BU_BIDI_EN && last == BU_BIDI_L) T(k) = BU_BIDI_L;
  }
  uint8_t e = level & 1 ? BU_BIDI_R : BU_BIDI_L;
  brackets(c, seq, n, sos, e);
  for (size_t k = 0; k < n;) { /* N1, N2 */
    if (!neutral_or_isolate(T(k))) { k++; continue; }
    size_t j = k;
    while (j < n && neutral_or_isolate(T(j))) j++;
    uint8_t before = k ? strong_dir(T(k - 1)) : sos;
    uint8_t after = j < n ? strong_dir(T(j)) : eos;
    uint8_t set = before == after ? before : e;
    for (size_t m = k; m < j; m++) T(m) = set;
    k = j;
  }
#undef T
}

static void paragraph(bidi_ctx *c, size_t start, size_t end, uint8_t para) {
  explicit_levels(c, start, end, para);
  /* X10 / BD7: level runs over the characters X9 keeps. */
  size_t runs = 0;
  for (size_t i = start; i < end; i++) {
    if (bunicode_bidi_removed(c->classes[i])) continue;
    if (!runs || c->levels[i] != c->levels[c->run_end[runs - 1]]) c->run_start[runs++] = i;
    c->run_end[runs - 1] = i;
    c->run_of[i] = runs - 1;
  }
  /* BD13: isolating run sequences, chained from initiator to matching PDI. */
  for (size_t r = 0; r < runs; r++) {
    size_t first = c->run_start[r];
    if (c->classes[first] == BU_BIDI_PDI && c->match[first] != NONE) continue;
    size_t n = 0, cur = r;
    for (;;) {
      for (size_t i = c->run_start[cur]; i <= c->run_end[cur]; i++)
        if (!bunicode_bidi_removed(c->classes[i])) c->seq[n++] = i;
      size_t last = c->run_end[cur];
      if (!isolate_initiator(c->classes[last]) || c->match[last] == NONE) break;
      cur = c->run_of[c->match[last]];
    }
    uint8_t level = c->levels[c->seq[0]];
    size_t before = prev_kept(c, c->seq[0], start);
    size_t lastpos = c->seq[n - 1];
    size_t after = isolate_initiator(c->classes[lastpos]) ? NONE : next_kept(c, lastpos, end);
    uint8_t lb = before == NONE ? para : c->levels[before];
    uint8_t la = after == NONE ? para : c->levels[after];
    uint8_t sos = (lb > level ? lb : level) & 1 ? BU_BIDI_R : BU_BIDI_L;
    uint8_t eos = (la > level ? la : level) & 1 ? BU_BIDI_R : BU_BIDI_L;
    resolve_sequence(c, c->seq, n, sos, eos, level);
  }
  /* I1, I2; removed characters take the level before them. */
  uint8_t prev = para;
  for (size_t i = start; i < end; i++) {
    if (bunicode_bidi_removed(c->classes[i])) { c->levels[i] = prev; continue; }
    uint8_t t = c->types[i], lv = c->levels[i];
    if (!(lv & 1)) { if (t == BU_BIDI_R) lv += 1; else if (t == BU_BIDI_AN || t == BU_BIDI_EN) lv += 2; }
    else if (t == BU_BIDI_L || t == BU_BIDI_EN || t == BU_BIDI_AN) lv += 1;
    c->levels[i] = prev = lv;
  }
  /* L1 on original classes: separators, and whitespace, isolate controls and
   * removed characters before them or at the end of the line. */
  bool trailing = true;
  for (size_t i = end; i > start; i--) {
    uint8_t t = c->classes[i - 1];
    if (t == BU_BIDI_S || t == BU_BIDI_B) { c->levels[i - 1] = para; trailing = true; }
    else if (trailing && (t == BU_BIDI_WS || isolate_initiator(t) || t == BU_BIDI_PDI || bunicode_bidi_removed(t)))
      c->levels[i - 1] = para;
    else trailing = false;
  }
}

int bunicode_bidi_levels(const uint8_t *classes, const uint32_t *cps, size_t n,
                         bunicode_bidi_direction direction, uint8_t *levels) {
  if (!n) return direction == BU_BIDI_RTL ? 1 : 0;
  if (n > SIZE_MAX / (8 * sizeof(size_t) + 2)) return -1;
  size_t *mem = malloc(n * 8 * sizeof(size_t) + n * 2);
  if (!mem) return -1;
  bidi_ctx c = {
    .classes = classes, .cps = cps, .levels = levels,
    .match = mem, .run_start = mem + n, .run_end = mem + 2 * n, .run_of = mem + 3 * n,
    .seq = mem + 4 * n, .pair_open = mem + 5 * n, .pair_close = mem + 6 * n,
  };
  /* mem + 7n is the isolate stack for BD9; the byte arrays follow. */
  size_t *open = mem + 7 * n;
  c.types = (uint8_t *)(mem + 8 * n);
  c.after_x = c.types + n;
  int first = -1;
  for (size_t start = 0; start < n;) {
    size_t end = start;
    while (end < n && classes[end] != BU_BIDI_B) end++;
    if (end < n) end++; /* P1: the separator belongs to its paragraph */
    size_t depth = 0; /* BD9 */
    for (size_t i = start; i < end; i++) {
      c.match[i] = NONE;
      if (isolate_initiator(classes[i])) open[depth++] = i;
      else if (classes[i] == BU_BIDI_PDI && depth) { size_t o = open[--depth]; c.match[o] = i; c.match[i] = o; }
    }
    uint8_t para;
    if (direction == BU_BIDI_AUTO) para = first_strong(&c, start, end) == 1;
    else para = direction == BU_BIDI_RTL;
    if (first < 0) first = para;
    paragraph(&c, start, end, para);
    start = end;
  }
  free(mem);
  return first;
}

void bunicode_bidi_reorder(const uint8_t *levels, size_t n, size_t *order) {
  uint8_t highest = 0, lowest_odd = 255;
  for (size_t i = 0; i < n; i++) {
    order[i] = i;
    if (levels[i] > highest) highest = levels[i];
    if (levels[i] & 1 && levels[i] < lowest_odd) lowest_odd = levels[i];
  }
  for (unsigned level = highest; level >= lowest_odd && level > 0; level--) {
    for (size_t i = 0; i < n;) {
      if (levels[order[i]] < level) { i++; continue; }
      size_t j = i;
      while (j < n && levels[order[j]] >= level) j++;
      for (size_t a = i, b = j - 1; a < b; a++, b--) { size_t s = order[a]; order[a] = order[b]; order[b] = s; }
      i = j;
    }
  }
}
