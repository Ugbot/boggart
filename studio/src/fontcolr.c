/* fontcolr.c -- COLRv1 colour glyphs.
 *
 * FreeType decodes COLRv1 but does not draw it: FT_Load_Glyph with
 * FT_LOAD_COLOR rasterises COLRv0 layers and bitmap strikes, and for a
 * COLRv1 glyph hands back only its (usually empty) base outline. A v1 glyph
 * is a graph of paint operations -- fills, gradients, transforms, clips to
 * glyph outlines, compositing -- that the client is expected to run itself,
 * the way Skia does for Chrome. This file runs it.
 *
 * The graph is walked twice. The first walk only measures: it unions the
 * device-space boxes of every outline the glyph clips to (or takes the
 * glyph's ClipBox when the font has one), which sizes the bitmap. The second
 * paints into float RGBA layers, premultiplied, one pixel per device pixel:
 *
 *   - PaintGlyph rasterises an outline, through the current transform, with
 *     FreeType's own antialiasing rasteriser into a coverage mask, and paints
 *     its child inside the mask (multiplied into any enclosing mask);
 *   - solid and gradient paints fill the current mask, src-over;
 *   - PaintColrLayers paints each layer in turn, src-over;
 *   - PaintComposite paints backdrop and source into layers of their own,
 *     combines them with its mode and puts the result down src-over;
 *   - the transforms multiply into the current matrix.
 *
 * Paint coordinates are font units, y up. The current matrix takes them to
 * pixels relative to the pen, still y up; a pixel's centre is mapped back
 * through its inverse to sample a gradient. Gradient colours interpolate in
 * premultiplied space (Skia does for COLRv1, and it keeps a fade to a
 * transparent stop from going grey). Palette 0 is used; the foreground colour
 * (palette index 0xFFFF) is opaque black, which is FreeType's own default for
 * COLRv0 layers, so the two versions of a font draw alike. Variable fonts get
 * whatever FreeType has already applied of the current instance. */
#include "fontcolr.h"
#include FT_COLOR_H
#include FT_OUTLINE_H
#include <math.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

/* x' = a x + c y + e, y' = b x + d y + f. */
typedef struct { double a, b, c, d, e, f; } Mat;

/* m after t: t is applied to a point first. */
static Mat mat_mul(Mat m, Mat t) {
  return (Mat){ m.a * t.a + m.c * t.b, m.b * t.a + m.d * t.b,
                m.a * t.c + m.c * t.d, m.b * t.c + m.d * t.d,
                m.a * t.e + m.c * t.f + m.e, m.b * t.e + m.d * t.f + m.f };
}
static int mat_inv(Mat m, Mat *out) {
  double det = m.a * m.d - m.b * m.c;
  if (fabs(det) < 1e-12) { return 0; }
  *out = (Mat){ m.d / det, -m.b / det, -m.c / det, m.a / det,
                (m.c * m.f - m.d * m.e) / det, (m.b * m.e - m.a * m.f) / det };
  return 1;
}
static void mat_apply(Mat m, double x, double y, double *ox, double *oy) {
  *ox = m.a * x + m.c * y + m.e;
  *oy = m.b * x + m.d * y + m.f;
}
static Mat about(Mat t, double cx, double cy) {
  Mat to = { 1, 0, 0, 1, cx, cy }, back = { 1, 0, 0, 1, -cx, -cy };
  return mat_mul(mat_mul(to, t), back);
}
#define FX(v) ((double) (v) / 65536.0)

/* A spec-conformant graph is shallow; this only stops a cycle (a glyph that
 * paints itself through PaintColrGlyph) or a hostile font. */
#define MAX_DEPTH 64
#define MAX_STOPS 256

typedef struct {
  FT_Face face;
  const FT_Color *palette;
  unsigned npalette;
  int w, h;
  double left, top;          /* the bitmap's top-left corner, pixels, y up */
  int depth;
  /* measuring walk */
  int measuring, have_box, unbounded;
  double bx0, by0, bx1, by1;
} Ctx;

/* ---- colour ----------------------------------------------------------------- */

typedef struct { float r, g, b, a; } Rgba; /* premultiplied */

