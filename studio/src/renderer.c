#include <stdio.h>
#include <stdbool.h>
#include <stdlib.h>
#include <assert.h>
#include <math.h>
#include <string.h>
#include <uv.h>
#include "renderer.h"
#include "fontglyph.h"
#include "utf8width.h"

typedef struct { int left, top, right, bottom; } RenClip;

static SDL_Window *window;
static SDL_Renderer *renderer;
static SDL_Texture *target;
static int target_w, target_h;
static RenClip clip;
/* An EMPTY clip means "draw nothing", and must never be confused with "no clip".
 * rencache replays the whole command list once per dirty rect, intersecting each
 * SET_CLIP with that rect, so a view whose clip does not touch the rect legally
 * yields a zero-sized clip. Passing NULL to SDL for that case disables clipping
 * instead of suppressing the draw, and the view then paints over the entire
 * target -- including over overlays drawn later in the frame, whose own cells
 * are not dirty and so are never repaired. That was the menu-dropdown flicker. */
static bool clip_empty;

#define GLYPH_BATCH_MAX 256
static SDL_Vertex glyph_batch[GLYPH_BATCH_MAX * 4];
static SDL_Texture *glyph_batch_tex;
static int glyph_batch_n;
static RenGlyphStats glyph_stats;

static void glyph_batch_flush(void);

static bool target_undrawn;
static bool window_shown;
static unsigned target_generation;
static RenPresentProbe present_probe;

/* The statics above describe the CURRENT window. The others wait here and are
 * swapped in by ren_window_select, which keeps every drawing path below exactly
 * as it was for the single window. Slot 0 is the main window; its saved copy is
 * stale while it is current. */
typedef struct {
  SDL_Window *window;
  SDL_Texture *target;
  int target_w, target_h;
  RenClip clip;
  bool clip_empty, target_undrawn, window_shown;
  unsigned generation;
} RenSurface;
static RenSurface surfaces[REN_MAX_WINDOWS];
static int current_slot;
static unsigned generation_counter;

bool ren_test_present_probe(bool enabled, int x, int y) {
  if (enabled && (x < 0 || y < 0 || x >= target_w || y >= target_h)) {
    return SDL_SetError("presentation probe outside retained target");
  }
  present_probe = (RenPresentProbe){.enabled=enabled, .x=x, .y=y};
  return true;
}

RenPresentProbe ren_test_present_sample(void) { return present_probe; }

void ren_test_note_replay_start(void) {
  if (present_probe.enabled) { present_probe.replay_start_ns = uv_hrtime(); }
}

static void sample_presented_pixel(void) {
  present_probe.ns = uv_hrtime();
  present_probe.render_ns = present_probe.replay_start_ns
    && present_probe.ns >= present_probe.replay_start_ns
    ? present_probe.ns - present_probe.replay_start_ns : 0;
  present_probe.serial++;
  present_probe.valid = false;
  SDL_Rect rect = {present_probe.x, present_probe.y, 1, 1};
  if (rect.x < target_w && rect.y < target_h &&
      SDL_SetRenderTarget(renderer, target)) {
    SDL_Surface *surface = SDL_RenderReadPixels(renderer, &rect);
    if (surface) {
      RenColor *c = &present_probe.color;
      present_probe.valid = surface->w == 1 && surface->h == 1 &&
        SDL_ReadSurfacePixel(surface, 0, 0, &c->r, &c->g, &c->b, &c->a);
      SDL_DestroySurface(surface);
    }
    SDL_SetRenderTarget(renderer, NULL);
  }
  present_probe.readback_ns = uv_hrtime() - present_probe.ns;
}

