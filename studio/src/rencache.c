#include <stdio.h>
#include <stdlib.h>
#include <limits.h>
#include <math.h>
#include <string.h>
#include "rencache.h"

/* a cache over the software renderer -- all drawing operations are stored as
** commands when issued. At the end of the frame we write the commands to a grid
** of hash values, take the cells that have changed since the previous frame,
** merge them into dirty rectangles and redraw only those regions */

#define CELLS_X 80
#define CELLS_Y 50
#define CELL_SIZE 96
/* The command buffer starts here and grows. It used to be a fixed 512 KB that
 * silently dropped everything past the limit -- a frame would simply lose its
 * tail, which reads as "the bottom of the window stopped drawing" rather than
 * as an error. One hatched diagram was enough to hit it: flattening curves into
 * short lines put a single shape over a thousand commands.
 *
 * lite-xl solves this with an arena allocator. Growing one buffer is the same
 * idea with less machinery, and safe here because a caller fills the command it
 * was handed before pushing the next one -- no pointer outlives a push. That
 * invariant is the whole argument, so it is stated rather than assumed. */
#define COMMAND_BUF_INITIAL (1024 * 512)

enum { FREE_FONT, SET_CLIP, DRAW_TEXT, DRAW_RECT, DRAW_LINE, DRAW_IMAGE, DRAW_ROW, DRAW_GRID };

typedef struct {
  int type, size;
  RenRect rect;
  RenColor color;
  RenFont *font;
  int tab_width;
  float x0, y0, x1, y1, thickness;   /* DRAW_LINE */
  RenImage *image;                   /* DRAW_IMAGE: the pixels (kept alive by the
                                        drawing view for the frame; commands are
                                        pushed and consumed within one frame) */
  RenRect sub;                       /* DRAW_IMAGE: source sub-rect (rect = dest) */
  unsigned serial;                   /* DRAW_IMAGE: which picture, where the address
                                        may be one a freed picture had */
  char text[0];
} Command;

/* Only terminal rows carry this payload; ordinary editor commands keep their
 * original size and hashing cost. */
typedef struct {
  Command command;
  tg_row *row;
  uint64_t row_hash;
  tg_theme theme;
  int cell_width, cell_height;
  double x;
  int y;
} RowCommand;


typedef struct {
  Command command;
  size_t length;
  int x,y;
  char text[];
} GridCommand;

/* One damage grid per window. Every window replays through the same command
 * buffer (frames never interleave: a window's frame ends before the next one
 * begins), but the hashes of what each window last showed are its own -- shared,
 * a pop-out window's frame would read as "everything changed" to the main
 * window and the main window would repaint in full on every frame. The grid
 * follows the renderer's current window (ren_window_slot), and starts over
 * whenever that window's retained target is recreated (ren_target_generation),
 * because a fresh target holds none of the pixels the old hashes describe. */
typedef struct {
  unsigned buf1[CELLS_X * CELLS_Y];
  unsigned buf2[CELLS_X * CELLS_Y];
  unsigned *cells, *prev;
  RenRect screen_rect;
  unsigned generation;
} CellGrid;
static CellGrid grids[REN_MAX_WINDOWS];
static CellGrid *grid = &grids[0];
static RenRect rect_buf[CELLS_X * CELLS_Y / 2];
static char *command_buf;
static int command_buf_size;
static int command_buf_idx;
static bool show_debug;
static RenCacheStats last_frame;


static inline int min(int a, int b) { return a < b ? a : b; }
static inline int max(int a, int b) { return a > b ? a : b; }

/* 32bit fnv-1a hash */
#define HASH_INITIAL 2166136261

static void hash(unsigned *h, const void *data, int size) {
  const unsigned char *p = data;
  while (size--) {
    *h = (*h ^ *p++) * 16777619;
  }
}


static inline int cell_idx(int x, int y) {
  return x + y * CELLS_X;
}


static inline bool rects_overlap(RenRect a, RenRect b) {
  return b.x + b.width  >= a.x && b.x <= a.x + a.width
      && b.y + b.height >= a.y && b.y <= a.y + a.height;
}


