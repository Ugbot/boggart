#include "boxdraw.h"
#include "utf8width.h"
#include <math.h>

/* Arms of U+2500..U+257F, two bits each: up<<6 | right<<4 | down<<2 | left.
 * 0 none, 1 light, 2 heavy, 3 double. Generated from the Unicode character
 * names ("DOWN LIGHT AND RIGHT HEAVY" and so on); zero marks the dashes, arcs
 * and diagonals, which are not arms and are drawn separately. */
static const uint8_t ARMS[128] = {
  0x11,0x22,0x44,0x88,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x14,0x24,0x18,0x28,
  0x05,0x06,0x09,0x0a,0x50,0x60,0x90,0xa0,0x41,0x42,0x81,0x82,0x54,0x64,0x94,0x58,
  0x98,0xa4,0x68,0xa8,0x45,0x46,0x85,0x49,0x89,0x86,0x4a,0x8a,0x15,0x16,0x25,0x26,
  0x19,0x1a,0x29,0x2a,0x51,0x52,0x61,0x62,0x91,0x92,0xa1,0xa2,0x55,0x56,0x65,0x66,
  0x95,0x59,0x99,0x96,0xa5,0x5a,0x69,0xa6,0x6a,0x9a,0xa9,0xaa,0x00,0x00,0x00,0x00,
  0x33,0xcc,0x34,0x1c,0x3c,0x07,0x0d,0x0f,0x70,0xd0,0xf0,0x43,0xc1,0xc3,0x74,0xdc,
  0xfc,0x47,0xcd,0xcf,0x37,0x1d,0x3f,0x73,0xd1,0xf3,0x77,0xdd,0xff,0x00,0x00,0x00,
  0x00,0x00,0x00,0x00,0x01,0x40,0x10,0x04,0x02,0x80,0x20,0x08,0x21,0x48,0x12,0x84,
};
enum { UP, RIGHT, DOWN, LEFT };

bool boxdraw_handles(uint32_t cp) {
  return (cp >= 0x2500 && cp <= 0x259F) || (cp >= 0xE0B0 && cp <= 0xE0B3);
}

static void fill(int x, int y, int w, int h, RenColor c) {
  if (w > 0 && h > 0) { ren_draw_rect((RenRect){x, y, w, h}, c); }
}

static int stroke(int weight, int light) {
  return weight == 1 ? light : weight == 2 ? 2 * light : weight == 3 ? 3 * light : 0;
}

/* Every arm is a band from its cell edge to the centre, thick as its weight.
 * Where a perpendicular stroke crosses the centre the band runs on to that
 * stroke's far side, so corners and tees are filled rather than notched.
 *
 * A double arm is a band three light strokes wide with its middle stroke
 * carved back out. The carve stops one light stroke short of the far side of
 * the perpendicular band, which is the whole trick: it leaves the outer line
 * of a corner continuous and opens the inner one, and it is the same rule for
 * a corner, a tee, a cross and a straight line. The gap is subtracted from
 * the band's rectangles before anything is drawn rather than erased after,
 * because erasing means painting a colour, and a cell's background may be
 * transparent. */
typedef struct { int x0, y0, x1, y1; } Box;

static void fill_minus(Box b, const Box *holes, int nholes, RenColor c) {
  if (nholes > 8) { nholes = 8; }
  /* Split along y at every hole edge, then emit the uncovered x runs of each
   * horizontal slab. At most four holes, so this is a handful of rectangles. */
  int ys[2 + 2 * 8], ny = 0;
  ys[ny++] = b.y0; ys[ny++] = b.y1;
  for (int i = 0; i < nholes; i++) {
    if (holes[i].y0 > b.y0 && holes[i].y0 < b.y1) { ys[ny++] = holes[i].y0; }
    if (holes[i].y1 > b.y0 && holes[i].y1 < b.y1) { ys[ny++] = holes[i].y1; }
  }
  for (int i = 1; i < ny; i++) {
    for (int j = i; j > 0 && ys[j - 1] > ys[j]; j--) { int t = ys[j]; ys[j] = ys[j - 1]; ys[j - 1] = t; }
  }
  for (int s = 0; s + 1 < ny; s++) {
    int top = ys[s], bottom = ys[s + 1];
    if (bottom <= top) { continue; }
    int x = b.x0;
    while (x < b.x1) {
      int next = b.x1;
      bool covered = false;
      for (int i = 0; i < nholes; i++) {
        const Box *hb = &holes[i];
        if (hb->y0 > top || hb->y1 < bottom || hb->x1 <= x || hb->x0 >= b.x1) { continue; }
        if (hb->x0 <= x) { covered = true; if (hb->x1 > x) { x = hb->x1; } break; }
        if (hb->x0 < next) { next = hb->x0; }
      }
      if (covered) { continue; }
      fill(x, top, next - x, bottom - top, c);
      x = next;
    }
  }
}