static Rgba resolve(const Ctx *c, FT_ColorIndex ci) {
  float alpha = (float) ci.alpha / 16384.0f;
  FT_Color col = { 0, 0, 0, 255 }; /* foreground: see the top of the file */
  if (ci.palette_index != 0xFFFF) {
    if (!c->palette || ci.palette_index >= c->npalette) { return (Rgba){ 0, 0, 0, 0 }; }
    col = c->palette[ci.palette_index];
  }
  float a = (float) col.alpha / 255.0f * alpha;
  if (a < 0) { a = 0; }
  if (a > 1) { a = 1; }
  return (Rgba){ col.red / 255.0f * a, col.green / 255.0f * a, col.blue / 255.0f * a, a };
}

typedef struct { float off; Rgba col; } Stop;
typedef struct { Stop s[MAX_STOPS]; int n; FT_PaintExtend extend; } ColorLine;

static void read_line(const Ctx *c, FT_ColorLine line, ColorLine *out) {
  out->n = 0;
  out->extend = line.extend;
  FT_ColorStopIterator it = line.color_stop_iterator;
  FT_ColorStop stop;
  while (out->n < MAX_STOPS && FT_Get_Colorline_Stops(c->face, &stop, &it)) {
    /* Insertion keeps equal offsets in file order, which is what makes a
     * pair of stops at one offset a hard edge. */
    Stop s = { (float) FX(stop.stop_offset), resolve(c, stop.color) };
    int i = out->n++;
    while (i > 0 && out->s[i - 1].off > s.off) { out->s[i] = out->s[i - 1]; i--; }
    out->s[i] = s;
  }
}

static Rgba line_at(const ColorLine *l, double t) {
  if (l->n == 0) { return (Rgba){ 0, 0, 0, 0 }; }
  double s0 = l->s[0].off, s1 = l->s[l->n - 1].off;
  if (l->extend != FT_COLR_PAINT_EXTEND_PAD && s1 > s0) {
    double u = (t - s0) / (s1 - s0);
    if (l->extend == FT_COLR_PAINT_EXTEND_REPEAT) {
      u -= floor(u);
    } else {
      u = fmod(fabs(u), 2.0);
      if (u > 1) { u = 2 - u; }
    }
    t = s0 + u * (s1 - s0);
  }
  if (t <= s0) { return l->s[0].col; }
  if (t >= s1) { return l->s[l->n - 1].col; }
  int k = 0;
  while (k + 1 < l->n && l->s[k + 1].off <= t) { k++; }
  const Stop *p = &l->s[k], *q = &l->s[k + 1];
  float f = q->off > p->off ? (float) ((t - p->off) / (q->off - p->off)) : 1.0f;
  return (Rgba){ p->col.r + (q->col.r - p->col.r) * f, p->col.g + (q->col.g - p->col.g) * f,
                 p->col.b + (q->col.b - p->col.b) * f, p->col.a + (q->col.a - p->col.a) * f };
}

static void over(float *d, Rgba s, float cov) {
  float k = 1 - s.a * cov;
  d[0] = s.r * cov + d[0] * k;
  d[1] = s.g * cov + d[1] * k;
  d[2] = s.b * cov + d[2] * k;
  d[3] = s.a * cov + d[3] * k;
}

/* ---- fills -------------------------------------------------------------------- */

typedef enum { G_LINEAR, G_RADIAL, G_SWEEP } GradKind;
typedef struct {
  GradKind kind;
  ColorLine line;
  /* linear: p0 and the projected p1 */
  double x0, y0, dx, dy, len2;
  /* radial: two circles */
  double cx0, cy0, r0, cdx, cdy, dr;
  /* sweep */
  double scx, scy, a0, a1;
} Grad;

/* The gradient's t at a point in paint space; 0 when nothing is drawn there
 * (a two-point conical gradient leaves holes outside its cone). */