static RenRect intersect_rects(RenRect a, RenRect b) {
  int x1 = max(a.x, b.x);
  int y1 = max(a.y, b.y);
  int x2 = min(a.x + a.width, b.x + b.width);
  int y2 = min(a.y + a.height, b.y + b.height);
  return (RenRect) { x1, y1, max(0, x2 - x1), max(0, y2 - y1) };
}


static RenRect merge_rects(RenRect a, RenRect b) {
  int x1 = min(a.x, b.x);
  int y1 = min(a.y, b.y);
  int x2 = max(a.x + a.width, b.x + b.width);
  int y2 = max(a.y + a.height, b.y + b.height);
  return (RenRect) { x1, y1, x2 - x1, y2 - y1 };
}


static Command* push_command(int type, int size) {
  /* Round the slot up to 8 bytes so every command starts aligned. DRAW_TEXT
   * appends a string of arbitrary length (sizeof(Command)+strlen+1), which would
   * otherwise leave the NEXT command at an odd offset -- next_command() then reads
   * its int/float/pointer fields unaligned (works on x86/ARM64 by luck, UB
   * strictly, and UBSan-tripping). */
  if (size < (int)sizeof(Command) || size > INT_MAX - 7) { return NULL; }
  size = (size + 7) & ~7;
  if (command_buf_idx > INT_MAX - size) { return NULL; }
  int n = command_buf_idx + size;
  if (n > command_buf_size) {
    /* Double until it fits. A frame's command list is bounded by what is on
     * screen, so this settles after the first busy frame and never shrinks --
     * the alternative is reallocating every time a diagram appears. */
    int want = command_buf_size ? command_buf_size : COMMAND_BUF_INITIAL;
    while (want < n) { want = want > INT_MAX / 2 ? n : want * 2; }
    char *grown = realloc(command_buf, want);
    if (!grown) {
      /* Out of memory is not a reason to take the window down; dropping the
       * rest of this frame is survivable and the next frame will retry. */
      fprintf(stderr, "Warning: (" __FILE__ "): cannot grow command buffer to %d\n", want);
      return NULL;
    }
    command_buf = grown;
    command_buf_size = want;
  }
  Command *cmd = (Command*) (command_buf + command_buf_idx);
  command_buf_idx = n;
  memset(cmd, 0, (size_t)size);
  cmd->type = type;
  cmd->size = size;
  return cmd;
}


static bool next_command(Command **prev) {
  if (!command_buf_idx) { return false; }
  if (*prev == NULL) {
    *prev = (Command*) command_buf;
  } else {
    *prev = (Command*) (((char*) *prev) + (*prev)->size);
  }
  return *prev != ((Command*) (command_buf + command_buf_idx));
}


void rencache_show_debug(bool enable) {
  show_debug = enable;
}


void rencache_free_font(RenFont *font) {
  Command *cmd = push_command(FREE_FONT, sizeof(Command));
  if (cmd) { cmd->font = font; }
}


void rencache_set_clip_rect(RenRect rect) {
  Command *cmd = push_command(SET_CLIP, sizeof(Command));
  if (cmd) { cmd->rect = intersect_rects(rect, grid->screen_rect); }
}


void rencache_draw_rect(RenRect rect, RenColor color) {
  if (!rects_overlap(grid->screen_rect, rect)) { return; }
  Command *cmd = push_command(DRAW_RECT, sizeof(Command));
  if (cmd) {
    cmd->rect = rect;
    cmd->color = color;
  }
}

void rencache_draw_image(RenImage *image, RenRect sub, RenRect dst, RenColor color) {
  if (!image || !rects_overlap(grid->screen_rect, dst)) { return; }
  Command *cmd = push_command(DRAW_IMAGE, sizeof(Command));
  if (cmd) {
    cmd->rect = dst;     /* dest, used by the damage/clip machinery like every cmd */
    cmd->sub = sub;
    cmd->image = image;
    cmd->serial = image->serial;
    cmd->color = color;
  }
}