static void ensure_target(void) {
  int pw = 0, ph = 0;
  if (!window || !renderer) { return; }
  SDL_GetWindowSizeInPixels(window, &pw, &ph);
  if (pw < 1) { pw = 1; }
  if (ph < 1) { ph = 1; }
  if (target && target_w == pw && target_h == ph) { return; }
  if (target) { SDL_DestroyTexture(target); target = NULL; }
  target = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_ARGB8888,
                             SDL_TEXTUREACCESS_TARGET, pw, ph);
  target_w = pw;
  target_h = ph;
  target_generation = ++generation_counter;
  if (target) {
    SDL_SetTextureScaleMode(target, SDL_SCALEMODE_NEAREST);
    SDL_SetRenderTarget(renderer, target);
    /* Match the studio chrome, not black: a resize that presents before the
       next Lua frame would otherwise flash the swapchain black. The undrawn
       flag still skips that present entirely (see ren_update_rects). */
    SDL_SetRenderDrawColor(renderer, 46, 46, 50, 255);
    SDL_SetRenderDrawBlendMode(renderer, SDL_BLENDMODE_NONE);
    SDL_RenderClear(renderer);
    target_undrawn = true;
  }
}

static void bind_target(void) {
  ensure_target();
  if (!renderer || !target) { return; }
  target_undrawn = false;
  if (SDL_GetRenderTarget(renderer) != target) {
    SDL_SetRenderTarget(renderer, target);
  }
  SDL_Rect r = {
    clip.left, clip.top,
    clip.right - clip.left, clip.bottom - clip.top
  };
  if (r.w < 0) { r.w = 0; }
  if (r.h < 0) { r.h = 0; }
  SDL_SetRenderClipRect(renderer, &r);
}


static void glyph_batch_flush(void) {
  if (glyph_batch_n <= 0 || !renderer || clip_empty) {
    glyph_batch_n = 0;
    glyph_batch_tex = NULL;
    return;
  }
  int indices[GLYPH_BATCH_MAX * 6];
  for (int i = 0; i < glyph_batch_n; i++) {
    int v = i * 4;
    int b = i * 6;
    indices[b + 0] = v + 0;
    indices[b + 1] = v + 1;
    indices[b + 2] = v + 2;
    indices[b + 3] = v + 0;
    indices[b + 4] = v + 2;
    indices[b + 5] = v + 3;
  }
  SDL_SetRenderTarget(renderer, target);
  SDL_Rect r = {
    clip.left, clip.top,
    clip.right - clip.left, clip.bottom - clip.top
  };
  if (r.w < 0) { r.w = 0; }
  if (r.h < 0) { r.h = 0; }
  SDL_SetRenderClipRect(renderer, &r);
  SDL_SetRenderDrawBlendMode(renderer, SDL_BLENDMODE_BLEND);
  SDL_RenderGeometry(renderer, glyph_batch_tex, glyph_batch, glyph_batch_n * 4,
                     indices, glyph_batch_n * 6);
  glyph_stats.batches++;
  glyph_batch_n = 0;
  glyph_batch_tex = NULL;
}

void ren_reset_glyph_stats(void){glyph_stats=(RenGlyphStats){.shared_style_atlases=ren_font_atlas_stats().shared_style_atlases};}
RenGlyphStats ren_glyph_stats(void){
  RenGlyphStats stats=glyph_stats;
  RenFontAtlasStats atlases=ren_font_atlas_stats();
  stats.shared_atlas_bytes=atlases.shared_bytes;
  stats.standalone_atlas_bytes=atlases.standalone_bytes;
  stats.backend=renderer ? SDL_GetRendererName(renderer) : NULL;
  return stats;
}
bool ren_test_style_atlas_sharing(bool enabled){return ren_font_style_atlas_sharing(enabled);}


static void* check_alloc(void *ptr) {
  if (!ptr) {
    fprintf(stderr, "Fatal error: memory allocation failed\n");
    exit(EXIT_FAILURE);
  }
  return ptr;
}


/* The compatibility header delegates to the shared strict Unicode decoder.
 * Studio and terminal layout agree on scalar boundaries and invalid input. */
static const char* utf8_to_codepoint(const char *p, unsigned *dst) {
  uint32_t cp;
  const char *next = bog_utf8_next(p, NULL, &cp);
  *dst = cp;
  return next;
}