static void draw_arms(uint8_t arms, int x, int y, int w, int h, int light, RenColor c) {
  int a[4] = {(arms >> 6) & 3, (arms >> 4) & 3, (arms >> 2) & 3, arms & 3};
  int vw = stroke(a[UP], light), hw = stroke(a[LEFT], light);
  if (stroke(a[DOWN], light) > vw) { vw = stroke(a[DOWN], light); }
  if (stroke(a[RIGHT], light) > hw) { hw = stroke(a[RIGHT], light); }
  int vx = x + (w - vw) / 2, hy = y + (h - hw) / 2;
  Box bands[4], holes[4];
  int nb = 0, nh = 0;
  for (int arm = 0; arm < 4; arm++) {
    int t = stroke(a[arm], light);
    if (!t) { continue; }
    Box b, gap = {0};
    if (arm == LEFT || arm == RIGHT) {
      int by = y + (h - t) / 2;
      int start = vw ? vx : x + (w - t) / 2, end = vw ? vx + vw : x + (w - t) / 2 + t;
      b = arm == LEFT ? (Box){x, by, end, by + t} : (Box){start, by, x + w, by + t};
      if (a[arm] == 3) {
        gap = arm == LEFT ? (Box){x, by + light, vw ? vx + vw - light : end, by + 2 * light}
                          : (Box){vw ? vx + light : start, by + light, x + w, by + 2 * light};
      }
    } else {
      int bx = x + (w - t) / 2;
      int start = hw ? hy : y + (h - t) / 2, end = hw ? hy + hw : y + (h - t) / 2 + t;
      b = arm == UP ? (Box){bx, y, bx + t, end} : (Box){bx, start, bx + t, y + h};
      if (a[arm] == 3) {
        gap = arm == UP ? (Box){bx + light, y, bx + 2 * light, hw ? hy + hw - light : end}
                        : (Box){bx + light, hw ? hy + light : start, bx + 2 * light, y + h};
      }
    }
    bands[nb++] = b;
    if (a[arm] == 3) { holes[nh++] = gap; }
  }
  /* Bands overlap at the centre; drawing each with every hole removed paints
   * the overlap more than once, which is harmless for an opaque colour and
   * would darken a translucent one, so a translucent colour clips each band
   * against the ones already drawn. */
  for (int i = 0; i < nb; i++) {
    Box cut[8];
    int n = 0;
    for (int k = 0; k < nh; k++) { cut[n++] = holes[k]; }
    if (c.a != 255) { for (int k = 0; k < i; k++) { cut[n++] = bands[k]; } }
    fill_minus(bands[i], cut, n, c);
  }
}

static void dashes(uint32_t cp, int x, int y, int w, int h, int light, RenColor c) {
  /* 2504..250B: triple then quadruple, each as light/heavy horizontal/vertical;
   * 254C..254F: double. */
  int n = cp >= 0x254C ? 2 : cp >= 0x2508 ? 4 : 3;
  int k = (int)(cp >= 0x254C ? cp - 0x254C : (cp - 0x2504) % 4);
  int t = k & 1 ? 2 * light : light;
  bool vertical = k >= 2;
  int len = vertical ? h : w;
  for (int i = 0; i < n; i++) {
    int s = len * i / n, e = len * (i + 1) / n;
    int gap = (e - s) / 3 > 0 ? (e - s) / 3 : 1;
    s += gap / 2; e -= gap - gap / 2;
    if (vertical) { fill(x + (w - t) / 2, y + s, t, e - s, c); }
    else { fill(x + s, y + (h - t) / 2, e - s, t, c); }
  }
}

static void arc(uint32_t cp, int x, int y, int w, int h, int light, RenColor c) {
  /* The rounded corners meet the straight lines on the same centre column and
   * row, so a rounded box joins its ─ and │ neighbours seamlessly. The curve
   * is a quarter circle of half the cell's smaller side, short straight runs
   * filling whatever is left to the cell edges. */
  float cx = (float)x + (float)((w - light) / 2) + (float)light / 2;
  float cy = (float)y + (float)((h - light) / 2) + (float)light / 2;
  float r = (float)(w < h ? w : h) / 2;
  bool right = cp == 0x256D || cp == 0x2570, down = cp == 0x256D || cp == 0x256E;
  float sx = right ? 1.0f : -1.0f, sy = down ? 1.0f : -1.0f;
  /* Arc centre sits r into the quadrant the two arms open toward. */
  float ox = cx + sx * r, oy = cy + sy * r;
  float px = cx, py = oy;
  for (int i = 1; i <= 12; i++) {
    float t = (float)i / 12.0f * 1.5707964f;
    float nx = ox - sx * r * cosf(t), ny = oy - sy * r * sinf(t);
    ren_draw_line(px, py, nx, ny, (float)light, c);
    px = nx; py = ny;
  }
  int vx = x + (w - light) / 2, hy = y + (h - light) / 2;
  if (down) { fill(vx, (int)oy, light, y + h - (int)oy, c); }
  else { fill(vx, y, light, (int)oy - y, c); }
  if (right) { fill((int)ox, hy, x + w - (int)ox, light, c); }
  else { fill(x, hy, (int)ox - x, light, c); }
}