/* The damage rectangle is the line's bounding box grown by the stroke width,
 * because a thick stroke reaches half its thickness either side of the ideal
 * line and the anti-aliasing reaches one pixel past that. Under-reporting it
 * leaves stale pixels on screen, which is the classic dirty-rect bug. */
void rencache_draw_line(float x0, float y0, float x1, float y1,
                        float thickness, RenColor color) {
  int pad = (int) (thickness < 1.0f ? 1.0f : thickness) + 2;
  RenRect rect;
  rect.x = (int) (x0 < x1 ? x0 : x1) - pad;
  rect.y = (int) (y0 < y1 ? y0 : y1) - pad;
  rect.width  = (int) (x0 < x1 ? x1 - x0 : x0 - x1) + pad * 2;
  rect.height = (int) (y0 < y1 ? y1 - y0 : y0 - y1) + pad * 2;
  if (!rects_overlap(grid->screen_rect, rect)) { return; }
  Command *cmd = push_command(DRAW_LINE, sizeof(Command));
  if (cmd) {
    cmd->rect = rect;
    cmd->color = color;
    cmd->x0 = x0; cmd->y0 = y0; cmd->x1 = x1; cmd->y1 = y1;
    cmd->thickness = thickness;
  }
}


int rencache_draw_text(RenFont *font, const char *text, int x, int y, RenColor color) {
  RenRect rect;
  rect.x = x;
  rect.y = y;
  rect.width = ren_get_font_width(font, text);
  rect.height = ren_get_font_height(font);

  if (rects_overlap(grid->screen_rect, rect)) {
    size_t length = strlen(text);
    if (length > (size_t)INT_MAX - sizeof(Command) - 1) { return x + rect.width; }
    int sz = (int)length + 1;
    Command *cmd = push_command(DRAW_TEXT, sizeof(Command) + sz);
    if (cmd) {
      memcpy(cmd->text, text, sz);
      cmd->color = color;
      cmd->font = font;
      cmd->rect = rect;
      cmd->tab_width = ren_get_font_tab_width(font);
    }
  }

  return x + rect.width;
}

bool rencache_draw_grid(RenFont *font,const char *text,size_t length,int x,int y,RenColor color,int *end) {
  int width=ren_get_grid_width(font,text,length);if(width<0)return false;
  if(end)*end=x+width;
  if(!color.a || !length || !width)return true;
  RenRect bounds;if(!ren_get_grid_bounds(font,text,length,&bounds))return false;
  RenRect rect={x+bounds.x,y+bounds.y,bounds.width,bounds.height};
  if(!rects_overlap(grid->screen_rect,rect))return true;
  if(length>(size_t)INT_MAX-sizeof(GridCommand))return false;
  GridCommand *cmd=(GridCommand *)push_command(DRAW_GRID,(int)(sizeof(GridCommand)+length));
  if(!cmd)return false;
  cmd->command.rect=rect;cmd->command.color=color;cmd->command.font=font;
  cmd->length=length;cmd->x=x;cmd->y=y;memcpy(cmd->text,text,length);return true;
}

bool rencache_draw_row(tg_row *row, RenFont *font, const tg_theme *theme,
                      double x, int y, int cw, int ch, RenRect bounds) {
  if (!row || !font || !theme || cw < 1 || ch < 1 || row->columns > (unsigned)(INT_MAX - 1) / (unsigned)cw) { return false; }
  RenRect rect = {(int)floor(x)+bounds.x, y+bounds.y, bounds.width, bounds.height};
  if (!rects_overlap(grid->screen_rect, rect)) { return true; }
  if (!tg_retain(row)) { return false; }
  Command *cmd = push_command(DRAW_ROW, sizeof(RowCommand));
  if (!cmd) { tg_release(row); return false; }
  RowCommand *payload = (RowCommand *)cmd;
  payload->row = row; payload->row_hash = row->hash; cmd->font = font;
  payload->theme = *theme; cmd->rect = rect; payload->cell_width = cw; payload->cell_height = ch;
  payload->x = x; payload->y = y;
  cmd->tab_width = ren_get_font_tab_width(font);
  return true;
}


