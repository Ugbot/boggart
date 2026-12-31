#ifndef RENDERER_H
#define RENDERER_H

#include <SDL3/SDL.h>
#include <stdint.h>
#include <stddef.h>

typedef struct RenFont RenFont;

typedef struct { uint8_t b, g, r, a; } RenColor;
typedef struct { int x, y, width, height; } RenRect;

/* An RGBA image (BGRA in memory, matching RenColor). Public so the Lua image
 * binding (src/api/renderer.c) and the glyph atlases can reach width/height/
 * pixels directly. Allocated as one block by ren_new_image, with pixels laid
 * out immediately after the struct. */
typedef struct RenImage {
  RenColor *pixels;      /* after the struct, or a block of its own */
  int width, height;
  unsigned serial;       /* its own: a freed image's address can come back */
  bool keep;             /* drawn again and again: its texture stays */
  bool opaque;           /* no pixel lets anything through (a JPEG) */
  SDL_Texture *texture;
  void (*free_pixels)(void *); /* for a block of its own, else NULL */
} RenImage;

/* How a glyph is rasterised, and how hard the outline is pulled onto the pixel
 * grid before it is. Both are per font, because the answers differ: the code
 * font wants everything the hinter will give it, and an icon font wants none of
 * it (hinting a pictograph distorts the picture).
 *
 * REN_AA_SUBPIXEL asks FreeType for LCD coverage -- three samples per pixel,
 * one per colour stripe -- which is a real legibility win on a 1x RGB-striped
 * panel and wrong everywhere else: on a rotated or OLED panel the stripe order
 * differs, and on a HiDPI backing store the fringes land between physical
 * subpixels and read as colour noise. It is offered, not defaulted. */
typedef enum {
  REN_AA_NONE,       /* 1-bit, no antialiasing at all */
  REN_AA_GRAYSCALE,  /* 8-bit coverage; the default */
  REN_AA_SUBPIXEL    /* LCD: 8-bit coverage per colour stripe */
} RenAntialias;

typedef enum {
  REN_HINT_NONE,     /* the outline as designed */
  REN_HINT_SLIGHT,   /* vertical-only autohint; the default, see fontglyph.c */
  REN_HINT_FULL      /* the autohinter's full grid fitting */
} RenHinting;

enum {
  REN_STYLE_BOLD          = 1 << 0,
  REN_STYLE_ITALIC        = 1 << 1,
  REN_STYLE_UNDERLINE     = 1 << 2,
  REN_STYLE_STRIKETHROUGH = 1 << 3
};

/* NULL anywhere a `const RenFontOptions*` is taken means "the defaults", which
 * are grayscale antialiasing, slight hinting and no synthesised style. */
typedef struct {
  RenAntialias antialiasing;
  RenHinting hinting;
  unsigned style;
} RenFontOptions;


void ren_init(SDL_Window *win);

/* More than one window (BSTUD-100: a thread popped out into its own window).
 *
 * There is still one SDL_Renderer, the main window's. Glyph atlases and image
 * textures belong to the renderer that made them, so a second renderer would
 * need a second copy of every atlas and a second upload of every glyph. Instead
 * each extra window gets its own retained target texture on the main renderer,
 * and presenting it reads that target back and copies it to the window's
 * surface. The readback costs a GPU sync per presented frame of that window --
 * paid only on frames where the window's content changed -- and buys sharing
 * every font cache with the main window.
 *
 * Slot 0 is always the main window. Drawing goes to the current window; select
 * one before begin_frame and the main window again after end_frame. */
#define REN_MAX_WINDOWS 8
/* 0 when the window cannot be made (no free slot, or SDL refused). Points, as
 * SDL sizes windows; w or h <= 0 means 60% of the main window. has_pos places
 * the window at x,y -- only when that point is on a connected display, so a
 * place remembered from a monitor that is gone falls back to the default. */
SDL_WindowID ren_window_open(const char *title, bool has_pos, int x, int y, int w, int h);
/* Destroys the window and its target; selects the main window if it was the
 * current one. False for the main window or an id that is not ours. */
bool ren_window_close(SDL_WindowID id);
/* 0, or the main window's id, selects the main window. */
bool ren_window_select(SDL_WindowID id);
SDL_WindowID ren_window_current(void);
bool ren_window_owns(SDL_WindowID id);
int ren_window_count(void);   /* extra windows open, the main one not counted */
SDL_Window *ren_window_handle(SDL_WindowID id);
/* For rencache: which damage grid is current, and whether its target has been
 * recreated since that grid last saw it. */