static void blocks(uint32_t cp, int x, int y, int w, int h, RenColor c) {
  if (cp == 0x2580) { fill(x, y, w, h / 2, c); return; }
  if (cp >= 0x2581 && cp <= 0x2588) {
    int part = (int)lroundf((float)h * (float)(cp - 0x2580) / 8.0f);
    fill(x, y + h - part, w, part, c); return;
  }
  if (cp >= 0x2589 && cp <= 0x258F) {
    fill(x, y, (int)lroundf((float)w * (float)(0x2590 - cp) / 8.0f), h, c); return;
  }
  if (cp == 0x2590) { fill(x + w / 2, y, w - w / 2, h, c); return; }
  if (cp >= 0x2591 && cp <= 0x2593) {
    /* Shades as a quarter, half and three quarters of the ink. A stipple would
     * be more literal and moires against the pixel grid at small sizes. */
    c.a = (uint8_t)((c.a * (cp - 0x2590)) / 4);
    fill(x, y, w, h, c); return;
  }
  if (cp == 0x2594) { fill(x, y, w, (int)lroundf((float)h / 8.0f), c); return; }
  if (cp == 0x2595) { int e = (int)lroundf((float)w / 8.0f); fill(x + w - e, y, e, h, c); return; }
  /* Quadrants, upper-left 1, upper-right 2, lower-left 4, lower-right 8. */
  static const uint8_t QUAD[10] = {4, 8, 1, 13, 9, 7, 11, 2, 6, 14};
  unsigned q = QUAD[cp - 0x2596];
  int hw = w / 2, hh = h / 2;
  if (q & 1) { fill(x, y, hw, hh, c); }
  if (q & 2) { fill(x + hw, y, w - hw, hh, c); }
  if (q & 4) { fill(x, y + hh, hw, h - hh, c); }
  if (q & 8) { fill(x + hw, y + hh, w - hw, h - hh, c); }
}

static void powerline(uint32_t cp, int x, int y, int w, int h, int light, RenColor c) {
  bool left = cp == 0xE0B2 || cp == 0xE0B3;
  if (cp == 0xE0B1 || cp == 0xE0B3) {
    float x0 = left ? (float)(x + w) : (float)x, x1 = left ? (float)x : (float)(x + w);
    float mid = (float)y + (float)h / 2;
    ren_draw_line(x0, (float)y, x1, mid, (float)light, c);
    ren_draw_line(x1, mid, x0, (float)(y + h), (float)light, c);
    return;
  }
  /* The solid arrow, one row at a time: whole pixels as one rectangle and the
   * pixel the edge passes through at its coverage, so the flat side is flush
   * with the cell edge -- that is where it meets the segment it ends -- and
   * the slanted side is antialiased without leaving the grid. */
  float half = (float)h / 2;
  for (int row = 0; row < h; row++) {
    float d = fabsf(((float)row + 0.5f) - half) / half;
    float span = (float)w * (1.0f - d);
    if (span <= 0) { continue; }
    int whole = (int)span;
    float frac = span - (float)whole;
    if (left) { fill(x + w - whole, y + row, whole, 1, c); }
    else { fill(x, y + row, whole, 1, c); }
    if (frac > 0.0f && whole < w) {
      RenColor edge = c;
      edge.a = (uint8_t)lroundf((float)c.a * frac);
      fill(left ? x + w - whole - 1 : x + whole, y + row, 1, 1, edge);
    }
  }
}

bool boxdraw_cluster(const char *text, size_t length, int x, int y, int w, int h,
                     int light, RenColor color) {
  if (!text || !length || w <= 0 || h <= 0) { return false; }
  uint32_t cp;
  const char *next = bog_utf8_next(text, text + length, &cp);
  if (next != text + length || !boxdraw_handles(cp)) { return false; }
  if (light < 1) { light = 1; }
  /* A light stroke is never more than a third of the cell's narrow side, or a
   * double line would have no gap left in it. */
  int narrow = w < h ? w : h;
  if (3 * light > narrow) { light = narrow / 3 > 0 ? narrow / 3 : 1; }
  if (cp >= 0xE0B0) { powerline(cp, x, y, w, h, light, color); return true; }
  if (cp >= 0x2580) { blocks(cp, x, y, w, h, color); return true; }
  if ((cp >= 0x2504 && cp <= 0x250B) || (cp >= 0x254C && cp <= 0x254F)) {
    dashes(cp, x, y, w, h, light, color); return true;
  }
  if (cp >= 0x256D && cp <= 0x2570) { arc(cp, x, y, w, h, light, color); return true; }
  if (cp >= 0x2571 && cp <= 0x2573) {
    if (cp != 0x2572) { ren_draw_line((float)(x + w), (float)y, (float)x, (float)(y + h), (float)light, color); }
    if (cp != 0x2571) { ren_draw_line((float)x, (float)y, (float)(x + w), (float)(y + h), (float)light, color); }
    return true;
  }
  draw_arms(ARMS[cp - 0x2500], x, y, w, h, light, color);
  return true;
}