static int grad_t(const Grad *g, double x, double y, double *t) {
  if (g->kind == G_LINEAR) {
    if (g->len2 <= 0) { return 0; }
    *t = ((x - g->x0) * g->dx + (y - g->y0) * g->dy) / g->len2;
    return 1;
  }
  if (g->kind == G_SWEEP) {
    double ang = atan2(y - g->scy, x - g->scx) * 180.0 / M_PI;
    if (ang < 0) { ang += 360.0; }
    if (g->a1 == g->a0) {
      *t = ang < g->a0 ? -1e9 : 1e9;
    } else {
      *t = (ang - g->a0) / (g->a1 - g->a0);
    }
    return 1;
  }
  /* Radial: the largest t for which the point lies on the circle
   * centre c0 + t*cd, radius r0 + t*dr, with that radius not negative. */
  double px = x - g->cx0, py = y - g->cy0;
  double a = g->cdx * g->cdx + g->cdy * g->cdy - g->dr * g->dr;
  double b = px * g->cdx + py * g->cdy + g->r0 * g->dr;
  double c = px * px + py * py - g->r0 * g->r0;
  if (fabs(a) < 1e-9) {
    if (fabs(b) < 1e-12) { return 0; }
    double tt = c / (2 * b);
    if (g->r0 + tt * g->dr < 0) { return 0; }
    *t = tt;
    return 1;
  }
  double disc = b * b - a * c;
  if (disc < 0) { return 0; }
  double sq = sqrt(disc);
  double t1 = (b + sq) / a, t2 = (b - sq) / a;
  if (t1 < t2) { double s = t1; t1 = t2; t2 = s; }
  if (g->r0 + t1 * g->dr >= 0) { *t = t1; return 1; }
  if (g->r0 + t2 * g->dr >= 0) { *t = t2; return 1; }
  return 0;
}

/* Fill the masked area of `dst` with a solid colour or a gradient. */
static void fill(Ctx *c, Mat m, const float *mask, float *dst, const Rgba *solid, const Grad *g) {
  Mat inv;
  if (g && !mat_inv(m, &inv)) { return; }
  for (int y = 0; y < c->h; y++) {
    for (int x = 0; x < c->w; x++) {
      size_t i = (size_t) y * c->w + x;
      float cov = mask ? mask[i] : 1.0f;
      if (cov <= 0) { continue; }
      Rgba s;
      if (solid) {
        s = *solid;
      } else {
        double px, py, t;
        mat_apply(inv, c->left + x + 0.5, c->top - y - 0.5, &px, &py);
        if (!grad_t(g, px, py, &t)) { continue; }
        s = line_at(&g->line, t);
      }
      over(dst + i * 4, s, cov);
    }
  }
}

/* ---- outlines ----------------------------------------------------------------- */

/* Load glyph `gid` in font units and hand a copy of its outline to `fn`,
 * which maps it to device space. Returns 0 when the glyph has no outline,
 * -1 when memory runs out, else what `fn` returns. */
static int with_outline(Ctx *c, FT_UInt gid, int (*fn)(Ctx *, FT_Outline *, void *), void *arg) {
  if (FT_Load_Glyph(c->face, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_BITMAP) != 0) { return 0; }
  FT_GlyphSlot slot = c->face->glyph;
  if (slot->format != FT_GLYPH_FORMAT_OUTLINE || slot->outline.n_points == 0) { return 0; }
  FT_Outline o;
  if (FT_Outline_New(slot->library, (FT_UInt) slot->outline.n_points, slot->outline.n_contours, &o)) {
    return -1;
  }
  FT_Outline_Copy(&slot->outline, &o);
  int r = fn(c, &o, arg);
  FT_Outline_Done(slot->library, &o);
  return r;
}

static int measure_outline(Ctx *c, FT_Outline *o, void *arg) {
  Mat m = *(Mat *) arg;
  for (int i = 0; i < o->n_points; i++) {
    double x, y;
    mat_apply(m, (double) o->points[i].x, (double) o->points[i].y, &x, &y);
    if (!c->have_box) { c->bx0 = c->bx1 = x; c->by0 = c->by1 = y; c->have_box = 1; }
    if (x < c->bx0) { c->bx0 = x; }
    if (x > c->bx1) { c->bx1 = x; }
    if (y < c->by0) { c->by0 = y; }
    if (y > c->by1) { c->by1 = y; }
  }
  return 1;
}

typedef struct { Mat m; unsigned char *cov; } MaskJob;

