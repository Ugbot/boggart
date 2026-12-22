/* Written for boggart from RFC 1950 and RFC 1951. Canonical Huffman codes are
 * decoded a bit at a time against per-length counts (the approach of Mark
 * Adler's puff.c, re-implemented here): slower than table lookup, but the
 * inputs are terminal images, already bounded by the caller's limit, and
 * there is no table to get wrong. */
#include "binflate.h"
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#define MAX_BITS 15
#define LITERALS 288
#define DISTANCES 30

typedef struct {
  const uint8_t *in; size_t length, position;
  uint32_t buffer; unsigned count; bool short_input;
  uint8_t *out; size_t used, capacity, limit;
} inflater;
typedef struct { uint16_t count[MAX_BITS + 1], symbol[LITERALS]; } huffman;

static uint32_t bits(inflater *s, unsigned need) {
  uint32_t value = s->buffer;
  while (s->count < need) {
    /* Reading past the end yields zeros and a flag the caller checks: every
     * decode path is bounded by its own counts, so it ends regardless. */
    if (s->position >= s->length) { s->short_input = true; return 0; }
    value |= (uint32_t)s->in[s->position++] << s->count; s->count += 8;
  }
  s->buffer = value >> need; s->count -= need;
  return value & ((1u << need) - 1);
}
static binflate_status put(inflater *s, uint8_t byte) {
  if (s->used == s->capacity) {
    if (s->used >= s->limit) return BINFLATE_TOO_BIG;
    size_t want = s->capacity ? s->capacity * 2 : 4096;
    if (want > s->limit) want = s->limit;
    uint8_t *grown = realloc(s->out, want);
    if (!grown) return BINFLATE_NOMEM;
    s->out = grown; s->capacity = want;
  }
  s->out[s->used++] = byte; return BINFLATE_OK;
}

/* Returns 0 for a complete code, >0 for an incomplete one, <0 for an
 * over-subscribed (impossible) one. */
static int build(huffman *h, const uint8_t *lengths, unsigned n) {
  uint16_t offsets[MAX_BITS + 1];
  memset(h->count, 0, sizeof h->count);
  for (unsigned i = 0; i < n; i++) h->count[lengths[i]]++;
  if (h->count[0] == n) return 0;
  int left = 1;
  for (unsigned len = 1; len <= MAX_BITS; len++) {
    left <<= 1; left -= h->count[len];
    if (left < 0) return left;
  }
  offsets[1] = 0;
  for (unsigned len = 1; len < MAX_BITS; len++) offsets[len + 1] = (uint16_t)(offsets[len] + h->count[len]);
  for (unsigned i = 0; i < n; i++) if (lengths[i]) h->symbol[offsets[lengths[i]]++] = (uint16_t)i;
  return left;
}
static int decode(inflater *s, const huffman *h) {
  int code = 0, first = 0, index = 0;
  for (unsigned len = 1; len <= MAX_BITS; len++) {
    code |= (int)bits(s, 1);
    if (s->short_input) return -1;
    int count = h->count[len];
    if (code - count < first) return h->symbol[index + (code - first)];
    index += count; first += count; first <<= 1; code <<= 1;
  }
  return -1;
}

static const uint16_t length_base[29] = {3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
  35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258};
static const uint8_t length_extra[29] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
  3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0};
static const uint16_t distance_base[DISTANCES] = {1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
  257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577};
static const uint8_t distance_extra[DISTANCES] = {0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
  7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13};