void ren_init(SDL_Window *win) {
  assert(win);
  window = win;
  renderer = SDL_CreateRenderer(window, NULL);
  if (!renderer) {
    fprintf(stderr, "Fatal error: SDL_CreateRenderer failed: %s\n", SDL_GetError());
    exit(EXIT_FAILURE);
  }
  SDL_SetRenderVSync(renderer, 0);
  /* Software geometry emulates per-vertex tint with texture color modulation.
   * Sharing styles makes alternating tints repeatedly invalidate its blit map. */
  const char *backend=SDL_GetRendererName(renderer);
  ren_font_set_device(renderer,backend && strcmp(backend,"software")!=0,glyph_batch_flush);
  ensure_target();
  ren_set_clip_rect( (RenRect) { 0, 0, target_w, target_h } );
}


/* A window other than the main one has no renderer of its own (see
 * renderer.h): its pixels go from its target to its window surface by way of
 * the CPU. Copied, not blended: the target is the whole opaque scene. */
static bool present_to_window_surface(void) {
  if (!SDL_SetRenderTarget(renderer, target)) { return false; }
  SDL_SetRenderClipRect(renderer, NULL);
  SDL_Surface *pixels = SDL_RenderReadPixels(renderer, NULL);
  if (!pixels) { return false; }
  SDL_Surface *dst = SDL_GetWindowSurface(window);
  bool ok = dst != NULL;
  if (ok) {
    SDL_SetSurfaceBlendMode(pixels, SDL_BLENDMODE_NONE);
    /* Equal unless the window was resized after this frame measured it; the
       next frame redraws at the new size, so a stretched frame is the stopgap. */
    ok = (pixels->w == dst->w && pixels->h == dst->h)
      ? SDL_BlitSurface(pixels, NULL, dst, NULL)
      : SDL_BlitSurfaceScaled(pixels, NULL, dst, NULL, SDL_SCALEMODE_NEAREST);
    ok = ok && SDL_UpdateWindowSurface(window);
  }
  SDL_DestroySurface(pixels);
  return ok;
}


void ren_update_rects(RenRect *rects, int count) {
  (void)rects;
  glyph_batch_flush();
  if (current_slot != 0) {
    if (count > 0 && renderer && target && !target_undrawn) { present_to_window_surface(); }
    if (!window_shown) { SDL_ShowWindow(window); window_shown = true; }
    return;
  }
  /* A just-resized target is filled with chrome grey and has no scene yet.
     Presenting it is the black/smear flash on the first event after a drag. */
  if (count > 0 && renderer && target && !target_undrawn) {
    bool composed = SDL_SetRenderTarget(renderer, NULL);
    composed = SDL_SetRenderClipRect(renderer, NULL) && composed;
    composed = SDL_RenderTexture(renderer, target, NULL, NULL) && composed;
    bool presented = SDL_RenderPresent(renderer);
    if (present_probe.enabled) {
      present_probe.valid = false;
      if (composed && presented) { sample_presented_pixel(); }
    }
  }
  if (!window_shown) {
    SDL_ShowWindow(window);
    window_shown = true;
  }
}


static void save_current(void) {
  surfaces[current_slot] = (RenSurface){
    .window = window, .target = target, .target_w = target_w, .target_h = target_h,
    .clip = clip, .clip_empty = clip_empty, .target_undrawn = target_undrawn,
    .window_shown = window_shown, .generation = target_generation };
}


static void load_slot(int slot) {
  const RenSurface *s = &surfaces[slot];
  window = s->window; target = s->target;
  target_w = s->target_w; target_h = s->target_h;
  clip = s->clip; clip_empty = s->clip_empty;
  target_undrawn = s->target_undrawn; window_shown = s->window_shown;
  target_generation = s->generation;
  current_slot = slot;
}


static int slot_of(SDL_WindowID id) {
  if (id == 0) { return 0; }
  for (int i = 0; i < REN_MAX_WINDOWS; i++) {
    SDL_Window *w = i == current_slot ? window : surfaces[i].window;
    if (w && SDL_GetWindowID(w) == id) { return i; }
  }
  return -1;
}


bool ren_window_select(SDL_WindowID id) {
  int slot = slot_of(id);
  if (slot < 0) { return SDL_SetError("no such studio window"); }
  if (slot == current_slot) { return true; }
  /* Glyphs queued so far belong to the window being left. */
  glyph_batch_flush();
  save_current();
  load_slot(slot);
  return true;
}


