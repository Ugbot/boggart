/* Written for boggart from the PNG specification (W3C, second edition):
 * chunk layout (5.3), colour types and bit depths (11.2.2), filters (9),
 * Adam7 (8.2) and tRNS (11.3.2.1). CRCs are not checked: a terminal shows
 * what it was sent, and the zlib stream carries its own Adler-32. */
#include "bpng.h"
#include "binflate.h"
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }

typedef struct {
  uint32_t width, height; unsigned depth, type, channels, bits;
  uint8_t palette[256][4]; unsigned palette_size;
  bool keyed; uint16_t key[3]; /* tRNS for grey and RGB: the one transparent colour */
} png;

static size_t stride(const png *p, uint32_t width) { return ((size_t)width * p->bits + 7) / 8; }
static uint8_t paeth(uint8_t a, uint8_t b, uint8_t c) {
  int p = a + b - c, pa = abs(p - a), pb = abs(p - b), pc = abs(p - c);
  return pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
}
/* Undo one row's filter in place; prior is the unfiltered row above, or NULL. */
static bool unfilter(uint8_t kind, uint8_t *row, const uint8_t *prior, size_t n, size_t bpp) {
  for (size_t i = 0; i < n; i++) {
    uint8_t a = i >= bpp ? row[i - bpp] : 0, b = prior ? prior[i] : 0, c = prior && i >= bpp ? prior[i - bpp] : 0;
    switch (kind) {
      case 0: return true;
      case 1: row[i] += a; break;
      case 2: row[i] += b; break;
      case 3: row[i] += (uint8_t)((a + b) / 2); break;
      case 4: row[i] += paeth(a, b, c); break;
      default: return false;
    }
  }
  return true;
}
/* Sample x of channel ch, at the image's own depth. */
static uint16_t sample(const png *p, const uint8_t *row, uint32_t x, unsigned ch) {
  if (p->depth == 16) { const uint8_t *s = row + ((size_t)x * p->channels + ch) * 2; return (uint16_t)(s[0] << 8 | s[1]); }
  if (p->depth == 8) return row[(size_t)x * p->channels + ch];
  size_t bit = (size_t)x * p->depth; /* depths below 8 have one channel */
  return (uint16_t)(row[bit / 8] >> (8 - p->depth - bit % 8) & ((1u << p->depth) - 1));
}
static uint8_t eight(const png *p, uint16_t v) {
  if (p->depth == 16) return (uint8_t)(v >> 8);
  if (p->depth == 8) return (uint8_t)v;
  return (uint8_t)(v * 255 / ((1u << p->depth) - 1));
}
static void pixel(const png *p, const uint8_t *row, uint32_t x, uint8_t *out) {
  uint16_t s0 = sample(p, row, x, 0);
  switch (p->type) {
    case 0: out[0] = out[1] = out[2] = eight(p, s0); out[3] = p->keyed && s0 == p->key[0] ? 0 : 255; break;
    case 2: {
      uint16_t s1 = sample(p, row, x, 1), s2 = sample(p, row, x, 2);
      out[0] = eight(p, s0); out[1] = eight(p, s1); out[2] = eight(p, s2);
      out[3] = p->keyed && s0 == p->key[0] && s1 == p->key[1] && s2 == p->key[2] ? 0 : 255;
      break;
    }
    case 3: memcpy(out, s0 < p->palette_size ? p->palette[s0] : (const uint8_t[4]){0, 0, 0, 255}, 4); break;
    case 4: out[0] = out[1] = out[2] = eight(p, s0); out[3] = eight(p, sample(p, row, x, 1)); break;
    default: for (unsigned c = 0; c < 4; c++) out[c] = eight(p, sample(p, row, x, c)); break;
  }
}

static const uint8_t adam7[7][4] = { /* x0, y0, dx, dy */
  {0, 0, 8, 8}, {4, 0, 8, 8}, {0, 4, 4, 8}, {2, 0, 4, 4}, {0, 2, 2, 4}, {1, 0, 2, 2}, {0, 1, 1, 2}};
static uint32_t span(uint32_t size, unsigned start, unsigned step) { return size > start ? (size - start + step - 1) / step : 0; }