static void grid_reset(CellGrid *g) {
  if (!g->cells) { g->cells = g->buf2; g->prev = g->buf1; }
  memset(g->prev, 0xff, sizeof(g->buf1));
}


/* Every window's grid, not just the current one: an expose names no window to
 * the caller, and repainting a window that did not need it costs one frame. */
void rencache_invalidate(void) {
  for (int i = 0; i < REN_MAX_WINDOWS; i++) { grid_reset(&grids[i]); }
}


void rencache_begin_frame(void) {
  ren_reset_glyph_stats();
  grid = &grids[ren_window_slot()];
  if (!grid->cells) { grid_reset(grid); }
  /* reset all cells if the screen width/height or the target has changed */
  int w, h;
  ren_get_size(&w, &h);
  unsigned generation = ren_target_generation();
  if (grid->screen_rect.width != w || h != grid->screen_rect.height
      || grid->generation != generation) {
    grid->screen_rect.width = w;
    grid->screen_rect.height = h;
    grid->generation = generation;
    grid_reset(grid);
  }
}


static void update_overlapping_cells(RenRect r, unsigned h) {
  int x1 = r.x / CELL_SIZE;
  int y1 = r.y / CELL_SIZE;
  int x2 = (r.x + r.width) / CELL_SIZE;
  int y2 = (r.y + r.height) / CELL_SIZE;

  /* Clamp to the fixed cell grid. It covers CELLS_X*CELL_SIZE by
   * CELLS_Y*CELL_SIZE = 7680x4800 px; a framebuffer larger than that -- an 8K
   * display, or 2x scaling on a 4K-wide window -- would otherwise index past the
   * static cells[] arrays and corrupt memory. */
  if (x1 < 0) { x1 = 0; }
  if (y1 < 0) { y1 = 0; }
  if (x2 > CELLS_X - 1) { x2 = CELLS_X - 1; }
  if (y2 > CELLS_Y - 1) { y2 = CELLS_Y - 1; }

  for (int y = y1; y <= y2; y++) {
    for (int x = x1; x <= x2; x++) {
      int idx = cell_idx(x, y);
      hash(&grid->cells[idx], &h, sizeof(h));
    }
  }
}


static void push_rect(RenRect r, int *count) {
  /* try to merge with existing rectangle */
  for (int i = *count - 1; i >= 0; i--) {
    RenRect *rp = &rect_buf[i];
    if (rects_overlap(*rp, r)) {
      *rp = merge_rects(*rp, r);
      return;
    }
  }
  /* couldn't merge with previous rectangle: push */
  rect_buf[(*count)++] = r;
}