static binflate_status codes(inflater *s, const huffman *literals, const huffman *distances) {
  for (;;) {
    int symbol = decode(s, literals);
    if (symbol < 0) return BINFLATE_BAD;
    if (symbol < 256) {
      binflate_status r = put(s, (uint8_t)symbol);
      if (r != BINFLATE_OK) return r;
      continue;
    }
    if (symbol == 256) return BINFLATE_OK;
    symbol -= 257;
    if (symbol >= 29) return BINFLATE_BAD;
    size_t length = length_base[symbol] + bits(s, length_extra[symbol]);
    int d = decode(s, distances);
    if (d < 0 || d >= DISTANCES) return BINFLATE_BAD;
    size_t distance = distance_base[d] + bits(s, distance_extra[d]);
    if (s->short_input || distance > s->used) return BINFLATE_BAD;
    /* byte by byte: a copy may overlap the bytes it is producing */
    while (length--) {
      binflate_status r = put(s, s->out[s->used - distance]);
      if (r != BINFLATE_OK) return r;
    }
  }
}
static binflate_status stored(inflater *s) {
  s->buffer = 0; s->count = 0; /* to the byte boundary */
  if (s->length - s->position < 4) return BINFLATE_BAD;
  const uint8_t *p = s->in + s->position;
  unsigned length = p[0] | (unsigned)p[1] << 8, check = p[2] | (unsigned)p[3] << 8;
  if (length != (~check & 0xffffu)) return BINFLATE_BAD;
  s->position += 4;
  if (s->length - s->position < length) return BINFLATE_BAD;
  for (unsigned i = 0; i < length; i++) {
    binflate_status r = put(s, s->in[s->position + i]);
    if (r != BINFLATE_OK) return r;
  }
  s->position += length;
  return BINFLATE_OK;
}
static binflate_status fixed(inflater *s) {
  /* Rebuilt per block rather than cached in statics: two terminals may
   * inflate on two threads, and building costs less than one image row. */
  huffman literals, distances; uint8_t lengths[LITERALS];
  unsigned i = 0;
  for (; i < 144; i++) lengths[i] = 8;
  for (; i < 256; i++) lengths[i] = 9;
  for (; i < 280; i++) lengths[i] = 7;
  for (; i < LITERALS; i++) lengths[i] = 8;
  build(&literals, lengths, LITERALS);
  for (i = 0; i < DISTANCES; i++) lengths[i] = 5;
  build(&distances, lengths, DISTANCES);
  return codes(s, &literals, &distances);
}
static binflate_status dynamic(inflater *s) {
  static const uint8_t order[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};
  uint8_t lengths[LITERALS + DISTANCES];
  huffman literals, distances;
  unsigned nliterals = bits(s, 5) + 257, ndistances = bits(s, 5) + 1, ncodes = bits(s, 4) + 4;
  if (s->short_input || nliterals > 286 || ndistances > DISTANCES) return BINFLATE_BAD;
  memset(lengths, 0, 19);
  for (unsigned i = 0; i < ncodes; i++) lengths[order[i]] = (uint8_t)bits(s, 3);
  if (s->short_input || build(&literals, lengths, 19) != 0) return BINFLATE_BAD;
  for (unsigned i = 0; i < nliterals + ndistances;) {
    int symbol = decode(s, &literals);
    if (symbol < 0) return BINFLATE_BAD;
    if (symbol < 16) { lengths[i++] = (uint8_t)symbol; continue; }
    uint8_t value = 0; unsigned repeat;
    if (symbol == 16) {
      if (!i) return BINFLATE_BAD;
      value = lengths[i - 1]; repeat = 3 + bits(s, 2);
    } else if (symbol == 17) repeat = 3 + bits(s, 3);
    else repeat = 11 + bits(s, 7);
    if (s->short_input || i + repeat > nliterals + ndistances) return BINFLATE_BAD;
    while (repeat--) lengths[i++] = value;
  }
  if (!lengths[256]) return BINFLATE_BAD; /* no end-of-block code */
  /* An incomplete code is legal only as a single one-bit code (RFC 1951 3.2.7). */
  int left = build(&literals, lengths, nliterals);
  if (left < 0 || (left > 0 && nliterals - literals.count[0] != 1)) return BINFLATE_BAD;
  left = build(&distances, lengths + nliterals, ndistances);
  if (left < 0 || (left > 0 && ndistances - distances.count[0] != 1)) return BINFLATE_BAD;
  return codes(s, &literals, &distances);
}

binflate_status binflate_zlib(const uint8_t *in, size_t length, size_t limit, uint8_t **out, size_t *out_length) {
  *out = NULL; *out_length = 0;
  /* CM 8 (deflate), window at most 32 KiB, header check, no preset dictionary */
  if (length < 6 || (in[0] & 15) != 8 || (in[0] >> 4) > 7 || ((unsigned)in[0] << 8 | in[1]) % 31 || (in[1] & 0x20))
    return BINFLATE_BAD;
  inflater s = {in, length, 2, 0, 0, false, NULL, 0, 0, limit};
  binflate_status r = BINFLATE_OK; uint32_t last;
  do {
    last = bits(&s, 1);
    uint32_t type = bits(&s, 2);
    if (s.short_input) { r = BINFLATE_BAD; break; }
    if (type == 0) r = stored(&s);
    else if (type == 1) r = fixed(&s);
    else if (type == 2) r = dynamic(&s);
    else r = BINFLATE_BAD;
  } while (r == BINFLATE_OK && !last);
  if (r == BINFLATE_OK) {
    if (s.short_input || s.length - s.position < 4) r = BINFLATE_BAD;
    else {
      uint32_t a = 1, b = 0;
      /* 5552 bytes is the most that cannot overflow b before the modulo */
      for (size_t i = 0; i < s.used;) {
        size_t end = s.used - i > 5552 ? i + 5552 : s.used;
        for (; i < end; i++) { a += s.out[i]; b += a; }
        a %= 65521; b %= 65521;
      }
      const uint8_t *p = s.in + s.position;
      uint32_t want = (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
      if ((b << 16 | a) != want) r = BINFLATE_BAD;
    }
  }
  if (r != BINFLATE_OK) { free(s.out); return r; }
  *out = s.out; *out_length = s.used;
  return BINFLATE_OK;
}