bpng_status bpng_decode(const uint8_t *in, size_t length, size_t limit, uint8_t **rgba, uint32_t *width, uint32_t *height) {
  *rgba = NULL; *width = *height = 0;
  if (length < 8 || memcmp(in, "\x89PNG\r\n\x1a\n", 8)) return BPNG_BAD;
  png p; memset(&p, 0, sizeof p);
  bool header = false, interlaced = false; size_t at = 8;
  uint8_t *idat = NULL; size_t idat_length = 0;
  bpng_status status = BPNG_BAD;
  while (at + 12 <= length) {
    uint32_t n = be32(in + at); const uint8_t *kind = in + at + 4, *data = in + at + 8;
    if (n > length - at - 12) goto done;
    if (!memcmp(kind, "IHDR", 4)) {
      if (n != 13 || header) goto done;
      p.width = be32(data); p.height = be32(data + 4); p.depth = data[8]; p.type = data[9];
      if (data[10] || data[11] || data[12] > 1 || !p.width || !p.height) goto done;
      interlaced = data[12] == 1;
      static const unsigned channels[7] = {1, 0, 3, 1, 2, 0, 4};
      if (p.type > 6 || !(p.channels = channels[p.type])) goto done;
      bool ok = p.depth == 8 || p.depth == 16;
      if (p.type == 0) ok = ok || p.depth == 1 || p.depth == 2 || p.depth == 4;
      if (p.type == 3) ok = p.depth != 16 && (ok || p.depth == 1 || p.depth == 2 || p.depth == 4);
      if (!ok) goto done;
      p.bits = p.channels * p.depth; header = true;
      if ((uint64_t)p.width * p.height * 4 > limit) { status = BPNG_TOO_BIG; goto done; }
    } else if (!header) goto done;
    else if (!memcmp(kind, "PLTE", 4)) {
      if (n % 3 || n > 768) goto done;
      p.palette_size = n / 3;
      for (unsigned i = 0; i < p.palette_size; i++) {
        memcpy(p.palette[i], data + i * 3, 3); p.palette[i][3] = 255;
      }
    } else if (!memcmp(kind, "tRNS", 4)) {
      if (p.type == 3) for (unsigned i = 0; i < n && i < 256; i++) p.palette[i][3] = data[i];
      else if (p.type == 0 && n >= 2) { p.keyed = true; p.key[0] = (uint16_t)(data[0] << 8 | data[1]); }
      else if (p.type == 2 && n >= 6) {
        p.keyed = true;
        for (int c = 0; c < 3; c++) p.key[c] = (uint16_t)(data[c * 2] << 8 | data[c * 2 + 1]);
      }
    } else if (!memcmp(kind, "IDAT", 4)) {
      uint8_t *grown = realloc(idat, idat_length + n + 1);
      if (!grown) { status = BPNG_NOMEM; goto done; }
      idat = grown; memcpy(idat + idat_length, data, n); idat_length += n;
    } else if (!memcmp(kind, "IEND", 4)) break;
    at += 12 + (size_t)n;
  }
  if (!header || !idat_length || (p.type == 3 && !p.palette_size)) goto done;
  /* The inflated size is fixed by the header: a filter byte and a packed row
   * for every row of every pass. */
  uint64_t expected = 0;
  for (int pass = interlaced ? 0 : 6; pass < 7; pass++) {
    uint32_t w = interlaced ? span(p.width, adam7[pass][0], adam7[pass][2]) : p.width;
    uint32_t h = interlaced ? span(p.height, adam7[pass][1], adam7[pass][3]) : p.height;
    if (w && h) expected += (uint64_t)h * (1 + stride(&p, w));
  }
  /* 16-bit RGBA with one-pixel rows is the worst case: 9 bytes a pixel */
  if (expected > (uint64_t)limit * 3) { status = BPNG_TOO_BIG; goto done; }
  uint8_t *raw; size_t raw_length;
  binflate_status r = binflate_zlib(idat, idat_length, (size_t)expected, &raw, &raw_length);
  if (r == BINFLATE_NOMEM) { status = BPNG_NOMEM; goto done; }
  if (r != BINFLATE_OK) goto done;
  if (raw_length < expected) { free(raw); goto done; }
  uint8_t *out = malloc((size_t)p.width * p.height * 4);
  if (!out) { free(raw); status = BPNG_NOMEM; goto done; }
  uint8_t *cursor = raw; bool ok = true;
  for (int pass = interlaced ? 0 : 6; pass < 7 && ok; pass++) {
    unsigned x0 = interlaced ? adam7[pass][0] : 0, y0 = interlaced ? adam7[pass][1] : 0;
    unsigned dx = interlaced ? adam7[pass][2] : 1, dy = interlaced ? adam7[pass][3] : 1;
    uint32_t w = span(p.width, x0, dx), h = span(p.height, y0, dy);
    if (!w || !h) continue;
    size_t n = stride(&p, w), bpp = p.bits >= 8 ? p.bits / 8 : 1;
    const uint8_t *prior = NULL;
    for (uint32_t y = 0; y < h && ok; y++) {
      uint8_t *row = cursor + 1;
      if (!(ok = unfilter(cursor[0], row, prior, n, bpp))) break;
      for (uint32_t x = 0; x < w; x++)
        pixel(&p, row, x, out + ((size_t)(y0 + y * dy) * p.width + x0 + x * dx) * 4);
      prior = row; cursor += 1 + n;
    }
  }
  free(raw);
  if (!ok) { free(out); goto done; }
  *rgba = out; *width = p.width; *height = p.height; status = BPNG_OK;
done:
  free(idat);
  return status;
}