static int mask_outline(Ctx *c, FT_Outline *o, void *arg) {
  MaskJob *job = arg;
  double oy = c->top - c->h; /* the bitmap's bottom edge, which is y = 0 to FreeType */
  for (int i = 0; i < o->n_points; i++) {
    double x, y;
    mat_apply(job->m, (double) o->points[i].x, (double) o->points[i].y, &x, &y);
    o->points[i].x = (FT_Pos) lround((x - c->left) * 64.0);
    o->points[i].y = (FT_Pos) lround((y - oy) * 64.0);
  }
  FT_Bitmap bm;
  memset(&bm, 0, sizeof bm);
  bm.rows = (unsigned) c->h;
  bm.width = (unsigned) c->w;
  bm.pitch = c->w;
  bm.buffer = job->cov;
  bm.num_grays = 256;
  bm.pixel_mode = FT_PIXEL_MODE_GRAY;
  return FT_Outline_Get_Bitmap(c->face->glyph->library, o, &bm) == 0 ? 1 : 0;
}

/* ---- compositing ---------------------------------------------------------------- */

static float blend_sep(FT_Composite_Mode mode, float s, float d) {
  switch (mode) {
  case FT_COLR_COMPOSITE_MULTIPLY: return s * d;
  case FT_COLR_COMPOSITE_SCREEN: return s + d - s * d;
  case FT_COLR_COMPOSITE_OVERLAY: return d <= 0.5f ? 2 * s * d : 1 - 2 * (1 - s) * (1 - d);
  case FT_COLR_COMPOSITE_DARKEN: return s < d ? s : d;
  case FT_COLR_COMPOSITE_LIGHTEN: return s > d ? s : d;
  case FT_COLR_COMPOSITE_COLOR_DODGE:
    if (d <= 0) { return 0; }
    if (s >= 1) { return 1; }
    return fminf(1, d / (1 - s));
  case FT_COLR_COMPOSITE_COLOR_BURN:
    if (d >= 1) { return 1; }
    if (s <= 0) { return 0; }
    return 1 - fminf(1, (1 - d) / s);
  case FT_COLR_COMPOSITE_HARD_LIGHT: return s <= 0.5f ? 2 * s * d : 1 - 2 * (1 - s) * (1 - d);
  case FT_COLR_COMPOSITE_SOFT_LIGHT: {
    if (s <= 0.5f) { return d - (1 - 2 * s) * d * (1 - d); }
    float dd = d <= 0.25f ? ((16 * d - 12) * d + 4) * d : sqrtf(d);
    return d + (2 * s - 1) * (dd - d);
  }
  case FT_COLR_COMPOSITE_DIFFERENCE: return fabsf(s - d);
  case FT_COLR_COMPOSITE_EXCLUSION: return s + d - 2 * s * d;
  default: return s;
  }
}

/* The non-separable modes, as the W3C compositing spec defines them. */
static float lum(const float *c) { return 0.3f * c[0] + 0.59f * c[1] + 0.11f * c[2]; }
static void clip_color(float *c) {
  float l = lum(c), n = fminf(c[0], fminf(c[1], c[2])), x = fmaxf(c[0], fmaxf(c[1], c[2]));
  for (int i = 0; i < 3; i++) {
    if (n < 0 && l - n > 0) { c[i] = l + (c[i] - l) * l / (l - n); }
    if (x > 1 && x - l > 0) { c[i] = l + (c[i] - l) * (1 - l) / (x - l); }
  }
}
static void set_lum(float *c, float l) {
  float d = l - lum(c);
  for (int i = 0; i < 3; i++) { c[i] += d; }
  clip_color(c);
}
static float sat(const float *c) {
  return fmaxf(c[0], fmaxf(c[1], c[2])) - fminf(c[0], fminf(c[1], c[2]));
}
static void set_sat(float *c, float s) {
  int mx = 0, mn = 0;
  for (int i = 1; i < 3; i++) {
    if (c[i] > c[mx]) { mx = i; }
    if (c[i] < c[mn]) { mn = i; }
  }
  if (mx == mn) { c[0] = c[1] = c[2] = 0; return; }
  int mid = 3 - mx - mn;
  c[mid] = (c[mid] - c[mn]) * s / (c[mx] - c[mn]);
  c[mx] = s;
  c[mn] = 0;
}
static void blend_hsl(FT_Composite_Mode mode, const float *s, const float *d, float *out) {
  float r[3] = { s[0], s[1], s[2] };
  switch (mode) {
  case FT_COLR_COMPOSITE_HSL_HUE: set_sat(r, sat(d)); set_lum(r, lum(d)); break;
  case FT_COLR_COMPOSITE_HSL_SATURATION:
    r[0] = d[0]; r[1] = d[1]; r[2] = d[2]; set_sat(r, sat(s)); set_lum(r, lum(d)); break;
  case FT_COLR_COMPOSITE_HSL_COLOR: set_lum(r, lum(d)); break;
  default: /* luminosity */
    r[0] = d[0]; r[1] = d[1]; r[2] = d[2]; set_lum(r, lum(s)); break;
  }
  out[0] = r[0]; out[1] = r[1]; out[2] = r[2];
}

