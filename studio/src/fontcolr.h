#ifndef BOGGART_FONTCOLR_H
#define BOGGART_FONTCOLR_H
#include <ft2build.h>
#include FT_FREETYPE_H

/* A COLRv1 colour glyph drawn from its paint graph (fontcolr.c). bgra is
 * premultiplied, w*h*4 bytes, rows top first -- the layout FreeType gives a
 * bitmap colour glyph, so the caller treats both the same. left/top are
 * FreeType's bitmap_left/bitmap_top: the bitmap's top-left corner relative to
 * the pen on the baseline, top counted upward. */
typedef struct {
  unsigned char *bgra;
  int w, h, left, top;
} FontColrBitmap;

/* Draw glyph `gid` of `face` at its current size, shifted right by x_shift
 * pixels (the subpixel phase). Returns 1 with *out filled (the caller frees
 * out->bgra), 0 when the glyph has no COLRv1 paint or draws nothing, -1 when
 * memory runs out and -2 when the drawing would be absurdly large. Loads
 * glyph outlines, so face->glyph is clobbered. */
int fontcolr_render(FT_Face face, FT_UInt gid, double x_shift, FontColrBitmap *out);

#endif
