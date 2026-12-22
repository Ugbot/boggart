#include <stdio.h>
#include <stdbool.h>
#include <stdlib.h>
#include <assert.h>
#include <math.h>
#include <string.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_LCD_FILTER_H
#include FT_OUTLINE_H
#include "fontcolr.h"
#include "fontglyph.h"
#include "fontshape.h"
#include "glyphcache.h"
#include "fontcluster.h"
#include "fontfallback.h"
#include "fontatlas.h"
#include "utf8width.h"

/* Why FreeType and not stb_truetype, which this used to be.
 *
 * stb_truetype has no hinting. None: it scales the outline and rasterises it
 * wherever it lands, so a 13px stem that wants to be one pixel wide comes out
 * as two columns of 50% grey and the whole page reads soft. That is the entire
 * legibility gap against every other editor on the machine, and no amount of
 * work on the blend or the atlas closes it -- the information was thrown away
 * at rasterisation.
 *
 * FreeType's autohinter is the fix, and specifically its *light* mode, which
 * only ever moves points vertically. That matters more here than it does in a
 * general text engine: horizontal grid fitting changes advance widths, and this
 * renderer's whole contract with the layout above it is that a monospace
 * advance is exactly one or two cells (see the snapping in pack_block). Light
 * hinting sharpens the horizontals -- baselines, x-height, crossbars, which is
 * where small text lives or dies -- and leaves the metrics alone.
 *
 * The cost is a vendored dependency of about a megabyte in the binary. It buys
 * hinting, real bitmap-strike and CFF support, correct metrics, and native
 * TrueType-collection handling that used to need a special case here. */

/* Glyph caching, and why it is a three-level table.
 *
 * This was `GlyphSet *sets[256]` indexed by `(codepoint >> 8) % 256`, which
 * is exactly the codepoints U+0000..U+FFFF and nothing else. Every codepoint
 * above the BMP -- which is all emoji, all of CJK Extension B, all of the
 * mathematical alphanumerics -- wrapped onto a slot already holding some
 * unrelated BMP block and drew whatever happened to live there. Not a blank:
 * a wrong glyph, silently.
 *
 * Unicode is 17 planes of 256 blocks, so a flat table of every block is 4352
 * pointers -- 34 KB per font, and the UI loads four fonts. That is not much,
 * but it is more than one glyph atlas (a 128x128 RGBA image is 64 KB) and it
 * is paid whether or not anything outside Latin is ever drawn. A plane table
 * of 17 pointers, each pointing at a 256-entry block table allocated the first
 * time that plane is touched, costs 136 bytes for a session that only ever
 * renders ASCII and 2 KB more per plane that is not. Two dereferences, no
 * hashing, no collisions, and nothing wraps. */
#define GLYPH_PLANES 17          /* U+0000..U+10FFFF */
#define BLOCKS_PER_PLANE 256

/* Subpixel positioning: how many horizontal phases of each glyph we keep.
 *
 * A glyph drawn at pen x = 100.0 and the same glyph at x = 100.66 are not the
 * same picture, and rounding the pen to an integer -- which is what this did
 * before -- throws away up to half a pixel of position on every character. In
 * a proportional run that error is not just blur, it is *uneven spacing*: the
 * gaps between letters wobble between two values because each advance was
 * floored independently. Three phases (0, 1/3, 2/3 of a pixel) is what lite-xl
 * settled on and it is enough; the residual is a sixth of a pixel.
 *
 * It costs nothing for the code font. Monospace advances are snapped to a whole
 * number of cells, so the pen never leaves the integers, phase 0 is the only
 * one ever asked for, and the other two atlases are never built. */
#define SUBPIXEL_BITMAPS REN_GLYPH_PHASES

/* Each phase is kept twice, once per blend polarity -- see coverage_curve.
 * Slot = phase + SUBPIXEL_BITMAPS * polarity; light text is polarity 0, so
 * measurement, which never draws, touches only the slots light text uses. */
#define GLYPH_SLOTS REN_GLYPH_SLOTS

/* Primary plus every fallback face, where a .ttc contributes one face per
 * subfont. Bounded because the chain is consulted linearly and a face past
 * the twentieth is not adding coverage. */
#define MAX_FACES 32

/* struct RenImage is now public in renderer.h. */

/* Where one glyph sits in its atlas, and what it does to the pen. Was
 * stbtt_bakedchar; the fields are the same because the drawing code was
 * already written against them. */
typedef struct {
  unsigned short x0, y0, x1, y1;
  float xoff, yoff, xadvance;
  bool colored;
} Glyph;

typedef struct {
  RenImage *image;
  SDL_Texture *texture;
  int tw, th;   /* atlas texture size, cached at bake -- constant per set, so the
                 * draw loop reads it here instead of SDL_GetTextureSize per glyph */
  /* An LCD atlas holds three coverages per pixel in r/g/b rather than one
   * alpha, so it needs a different blend. Recorded per atlas rather than per
   * font because a bitmap-strike glyph inside a subpixel font still comes out
   * grayscale. GPU drawing always uses coverage-in-A (see load_glyphset). */
  int lcd;
  bool shared_texture;
  Glyph glyphs[256];
} GlyphSet;

typedef struct { GlyphSet *phase[GLYPH_SLOTS]; FontAtlas *atlas[GLYPH_SLOTS]; } Block;

/* One font file (or one subfont of a collection) at this RenFont's size.
 * The face reads directly out of memory owned elsewhere: font->data for the
 * primary, fontfallback.c's process-wide cache for the rest. FreeType does not
 * copy that memory, so it has to outlive the face -- see ren_free_font. */
typedef struct {
  FT_Face face;
  const void *bytes; size_t length; unsigned index;
  FontShape *shape;
} Face;

struct RenFont {
  void *data;
  size_t datalen;
  /* Lua owns the base. Its variants own faces/atlases but borrow these bytes;
   * row commands retain the base lifetime through deferred frame replay. */
  RenFont *base;
  RenFont *variants[4];
  Block *planes[GLYPH_PLANES];
  Face faces[MAX_FACES];
  GlyphCache *ids; FontClusters *clusters;
  int nfaces;        /* faces materialised so far; faces[0] is ours */
  int next_file;     /* next entry of the fallback chain left to expand */
  uint32_t covered;  /* union of the accepted faces' coverage signatures */
  float size;
  int height;
  int baseline;
  int underline;     /* thickness in pixels, at least 1 */
  /* Monospace fonts get their advances snapped to the cell grid -- see
   * pack_block. Zero when the font is proportional. */
  int cell;
  /* What Lua last asked a tab to advance by, 0 until it asks. Remembered
   * rather than only written into the atlas, because a subpixel phase baked
   * after the call would otherwise get the font's own tab advance back. */
  int tab_advance;
  unsigned char antialias, hinting;
  unsigned style;
  /* The style bits drawn by distorting the outline: whatever `style` asks for
   * that the face itself is not. Zero for a variant that found a real bold or
   * italic face (see find_style_face), all of bold|italic for one that did not. */
  unsigned synth;
  /* Which subfont of `data` is the primary face: non-zero only for a style
   * variant that found its face inside the base font's collection. */
  long face_index;
  /* A variant normally borrows the base's bytes. One whose real style face
   * came from a sibling file owns those bytes instead. */
  bool owns_data;
  /* Where the base was read from, for finding its sibling style files. NULL
   * for a font loaded from memory, which has no siblings. */
  char *path;
};


static FT_Library library;
static SDL_Renderer *font_renderer;
static void (*flush_pending_glyphs)(void);
static bool share_style_atlases;
static uint64_t standalone_atlas_bytes;

static void flush_glyphs(void) {
  if (flush_pending_glyphs) { flush_pending_glyphs(); }
}

static void* font_alloc(void *ptr) {
  if (!ptr) {
    fprintf(stderr, "Fatal error: memory allocation failed\n");
    exit(EXIT_FAILURE);
  }
  return ptr;
}

/* FreeType is initialised on first use rather than in ren_init, because fonts
 * are loaded from Lua and a headless probe can reach renderer.font.load before
 * a window exists. */
static int ft_ready(void) {
  if (!library && FT_Init_FreeType(&library) != 0) { library = NULL; }
  return library != NULL;
}


/* The compatibility header delegates to the shared strict Unicode decoder.
 * Studio and terminal layout agree on scalar boundaries and invalid input. */