static bool point_on_a_display(int x, int y) {
  int n = 0;
  SDL_DisplayID *ids = SDL_GetDisplays(&n);
  bool on = false;
  for (int i = 0; ids && i < n && !on; i++) {
    SDL_Rect r;
    if (SDL_GetDisplayBounds(ids[i], &r)) {
      on = x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h;
    }
  }
  SDL_free(ids);
  return on;
}


SDL_WindowID ren_window_open(const char *title, bool has_pos, int x, int y, int w, int h) {
  if (!renderer) { SDL_SetError("renderer not initialised"); return 0; }
  int slot = 0;
  for (int i = 1; i < REN_MAX_WINDOWS && !slot; i++) {
    if (i != current_slot && !surfaces[i].window) { slot = i; }
  }
  if (!slot) { SDL_SetError("too many studio windows"); return 0; }
  if (w <= 0 || h <= 0) {
    SDL_Window *main_window = current_slot == 0 ? window : surfaces[0].window;
    int mw = 800, mh = 600;
    if (main_window) { SDL_GetWindowSize(main_window, &mw, &mh); }
    w = mw * 6 / 10; h = mh * 6 / 10;
    if (w < 320) { w = 320; }
    if (h < 240) { h = 240; }
  }
  SDL_Window *win = SDL_CreateWindow(title ? title : "", w, h,
    SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY | SDL_WINDOW_HIDDEN);
  if (!win) { return 0; }
  /* The title bar is what must be reachable: a window whose top-left corner
   * is on a display can always be dragged back. */
  if (has_pos && point_on_a_display(x + 16, y + 16)) { SDL_SetWindowPosition(win, x, y); }
  /* As for the main window (main.c): no text input events without this. */
  SDL_StartTextInput(win);
  surfaces[slot] = (RenSurface){ .window = win };
  return SDL_GetWindowID(win);
}


bool ren_window_close(SDL_WindowID id) {
  int slot = slot_of(id);
  if (slot <= 0) { return SDL_SetError("not a studio pop-out window"); }
  if (slot == current_slot) { ren_window_select(0); }
  RenSurface *s = &surfaces[slot];
  if (s->target) { SDL_DestroyTexture(s->target); }
  SDL_StopTextInput(s->window);
  SDL_DestroyWindow(s->window);
  *s = (RenSurface){0};
  return true;
}


SDL_WindowID ren_window_current(void) { return window ? SDL_GetWindowID(window) : 0; }
bool ren_window_owns(SDL_WindowID id) { return slot_of(id) > 0; }
int ren_window_slot(void) { return current_slot; }
unsigned ren_target_generation(void) { return target_generation; }

int ren_window_count(void) {
  int n = 0;
  for (int i = 1; i < REN_MAX_WINDOWS; i++) {
    if (i == current_slot ? window != NULL : surfaces[i].window != NULL) { n++; }
  }
  return n;
}

SDL_Window *ren_window_handle(SDL_WindowID id) {
  int slot = slot_of(id);
  if (slot < 0) { return NULL; }
  return slot == current_slot ? window : surfaces[slot].window;
}


void ren_set_clip_rect(RenRect rect) {
  glyph_batch_flush();   /* flush under the OLD clip, before it changes */
  clip.left   = rect.x;
  clip.top    = rect.y;
  clip.right  = rect.x + rect.width;
  clip.bottom = rect.y + rect.height;
  clip_empty  = (clip.right <= clip.left) || (clip.bottom <= clip.top);
}


void ren_get_size(int *x, int *y) {
  ensure_target();
  *x = target_w;
  *y = target_h;
}


int ren_save_screenshot(const char *path) {
  if (!renderer || !target) { return -1; }
  glyph_batch_flush();
  SDL_SetRenderTarget(renderer, target);
  SDL_Surface *surf = SDL_RenderReadPixels(renderer, NULL);
  if (!surf) { return -1; }
  int ok = SDL_SaveBMP(surf, path) ? 0 : -1;
  SDL_DestroySurface(surf);
  return ok;
}


