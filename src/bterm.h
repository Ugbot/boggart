/* Boggart's headless terminal: one owner thread, no Lua/PTY/window dependency. */
#ifndef BOGGART_BTERM_H
#define BOGGART_BTERM_H
#include "lpage.h"
#include "lvt.h"
#include "bosc.h"
#include "bmouse.h"
#include "bkey.h"
#include "bpaste.h"
typedef struct bterm bterm;
enum {
  BT_AUTOWRAP = 1u << 0, BT_ORIGIN = 1u << 1, BT_CURSOR_VISIBLE = 1u << 2,
  BT_INSERT = 1u << 3, BT_NEWLINE = 1u << 4, BT_APP_CURSOR = 1u << 5,
  BT_APP_KEYPAD = 1u << 6, BT_BRACKETED_PASTE = 1u << 7, BT_FOCUS = 1u << 8,
  BT_REVERSE_VIDEO = 1u << 9, BT_GRAPHEME = 1u << 10,
  /* DEC 2026: the application is mid-frame. Renderers hold the last complete
   * frame until it resets, bounded by their own timeout (the terminal keeps no
   * clock). */
  BT_SYNC = 1u << 11,
  /* DEC 69 (DECLRMM): CSI Pl;Pr s sets left/right margins, not save cursor. */
  BT_LR_MARGINS = 1u << 12,
  /* DEC 45 (XTREVWRAP) and 1045 (XTREVWRAP2): CUB and BS carry on from the left
   * margin to the row above, over soft wraps only or over any row. */
  BT_REVERSE_WRAP = 1u << 13, BT_REVERSE_WRAP_EXTENDED = 1u << 14
};
typedef struct {
  size_t x, y, top, bottom;
  uint32_t modes;
  unsigned cursor_style;
  bool alternate, pending_wrap;
  lpage_style pen;
  /* OSC 133 prompt starts seen since creation, never reset: a script can take
   * it before sending a command and wait for it to grow, which row positions
   * cannot do once a full scrollback evicts or a 0-history screen scrolls. */
  uint64_t prompts;
  /* Left/right margins (DECSLRM); 0 and columns-1 unless DECLRMM set them. */
  size_t left, right;
  /* The program's own cursor and background (OSC 12, 11), LP_COLOR_RGB | rgb,
   * or 0 while the host's apply. */
  uint32_t cursor_color, background_color;
} bterm_status;
typedef struct {
  bmouse_mode mouse_mode; bmouse_format mouse_format;
  unsigned kitty_flags;
  bool backarrow, ignore_keypad_numlock, alt_prefix, modify_other_keys_2;
  bool bracketed_paste, focus_reporting, focused;
} bterm_input_status;
bterm_input_status bterm_input_state(const bterm *terminal);
bkey_options bterm_key_options(const bterm *terminal, bool macos, bkey_option option_as_alt);
bool bterm_key(const bterm *terminal, const bkey_event *event, bool macos, bkey_option option_as_alt,
                uint8_t *output, size_t capacity, size_t *length);
/* Paste transforms bytes for the child using negotiated mode 2004; empty text
 * emits nothing. It does not consult the optional safety heuristic or any
 * clipboard policy. The host decides whether/when to send the returned bytes. */
bool bterm_paste(const bterm *terminal, const uint8_t *data, size_t size,
                  uint8_t *output, size_t capacity, size_t *length);
bool bterm_paste_safe(const bterm *terminal, const uint8_t *data, size_t size);
/* Focus is host state and survives RIS. Successful calls update it even with
 * mode 1004 off; with reporting on they return CSI I/O (3 bytes). Capacity
 * failure changes neither output nor focus. Enabling 1004 emits current host
 * focus through the reply sink. Calls never infer/deduplicate OS transitions. */
bool bterm_focus(bterm *terminal, bool focused, uint8_t *output, size_t capacity, size_t *length);
/* Uses current negotiated mouse modes and terminal geometry. Output is input
 * for the child PTY, distinct from the reply sink. Failure does not fail feed. */
bool bterm_mouse(bterm *terminal, const bmouse_event *event, uint32_t cell_width, uint32_t cell_height,
                  uint8_t *output, size_t capacity, size_t *length);