static const char* font_decode(const char *p, unsigned *dst) {
  uint32_t cp;
  const char *next = bog_utf8_next(p, NULL, &cp);
  *dst = cp;
  return next;
}


/* ---- FreeType load and render options -------------------------------------
 *
 * The split is FreeType's: the *load* flags decide how the outline is fitted
 * to the grid, the *render* mode decides how it is sampled. Hinting therefore
 * belongs to the first and antialiasing to the second, and they are chosen
 * separately because a font can sensibly want either without the other. */
static int load_flags(const RenFont *font) {
  int target = FT_LOAD_TARGET_NORMAL;
  if (font->antialias == REN_AA_NONE) {
    target = FT_LOAD_TARGET_MONO;
  } else if (font->hinting == REN_HINT_SLIGHT) {
    target = FT_LOAD_TARGET_LIGHT;
  }
  /* FORCE_AUTOHINT rather than the font's own bytecode. The autohinter is
   * consistent across every font we might fall back to, including the ones
   * whose shipped bytecode was written for a rasteriser that no longer
   * exists; a fallback chain that renders each face by a different set of
   * rules is exactly the inconsistency this is trying to remove. */
  int hint = (font->hinting == REN_HINT_NONE)
    ? FT_LOAD_NO_HINTING : FT_LOAD_FORCE_AUTOHINT;
  return target | hint;
}


static int render_mode(const RenFont *font) {
  if (font->antialias == REN_AA_NONE) { return FT_RENDER_MODE_MONO; }
  if (font->antialias == REN_AA_SUBPIXEL) {
    /* The five-tap FIR that spreads each stripe's energy into its neighbours.
     * Without it a subpixel-rendered stem is a coloured bar rather than a
     * black one; the filter is what trades the fringes back for resolution.
     * Weights are FreeType's own light default. A build without
     * FT_CONFIG_OPTION_SUBPIXEL_RENDERING answers "unimplemented" and uses
     * Harmony mode instead, which needs no filter -- either is fine, so the
     * return value is deliberately ignored. */
    unsigned char weights[] = { 0x10, 0x40, 0x70, 0x40, 0x10 };
    if (font->hinting == REN_HINT_NONE) {
      FT_Library_SetLcdFilter(library, FT_LCD_FILTER_NONE);
    } else {
      FT_Library_SetLcdFilterWeights(library, weights);
    }
    return FT_RENDER_MODE_LCD;
  }
  return font->hinting == REN_HINT_NONE
    ? FT_RENDER_MODE_NORMAL : FT_RENDER_MODE_LIGHT;
}


/* One codepoint per script or block we might have to draw, used as a coverage
 * signature. A subfont whose signature adds no bit the chain already has is a
 * different weight of a face we have -- and .ttc collections are mostly
 * weights: AppleSDGothicNeo.ttc is eighteen of them.
 *
 * That mattered rather than being tidy. Admitting all eighteen filled the face
 * budget before the chain reached Geeza Pro or Kohinoor, so on this machine
 * Arabic and Devanagari had fallbacks discovered, listed, and never consulted.
 * Coverage is what a fallback is for, so coverage is what earns a slot.
 *
 * The signature is a sample, so two faces differing only outside it collapse
 * into one. Thirty-two probes across the scripts a code editor sees is a good
 * trade against the alternative, which is intersecting whole cmaps. */
static const int FACE_PROBE[] = {
  0x0041, 0x00E9, 0x03B1, 0x0410, 0x05D0, 0x0627, 0x0915, 0x0E01,
  0x10A0, 0x0531, 0x1200, 0x0700, 0x0D85, 0x1780, 0x3042, 0x30A2,
  0x3131, 0x4E2D, 0x9F8D, 0xD55C, 0x2192, 0x2500, 0x2665, 0x2200,
  0xFF21, 0x20AC, 0x1E00, 0xA000, 0x1F600, 0x1D400, 0x13000, 0x2E80,
};
#define FACE_PROBE_N ((int) (sizeof FACE_PROBE / sizeof *FACE_PROBE))

static uint32_t face_signature(FT_Face face) {
  uint32_t sig = 0;
  for (int i = 0; i < FACE_PROBE_N; i++) {
    if (FT_Get_Char_Index(face, (FT_ULong) FACE_PROBE[i])) { sig |= 1u << i; }
  }
  return sig;
}


/* Size a face so that its em box is `size` pixels tall.
 *
 * Em, not cap height and not line height, and the same rule for every face in
 * the chain -- that is what makes a 27px Hiragino ideograph and a 27px Latin
 * letter agree about how big they are. FT_Set_Char_Size at 72 dpi is the only
 * way to say that in fractional pixels; FT_Set_Pixel_Sizes takes an integer
 * and would quietly turn our 13.5 into 13. The integer call is still the
 * fallback, because a bitmap-strike face has no continuous sizes and rejects
 * the first form. */
static int face_set_size(FT_Face face, float size) {
  FT_F26Dot6 sz = (FT_F26Dot6) (size * 64.0f + 0.5f);
  if (FT_Set_Char_Size(face, 0, sz, 72, 72) == 0) { return 1; }
  if (FT_Set_Pixel_Sizes(face, 0, (FT_UInt) (size + 0.5f)) == 0) { return 1; }
  /* CBDT/sbix faces often offer one large strike, not the requested size.
   * Select the nearest em; rasterization resamples its pixels and bearings. */
  int best=-1;float distance=INFINITY;
  for(int i=0;i<face->num_fixed_sizes;i++) {
    float delta=fabsf((float)face->available_sizes[i].y_ppem/64-size);
    if(delta<distance){distance=delta;best=i;}
  }
  if(best>=0 && !FT_Select_Size(face,best))return 1;
  return 0;
}


/* The i-th face of this font's chain, materialised on demand, or NULL once the
 * chain runs out.
 *
 * Lazy file by file, not lazy in one lump. Callers walk i upwards until a face
 * has the glyph, so a block of ASCII never opens a fallback at all, a block of
 * Japanese opens files up to the first CJK one, and only a codepoint that
 * nothing on the machine can draw pays for reading the whole chain -- which is
 * a one-off of tens of megabytes, once, and then it is cached for the session.
 *
 * A .ttc is a collection and its subfonts are separate faces. Some collections
 * really are several families -- Noto Sans CJK ships JP, KR, SC and TC in one
 * file -- so they are all considered, and filtered by what they add. */
static Face* face_at(RenFont *font, int i) {
  if (i < 0 || i >= MAX_FACES) { return NULL; }
  while (i >= font->nfaces) {
    int n = 0;
    FontFallback *chain = fontfallback_chain(&n);
    if (font->next_file >= n) { return NULL; }

    FontFallback *entry = &chain[font->next_file++];
    size_t sz = 0;
    unsigned char *data = fontfallback_data(entry, &sz);
    if (!data) { continue; }

    /* Face index -1 asks FreeType for the collection's shape without building
     * anything; num_faces is 1 for a plain file. */
    FT_Face probe = NULL;
    FT_Long nsub = 1;
    if (FT_New_Memory_Face(library, data, (FT_Long) sz, -1, &probe) == 0) {
      nsub = probe->num_faces > 0 ? probe->num_faces : 1;
      FT_Done_Face(probe);
    }

    for (FT_Long s = 0; s < nsub && font->nfaces < MAX_FACES; s++) {
      FT_Face f = NULL;
      if (FT_New_Memory_Face(library, data, (FT_Long) sz, s, &f) != 0) { continue; }
      /* A face with no Unicode cmap cannot answer "do you have U+65E5", which
       * is the only question the chain asks it. */
      if (!f->charmap && FT_Select_Charmap(f, FT_ENCODING_UNICODE) != 0) {
        FT_Done_Face(f);
        continue;
      }
      uint32_t sig = face_signature(f);
      /* A color face adds presentation/sequence coverage even when a symbols
       * face already covered the sampled emoji scalars. */
      if (((sig & ~font->covered) == 0 && !FT_HAS_COLOR(f)) || !face_set_size(f, font->size)) {
        FT_Done_Face(f);
        continue;
      }
      font->covered |= sig;
      font->faces[font->nfaces++] = (Face){.face=f,.bytes=data,.length=sz,.index=(unsigned)s};
      entry->usable = 1;
    }
  }
  return &font->faces[i];
}