static RenImage* start_image(RenImage *image, RenColor *pixels, int width, int height) {
  static SDL_AtomicInt serials; /* images are also made on libuv's pool */
  image->pixels = pixels;
  image->free_pixels = NULL;
  image->width = width;
  image->height = height;
  image->serial = (unsigned)SDL_AddAtomicInt(&serials, 1) + 1;
  image->keep = image->opaque = false;
  image->texture = NULL;
  return image;
}


RenImage* ren_new_image(int width, int height) {
  assert(width > 0 && height > 0);
  RenImage *image = malloc(sizeof(RenImage) + (size_t)width * (size_t)height * sizeof(RenColor));
  check_alloc(image);
  return start_image(image, (void*) (image + 1), width, height);
}


RenImage* ren_adopt_image(RenColor *pixels, int width, int height, void (*free_pixels)(void *)) {
  RenImage *image = malloc(sizeof(RenImage));
  check_alloc(image);
  start_image(image, pixels, width, height)->free_pixels = free_pixels;
  return image;
}


void ren_free_image(RenImage *image) {
  if (!image) { return; }
  if (image->texture) { SDL_DestroyTexture(image->texture); }
  if (image->free_pixels) { image->free_pixels(image->pixels); }
  free(image);
}


static SDL_FColor fcolor(RenColor c) {
  return (SDL_FColor) {
    (float) c.r / 255.0f,
    (float) c.g / 255.0f,
    (float) c.b / 255.0f,
    (float) c.a / 255.0f
  };
}


/* Anti-aliased thick line as a GPU quad.
 *
 * The editor core this grew from draws axis-aligned rectangles and glyphs,
 * which is everything a text editor needs and nothing a diagram does. A line at
 * an arbitrary angle is the one primitive that unlocks the rest: the sketch
 * engine -- and any other vector work -- reduces curves, ellipses, arrows and
 * hatch fills to short straight segments, so a line is not one feature among
 * many, it is the whole capability.
 *
 * Core width is `thickness`; a 0.5px fringe with vertex alpha 0 antialiases
 * the edges. Clip is the renderer clip rect. */
void ren_draw_line(float x0, float y0, float x1, float y1, float thickness,
                   RenColor color) {
  if (color.a == 0 || !renderer || clip_empty) { return; }
  glyph_batch_flush();
  bind_target();
  if (thickness < 1.0f) { thickness = 1.0f; }

  float dx = x1 - x0, dy = y1 - y0;
  float len = sqrtf(dx * dx + dy * dy);
  SDL_SetRenderDrawBlendMode(renderer, SDL_BLENDMODE_BLEND);
  if (len < 0.0001f) {
    /* A zero-length line is a dot, which is a legitimate thing for a dotted
     * fill to ask for. */
    SDL_SetRenderDrawColor(renderer, color.r, color.g, color.b, color.a);
    SDL_RenderPoint(renderer, x0, y0);
    return;
  }

  float nx = -dy / len, ny = dx / len;
  float hw = thickness * 0.5f;
  float fr = 0.5f;
  SDL_FColor solid = fcolor(color);
  SDL_FColor fade = solid;
  fade.a = 0.0f;

  SDL_Vertex v[8];
  SDL_Vertex tmpl = { .position = { 0, 0 }, .color = solid, .tex_coord = { 0, 0 } };
  v[0] = tmpl; v[0].position.x = x0 + nx * hw; v[0].position.y = y0 + ny * hw;
  v[1] = tmpl; v[1].position.x = x0 - nx * hw; v[1].position.y = y0 - ny * hw;
  v[2] = tmpl; v[2].position.x = x1 - nx * hw; v[2].position.y = y1 - ny * hw;
  v[3] = tmpl; v[3].position.x = x1 + nx * hw; v[3].position.y = y1 + ny * hw;
  tmpl.color = fade;
  v[4] = tmpl; v[4].position.x = x0 + nx * (hw + fr); v[4].position.y = y0 + ny * (hw + fr);
  v[5] = tmpl; v[5].position.x = x0 - nx * (hw + fr); v[5].position.y = y0 - ny * (hw + fr);
  v[6] = tmpl; v[6].position.x = x1 - nx * (hw + fr); v[6].position.y = y1 - ny * (hw + fr);
  v[7] = tmpl; v[7].position.x = x1 + nx * (hw + fr); v[7].position.y = y1 + ny * (hw + fr);

  static const int idx[] = {
    0, 1, 2,  0, 2, 3,
    0, 3, 7,  0, 7, 4,
    1, 5, 6,  1, 6, 2,
    0, 4, 5,  0, 5, 1,
    3, 2, 6,  3, 6, 7
  };
  SDL_RenderGeometry(renderer, NULL, v, 8, idx, (int) (sizeof idx / sizeof idx[0]));
}


