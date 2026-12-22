/* font_colr -- COLRv1 colour glyphs drawn from their paint graph
 * (studio/src/fontcolr.c, BMUX-332).
 *
 * The fixture (tests/fixtures/fonts/make_colrv1_font.py) puts one paint
 * format per glyph on a 1000-unit square at U+E000 on. At 100 pixels per em
 * a font unit is a tenth of a pixel, so each check names a point in font
 * units and the colour the paint must give it. Before fontcolr.c existed
 * FreeType drew none of these: a COLRv1 glyph came back as its empty base
 * outline.
 *
 * The last check goes through the studio's own glyph path (fontglyph.c), so
 * the editor draws these as colour glyphs and not as blanks. */
#include "renderer.h"
#include "fontcolr.h"
#include <ft2build.h>
#include FT_FREETYPE_H
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../../studio/src/renderer.c"
#include "../../studio/src/fontglyph.c"

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; fprintf(stderr, "line %d: %s: ", __LINE__, #c); \
  fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

typedef struct { int r, g, b, a; } Px;

static FT_Face face;

static int draw(unsigned cp, FontColrBitmap *bm) {
  FT_UInt gid = FT_Get_Char_Index(face, cp);
  if (!gid) { return -3; }
  return fontcolr_render(face, gid, 0.0, bm);
}

/* The pixel under font-unit point (u, v); transparent outside the bitmap. */
static Px at(const FontColrBitmap *bm, double u, double v) {
  int x = (int) (u / 10.0) - bm->left, y = bm->top - 1 - (int) (v / 10.0);
  if (x < 0 || y < 0 || x >= bm->w || y >= bm->h) { return (Px){ 0, 0, 0, 0 }; }
  const unsigned char *p = bm->bgra + ((size_t) y * bm->w + x) * 4;
  return (Px){ p[2], p[1], p[0], p[3] };
}

static int near(Px p, int r, int g, int b, int a, int tol) {
  return abs(p.r - r) <= tol && abs(p.g - g) <= tol && abs(p.b - b) <= tol && abs(p.a - a) <= tol;
}
#define PX(p) "got %d,%d,%d,%d", (p).r, (p).g, (p).b, (p).a

int main(int argc, char **argv) {
  if (argc != 2) { fprintf(stderr, "usage: font_colr_test colrv1-test.ttf\n"); return 2; }
  FT_Library lib;
  if (FT_Init_FreeType(&lib) || FT_New_Face(lib, argv[1], 0, &face) || FT_Set_Pixel_Sizes(face, 0, 100)) {
    fprintf(stderr, "cannot load %s\n", argv[1]);
    return 2;
  }
  FontColrBitmap bm;
  Px p;

  /* A plain outline glyph is not COLRv1 and is left to FreeType. */
  CHECK(fontcolr_render(face, 1, 0.0, &bm) == 0, "the outline glyph \"square\"");

  /* U+E000 solid red square, with a clip box. */
  CHECK(draw(0xE000, &bm) == 1, "solid draws");
  CHECK(bm.w == 100 && bm.h == 100 && bm.left == 0 && bm.top == 100, "solid box %dx%d at %d,%d", bm.w, bm.h, bm.left, bm.top);
  p = at(&bm, 500, 500); CHECK(near(p, 255, 0, 0, 255, 0), PX(p));
  p = at(&bm, 5, 995); CHECK(near(p, 255, 0, 0, 255, 0), "corner " PX(p));
  free(bm.bgra);

  /* U+E001 linear red -> blue, left to right. */
  CHECK(draw(0xE001, &bm) == 1, "linear draws");
  p = at(&bm, 25, 500); CHECK(near(p, 250, 0, 5, 255, 4), "left " PX(p));
  p = at(&bm, 975, 500); CHECK(near(p, 5, 0, 250, 255, 4), "right " PX(p));
  p = at(&bm, 500, 900); CHECK(near(p, 128, 0, 128, 255, 4), "middle " PX(p));
  free(bm.bgra);

  /* U+E002 radial from red at the centre to blue at radius 500, padded. */
  CHECK(draw(0xE002, &bm) == 1, "radial draws");
  p = at(&bm, 500, 500); CHECK(near(p, 255, 0, 0, 255, 6), "centre " PX(p));
  p = at(&bm, 500, 750); CHECK(near(p, 128, 0, 128, 255, 8), "half way " PX(p));
  p = at(&bm, 990, 990); CHECK(near(p, 0, 0, 255, 255, 0), "corner, past the end " PX(p));
  free(bm.bgra);

  /* U+E003 sweep red -> blue counter-clockwise from the positive x axis. */
  CHECK(draw(0xE003, &bm) == 1, "sweep draws");
  p = at(&bm, 950, 520); CHECK(p.r > 245 && p.b < 10, "just past 0 degrees " PX(p));
  p = at(&bm, 500, 950); CHECK(near(p, 191, 0, 64, 255, 3), "90 degrees " PX(p));
  p = at(&bm, 50, 500); CHECK(near(p, 128, 0, 128, 255, 3), "180 degrees " PX(p));
  p = at(&bm, 950, 470); CHECK(p.b > 245 && p.r < 10, "just short of 360 " PX(p));
  free(bm.bgra);

  /* U+E004 layers: blue, then half-transparent red over the left half. */
  CHECK(draw(0xE004, &bm) == 1, "layers draw");
  p = at(&bm, 250, 500); CHECK(near(p, 128, 0, 128, 255, 1), "left " PX(p));
  p = at(&bm, 750, 500); CHECK(near(p, 0, 0, 255, 255, 0), "right " PX(p));
  free(bm.bgra);

  /* U+E005 the green left half moved right by 500 units; no clip box, so the
   * bitmap is the moved outline's box. */
  CHECK(draw(0xE005, &bm) == 1, "translate draws");
  CHECK(bm.left == 50 && bm.w == 50 && bm.h == 100, "translate box %dx%d at %d", bm.w, bm.h, bm.left);
  p = at(&bm, 750, 500); CHECK(near(p, 0, 255, 0, 255, 0), PX(p));
  free(bm.bgra);

  /* U+E006 the left half turned 90 degrees counter-clockwise about the
   * centre becomes the bottom half. */
  CHECK(draw(0xE006, &bm) == 1, "rotate draws");
  p = at(&bm, 500, 250); CHECK(near(p, 0, 255, 0, 255, 0), "bottom " PX(p));
  p = at(&bm, 500, 750); CHECK(p.a == 0, "top " PX(p));
  free(bm.bgra);

  /* U+E007 red square src-in a white left half: red only on the left. */
  CHECK(draw(0xE007, &bm) == 1, "composite draws");
  p = at(&bm, 250, 500); CHECK(near(p, 255, 0, 0, 255, 0), "left " PX(p));
  p = at(&bm, 750, 500); CHECK(p.a == 0, "right " PX(p));
  free(bm.bgra);

  /* U+E008 paints U+E000's graph through PaintColrGlyph. */
  CHECK(draw(0xE008, &bm) == 1, "colr glyph draws");
  CHECK(bm.w == 100 && bm.h == 100, "colr glyph box %dx%d", bm.w, bm.h);
  p = at(&bm, 500, 500); CHECK(near(p, 255, 0, 0, 255, 0), PX(p));
  free(bm.bgra);

  /* U+E009 the red square scaled by a half about its centre. */
  CHECK(draw(0xE009, &bm) == 1, "scale draws");
  p = at(&bm, 300, 300); CHECK(near(p, 255, 0, 0, 255, 0), "inside " PX(p));
  p = at(&bm, 150, 150); CHECK(p.a == 0, "outside " PX(p));
  free(bm.bgra);

  /* U+E00A x skew of -45 degrees: x' = x + y, so half way up the left half
   * spans 500..1000. Its clip box keeps the drawing to the square. */
  CHECK(draw(0xE00A, &bm) == 1, "skew draws");
  CHECK(bm.left == 0 && bm.w == 100, "skew box %d wide at %d", bm.w, bm.left);
  p = at(&bm, 750, 500); CHECK(near(p, 0, 255, 0, 255, 0), "sheared in " PX(p));
  p = at(&bm, 250, 500); CHECK(p.a == 0, "sheared out " PX(p));
  free(bm.bgra);

  /* U+E00B palette index 0xFFFF, the foreground: opaque black. */
  CHECK(draw(0xE00B, &bm) == 1, "foreground draws");
  p = at(&bm, 500, 500); CHECK(near(p, 0, 0, 0, 255, 0), PX(p));
  free(bm.bgra);

  /* U+E00C linear red -> blue over 0..500, reflected beyond. */
  CHECK(draw(0xE00C, &bm) == 1, "reflect draws");
  p = at(&bm, 485, 500); CHECK(p.b > 240, "end of the line " PX(p));
  p = at(&bm, 755, 500); CHECK(near(p, 128, 0, 128, 255, 6), "reflected half way " PX(p));
  p = at(&bm, 995, 500); CHECK(p.r > 245, "reflected back to the start " PX(p));
  free(bm.bgra);

  /* U+E00D green multiplied onto white is green. */
  CHECK(draw(0xE00D, &bm) == 1, "multiply draws");
  p = at(&bm, 500, 500); CHECK(near(p, 0, 255, 0, 255, 0), PX(p));
  free(bm.bgra);

  /* A subpixel phase moves the drawing, not the colours. */
  CHECK(fontcolr_render(face, FT_Get_Char_Index(face, 0xE000), 0.5, &bm) == 1, "shifted draws");
  CHECK(bm.w == 101 && bm.left == 0, "a half-pixel shift widens the box by one: %d", bm.w);
  p = at(&bm, 500, 500); CHECK(near(p, 255, 0, 0, 255, 0), PX(p));
  free(bm.bgra);

  FT_Done_Face(face);
  FT_Done_FreeType(lib);

  /* The renderer's glyph path: U+E001 (the linear gradient) comes out as a
   * colour glyph, red on its left and blue on its right, straight alpha. */
  RenFont *font = ren_load_font(argv[1], 100, NULL);
  CHECK(font != NULL, "ren_load_font");
  if (font) {
    GlyphSet *set = get_glyphset(font, 0xE001, 0);
    const Glyph *g = &set->glyphs[0xE001 & 255];
    CHECK(g->colored, "the glyph is marked colour");
    CHECK(g->x1 - g->x0 == 100 && g->y1 - g->y0 == 100, "atlas cell %dx%d", g->x1 - g->x0, g->y1 - g->y0);
    if (set->image && g->x1 - g->x0 == 100) {
      const RenColor *row = set->image->pixels + (size_t) (g->y0 + 50) * set->image->width;
      RenColor l = row[g->x0 + 2], r = row[g->x0 + 97];
      CHECK(l.r > 240 && l.b < 15 && l.a == 255, "left %d,%d,%d,%d", l.r, l.g, l.b, l.a);
      CHECK(r.b > 240 && r.r < 15 && r.a == 255, "right %d,%d,%d,%d", r.r, r.g, r.b, r.a);
    }
    ren_free_font(font);
  }
  if (failures) { fprintf(stderr, "font_colr: %d failed\n", failures); return 1; }
  printf("font_colr: ok\n");
  return 0;
}