/* Which face draws this codepoint, and as which glyph.
 *
 * FT_Get_Char_Index returning 0 means "this font has no glyph for that
 * character" -- it is the .notdef index, not an error -- and that is the whole
 * test a fallback chain needs. First face that answers wins, so the chain's
 * order in fontfallback.c is the coverage policy.
 *
 * Returns 0 when nothing has it, with *out set to the primary face, so the
 * caller draws our own .notdef. That is deliberate: a character the machine
 * cannot draw should look like a character the machine cannot draw, not like
 * a space. */
static int find_glyph(RenFont *font, unsigned cp, Face **out) {
  for (int i = 0; i < MAX_FACES; i++) {
    Face *f = face_at(font, i);
    if (!f) { break; }
    FT_UInt g = FT_Get_Char_Index(f->face, (FT_ULong) cp);
    if (g) { *out = f; return (int) g; }
  }
  *out = &font->faces[0];
  return 0;
}


/* ---- baking a block -------------------------------------------------------
 *
 * A glyph as FreeType hands it over, before it has been given a home in an
 * atlas. Kept for the whole block because the atlas is sized by trial: the
 * shelf packer is told 128x128, and if the block does not fit it is told 256
 * and so on. Rendering is by far the expensive half of that loop -- an
 * autohinted CJK ideograph is not cheap and there are 256 of them -- so it
 * happens once and only the arithmetic is repeated. */
typedef struct {
  unsigned char *bits;   /* w*h, or w*h*3 when lcd; NULL for a blank */
  int w, h;
  int left, top;         /* FreeType's bitmap_left / bitmap_top */
  float advance;
  int lcd;
  int colored;
} RawGlyph;


/* The advance, measured with hinting off.
 *
 * Separate from the render pass and deliberately so. A grid-fitted advance is
 * rounded to a whole pixel by the hinter, and for a monospace face that means
 * the reported cell width depends on which glyph you asked about -- which is
 * how a "monospace" font stops being one. Positioning and styling do not touch
 * the advance either, so this is also the only load the three subpixel phases
 * need to share. */
static float glyph_advance(RenFont *font, FT_Face face, FT_UInt gid) {
  int flags = (load_flags(font) | FT_LOAD_NO_HINTING) & ~FT_LOAD_FORCE_AUTOHINT;
  if (FT_Load_Glyph(face, gid, flags) != 0) { return 0.0f; }
  float scale=!FT_IS_SCALABLE(face) && face->size->metrics.y_ppem
    ? font->size/face->size->metrics.y_ppem : 1;
  return face->glyph->advance.x / 64.0f*scale;
}


/* Render one glyph at one subpixel phase into `g`. Returns 0 for no ink (space),
 * -1 for allocation failure and -2 for an unsupported glyph raster format.
 *
 * The phase shift happens after FT_Load_Glyph, so it moves an outline that has
 * already been hinted. That is only sound because the hinting is vertical
 * (see load_flags): a horizontal nudge cannot undo alignment that was never
 * horizontal. It would be wrong under full hinting, which is one more reason
 * slight is the default. */
static int render_glyph(RenFont *font, FT_Face face, FT_UInt gid, int phase,
                        RawGlyph *g) {
  memset(g, 0, sizeof *g);
  /* A COLRv1 glyph is a paint graph FreeType will not draw (fontcolr.c). It
   * is a picture, so the synthetic bold and italic below do not apply. */
  if (FT_HAS_COLOR(face)) {
    FontColrBitmap colr;
    int drawn = fontcolr_render(face, gid, (double) phase / SUBPIXEL_BITMAPS, &colr);
    if (drawn < 0) { return drawn; }
    if (drawn > 0) {
      g->bits = colr.bgra;
      g->w = colr.w;
      g->h = colr.h;
      g->left = colr.left;
      g->top = colr.top;
      g->colored = 1;
      return 1;
    }
  }
  if (FT_Load_Glyph(face, gid, load_flags(font)|FT_LOAD_COLOR) != 0) { return -2; }

  FT_GlyphSlot slot = face->glyph;
  if (slot->format == FT_GLYPH_FORMAT_OUTLINE) {
    if (phase) {
      FT_Outline_Translate(&slot->outline, phase * (64 / SUBPIXEL_BITMAPS), 0);
    }
    /* Synthesised bold and italic: fatten in x only so the baseline and
     * x-height stay where the regular weight put them, and shear by 1/4 which
     * is the usual 14 degrees. Neither is as good as a real bold or italic
     * face and both are better than drawing the same shape twice. */
    /* A fallback face is never the real style face, so it is always styled
     * synthetically; the primary only for what its face is not. */
    unsigned synth = face == font->faces[0].face ? font->synth
                   : font->style & (REN_STYLE_BOLD | REN_STYLE_ITALIC);
    if (synth & REN_STYLE_BOLD) {
      FT_Outline_EmboldenXY(&slot->outline, 1 << 5, 0);
    }
    if (synth & REN_STYLE_ITALIC) {
      FT_Matrix m = { 1 << 16, 1 << 14, 0, 1 << 16 };
      FT_Outline_Transform(&slot->outline, &m);
    }
  }
  if (slot->format!=FT_GLYPH_FORMAT_BITMAP
      && FT_Render_Glyph(slot,FT_HAS_COLOR(face) ? FT_RENDER_MODE_NORMAL : render_mode(font)) != 0) { return -2; }

  FT_Bitmap *bm = &slot->bitmap;
  if (!bm->width || !bm->rows || !bm->buffer) { return 0; }

  int channels = 1;
  int w = (int) bm->width;
  if (bm->pixel_mode == FT_PIXEL_MODE_LCD) {
    channels = 3;
    w = (int) bm->width / 3;
  } else if(bm->pixel_mode==FT_PIXEL_MODE_BGRA) {
    channels=4;g->colored=1;
  } else if (bm->pixel_mode != FT_PIXEL_MODE_GRAY
             && bm->pixel_mode != FT_PIXEL_MODE_MONO) {
    return -2;
  }
  if (w <= 0) { return 0; }

  int h = (int) bm->rows;
  if(w>4096 || h>4096)return -2;
  g->bits = calloc((size_t) w * (size_t) h, (size_t) channels);
  if(!g->bits)return -1;
  g->w = w;
  g->h = h;
  g->lcd = (channels == 3);
  g->left = slot->bitmap_left;
  g->top = slot->bitmap_top;

  for (int row = 0; row < h; row++) {
    const unsigned char *src = bm->buffer + (ptrdiff_t) row * bm->pitch;
    unsigned char *dst = g->bits + (size_t) row * (size_t) w * (size_t) channels;
    if (bm->pixel_mode == FT_PIXEL_MODE_MONO) {
      for (int x = 0; x < w; x++) {
        dst[x] = (unsigned char) (((src[x / 8] >> (7 - (x % 8))) & 1) * 0xff);
      }
    } else if (bm->pixel_mode == FT_PIXEL_MODE_GRAY && bm->num_grays != 256
               && bm->num_grays > 1) {
      /* A 2- or 4-level strike, which some bitmap faces ship. */
      for (int x = 0; x < w; x++) {
        dst[x] = (unsigned char) (src[x] * 255 / (bm->num_grays - 1));
      }
    } else {
      memcpy(dst, src, (size_t) w * (size_t) channels);
    }
  }
  if(slot->format==FT_GLYPH_FORMAT_BITMAP && face->size->metrics.y_ppem
     && !FT_IS_SCALABLE(face)) {
    float scale=font->size/face->size->metrics.y_ppem;
    int sw=(int)lroundf(w*scale),sh=(int)lroundf(h*scale);
    if(sw<1)sw=1;if(sh<1)sh=1;
    if(sw>4096 || sh>4096){free(g->bits);g->bits=NULL;return -2;}
    unsigned char *scaled=malloc((size_t)sw*sh*channels);
    if(!scaled){free(g->bits);g->bits=NULL;return -1;}
    /* Interpolate premultiplied samples before unpremultiplying at upload;
     * transparent PNG edges must not pick up dark/colored fringes. */
    for(int y=0;y<sh;y++)for(int x=0;x<sw;x++) {
      float sx=((float)x+.5f)/scale-.5f,sy=((float)y+.5f)/scale-.5f;
      if(sx<0)sx=0;if(sy<0)sy=0;if(sx>w-1)sx=(float)(w-1);if(sy>h-1)sy=(float)(h-1);
      int x0=(int)sx,y0=(int)sy,x1=x0+1<w?x0+1:x0,y1=y0+1<h?y0+1:y0;
      float fx=sx-x0,fy=sy-y0;
      for(int c=0;c<channels;c++) {
        float a=g->bits[((size_t)y0*w+x0)*channels+c]*(1-fx)+g->bits[((size_t)y0*w+x1)*channels+c]*fx;
        float b=g->bits[((size_t)y1*w+x0)*channels+c]*(1-fx)+g->bits[((size_t)y1*w+x1)*channels+c]*fx;
        scaled[((size_t)y*sw+x)*channels+c]=(unsigned char)lroundf(a*(1-fy)+b*fy);
      }
    }
    free(g->bits);g->bits=scaled;g->w=sw;g->h=sh;
    g->left=(int)lroundf(g->left*scale);g->top=(int)lroundf(g->top*scale);
  }
  return 1;
}

