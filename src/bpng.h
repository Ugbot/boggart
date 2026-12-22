/* PNG to RGBA, for the kitty graphics protocol's animation: frames are
 * composed pixel by pixel, so a PNG root frame or a PNG frame must be decoded
 * in the terminal core. Written for boggart from the PNG specification (W3C,
 * second edition); the zlib stream goes through the core's own inflater, so
 * the CLI still links no image library. */
#ifndef BOGGART_BPNG_H
#define BOGGART_BPNG_H
#include <stddef.h>
#include <stdint.h>

typedef enum {
  BPNG_OK,
  BPNG_BAD,     /* not a PNG this decoder reads */
  BPNG_TOO_BIG, /* width x height x 4 would pass limit */
  BPNG_NOMEM
} bpng_status;

/* Decode every colour type (grey, RGB, palette, grey+alpha, RGBA), bit depths
 * 1 to 16, tRNS transparency and Adam7 interlacing into 8-bit straight-alpha
 * RGBA, row-major. On BPNG_OK *rgba is a malloc'd buffer of width*height*4
 * bytes the caller frees. Gamma and colour-space chunks are ignored, as the
 * renderer's own decoder ignores them. */
bpng_status bpng_decode(const uint8_t *in, size_t length, size_t limit, uint8_t **rgba, uint32_t *width, uint32_t *height);
#endif