/* Composite source pixel `s` onto backdrop pixel `d` (both premultiplied),
 * result in d. */
static void composite(FT_Composite_Mode mode, const float *s, float *d) {
  float sa = s[3], da = d[3], fa, fb;
  switch (mode) {
  case FT_COLR_COMPOSITE_CLEAR: fa = 0; fb = 0; break;
  case FT_COLR_COMPOSITE_SRC: fa = 1; fb = 0; break;
  case FT_COLR_COMPOSITE_DEST: fa = 0; fb = 1; break;
  case FT_COLR_COMPOSITE_SRC_OVER: fa = 1; fb = 1 - sa; break;
  case FT_COLR_COMPOSITE_DEST_OVER: fa = 1 - da; fb = 1; break;
  case FT_COLR_COMPOSITE_SRC_IN: fa = da; fb = 0; break;
  case FT_COLR_COMPOSITE_DEST_IN: fa = 0; fb = sa; break;
  case FT_COLR_COMPOSITE_SRC_OUT: fa = 1 - da; fb = 0; break;
  case FT_COLR_COMPOSITE_DEST_OUT: fa = 0; fb = 1 - sa; break;
  case FT_COLR_COMPOSITE_SRC_ATOP: fa = da; fb = 1 - sa; break;
  case FT_COLR_COMPOSITE_DEST_ATOP: fa = 1 - da; fb = sa; break;
  case FT_COLR_COMPOSITE_XOR: fa = 1 - da; fb = 1 - sa; break;
  case FT_COLR_COMPOSITE_PLUS:
    for (int i = 0; i < 4; i++) { d[i] = fminf(1, s[i] + d[i]); }
    return;
  default: {
    /* A blend mode: co = (1 - da) cs + (1 - sa) cd + sa da B(Cs, Cd), on the
     * unpremultiplied colours. */
    float cs[3], cd[3], b[3];
    for (int i = 0; i < 3; i++) {
      cs[i] = sa > 0 ? s[i] / sa : 0;
      cd[i] = da > 0 ? d[i] / da : 0;
    }
    if (mode >= FT_COLR_COMPOSITE_HSL_HUE && mode <= FT_COLR_COMPOSITE_HSL_LUMINOSITY) {
      blend_hsl(mode, cs, cd, b);
    } else {
      for (int i = 0; i < 3; i++) { b[i] = blend_sep(mode, cs[i], cd[i]); }
    }
    for (int i = 0; i < 3; i++) { d[i] = (1 - da) * s[i] + (1 - sa) * d[i] + sa * da * b[i]; }
    d[3] = sa + da - sa * da;
    return;
  }
  }
  for (int i = 0; i < 4; i++) { d[i] = s[i] * fa + d[i] * fb; }
}

/* ---- the walk ------------------------------------------------------------------ */

static int paint(Ctx *c, FT_OpaquePaint op, Mat m, const float *mask, float *dst);

static int paint_child(Ctx *c, FT_OpaquePaint op, Mat m, const float *mask, float *dst) {
  if (++c->depth > MAX_DEPTH) { c->depth--; return 0; }
  int r = paint(c, op, m, mask, dst);
  c->depth--;
  return r;
}