/* FreeType BGRA is premultiplied; SDL's ordinary blend expects straight RGB. */
static RenColor color_pixel(const unsigned char *bgra) {
  unsigned a=bgra[3];
  return (RenColor){.r=a?(uint8_t)fminf(255,((unsigned)bgra[2]*255+a/2)/a):0,
    .g=a?(uint8_t)fminf(255,((unsigned)bgra[1]*255+a/2)/a):0,
    .b=a?(uint8_t)fminf(255,((unsigned)bgra[0]*255+a/2)/a):0,.a=(uint8_t)a};
}


/* Nothing on this machine has this character. Draw the box.
 *
 * The alternative was in front of me on screen: emoji laid out two cells wide
 * and drawn as nothing at all, because monospace.ttf's .notdef is an empty
 * outline. Blank is the one thing a missing glyph must not be -- it reads as
 * "the text is not there" rather than "this font cannot draw the text", and
 * those call for completely different reactions from whoever is looking.
 * Synthesised rather than borrowed from a fallback's U+FFFD so it is always
 * available, including on a machine with no fallbacks at all. */
static bool synth_missing(RenFont *font, unsigned cp, RawGlyph *g) {
  memset(g, 0, sizeof *g);
  int cells = bog_cp_width(cp);
  int w = (font->cell > 0 ? font->cell * cells : (int) (font->size * 0.55f)) - 2;
  int h = (int) (font->size * 0.72f);
  if (w < 3) { w = 3; }
  if (h < 3) { h = 3; }

  g->bits = calloc((size_t) w * (size_t) h, 1);if(!g->bits)return false;
  g->w = w;
  g->h = h;
  g->left = 1;
  g->top = h;    /* sits on the baseline, like a capital letter */
  for (int c = 0; c < w; c++) { g->bits[c] = 0xa0; g->bits[c + (h - 1) * w] = 0xa0; }
  for (int r = 0; r < h; r++) { g->bits[r * w] = 0xa0; g->bits[w - 1 + r * w] = 0xa0; }
  return true;
}


/* Shelf-pack the block's glyphs into a pw x ph atlas, filling in each Glyph's
 * rectangle. Returns 0 if they do not fit and the caller should try bigger.
 * The packing is stb_truetype's -- a row at a time, no rotation, no
 * repacking -- because it is the right amount of packing for a 256-glyph atlas
 * and there was no reason to invent a different one. */
static int pack_block(GlyphSet *set, const RawGlyph *raw, int pw, int ph) {
  int x = 1, y = 1, bottom_y = 1;
  for (int i = 0; i < 256; i++) {
    int w = raw[i].w, h = raw[i].h;
    if (x + w + 1 >= pw) { y = bottom_y; x = 1; }
    if (y + h + 1 >= ph) { return 0; }
    Glyph *g = &set->glyphs[i];
    g->x0 = (unsigned short) x;
    g->y0 = (unsigned short) y;
    g->x1 = (unsigned short) (x + w);
    g->y1 = (unsigned short) (y + h);
    x = x + w + 1;
    if (y + h + 1 > bottom_y) { bottom_y = y + h + 1; }
  }
  return 1;
}


/* Gamma-correct glyph blending, done in the coverage.
 *
 * Coverage is a fraction of a pixel, and fractions of light add in linear
 * space. SDL's blend mixes the sRGB-encoded bytes instead, so a pixel half
 * covered by white text on black comes out at byte 128 -- 22% of the light --
 * where the physically right answer is 50%, byte 188. That is the thin, grey,
 * slightly muddy look of antialiased text composited naively, and it is the
 * opposite error for dark text on light, which comes out too heavy.
 *
 * The fixed-function blend cannot read the destination, so the correction
 * cannot be applied at the blend. It is applied to the coverage instead,
 * solved so the ordinary sRGB blend lands on the linear-space result: for
 * light ink on a dark ground a' = srgb(a), for dark ink on a light ground
 * a' = 1 - srgb(1 - a). Each is exact at its extreme (white on black, black
 * on white) and close in between, and text is almost always near one or the
 * other; ink is classed by its own luminance (ren_glyph_slot), so the ground
 * is never needed. Intrinsic-colour emoji are pictures, not coverage, and are
 * left alone. */
static uint8_t coverage_curve[2][256];
static float srgb_linear[256];   /* byte -> linear light, for classing ink */

static void coverage_curves_init(void) {
  if (coverage_curve[0][255]) { return; }
  for (int i = 0; i < 256; i++) {
    double c = (double) i / 255.0;
    srgb_linear[i] = (float) (c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4));
  }
  for (int i = 0; i < 256; i++) {
    double a = (double) i / 255.0;
    double e = a <= 0.0031308 ? 12.92 * a : 1.055 * pow(a, 1.0 / 2.4) - 0.055;
    coverage_curve[0][i] = (uint8_t) lround(e * 255.0);
  }
  for (int i = 0; i < 256; i++) {
    coverage_curve[1][i] = (uint8_t) (255 - coverage_curve[0][255 - i]);
  }
}

static uint8_t coverage_at(int slot, unsigned cov) {
  coverage_curves_init();
  return coverage_curve[slot / SUBPIXEL_BITMAPS][cov > 255 ? 255 : cov];
}

int ren_glyph_slot(int phase, RenColor ink) {
  if (phase < 0) { phase = 0; }
  if (phase >= SUBPIXEL_BITMAPS) { phase = SUBPIXEL_BITMAPS - 1; }
  /* Relative luminance of the ink against the L* = 50 midpoint (Y = 0.18):
   * brighter than mid-grey is read on a darker ground, and the reverse. */
  coverage_curves_init();
  float y = 0.2126f * srgb_linear[ink.r] + 0.7152f * srgb_linear[ink.g]
          + 0.0722f * srgb_linear[ink.b];
  return phase + (y < 0.18f ? SUBPIXEL_BITMAPS : 0);
}