void rencache_end_frame(void) {
  ren_test_note_replay_start();
  last_frame = (RenCacheStats){0};
  /* update cells from commands */
  Command *cmd = NULL;
  RenRect cr = grid->screen_rect;
  while (next_command(&cmd)) {
    if (cmd->type == DRAW_ROW) { last_frame.rows_queued++; }
    if (cmd->type == SET_CLIP) { cr = cmd->rect; }
    RenRect r = intersect_rects(cmd->rect, cr);
    if (r.width == 0 || r.height == 0) { continue; }
    unsigned h = HASH_INITIAL;
    /* Snapshot allocation addresses are not visual identity. Hash their
     * content instead, so cache eviction/reallocation cannot create damage. */
    if (cmd->type == DRAW_ROW) {
      RowCommand *payload = (RowCommand *)cmd;
      tg_row *row = payload->row; payload->row = NULL;
      hash(&h, cmd, cmd->size); payload->row = row;
    } else { hash(&h, cmd, cmd->size); }
    update_overlapping_cells(r, h);
  }

  /* push rects for all cells changed from last frame, reset cells */
  int rect_count = 0;
  int max_x = grid->screen_rect.width / CELL_SIZE + 1;
  int max_y = grid->screen_rect.height / CELL_SIZE + 1;
  /* Same clamp: never scan past the fixed cell grid on an oversized framebuffer. */
  if (max_x > CELLS_X) { max_x = CELLS_X; }
  if (max_y > CELLS_Y) { max_y = CELLS_Y; }
  for (int y = 0; y < max_y; y++) {
    for (int x = 0; x < max_x; x++) {
      /* compare previous and current cell for change */
      int idx = cell_idx(x, y);
      if (grid->cells[idx] != grid->prev[idx]) {
        push_rect((RenRect) { x, y, 1, 1 }, &rect_count);
      }
      grid->prev[idx] = HASH_INITIAL;
    }
  }

  /* expand rects from cells to pixels */
  for (int i = 0; i < rect_count; i++) {
    RenRect *r = &rect_buf[i];
    r->x *= CELL_SIZE;
    r->y *= CELL_SIZE;
    r->width *= CELL_SIZE;
    r->height *= CELL_SIZE;
    *r = intersect_rects(*r, grid->screen_rect);
  }

  /* redraw updated regions */
  last_frame.dirty_rects = rect_count;
  for (int i = 0; i < rect_count; i++) {
    /* draw */
    RenRect r = rect_buf[i];
    RenRect replay_clip = r;
    ren_set_clip_rect(r);

    cmd = NULL;
    while (next_command(&cmd)) {
      switch (cmd->type) {
        case FREE_FONT:
          break;  /* a marker, not drawn; freed unconditionally below */
        case SET_CLIP:
          replay_clip = intersect_rects(cmd->rect, r);
          ren_set_clip_rect(replay_clip);
          break;
        case DRAW_RECT:
          ren_draw_rect(cmd->rect, cmd->color);
          break;
        case DRAW_LINE:
          ren_draw_line(cmd->x0, cmd->y0, cmd->x1, cmd->y1, cmd->thickness,
                        cmd->color);
          break;
        case DRAW_TEXT:
          ren_set_font_tab_width(cmd->font, cmd->tab_width);
          ren_draw_text(cmd->font, cmd->text, cmd->rect.x, cmd->rect.y, cmd->color);
          break;
        case DRAW_GRID: {
          GridCommand *payload=(GridCommand *)cmd;
          ren_draw_grid(cmd->font,payload->text,payload->length,payload->x,payload->y,cmd->color);
          break;
        }
        case DRAW_IMAGE:
          ren_draw_image(cmd->image, &cmd->sub, &cmd->rect, cmd->color);
          break;
        case DRAW_ROW: {
          /* The cached bounds include glyph/decorations overhang. Clip state
           * must still be replayed in order, even when a row has no pixels. */
          RenRect visible = intersect_rects(cmd->rect, replay_clip);
          if (!visible.width || !visible.height) { last_frame.rows_skipped++; break; }
          last_frame.rows_replayed++;
          RowCommand *payload = (RowCommand *)cmd;
          ren_set_font_tab_width(cmd->font, cmd->tab_width);
          tg_draw(payload->row, cmd->font, &payload->theme, payload->x, payload->y,
                  payload->cell_width, payload->cell_height);
          break;
        }
      }
    }

    if (show_debug) {
      RenColor color = { rand(), rand(), rand(), 50 };
      ren_draw_rect(r, color);
    }
  }

  /* update dirty rects */
  if (rect_count > 0) {
    ren_update_rects(rect_buf, rect_count);
  }

  /* Free fonts UNCONDITIONALLY: a rencache_free_font pushed on a frame with no
   * visual change (rect_count == 0, so the draw loop above never ran) would
   * otherwise never be freed, leaking the RenFont, its FT_Faces and every atlas
   * texture. Scan the whole command list regardless of what was redrawn. */
  cmd = NULL;
  while (next_command(&cmd)) {
    if (cmd->type == FREE_FONT) {
      ren_free_font(cmd->font);
    }
    if (cmd->type == DRAW_ROW) { tg_release(((RowCommand *)cmd)->row); }
  }

  /* swap cell buffer and reset */
  unsigned *tmp = grid->cells;
  grid->cells = grid->prev;
  grid->prev = tmp;
  command_buf_idx = 0;
  last_frame.glyphs=ren_glyph_stats();
}

RenCacheStats rencache_stats(void) { return last_frame; }