int ren_window_slot(void);
unsigned ren_target_generation(void);
void ren_update_rects(RenRect *rects, int count);
void ren_set_clip_rect(RenRect rect);
void ren_get_size(int *x, int *y);
typedef struct {
  uint64_t quads,batches,texture_switches,shared_atlas_bytes,standalone_atlas_bytes;
  bool shared_style_atlases;const char *backend;
} RenGlyphStats;
void ren_reset_glyph_stats(void);
RenGlyphStats ren_glyph_stats(void);
/* Test-script control affects future atlas loads, not existing pages. */
bool ren_test_style_atlas_sharing(bool enabled);
bool ren_test_cluster_shaping(bool enabled);
/* Writes the retained backbuffer to a BMP. 0 on success; SDL_GetError() on fail. */
int ren_save_screenshot(const char *path);
/* Opt-in script probe: retained scene pixel validated AFTER a successful
 * present. ns precedes the readback; this is not a display scanout clock. */
typedef struct {
  bool enabled, valid;
  int x, y;
  uint64_t serial, ns, readback_ns;
  /* replay_start_ns to ns: command replay, compose and SDL_RenderPresent of
   * the presented frame. That span is all a different GPU backend could
   * shorten; Lua drawing, PTY and pacing happen outside it (BMUX-29). */
  uint64_t replay_start_ns, render_ns;
  RenColor color;
} RenPresentProbe;
bool ren_test_present_probe(bool enabled, int x, int y);
/* Called by rencache at the start of each frame's replay; free unless probing. */
void ren_test_note_replay_start(void);
RenPresentProbe ren_test_present_sample(void);

RenImage* ren_new_image(int width, int height);
RenImage* ren_adopt_image(RenColor *pixels, int width, int height, void (*free_pixels)(void *));
void ren_free_image(RenImage *image);

RenFont* ren_load_font(const char *filename, float size, const RenFontOptions *opt);
/* Same, from bytes already in memory -- a font baked into the binary by
 * tools/bake_assets.cmake. The bytes are copied, so the caller keeps ownership
 * and .rodata is never written to. The copy also has to outlive the FT_Face
 * built on top of it, which is why ren_free_font drops the face first. */
RenFont* ren_load_font_mem(const void *data, size_t len, float size,
                           const RenFontOptions *opt);
void ren_free_font(RenFont *font);
/* Borrowed synthetic variant, owned/freed by the base font. Only BOLD/ITALIC
 * bits are added; caches and file bytes are shared across repeated requests.
 * NULL on allocation/face failure, without changing the base font. */
RenFont *ren_get_font_variant(RenFont *font, unsigned style);
/* The system fonts discovered to draw what the bundled ones cannot, in the
 * order they are consulted. Diagnostic: it is how a user finds out why their
 * Japanese is boxes, and how the tests assert the chain degrades rather than
 * crashing on a machine that has none. */
int ren_fallback_count(void);
const char* ren_fallback_path(int i, int *loaded);
void ren_set_font_tab_width(RenFont *font, int n);
int ren_get_font_tab_width(RenFont *font);
int ren_get_font_width(RenFont *font, const char *text);
RenRect ren_get_text_bounds(RenFont *font, const char *text);
int ren_get_font_height(RenFont *font);

void ren_draw_rect(RenRect rect, RenColor color);
void ren_draw_line(float x0, float y0, float x1, float y1, float thickness, RenColor color);
void ren_draw_image(RenImage *image, RenRect *sub, RenRect *dst, RenColor color);
int ren_draw_text(RenFont *font, const char *text, int x, int y, RenColor color);
/* Native cell text with authoritative pixel advance; shapes one bounded cell
 * cluster. Bounds prepare font caches before deferred replay. */
bool ren_get_cluster_bounds(RenFont *font,const char *text,size_t length,int advance,RenRect *bounds);
void ren_draw_cluster(RenFont *font,const char *text,size_t length,int x,int y,int advance,RenColor color);
/* Whole plain-text grid strings use the native on-mode policy and font's "0"
 * cell unit. Explicit lengths include NUL; C0/DEL do not paint/move the pen. */
int ren_get_grid_width(RenFont *font,const char *text,size_t length);
bool ren_get_grid_bounds(RenFont *font,const char *text,size_t length,RenRect *bounds);
void ren_draw_grid(RenFont *font,const char *text,size_t length,int x,int y,RenColor color);
#endif