static GlyphSet* bake_glyphset(RenFont *font, int block, int slot) {
  int phase = slot % SUBPIXEL_BITMAPS;
  GlyphSet *set = calloc(1, sizeof(GlyphSet));if(!set)return NULL;
  RawGlyph raw[256]={0};

  /* ---- render ------------------------------------------------------------
   *
   * Baseline alignment across faces is the subtle part. Each face is sized so
   * its em box is font->size pixels (face_set_size), and every glyph's
   * vertical offset is then measured from *our* font's baseline -- the
   * primary's, once, for every glyph. Sharing one baseline is what stops mixed
   * text from stepping up and down as it changes script. */
  for (int i = 0; i < 256; i++) {
    unsigned cp = (unsigned) block * 256u + (unsigned) i;
    Face *face = NULL;
    int gid = find_glyph(font, cp, &face);

    float advance = glyph_advance(font, face->face, (FT_UInt) gid);
    int missing = (gid == 0 && bog_cp_width(cp) > 0);

    if (missing) {
      if(!synth_missing(font,cp,&raw[i]))goto fail;
      raw[i].advance = advance;
      if (font->cell <= 0 && advance < (float) (raw[i].w + 2)) {
        /* A proportional font's .notdef often advances zero, which would stack
         * every unknown character on the same pixel. */
        raw[i].advance = (float) (raw[i].w + 2);
      }
    } else {
      int status=render_glyph(font,face->face,(FT_UInt)gid,phase,&raw[i]);
      if(status==-1)goto fail;
      if(status==-2) {
        if(!synth_missing(font,cp,&raw[i]))goto fail;
      } else if (!status) {
        memset(&raw[i], 0, sizeof raw[i]);
      }
      raw[i].advance = advance;
    }

    /* Tab and newline are laid out by the code above the renderer and must not
     * also be drawn. A tab in particular has a real glyph in some faces. */
    if (cp == '\t' || cp == '\n') {
      free(raw[i].bits);
      raw[i].bits = NULL;
      raw[i].w = raw[i].h = 0;
    }
  }

  /* ---- place -------------------------------------------------------------- */
  int width = 128, height = 128;
  while (!pack_block(set, raw, width, height)) {
    if(width>=16384 || height>=16384)goto fail;
    /* CJK blocks are 256 ideographs at full em, so they land here two or three
     * times before they fit. Only the arithmetic repeats; see RawGlyph. */
    width *= 2;
    height *= 2;
  }
  size_t bytes=(size_t)width*(size_t)height*sizeof(RenColor);
  set->image=malloc(sizeof(RenImage)+bytes);if(!set->image)goto fail;
  set->image->pixels=(void *)(set->image+1);set->image->width=width;set->image->height=height;
  /* GPU path stores coverage in A. Per-channel LCD needs a custom blend that
   * is not portable across Metal/D3D/GL, and REN_AA_SUBPIXEL is already wrong
   * on HiDPI; average the three coverages instead. */
  set->lcd = 0;
  memset(set->image->pixels, 0, (size_t) width * (size_t) height * sizeof(RenColor));

  /* ---- blit and finish the metrics ---------------------------------------- */
  for (int i = 0; i < 256; i++) {
    unsigned cp = (unsigned) block * 256u + (unsigned) i;
    Glyph *g = &set->glyphs[i];
    const RawGlyph *r = &raw[i];

    /* Everything in one atlas is stored in that atlas's format, whatever the
     * glyph arrived as. It has to be: the blend is chosen per atlas, so a
     * grayscale glyph sitting in an LCD atlas -- the synthesised missing-glyph
     * box is exactly that, and so is anything that came from a bitmap strike --
     * would otherwise be composited as if its coverage were a colour. Widening
     * one coverage into three equal stripes is what grayscale *is* under the
     * subpixel blend, so the conversion is exact rather than approximate. */
    for (int row = 0; row < r->h; row++) {
      RenColor *dst = set->image->pixels + (g->y0 + row) * width + g->x0;
      const unsigned char *src = r->bits + (size_t) row * (size_t) r->w
                               * (size_t) (r->colored ? 4 : r->lcd ? 3 : 1);
      for (int c = 0; c < r->w; c++) {
        if(r->colored) {
          dst[c]=color_pixel(src+c*4);
        } else if (set->lcd) {
          unsigned char cr = r->lcd ? src[c * 3]     : src[c];
          unsigned char cg = r->lcd ? src[c * 3 + 1] : src[c];
          unsigned char cb = r->lcd ? src[c * 3 + 2] : src[c];
          dst[c] = (RenColor) { .r = cr, .g = cg, .b = cb, .a = 255 };
        } else {
          unsigned cov = r->lcd
            ? ((unsigned) src[c * 3] + src[c * 3 + 1] + src[c * 3 + 2]) / 3u
            : src[c];
          dst[c] = (RenColor) { .r = 255, .g = 255, .b = 255, .a = coverage_at(slot, cov) };
        }
      }
    }

    g->xoff = (float) r->left;
    g->yoff = (float) (font->baseline - r->top);
    g->xadvance = r->advance;
    g->colored = r->colored;

    /* Grid snapping, and only for a monospace font.
     *
     * The chat panel measures in columns and multiplies by the width of "0".
     * A fallback face has its own advances -- Hiragino's ideograph is a full
     * em where our monospace cell is about 0.6 of one -- so an unsnapped CJK
     * run drifts left of the grid it was laid out on, a little more with every
     * character, and the caret ends up somewhere else entirely. Snapping the
     * advance to one or two cells, exactly as bog_cp_width says, is what makes
     * the drawn line and the measured line the same line.
     *
     * Centring within the cells is cosmetic and cheap: a wide glyph narrower
     * than two cells sits between them rather than hugging the left one.
     *
     * A proportional font gets none of this. There is no grid to snap to, and
     * forcing one would make the menu bar look like a ransom note -- it keeps
     * the fractional advance FreeType reported, which together with the three
     * subpixel phases is what makes its spacing even. */
    if (font->cell > 0) {
      int cells = bog_cp_width(cp);
      if (cells > 0) {
        float want = (float) (font->cell * cells);
        g->xoff += (want - g->xadvance) / 2.0f;
        g->xadvance = want;
      } else {
        /* A combining mark has no advance of its own and stacks on what came
         * before it. Only true for the simple cases -- there is no mark
         * positioning here, so the mark lands on the cell, not on the letter's
         * actual centre. */
        g->xadvance = 0.0f;
      }
    }

    free(raw[i].bits);raw[i].bits=NULL;
  }

  if (block == 0 && font->tab_advance > 0) {
    set->glyphs['\t'].xadvance = (float) font->tab_advance;
  }

  return set;
fail:
  for(unsigned i=0;i<256;i++)free(raw[i].bits);
  if(set->image)ren_free_image(set->image);free(set);return NULL;
}

static bool glyph_metrics_equal(const GlyphSet *a,const GlyphSet *b) {
  for(unsigned i=0;i<256;i++) {
    const Glyph *x=&a->glyphs[i],*y=&b->glyphs[i];
    if(x->xoff!=y->xoff || x->yoff!=y->yoff || x->xadvance!=y->xadvance
      || x->x1-x->x0!=y->x1-y->x0 || x->y1-x->y0!=y->y1-y->y0
      || x->colored!=y->colored)return false;
  }
  return true;
}

static bool share_glyphset(RenFont *font,GlyphSet *fresh,unsigned block,int phase) {
  RenFont *base=font->base ? font->base : font;
  RenFont *owners[4]={NULL};GlyphSet *sets[4]={NULL},*copies[4]={NULL};
  owners[base->style&3]=base;
  for(unsigned i=0;i<4;i++)if(base->variants[i])owners[i]=base->variants[i];
  unsigned count=0,plane=block>>8,index=block&255;
  for(unsigned i=0;i<4;i++)if(owners[i]) {
    sets[i]=owners[i]==font ? fresh : owners[i]->planes[plane] ? owners[i]->planes[plane][index].phase[phase] : NULL;
    if(sets[i])count++;
  }
  if(count<2)return false;
  if(!base->planes[plane]) {
    base->planes[plane]=calloc(BLOCKS_PER_PLANE,sizeof(Block));if(!base->planes[plane])return false;
  }
  FontAtlas **slot=&base->planes[plane][index].atlas[phase],*old=*slot,*page=old;
  int tile=old ? fontatlas_tile(old) : 0;
  if(fresh->image->width>tile)tile=fresh->image->width;
  if(fresh->image->height>tile)tile=fresh->image->height;
  for(unsigned i=0;i<4;i++)if(sets[i] && !sets[i]->shared_texture) {
    if(sets[i]->tw>tile)tile=sets[i]->tw;if(sets[i]->th>tile)tile=sets[i]->th;
  }
  bool replace=!old || tile>fontatlas_tile(old),success=false;
  for(unsigned i=0;i<4;i++)if(sets[i] && (replace || !sets[i]->shared_texture)) {
    if(!sets[i]->image) {
      copies[i]=bake_glyphset(owners[i],(int)block,phase);
      if(!copies[i] || !glyph_metrics_equal(sets[i],copies[i]))goto done;
    }
    RenImage *image=copies[i] ? copies[i]->image : sets[i]->image;
    if(image->width>tile)tile=image->width;if(image->height>tile)tile=image->height;
  }
  if(replace){page=fontatlas_create(font_renderer,tile);if(!page)goto done;}
  for(unsigned i=0;i<4;i++)if(sets[i] && (replace || !sets[i]->shared_texture)) {
    RenImage *image=copies[i] ? copies[i]->image : sets[i]->image;
    if(!fontatlas_upload(page,i,image))goto done;
  }
  /* No live batch may refer to a texture or UV coordinates being retired. */
  flush_glyphs();
  for(unsigned i=0;i<4;i++)if(sets[i] && (replace || !sets[i]->shared_texture)) {
    GlyphSet *set=sets[i],*source=copies[i] ? copies[i] : set;
    if(set->texture && !set->shared_texture){
      standalone_atlas_bytes-=(uint64_t)set->tw*(uint64_t)set->th*4;SDL_DestroyTexture(set->texture);
    }
    if(source!=set)memcpy(set->glyphs,source->glyphs,sizeof set->glyphs);
    for(unsigned cp=0;cp<256;cp++) {
      Glyph *g=&set->glyphs[cp];unsigned x=(i&1)*(unsigned)tile,y=(i>>1)*(unsigned)tile;
      g->x0=(unsigned short)(g->x0+x);g->x1=(unsigned short)(g->x1+x);
      g->y0=(unsigned short)(g->y0+y);g->y1=(unsigned short)(g->y1+y);
    }
    set->texture=fontatlas_texture(page);set->tw=set->th=tile*2;set->shared_texture=true;
    if(set->image){ren_free_image(set->image);set->image=NULL;}
  }
  *slot=page;if(replace)fontatlas_destroy(old);success=true;
done:
  if(!success && replace && page!=old)fontatlas_destroy(page);
  for(unsigned i=0;i<4;i++)if(copies[i]){ren_free_image(copies[i]->image);free(copies[i]);}
  return success;
}