typedef enum { BT_INPUT_KEY, BT_INPUT_PASTE, BT_INPUT_FOCUS, BT_INPUT_MOUSE } bterm_input_kind;
typedef struct {
  bterm_input_kind kind;
  bkey_event key;
  bmouse_event mouse;
  const uint8_t *text; size_t text_length;
  uint32_t cell_width,cell_height;
  bool focused,macos;
  bkey_option option_as_alt;
} bterm_input_event;
#define BTERM_INPUT_EVENTS 64
#define BTERM_INPUT_BYTES 65536
/* Encode using current negotiated state, then call the sink exactly once.
 * No sink call on malformed/overlarge batches. Rejected sink/encoding restores
 * focus and mouse deduplication state; accepted empty output still calls sink.
 * The sink must neither enter Lua nor mutate/re-enter this terminal. */
bool bterm_send_events(bterm *terminal,const bterm_input_event *events,size_t count,
                      bool (*send)(void *,const uint8_t *,size_t),void *context,size_t *length);
/* Consume/copy the borrowed reply synchronously. Never re-enter the terminal
 * from this callback. A NULL sink intentionally discards replies. */
typedef bool (*bterm_reply)(void *context, const uint8_t *bytes, size_t length);
typedef struct { bosc_command command; size_t x, y; bool alternate; } bterm_event;
/* Events borrow payloads only during this callback. Copy synchronously; never
 * re-enter the terminal. Delivery is optional and does not imply side effects. */
typedef void (*bterm_event_sink)(void *context, const bterm_event *event);
void bterm_set_event_sink(bterm *terminal, bterm_event_sink sink, void *context);
/* Host pixel size of one cell, for XTWINOPS 14/16 reports. Zero (the
 * default) leaves pixel queries unanswered rather than inventing a size.
 * Host state: survives reset/RIS. */
void bterm_set_cell_size(bterm *terminal, uint32_t width, uint32_t height);
/* DECRQCRA reports a checksum of any rectangle, which reads the screen back one
 * cell at a time. Default deny; host state, survives reset/RIS. flags are the
 * XTCHECKSUM bits (0..31) in force now and after RIS or DECSTR, like xterm's
 * checksumExtension resource; 0 is the DEC checksum. */
void bterm_checksum_policy(bterm *terminal, bool allow, unsigned flags);
/* Host policy defaults to deny and survives reset/RIS. */
void bterm_clipboard_policy(bterm *terminal, bool read, bool write);
/* Respond to an allowed OSC 52 query. Denial/invalid text returns false without
 * failing the terminal. The usual reply sink handles successful responses. */
bool bterm_clipboard_reply(bterm *terminal, char selection, bool bel,
                           const uint8_t *text, size_t length);
bterm *bterm_create(size_t columns, size_t rows, size_t history_limit,
                    bterm_reply reply, void *context);
void bterm_destroy(bterm *terminal);
/* false means allocation/reply failure: later feed/finish fail until reset.
 * Stream consumption and grid mutations before failure are not rolled back. */
bool bterm_feed(bterm *terminal, const uint8_t *bytes, size_t length);
bool bterm_finish(bterm *terminal);
bool bterm_reset(bterm *terminal);
/* Drop the primary screen's history (as ED 3 does), keeping the screen. */
void bterm_clear_history(bterm *terminal);
/* Resize both allocated screens, reflowing primary when autowrap is enabled.
 * Dimensions are in 1..4096; same geometry is a no-op. Allocation/validation
 * failure preserves both screens and all state, and does not poison feed.
 * Success resets margins and width-dependent tabs, damages both screens, and
 * invalidates mouse motion. Parser fragments, queues and modes survive. */
bool bterm_resize(bterm *terminal, size_t columns, size_t rows);
/* Prepare both screens, then check the host resize before allocation-free
 * commit. The check may update host geometry, but must not mutate/reenter the
 * terminal. Failure preserves terminal geometry and ownership. */
bool bterm_resize_guarded(bterm *terminal, size_t columns, size_t rows, bool (*check)(void *), void *context);
bterm_status bterm_state(const bterm *terminal);
/* Screen/style borrows expire on mutation. IDs belong to the active screen. */
const lpage_screen *bterm_screen(const bterm *terminal);
const lpage_style *bterm_style(const bterm *terminal, uint32_t id);
/* The colours the host draws with (0xRRGGBB), so OSC 4, 10, 11 and 12 can be
 * answered. Host state: survives reset/RIS, and changes no cell. palette is
 * the first 16 when palette_set, otherwise xterm's are reported. */