void ren_draw_rect(RenRect rect, RenColor color) {
  if (color.a == 0 || !renderer || clip_empty) { return; }
  glyph_batch_flush();
  bind_target();
  SDL_SetRenderDrawColor(renderer, color.r, color.g, color.b, color.a);
  SDL_SetRenderDrawBlendMode(renderer,
                             color.a == 0xff ? SDL_BLENDMODE_NONE : SDL_BLENDMODE_BLEND);
  SDL_FRect r = {
    (float) rect.x, (float) rect.y,
    (float) rect.width, (float) rect.height
  };
  SDL_RenderFillRect(renderer, &r);
}


/* Blit the sub-rect of an RGBA image, scaled into the destination rect. src and
 * dst are independent so the caller can fit an image to a column width. The
 * texture is created and destroyed per call: images are occasional (Markdown,
 * later PDF pages), so this stays simple rather than caching a texture on the
 * RenImage and having to invalidate it. An image marked keep (a web page, which
 * fills a pane and is drawn again for every blink beside it) has its texture made
 * once; nothing writes to the pixels after that. Linear scaling reads better than
 * nearest for a down-scaled photo/diagram. */
void ren_draw_image(RenImage *image, RenRect *sub, RenRect *dst, RenColor color) {
  if (color.a == 0 || !renderer || !image || !sub || !dst || clip_empty) { return; }
  if (sub->width <= 0 || sub->height <= 0 || dst->width <= 0 || dst->height <= 0) { return; }
  glyph_batch_flush();
  bind_target();
  SDL_Texture *tex = image->texture;
  if (!tex) {
    tex = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_ARGB8888,
                            SDL_TEXTUREACCESS_STATIC,
                            image->width, image->height);
    if (!tex) { return; }
    SDL_SetTextureScaleMode(tex, SDL_SCALEMODE_LINEAR);
    SDL_UpdateTexture(tex, NULL, image->pixels, image->width * (int)sizeof(RenColor));
    if (image->keep) { image->texture = tex; }
  }
  /* Without blending where there is nothing to blend: SDL's software renderer would
   * encode the whole picture anew for every draw. */
  SDL_SetTextureBlendMode(tex, image->opaque && color.a == 255 ? SDL_BLENDMODE_NONE : SDL_BLENDMODE_BLEND);
  SDL_SetTextureColorMod(tex, color.r, color.g, color.b);
  SDL_SetTextureAlphaMod(tex, color.a);
  SDL_FRect src = {
    (float) sub->x, (float) sub->y,
    (float) sub->width, (float) sub->height
  };
  SDL_FRect fdst = {
    (float) dst->x, (float) dst->y,
    (float) dst->width, (float) dst->height
  };
  SDL_RenderTexture(renderer, tex, &src, &fdst);
  if (!image->keep) { SDL_DestroyTexture(tex); }
}


static void glyph_batch_push(SDL_Texture *tex, float x0, float y0, float x1, float y1,
                             float u0, float v0, float u1, float v1, SDL_FColor col) {
  if (!tex) { return; }
  if (glyph_batch_tex != tex || glyph_batch_n >= GLYPH_BATCH_MAX) {
    if(glyph_batch_n && glyph_batch_tex!=tex)glyph_stats.texture_switches++;
    glyph_batch_flush();
    bind_target();
    glyph_batch_tex = tex;
  }
  SDL_Vertex *q = &glyph_batch[glyph_batch_n * 4];
  q[0].position.x = x0; q[0].position.y = y0; q[0].color = col; q[0].tex_coord.x = u0; q[0].tex_coord.y = v0;
  q[1].position.x = x1; q[1].position.y = y0; q[1].color = col; q[1].tex_coord.x = u1; q[1].tex_coord.y = v0;
  q[2].position.x = x1; q[2].position.y = y1; q[2].color = col; q[2].tex_coord.x = u1; q[2].tex_coord.y = v1;
  q[3].position.x = x0; q[3].position.y = y1; q[3].color = col; q[3].tex_coord.x = u0; q[3].tex_coord.y = v1;
  glyph_batch_n++;
  glyph_stats.quads++;
}