static GlyphSet* load_glyphset(RenFont *font,int block,int phase) {
  GlyphSet *set=font_alloc(bake_glyphset(font,block,phase));
  int width=set->image->width,height=set->image->height;
  if (font_renderer && (!share_style_atlases || !share_glyphset(font,set,(unsigned)block,phase))) {
    set->texture = SDL_CreateTexture(font_renderer, SDL_PIXELFORMAT_ARGB8888,
                                     SDL_TEXTUREACCESS_STATIC, width, height);
    if (!set->texture) {
      /* Text in this atlas will silently render as nothing; say so once. */
      fprintf(stderr, "Warning: (" __FILE__ "): glyph atlas texture failed: %s\n",
              SDL_GetError());
    }
    if (set->texture) {
      set->tw = width; set->th = height;
      standalone_atlas_bytes+=(uint64_t)width*(uint64_t)height*4;
      SDL_SetTextureBlendMode(set->texture, SDL_BLENDMODE_BLEND);
      SDL_SetTextureScaleMode(set->texture, SDL_SCALEMODE_NEAREST);
      SDL_SetTextureColorMod(set->texture, 255, 255, 255);
      SDL_UpdateTexture(set->texture, NULL, set->image->pixels,
                        width * (int)sizeof(RenColor));
      ren_free_image(set->image);
      set->image = NULL;
    }
  }
  return set;
}


static GlyphSet* get_glyphset(RenFont *font, unsigned codepoint, int phase) {
  /* Unsigned throughout, so a decode that went wrong cannot index backwards --
   * font->planes[-1] is a pointer read out of the struct above this array, and
   * that is what a signed shift of a sign-extended continuation byte used to
   * produce. Anything past U+10FFFF is not a codepoint and is folded onto the
   * replacement character's block rather than given one of its own. */
  unsigned cp = codepoint;
  if (cp > 0x10FFFFu) { cp = 0xFFFDu; }

  unsigned plane = cp >> 16;
  unsigned block = (cp >> 8) & 0xffu;
  if (!font->planes[plane]) {
    font->planes[plane] = font_alloc(calloc(BLOCKS_PER_PLANE, sizeof(Block)));
  }
  Block *b = &font->planes[plane][block];
  if (!b->phase[phase]) {
    b->phase[phase] = load_glyphset(font, (int) (cp >> 8), phase);
  }
  return b->phase[phase];
}


/* The shared tail of ren_load_font and ren_load_font_mem: everything from
 * "we have the bytes" onwards. `font->data` is owned by the RenFont either
 * way -- the memory entry point copies, so a baked-in asset in read-only
 * .rodata and a file read off disk are freed the same way, and both outlive
 * the FT_Face that reads out of them. */
static RenFont* font_from_data(RenFont *font);


static void apply_options(RenFont *font, const RenFontOptions *opt) {
  font->antialias = REN_AA_GRAYSCALE;
  font->hinting = REN_HINT_SLIGHT;
  font->style = 0;
  if (opt) {
    font->antialias = (unsigned char) opt->antialiasing;
    font->hinting = (unsigned char) opt->hinting;
    font->style = opt->style;
  }
  font->synth = font->style & (REN_STYLE_BOLD | REN_STYLE_ITALIC);
}


RenFont* ren_load_font_mem(const void *data, size_t len, float size,
                           const RenFontOptions *opt) {
  if (!data || len == 0) { return NULL; }
  RenFont *font = font_alloc(calloc(1, sizeof(RenFont)));
  font->size = size;
  apply_options(font, opt);
  font->data = font_alloc(malloc(len));
  font->datalen = len;
  memcpy(font->data, data, len);
  return font_from_data(font);
}


RenFont* ren_load_font(const char *filename, float size,
                       const RenFontOptions *opt) {
  RenFont *font = NULL;
  FILE *fp = NULL;

  /* init font */
  font = font_alloc(calloc(1, sizeof(RenFont)));
  font->size = size;
  apply_options(font, opt);

  /* load font into buffer */
  fp = fopen(filename, "rb");
  if (!fp) { free(font); return NULL; }
  /* get size */
  fseek(fp, 0, SEEK_END); long buf_size = ftell(fp); fseek(fp, 0, SEEK_SET);
  if (buf_size <= 0) { fclose(fp); free(font); return NULL; }
  /* load */
  font->data = font_alloc(malloc((size_t) buf_size));
  size_t got = fread(font->data, 1, (size_t) buf_size, fp);
  fclose(fp);
  if (got != (size_t) buf_size) { free(font->data); free(font); return NULL; }
  font->datalen = got;
  font->path = font_alloc(malloc(strlen(filename) + 1));
  memcpy(font->path, filename, strlen(filename) + 1);

  return font_from_data(font);
}


static RenFont* font_from_data(RenFont *font) {
  if (!ft_ready()) { goto fail; }

  /* Face 0 of the file. A TrueType *collection* (.ttc, and some .otf) packs
   * several faces behind a header; FreeType reads one natively, which is a
   * special case this used to need and no longer does. Face 0 is taken because
   * the alternative -- a syntax for naming a face inside a file -- is a setting
   * nobody wants to learn, and face 0 is the regular weight in every collection
   * I have looked at. */
  FT_Face face = NULL;
  if (FT_New_Memory_Face(library, font->data, (FT_Long) font->datalen,
                         font->face_index, &face) != 0) {
    goto fail;
  }
  if (!face->charmap && FT_Select_Charmap(face, FT_ENCODING_UNICODE) != 0) {
    FT_Done_Face(face);
    goto fail;
  }
  if (!face_set_size(face, font->size)) {
    FT_Done_Face(face);
    goto fail;
  }

  /* The primary face is the head of its own fallback chain. Everything after
   * it is discovered lazily by face_at(). */
  font->faces[0] = (Face){.face=face,.bytes=font->data,.length=font->datalen,
                          .index=(unsigned)font->face_index};
  font->nfaces = 1;
  font->covered = face_signature(face);

  /* Vertical metrics. FT_IS_SCALABLE decides which of the two the face can
   * actually answer: an outline face is asked in design units and scaled here,
   * a bitmap strike only knows the size it was made at. */
  if (FT_IS_SCALABLE(face) && face->units_per_EM > 0) {
    float s = font->size / (float) face->units_per_EM;
    font->height = (int) (face->height * s + 0.5f);
    font->baseline = (int) (face->ascender * s + 0.5f);
    font->underline = (int) (face->underline_thickness * s + 0.5f);
  } else {
    float scale=face->size->metrics.y_ppem ? font->size/face->size->metrics.y_ppem : 1;
    font->height = (int) (face->size->metrics.height / 64.0f*scale + 0.5f);
    font->baseline = (int) (face->size->metrics.ascender / 64.0f*scale + 0.5f);
    font->underline = 0;
  }
  if (font->underline < 1) { font->underline = 1; }

  /* Is this a monospace font? Four characters that differ as much as Latin
   * ones can -- widest, narrowest, a digit, punctuation -- agreeing on their
   * advance is a reliable answer, and a cheap one. It decides whether glyphs
   * get snapped to a cell grid; see pack_block's snapping.
   *
   * All four have to be present. A font with none of them -- icons.ttf is
   * exactly that, fourteen pictographs and no Latin -- answers every probe
   * with .notdef, so the four advances agree trivially and an icon font would
   * be declared monospace and have every icon crushed to one cell.
   *
   * FT_IS_FIXED_WIDTH is not used instead: it reads the OS/2 panose byte,
   * which plenty of genuinely monospaced fonts leave unset. */
  {
    static const unsigned char probe[] = { 'W', 'i', '0', '.' };
    int cell = -1;
    font->cell = 0;
    for (size_t i = 0; i < sizeof probe; i++) {
      FT_UInt gid = FT_Get_Char_Index(face, (FT_ULong) probe[i]);
      if (!gid) { cell = 0; break; }
      int w = (int) floorf(glyph_advance(font, face, gid));
      if (cell < 0) { cell = w; }
      else if (w != cell) { cell = 0; break; }
    }
    if (cell > 0) { font->cell = cell; }
  }

  return font;

fail:
  if (!font->base || font->owns_data) { free(font->data); }
  free(font->path);
  free(font);
  return NULL;
}