typedef struct { uint32_t foreground, background, cursor, palette[16]; bool palette_set; } bterm_theme;
void bterm_set_theme(bterm *terminal, const bterm_theme *theme);
/* bterm_style with the colours a program set (OSC 4, 10, 11) put in as RGB:
 * what a renderer or a copy of the grid should use. */
lpage_style bterm_drawn_style(const bterm *terminal, uint32_t id);
const llink_value *bterm_link(const bterm *terminal, uint32_t id);
/* Inline images (kitty graphics, sixel, iTerm2 OSC 1337 File). The terminal
 * keeps each image's pixels or file bytes and where it was placed; a renderer
 * draws them over the grid. RGBA is 8-bit straight alpha, row-major; PNG, JPEG
 * and GIF are the file bytes the application sent, left for the renderer to
 * decode. */
typedef enum { BTERM_IMAGE_RGBA = 1, BTERM_IMAGE_PNG, BTERM_IMAGE_JPEG, BTERM_IMAGE_GIF } bterm_image_format;
typedef struct {
  /* serial names the stored pixels: it changes whenever they do, so a
   * renderer can cache its decoded texture under it. */
  uint64_t serial;
  uint32_t id, placement;   /* kitty image/placement ids; 0 when anonymous */
  bterm_image_format format;
  uint32_t width, height;   /* source pixels */
  const uint8_t *data; size_t size;
  /* Anchor cell: row is relative to the top of the active screen and is
   * negative once the image has scrolled into history (row -1 is the newest
   * history row). columns x rows is the footprint the cursor moved over. */
  int64_t row; size_t column, columns, rows;
  /* Drawn size in pixels of a cell_width x cell_height cell: a renderer whose
   * cells are another size scales by its own cell over this one. */
  uint32_t display_width, display_height, cell_width, cell_height;
  int32_t z;
  /* Kitty animation: data is frame `frame` of `frames` (1-based; 1 of 1 for a
   * still). version changes whenever any frame's pixels do, so serial, frame
   * and version together name what data holds. An animated image is RGBA. */
  uint32_t frame, frames; uint64_t version;
} bterm_image;
/* Placements on the active screen, oldest first. Fills up to capacity and
 * returns the total. Data borrows expire on the next feed/reset/resize/animate. */
size_t bterm_images(const bterm *terminal, bterm_image *images, size_t capacity);
/* The stored image with this serial, placed or not (placement fields zero). */
bool bterm_image_lookup(const bterm *terminal, uint64_t serial, bterm_image *image);
/* Bumped by every image or placement change, so a host can skip work. */
uint64_t bterm_images_generation(const bterm *terminal);
/* Kitty animations run on the host's clock: now is any monotonic time in
 * milliseconds. Moves running animations to the frame due at now (bumping the
 * generation when one moved) and returns when the next frame is due, or 0
 * when nothing is running. */
uint64_t bterm_images_animate(bterm *terminal, uint64_t now_ms);
/* A run of kitty Unicode placeholder cells (U+10EEEE) on one row, resolved to
 * the virtual placement (a=p,U=1) it shows. The placement is a grid of
 * grid_columns x grid_rows cells with the image fitted inside it, keeping its
 * aspect ratio and centred; this run shows grid cells source_column ..
 * source_column + columns - 1 of grid row source_row, drawn at row/column
 * (row as in bterm_image: negative in history). */
typedef struct {
  uint64_t serial; uint32_t id, placement;
  int64_t row; size_t column, columns;
  uint32_t source_row, source_column, grid_columns, grid_rows;
} bterm_placeholder;
/* Placeholder runs on rows first..last of the active screen, left to right,
 * top to bottom. Fills up to capacity and returns the total. */
size_t bterm_image_placeholders(const bterm *terminal, int64_t first, int64_t last,
                                bterm_placeholder *runs, size_t capacity);
/* Diagnostic stream state, borrowed until the next feed/reset. */
const lvt_parser *bterm_parser(const bterm *terminal);
void bterm_ack_damage(bterm *terminal);
#endif