int ren_draw_text(RenFont *font, const char *text, int x, int y, RenColor color) {
  /* The pen is a float even though the entry and exit points are integers.
   * That is the whole of subpixel positioning: a proportional advance of 7.4px
   * puts the next glyph at .4 of a pixel, and the phase index picks the
   * pre-rendered bitmap that was shifted by the nearest third. Rounding the
   * pen instead -- which is what this did while it was stb_truetype -- loses
   * that, and the loss compounds across a word. */
  float pen = (float) x;
  const char *p = text;
  unsigned codepoint;
  SDL_FColor col = fcolor(color);

  /* Clipped to nothing: skip the raster/batch entirely, but still answer with
   * the advance the caller would have got, since the return value is the pen. */
  if (clip_empty) { return x + ren_get_font_width(font, text); }

  if (color.a != 0 && renderer) {
    bind_target();
  }

  while (*p) {
    p = utf8_to_codepoint(p, &codepoint);
    int origin = (int) floorf(pen);
    int phase = (int) ((pen - (float) origin) * REN_GLYPH_PHASES);
    if (phase < 0) { phase = 0; }
    if (phase >= REN_GLYPH_PHASES) { phase = REN_GLYPH_PHASES - 1; }

    RenGlyph glyph = ren_font_glyph(font, codepoint, ren_glyph_slot(phase, color));
    const RenGlyph *g = &glyph;
    int gw = g->x1 - g->x0;
    int gh = g->y1 - g->y0;
    if (gw > 0 && gh > 0 && color.a != 0 && g->texture) {
      float tw = (float) g->tw, th = (float) g->th;
      if (tw > 0 && th > 0) {
        float gx = (float) origin + g->xoff;
        float gy = (float) y + g->yoff;
        glyph_batch_push(g->texture, gx, gy, gx + (float) gw, gy + (float) gh,
                         (float) g->x0 / tw, (float) g->y0 / th,
                         (float) g->x1 / tw, (float) g->y1 / th,
                         g->colored ? (SDL_FColor){1,1,1,col.a} : col);
      }
    }
    pen += g->xadvance;
  }

  int end = (int) lroundf(pen);
  RenFontMetrics metrics = ren_font_metrics(font);
  /* Synthesised decorations, drawn once for the whole run rather than per
   * glyph so a dashed-looking underline is impossible. */
  if (metrics.style & REN_STYLE_UNDERLINE) {
    ren_draw_rect((RenRect) { x, y + metrics.height - metrics.underline,
                              end - x, metrics.underline }, color);
  }
  if (metrics.style & REN_STYLE_STRIKETHROUGH) {
    ren_draw_rect((RenRect) { x, y + metrics.baseline - metrics.height / 6,
                              end - x, metrics.underline }, color);
  }
  return end;
}
void ren_draw_glyph_intensity(RenGlyph glyph,float x,float y,float scale,RenColor color,uint8_t intensity) {
  if(clip_empty || !renderer || !color.a || !glyph.texture || !glyph.tw || !glyph.th)return;
  bind_target();
  if(glyph.colored)color.r=color.g=color.b=intensity;
  float x0=x+glyph.xoff*scale,y0=y+glyph.yoff;
  float w=(float)(glyph.x1-glyph.x0)*scale,h=(float)(glyph.y1-glyph.y0);
  if(w>0 && h>0)glyph_batch_push(glyph.texture,x0,y0,x0+w,y0+h,
    (float)glyph.x0/glyph.tw,(float)glyph.y0/glyph.th,(float)glyph.x1/glyph.tw,(float)glyph.y1/glyph.th,fcolor(color));
}
void ren_draw_glyph(RenGlyph glyph,float x,float y,float scale,RenColor color) {
  ren_draw_glyph_intensity(glyph,x,y,scale,color,255);
}