/* ---- real style faces --------------------------------------------------
 *
 * Bold and italic used to be synthesised from the regular outline, always.
 * A designed bold is not a fattened regular -- its counters stay open, its
 * joins are redrawn -- and a designed italic is not a sheared roman: the a
 * and the f change shape. So a variant first looks for the face the family
 * actually ships, and synthesises only what it cannot find:
 *
 *   - inside the base's own collection, which is how Menlo.ttc and most
 *     system .ttc monospace families ship their four styles;
 *   - beside the base's file, by the naming every family distribution uses:
 *     Name-Regular.ttf next to Name-Bold.ttf, Name.ttf next to Name-Bold.ttf,
 *     with Oblique accepted for Italic.
 *
 * A candidate counts only if FreeType says it is exactly the wanted style, so
 * a stray Name-Bold.ttf that is really a regular is ignored rather than
 * trusted. The base keeps the metrics: the variant draws in the cells the
 * regular laid out, so a designed bold that is a hair wider still sits on the
 * grid (pack_block snaps and centres its advances). */
static unsigned face_style(FT_Face face) {
  unsigned style = 0;
  if (face->style_flags & FT_STYLE_FLAG_BOLD) { style |= REN_STYLE_BOLD; }
  if (face->style_flags & FT_STYLE_FLAG_ITALIC) { style |= REN_STYLE_ITALIC; }
  return style;
}

static bool same_family(FT_Face a, FT_Face b) {
  return a->family_name && b->family_name && !strcmp(a->family_name, b->family_name);
}

/* Read a whole file, or NULL. Bounded: a style face is a font, not a corpus. */
static void *read_file(const char *path, size_t *len) {
  FILE *fp = fopen(path, "rb");
  if (!fp) { return NULL; }
  void *data = NULL;
  if (fseek(fp, 0, SEEK_END) == 0) {
    long n = ftell(fp);
    if (n > 0 && n < (64L << 20) && fseek(fp, 0, SEEK_SET) == 0) {
      data = malloc((size_t) n);
      if (data && fread(data, 1, (size_t) n, fp) != (size_t) n) { free(data); data = NULL; }
      if (data) { *len = (size_t) n; }
    }
  }
  fclose(fp);
  return data;
}

/* Does `data` hold, as face `index`, exactly `want` of the base's family?
 * A sibling file is held to the family check only loosely -- its name already
 * says which family it belongs to, and families rename themselves between
 * releases -- but a collection subfont is checked strictly, because a
 * collection can hold several families. */
static bool face_matches(const void *data, size_t len, long index, unsigned want,
                         FT_Face base, bool strict_family) {
  FT_Face face = NULL;
  if (FT_New_Memory_Face(library, data, (FT_Long) len, index, &face) != 0) { return false; }
  bool ok = face_style(face) == want && FT_IS_SCALABLE(face)
         && (!strict_family || same_family(face, base));
  FT_Done_Face(face);
  return ok;
}

static bool sibling_name(const char *path, const char *suffix, char *out, size_t cap) {
  const char *slash = strrchr(path, '/');
  const char *bslash = strrchr(path, '\\');
  if (bslash && (!slash || bslash > slash)) { slash = bslash; }
  const char *name = slash ? slash + 1 : path;
  const char *dot = strrchr(name, '.');
  if (!dot || dot == name) { return false; }
  size_t stem = (size_t) (dot - path);
  /* Name-Regular.ttf -> Name-<suffix>.ttf; Name.ttf -> Name-<suffix>.ttf */
  static const char regular[] = "-Regular";
  if ((size_t) (dot - name) > sizeof regular - 1
      && !strncmp(dot - (sizeof regular - 1), regular, sizeof regular - 1)) {
    stem -= sizeof regular - 1;
  }
  int n = snprintf(out, cap, "%.*s-%s%s", (int) stem, path, suffix, dot);
  return n > 0 && (size_t) n < cap;
}

static void find_style_face(RenFont *base, RenFont *variant, unsigned want) {
  FT_Face primary = base->faces[0].face;
  if (!want || !primary || face_style(primary)) { return; }
  for (long i = 1; i < primary->num_faces; i++) {
    if (face_matches(base->data, base->datalen, i, want, primary, true)) {
      variant->face_index = i;
      variant->synth = 0;
      return;
    }
  }
  if (!base->path) { return; }
  static const char *const BOLD[] = {"Bold", NULL};
  static const char *const ITALIC[] = {"Italic", "Oblique", NULL};
  static const char *const BOTH[] = {"BoldItalic", "BoldOblique", NULL};
  const char *const *names = want == REN_STYLE_BOLD ? BOLD : want == REN_STYLE_ITALIC ? ITALIC : BOTH;
  for (int i = 0; names[i]; i++) {
    char path[4096];
    size_t len = 0;
    if (!sibling_name(base->path, names[i], path, sizeof path)) { continue; }
    void *data = read_file(path, &len);
    if (!data) { continue; }
    if (face_matches(data, len, 0, want, primary, false)) {
      variant->data = data;
      variant->datalen = len;
      variant->owns_data = true;
      variant->synth = 0;
      return;
    }
    free(data);
  }
}

RenFont *ren_get_font_variant(RenFont *font, unsigned style) {
  RenFont *base = font->base ? font->base : font;
  unsigned wanted = font->style | (style & (REN_STYLE_BOLD | REN_STYLE_ITALIC));
  if (wanted == base->style) { return base; }
  unsigned slot = wanted & (REN_STYLE_BOLD | REN_STYLE_ITALIC);
  RenFont *variant = base->variants[slot];
  if (!variant) {
    variant = calloc(1, sizeof *variant);
    if (!variant) { return NULL; }
    variant->base = base; variant->data = base->data; variant->datalen = base->datalen;
    variant->size = base->size; variant->antialias = base->antialias;
    variant->hinting = base->hinting; variant->style = wanted;
    variant->synth = wanted & (REN_STYLE_BOLD | REN_STYLE_ITALIC);
    /* Only a regular base looks for real faces: a base that is itself bold
     * by request is already synthetic, and pairing a real italic with a fake
     * bold would mix two weights in one run. */
    if (!(base->style & (REN_STYLE_BOLD | REN_STYLE_ITALIC))) {
      find_style_face(base, variant, slot);
    }
    variant = font_from_data(variant);
    if (!variant) { return NULL; }
    if (variant->owns_data || variant->face_index) {
      variant->height = base->height; variant->baseline = base->baseline;
      variant->underline = base->underline; variant->cell = base->cell;
    }
    base->variants[slot] = variant;
  }
  if (variant->tab_advance != base->tab_advance) {
    ren_set_font_tab_width(variant, base->tab_advance);
  }
  return variant;
}