static int paint_glyph(Ctx *c, const FT_PaintGlyph *pg, Mat m, const float *mask, float *dst) {
  if (c->measuring) {
    /* Everything the child draws is inside this outline. */
    return with_outline(c, pg->glyphID, measure_outline, &m) < 0 ? -1 : 0;
  }
  size_t n = (size_t) c->w * c->h;
  unsigned char *cov = calloc(n, 1);
  float *inner = cov ? malloc(n * sizeof *inner) : NULL;
  if (!inner) { free(cov); return -1; }
  MaskJob job = { m, cov };
  int r = with_outline(c, pg->glyphID, mask_outline, &job);
  if (r > 0) {
    for (size_t i = 0; i < n; i++) { inner[i] = cov[i] / 255.0f * (mask ? mask[i] : 1.0f); }
    r = paint_child(c, pg->paint, m, inner, dst);
  }
  free(cov);
  free(inner);
  return r < 0 ? -1 : 0;
}

static int paint(Ctx *c, FT_OpaquePaint op, Mat m, const float *mask, float *dst) {
  FT_COLR_Paint p;
  if (!FT_Get_Paint(c->face, op, &p)) { return 0; }
  switch (p.format) {
  case FT_COLR_PAINTFORMAT_COLR_LAYERS: {
    FT_LayerIterator it = p.u.colr_layers.layer_iterator;
    FT_OpaquePaint layer;
    while (FT_Get_Paint_Layers(c->face, &it, &layer)) {
      if (paint_child(c, layer, m, mask, dst) < 0) { return -1; }
    }
    return 0;
  }
  case FT_COLR_PAINTFORMAT_SOLID: {
    if (c->measuring) { c->unbounded = 1; return 0; }
    Rgba s = resolve(c, p.u.solid.color);
    fill(c, m, mask, dst, &s, NULL);
    return 0;
  }
  case FT_COLR_PAINTFORMAT_LINEAR_GRADIENT:
  case FT_COLR_PAINTFORMAT_RADIAL_GRADIENT:
  case FT_COLR_PAINTFORMAT_SWEEP_GRADIENT: {
    if (c->measuring) { c->unbounded = 1; return 0; }
    Grad *g = calloc(1, sizeof *g);
    if (!g) { return -1; }
    if (p.format == FT_COLR_PAINTFORMAT_LINEAR_GRADIENT) {
      const FT_PaintLinearGradient *l = &p.u.linear_gradient;
      read_line(c, l->colorline, &g->line);
      /* The colour line runs from p0 to p1 projected onto the line through
       * p0 perpendicular to p0-p2, which is how p2 rotates the gradient. */
      double x0 = FX(l->p0.x), y0 = FX(l->p0.y), x1 = FX(l->p1.x), y1 = FX(l->p1.y);
      double nx = -(FX(l->p2.y) - y0), ny = FX(l->p2.x) - x0;
      double nn = nx * nx + ny * ny;
      if (nn > 0) {
        double k = ((x1 - x0) * nx + (y1 - y0) * ny) / nn;
        x1 = x0 + nx * k;
        y1 = y0 + ny * k;
      }
      g->kind = G_LINEAR;
      g->x0 = x0; g->y0 = y0; g->dx = x1 - x0; g->dy = y1 - y0;
      g->len2 = g->dx * g->dx + g->dy * g->dy;
    } else if (p.format == FT_COLR_PAINTFORMAT_RADIAL_GRADIENT) {
      const FT_PaintRadialGradient *r = &p.u.radial_gradient;
      read_line(c, r->colorline, &g->line);
      g->kind = G_RADIAL;
      g->cx0 = FX(r->c0.x); g->cy0 = FX(r->c0.y); g->r0 = FX(r->r0);
      g->cdx = FX(r->c1.x) - g->cx0; g->cdy = FX(r->c1.y) - g->cy0; g->dr = FX(r->r1) - g->r0;
    } else {
      const FT_PaintSweepGradient *s = &p.u.sweep_gradient;
      read_line(c, s->colorline, &g->line);
      g->kind = G_SWEEP;
      g->scx = FX(s->center.x); g->scy = FX(s->center.y);
      /* Sweep angles are stored biased by 1.0 (180 degrees) so that 0..360
       * fits the field; FreeType hands them over raw. They run
       * counter-clockwise from the positive x axis. */
      g->a0 = (FX(s->start_angle) + 1.0) * 180.0; g->a1 = (FX(s->end_angle) + 1.0) * 180.0;
    }
    fill(c, m, mask, dst, NULL, g);
    free(g);
    return 0;
  }
  case FT_COLR_PAINTFORMAT_GLYPH:
    return paint_glyph(c, &p.u.glyph, m, mask, dst);
  case FT_COLR_PAINTFORMAT_COLR_GLYPH: {
    FT_OpaquePaint root = { NULL, 0 };
    if (!FT_Get_Color_Glyph_Paint(c->face, p.u.colr_glyph.glyphID, FT_COLOR_NO_ROOT_TRANSFORM, &root)) {
      return 0;
    }
    return paint_child(c, root, m, mask, dst);
  }
  case FT_COLR_PAINTFORMAT_TRANSFORM: {
    const FT_Affine23 *t = &p.u.transform.affine;
    Mat tm = { FX(t->xx), FX(t->yx), FX(t->xy), FX(t->yy), FX(t->dx), FX(t->dy) };
    return paint_child(c, p.u.transform.paint, mat_mul(m, tm), mask, dst);
  }
  case FT_COLR_PAINTFORMAT_TRANSLATE: {
    Mat tm = { 1, 0, 0, 1, FX(p.u.translate.dx), FX(p.u.translate.dy) };
    return paint_child(c, p.u.translate.paint, mat_mul(m, tm), mask, dst);
  }
  case FT_COLR_PAINTFORMAT_SCALE: {
    const FT_PaintScale *s = &p.u.scale;
    Mat tm = about((Mat){ FX(s->scale_x), 0, 0, FX(s->scale_y), 0, 0 }, FX(s->center_x), FX(s->center_y));
    return paint_child(c, s->paint, mat_mul(m, tm), mask, dst);
  }
  case FT_COLR_PAINTFORMAT_ROTATE: {
    const FT_PaintRotate *r = &p.u.rotate;
    double a = FX(r->angle) * M_PI, co = cos(a), si = sin(a);
    Mat tm = about((Mat){ co, si, -si, co, 0, 0 }, FX(r->center_x), FX(r->center_y));
    return paint_child(c, r->paint, mat_mul(m, tm), mask, dst);
  }
  case FT_COLR_PAINTFORMAT_SKEW: {
    /* Positive angles are counter-clockwise: an x skew leans verticals to
     * the left, a y skew lifts horizontals on the right. */
    const FT_PaintSkew *s = &p.u.skew;
    double kx = tan(FX(s->x_skew_angle) * M_PI), ky = tan(FX(s->y_skew_angle) * M_PI);
    Mat tm = about((Mat){ 1, ky, -kx, 1, 0, 0 }, FX(s->center_x), FX(s->center_y));
    return paint_child(c, s->paint, mat_mul(m, tm), mask, dst);
  }
  case FT_COLR_PAINTFORMAT_COMPOSITE: {
    const FT_PaintComposite *pc = &p.u.composite;
    if (c->measuring) {
      if (paint_child(c, pc->backdrop_paint, m, NULL, NULL) < 0) { return -1; }
      return paint_child(c, pc->source_paint, m, NULL, NULL) < 0 ? -1 : 0;
    }
    size_t n = (size_t) c->w * c->h * 4;
    float *back = calloc(n, sizeof *back), *src = back ? calloc(n, sizeof *src) : NULL;
    if (!src) { free(back); return -1; }
    int r = paint_child(c, pc->backdrop_paint, m, mask, back);
    if (r >= 0) { r = paint_child(c, pc->source_paint, m, mask, src); }
    if (r >= 0) {
      for (size_t i = 0; i < n; i += 4) {
        composite(pc->composite_mode, src + i, back + i);
        over(dst + i, (Rgba){ back[i], back[i + 1], back[i + 2], back[i + 3] }, 1.0f);
      }
    }
    free(back);
    free(src);
    return r < 0 ? -1 : 0;
  }
  default:
    return 0;
  }
}

