/* Unicode normalization (UAX #15): NFD, NFC, NFKD and NFKC. Written for
 * boggart from the specification; the mappings are generated from the UCD by
 * tools/genwidth.py into bunicode_norm_data.h and checked against every line
 * of NormalizationTest.txt (tests/c/unicode.c). */
#include "bunicode.h"
#include "bunicode_norm_data.h"
#include <stdlib.h>
#include <string.h>

/* Hangul syllables decompose and compose arithmetically (Unicode 3.12). */
#define S_BASE 0xac00u
#define L_BASE 0x1100u
#define V_BASE 0x1161u
#define T_BASE 0x11a7u
#define L_COUNT 19u
#define V_COUNT 21u
#define T_COUNT 28u
#define N_COUNT (V_COUNT * T_COUNT)
#define S_COUNT (L_COUNT * N_COUNT)
/* The longest full decomposition of one scalar (U+FDFA, NFKD) */
#define MAX_EXPANSION 18u

uint8_t bunicode_ccc(uint32_t cp) {
  if (cp > 0x10ffff) return 0;
  return bunicode_ccc_pages[bunicode_ccc_page_index[cp >> 8]][cp & 255];
}

static long lookup(uint32_t cp) {
  size_t lo = 0, hi = sizeof bunicode_decompositions / sizeof bunicode_decompositions[0];
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (bunicode_decompositions[mid].cp < cp) lo = mid + 1;
    else hi = mid;
  }
  if (lo < sizeof bunicode_decompositions / sizeof bunicode_decompositions[0] && bunicode_decompositions[lo].cp == cp)
    return (long)lo;
  return -1;
}
/* The full decomposition of cp into out (if not NULL); returns its length. */
static size_t decompose(uint32_t cp, bool compat, uint32_t *out) {
  if (cp - S_BASE < S_COUNT) {
    uint32_t s = cp - S_BASE, t = s % T_COUNT;
    if (out) {
      out[0] = L_BASE + s / N_COUNT; out[1] = V_BASE + (s % N_COUNT) / T_COUNT;
      if (t) out[2] = T_BASE + t;
    }
    return t ? 3 : 2;
  }
  long i = lookup(cp);
  if (i < 0 || (bunicode_decompositions[i].compat && !compat)) {
    if (out) out[0] = cp;
    return 1;
  }
  size_t n = 0;
  const uint32_t *mapping = bunicode_decomposition_pool + bunicode_decompositions[i].offset;
  for (unsigned k = 0; k < bunicode_decompositions[i].length; k++) n += decompose(mapping[k], compat, out ? out + n : NULL);
  return n;
}

/* Canonical ordering: each run of non-starters sorted stably by class. Runs
 * are short in text, but a program can send a million combining marks, so a
 * long run is counting-sorted instead of insertion-sorted. */
static void order(uint32_t *s, size_t n) {
  for (size_t i = 0; i < n;) {
    if (!bunicode_ccc(s[i])) { i++; continue; }
    size_t end = i;
    while (end < n && bunicode_ccc(s[end])) end++;
    size_t length = end - i; uint32_t *copy = length > 32 ? malloc(length * sizeof *copy) : NULL;
    if (copy) {
      size_t start[257] = {0};
      memcpy(copy, s + i, length * sizeof *copy);
      for (size_t k = 0; k < length; k++) start[bunicode_ccc(copy[k]) + 1]++;
      for (unsigned c = 1; c <= 256; c++) start[c] += start[c - 1];
      for (size_t k = 0; k < length; k++) s[i + start[bunicode_ccc(copy[k])]++] = copy[k];
      free(copy);
    } else
      for (size_t k = i + 1; k < end; k++) {
        uint32_t cp = s[k]; uint8_t c = bunicode_ccc(cp); size_t j = k;
        while (j > i && bunicode_ccc(s[j - 1]) > c) { s[j] = s[j - 1]; j--; }
        s[j] = cp;
      }
    i = end;
  }
}

static uint32_t compose_pair(uint32_t a, uint32_t b) {
  if (a - L_BASE < L_COUNT && b - V_BASE < V_COUNT) return S_BASE + ((a - L_BASE) * V_COUNT + (b - V_BASE)) * T_COUNT;
  if (a - S_BASE < S_COUNT && (a - S_BASE) % T_COUNT == 0 && b - T_BASE - 1 < T_COUNT - 1) return a + (b - T_BASE);
  size_t lo = 0, hi = sizeof bunicode_compositions / sizeof bunicode_compositions[0];
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    uint32_t f = bunicode_compositions[mid].first, g = bunicode_compositions[mid].second;
    if (f < a || (f == a && g < b)) lo = mid + 1;
    else hi = mid;
  }
  if (lo < sizeof bunicode_compositions / sizeof bunicode_compositions[0] && bunicode_compositions[lo].first == a
      && bunicode_compositions[lo].second == b)
    return bunicode_compositions[lo].composite;
  return 0;
}
/* Canonical composition (UAX #15 section 3.11), in place. A character
 * composes with the last starter unless something between them is blocking:
 * a starter, or a mark of the same or a higher class. */
static size_t compose(uint32_t *s, size_t n) {
  if (!n) return 0;
  size_t starter = 0, kept = 1;
  /* a leading non-starter has no starter to join: block everything after */
  unsigned last = bunicode_ccc(s[0]) ? 256 : 0;
  for (size_t i = 1; i < n; i++) {
    uint32_t cp = s[i]; unsigned c = bunicode_ccc(cp);
    uint32_t composite = last == 256 ? 0 : compose_pair(s[starter], cp);
    if (composite && (last < c || last == 0)) { s[starter] = composite; continue; }
    if (!c) { starter = kept; last = 0; }
    else last = c;
    s[kept++] = cp;
  }
  return kept;
}

size_t bunicode_normalize_bound(bunicode_form form, const uint32_t *in, size_t n) {
  bool compat = form == BU_NFKD || form == BU_NFKC; size_t total = 0;
  for (size_t i = 0; i < n; i++) {
    size_t k = decompose(in[i], compat, NULL);
    if (total > SIZE_MAX - k) return SIZE_MAX;
    total += k;
  }
  return total;
}
size_t bunicode_normalize(bunicode_form form, const uint32_t *in, size_t n, uint32_t *out, size_t capacity) {
  bool compat = form == BU_NFKD || form == BU_NFKC; size_t used = 0;
  for (size_t i = 0; i < n; i++) {
    if (capacity - used < MAX_EXPANSION && decompose(in[i], compat, NULL) > capacity - used) return SIZE_MAX;
    used += decompose(in[i], compat, out + used);
  }
  order(out, used);
  return form == BU_NFC || form == BU_NFKC ? compose(out, used) : used;
}