void ren_free_font(RenFont *font) {
  flush_glyphs();
  fontcluster_destroy(font->clusters);glyphcache_destroy(font->ids);
  for (unsigned i = 0; i < 4; i++) {
    if (font->variants[i]) { ren_free_font(font->variants[i]); }
  }
  for (int p = 0; p < GLYPH_PLANES; p++) {
    Block *table = font->planes[p];
    if (!table) { continue; }
    for (int b = 0; b < BLOCKS_PER_PLANE; b++) {
      for (int s = 0; s < GLYPH_SLOTS; s++) {
        GlyphSet *set = table[b].phase[s];
        if (!set) { continue; }
        if (set->texture && !set->shared_texture) {
          standalone_atlas_bytes-=(uint64_t)set->tw*(uint64_t)set->th*4;SDL_DestroyTexture(set->texture);
        }
        if (set->image) { ren_free_image(set->image); }
        free(set);
      }
      for(int s=0;s<GLYPH_SLOTS;s++)fontatlas_destroy(table[b].atlas[s]);
    }
    free(table);
  }
  /* Faces first, bytes second, and not the other way round: FreeType reads out
   * of the buffer it was given for as long as the face exists. */
  for (int i = 0; i < font->nfaces; i++) {
    fontshape_destroy(font->faces[i].shape);
    if (font->faces[i].face) { FT_Done_Face(font->faces[i].face); }
  }
  /* Only our own file. The fallback faces point into fontfallback.c's cache,
   * which is shared by every RenFont and lives as long as the process -- the
   * alternative is re-reading a 23 MB pan-Unicode face once per font size the
   * UI happens to load. */
  if (!font->base || font->owns_data) { free(font->data); }
  free(font->path);
  free(font);
}


int ren_fallback_count(void) {
  int n = 0;
  fontfallback_chain(&n);
  return n;
}


const char* ren_fallback_path(int i, int *loaded) {
  int n = 0;
  FontFallback *chain = fontfallback_chain(&n);
  if (i < 0 || i >= n) { return NULL; }
  if (loaded) { *loaded = chain[i].data != NULL; }
  return chain[i].path;
}


void ren_set_font_tab_width(RenFont *font, int n) {
  font->tab_advance = n;
  Block *table = font->planes[0];
  if (!table) { return; }
  for (int s = 0; s < GLYPH_SLOTS; s++) {
    if (table[0].phase[s]) { table[0].phase[s]->glyphs['\t'].xadvance = (float) n; }
  }
}


int ren_get_font_tab_width(RenFont *font) {
  return (int) get_glyphset(font, '\t', 0)->glyphs['\t'].xadvance;
}


int ren_get_font_width(RenFont *font, const char *text) {
  /* Phase 0 for the measurement, because the three phases differ only in where
   * the ink lands, never in what the pen does. Measuring at phase 0 also keeps
   * a width query from building two atlases it will never draw from. */
  float x = 0;
  const char *p = text;
  unsigned codepoint;
  while (*p) {
    p = font_decode(p, &codepoint);
    GlyphSet *set = get_glyphset(font, codepoint, 0);
    x += set->glyphs[codepoint & 0xff].xadvance;
  }
  return (int) lroundf(x);
}

RenRect ren_get_text_bounds(RenFont *font, const char *text) {
  float pen = 0;
  int left = 0, top = 0, right = 0, bottom = font->height;
  const char *p = text;
  while (*p) {
    unsigned cp; p = font_decode(p, &cp);
    int origin = (int)floorf(pen);
    int phase = (int)((pen - (float)origin) * SUBPIXEL_BITMAPS);
    if (phase >= SUBPIXEL_BITMAPS) { phase = SUBPIXEL_BITMAPS - 1; }
    Glyph *glyph = &get_glyphset(font, cp, phase)->glyphs[cp & 255];
    int width = glyph->x1 - glyph->x0, height = glyph->y1 - glyph->y0;
    if (width && height) {
      int x0 = (int)floorf((float)origin + glyph->xoff), y0 = (int)floorf(glyph->yoff);
      int x1 = (int)ceilf((float)origin + glyph->xoff + (float)width);
      int y1 = (int)ceilf(glyph->yoff + (float)height);
      if (x0 < left) { left = x0; } if (y0 < top) { top = y0; }
      if (x1 > right) { right = x1; } if (y1 > bottom) { bottom = y1; }
    }
    pen += glyph->xadvance;
  }
  int advance = (int)lroundf(pen);
  if (advance > right) { right = advance; }
  if (advance > 0 && (font->style & REN_STYLE_UNDERLINE)) {
    int y = font->height - font->underline;
    if (y < top) { top = y; }
  }
  if (advance > 0 && (font->style & REN_STYLE_STRIKETHROUGH)) {
    int y = font->baseline - font->height / 6;
    if (y < top) { top = y; }
    if (y + font->underline > bottom) { bottom = y + font->underline; }
  }
  return (RenRect){left, top, right - left, bottom - top};
}


int ren_get_font_height(RenFont *font) {
  return font->height;
}


/* The device and flush hook are borrowed from the SDL renderer. Font caches
 * are main-thread only and must be freed before the device is destroyed. */
void ren_font_set_device(SDL_Renderer *device, bool sharing, void (*flush)(void)) {
  assert(!standalone_atlas_bytes && !fontatlas_capacity_bytes() && !glyphcache_bytes());
  font_renderer = device;
  share_style_atlases = sharing;
  flush_pending_glyphs = flush;
}

bool ren_font_style_atlas_sharing(bool enabled) {
  bool old = share_style_atlases;
  share_style_atlases = enabled;
  return old;
}

RenFontAtlasStats ren_font_atlas_stats(void) {
  return (RenFontAtlasStats){share_style_atlases, fontatlas_capacity_bytes(), standalone_atlas_bytes+glyphcache_bytes()};
}

RenFontMetrics ren_font_metrics(const RenFont *font) {
  return (RenFontMetrics){font->height, font->baseline, font->underline, font->style};
}

RenGlyph ren_font_glyph(RenFont *font, unsigned codepoint, int phase) {
  assert(phase >= 0 && phase < GLYPH_SLOTS);
  if (codepoint > 0x10FFFFu) { codepoint = 0xFFFDu; }
  GlyphSet *set = get_glyphset(font, codepoint, phase);
  const Glyph *g = &set->glyphs[codepoint & 255];
  return (RenGlyph){set->texture, set->tw, set->th,
    g->x0, g->y0, g->x1, g->y1, g->xoff, g->yoff, g->xadvance,g->colored};
}
bool ren_font_face_color(RenFont *font,unsigned index) {
  Face *face=face_at(font,(int)index);return face && FT_HAS_COLOR(face->face);
}
bool ren_font_face_shape(RenFont *font,unsigned index,FontShape **out) {
  *out=NULL;if(index>=MAX_FACES)return true;
  Face *face=face_at(font,(int)index);if(!face)return true;
  if(!face->shape)face->shape=fontshape_create(face->bytes,face->length,face->index,font->size);
  if(!face->shape)return false;
  *out=face->shape;return true;
}
const RenCluster *ren_font_cluster(RenFont *font,const char *text,size_t length) {
  if(!font->clusters)font->clusters=fontcluster_create();
  return fontcluster_layout(font->clusters,font,text,length);
}
bool ren_font_glyph_id(RenFont *font,unsigned face_index,uint32_t id,int phase,RenGlyph *out) {
  if(face_index>=(unsigned)font->nfaces || !id || phase<0 || phase>=GLYPH_SLOTS || !out)return false;
  if(!font->ids)font->ids=glyphcache_create(font_renderer,flush_glyphs);
  if(!font->ids)return false;
  uint64_t key=((uint64_t)face_index<<35)|((uint64_t)id<<3)|(unsigned)phase;
  if(glyphcache_find(font->ids,key,out))return true;
  RawGlyph raw;int status=render_glyph(font,font->faces[face_index].face,id,phase%SUBPIXEL_BITMAPS,&raw);
  if(status<0)return false;
  if(raw.w>1022 || raw.h>1022){free(raw.bits);return false;}
  size_t pixels=(size_t)raw.w*(size_t)raw.h;
  RenImage image={.width=raw.w,.height=raw.h};
  if(pixels) {
    image.pixels=malloc(pixels*sizeof *image.pixels);
    if(!image.pixels){free(raw.bits);return false;}
    for(size_t i=0;i<pixels;i++) {
      if(raw.colored)image.pixels[i]=color_pixel(raw.bits+i*4);
      else {
        unsigned coverage=raw.lcd ? ((unsigned)raw.bits[i*3]+raw.bits[i*3+1]+raw.bits[i*3+2])/3 : raw.bits[i];
        image.pixels[i]=(RenColor){.r=255,.g=255,.b=255,.a=coverage_at(phase,coverage)};
      }
    }
  }
  bool ok=glyphcache_insert(font->ids,key,&image,(float)raw.left,(float)(font->baseline-raw.top),0,raw.colored,out);
  free(image.pixels);free(raw.bits);return ok;
}