/* ---- entry ----------------------------------------------------------------------- */

int fontcolr_render(FT_Face face, FT_UInt gid, double x_shift, FontColrBitmap *out) {
  memset(out, 0, sizeof *out);
  if (!face || !face->size || !FT_HAS_COLOR(face)) { return 0; }
  FT_OpaquePaint root = { NULL, 0 };
  if (!FT_Get_Color_Glyph_Paint(face, gid, FT_COLOR_NO_ROOT_TRANSFORM, &root)) { return 0; }

  Ctx c;
  memset(&c, 0, sizeof c);
  c.face = face;
  FT_Palette_Data pd;
  FT_Color *pal = NULL;
  if (FT_Palette_Data_Get(face, &pd) == 0 && pd.num_palettes > 0
      && FT_Palette_Select(face, 0, &pal) == 0) {
    c.palette = pal;
    c.npalette = pd.num_palette_entries;
  }
  /* Font units to pixels: x_scale is 16.16 from units to 26.6. */
  Mat base = { face->size->metrics.x_scale / 65536.0 / 64.0, 0, 0,
               face->size->metrics.y_scale / 65536.0 / 64.0, x_shift, 0 };

  /* Bounds: the font's ClipBox when it has one (FreeType returns it scaled,
   * 26.6), else everything the outlines cover, else the em box. */
  FT_ClipBox cb;
  if (FT_Get_Color_Glyph_ClipBox(face, gid, &cb)) {
    FT_Vector v[4] = { cb.bottom_left, cb.top_left, cb.top_right, cb.bottom_right };
    for (int i = 0; i < 4; i++) {
      double x = v[i].x / 64.0 + x_shift, y = v[i].y / 64.0;
      if (!c.have_box) { c.bx0 = c.bx1 = x; c.by0 = c.by1 = y; c.have_box = 1; }
      c.bx0 = fmin(c.bx0, x); c.bx1 = fmax(c.bx1, x);
      c.by0 = fmin(c.by0, y); c.by1 = fmax(c.by1, y);
    }
  } else {
    c.measuring = 1;
    if (paint(&c, root, base, NULL, NULL) < 0) { return -1; }
    c.measuring = 0;
    if (!c.have_box && c.unbounded) {
      c.bx0 = x_shift;
      c.bx1 = x_shift + face->size->metrics.max_advance / 64.0;
      c.by0 = face->size->metrics.descender / 64.0;
      c.by1 = face->size->metrics.ascender / 64.0;
      c.have_box = 1;
    }
  }
  if (!c.have_box) { return 0; }
  /* x_scale is rounded, so an edge on a pixel boundary in font units can
   * land a hair either side of it; a 64th of a pixel is below anything the
   * rasteriser resolves. */
  const double eps = 1.0 / 64.0;
  int x0 = (int) floor(c.bx0 + eps), x1 = (int) ceil(c.bx1 - eps);
  int y0 = (int) floor(c.by0 + eps), y1 = (int) ceil(c.by1 - eps);
  if (x1 <= x0 || y1 <= y0) { return 0; }
  if (x1 - x0 > 4096 || y1 - y0 > 4096) { return -2; }
  c.w = x1 - x0;
  c.h = y1 - y0;
  c.left = x0;
  c.top = y1;

  size_t n = (size_t) c.w * c.h;
  float *layer = calloc(n * 4, sizeof *layer);
  if (!layer) { return -1; }
  if (paint(&c, root, base, NULL, layer) < 0) { free(layer); return -1; }
  unsigned char *bgra = malloc(n * 4);
  if (!bgra) { free(layer); return -1; }
  int ink = 0;
  for (size_t i = 0; i < n; i++) {
    const float *px = layer + i * 4;
    float a = fminf(1, fmaxf(0, px[3]));
    /* Premultiplied: no channel may exceed alpha. */
    float r = fminf(a, fmaxf(0, px[0])), g = fminf(a, fmaxf(0, px[1])), b = fminf(a, fmaxf(0, px[2]));
    bgra[i * 4 + 0] = (unsigned char) lroundf(b * 255);
    bgra[i * 4 + 1] = (unsigned char) lroundf(g * 255);
    bgra[i * 4 + 2] = (unsigned char) lroundf(r * 255);
    bgra[i * 4 + 3] = (unsigned char) lroundf(a * 255);
    ink |= bgra[i * 4 + 3];
  }
  free(layer);
  if (!ink) { free(bgra); return 0; }
  out->bgra = bgra;
  out->w = c.w;
  out->h = c.h;
  out->left = x0;
  out->top = y1;
  return 1;
}
