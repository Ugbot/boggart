/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/Screen.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/kitty/key.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * Private state shared by terminal lifecycle, CSI dispatch and SGR parsing.
 */
#ifndef BOGGART_BTERM_INTERNAL_H
#define BOGGART_BTERM_INTERNAL_H
#include "bterm.h"
#include "lvt.h"
typedef struct { size_t x, y; bool pending_wrap; } bt_cursor;
/* Character sets designated into G0-G3 (ESC ( ) * +) and invoked into GL by
 * SI/SO/LS2/LS3 or for one character by SS2/SS3. GR is tracked but never maps:
 * the stream is UTF-8, so bytes above 0x7f never reach print as GR codes. */
enum { BT_CS_UTF8, BT_CS_ASCII, BT_CS_BRITISH, BT_CS_DEC_SPECIAL };
typedef struct { uint8_t g[4], gl, gr, single; /* single: slot+1, 0 = none */ } bt_charset;
void bt_charset_default(bt_charset *charset);
/* Protection modes for selective erase: which of DECSCA (dec) or SPA (iso)
 * last turned protection on. ISO protection also guards ED/EL/ECH. */
enum { BT_PROTECT_OFF, BT_PROTECT_ISO, BT_PROTECT_DEC };
typedef struct { bt_cursor cursor; lpage_style pen; bt_charset charset; bool origin, protect, valid; } bt_saved;
typedef struct {
  lpage_screen *screen;
  bt_cursor cursor;
  bt_saved saved;
  uint32_t pen_id;
  uint32_t hyperlink_id;
  bool pen_valid;
  uint8_t kitty_flags[8], kitty_index;
  uint8_t protect_mode; /* BT_PROTECT_*, never reset by EPA (see bt_erase_cells) */
} bt_buffer;
/* DCS requests this terminal answers; anything else is consumed unanswered. */
enum { BT_DCS_NONE, BT_DCS_DECRQSS, BT_DCS_XTGETTCAP, BT_DCS_SIXEL };
#define BT_DCS_CAPACITY 1024
typedef struct bt_notifications bt_notifications;
typedef struct bt_images bt_images;
typedef struct bt_colors bt_colors;
struct bterm {
  lvt_parser parser;
  bt_buffer buffers[2];
  unsigned active;
  size_t columns, rows, top, bottom, left, right;
  uint32_t modes, last_printed;
  unsigned cursor_style;
  bmouse_mode mouse_mode;
  bmouse_format mouse_format;
  bmouse_motion mouse_motion;
  uint32_t saved_modes; /* XTSAVE, one bit per entry of saved_modes[] (bterm_dispatch.c) */
  bmouse_mode saved_mouse_mode;
  bmouse_format saved_mouse_format;
  uint32_t mouse_cell_width, mouse_cell_height;
  uint32_t cell_width, cell_height; /* host-reported, for XTWINOPS */
  bool backarrow, ignore_keypad_numlock, alt_prefix, modify_other_keys_2;
  bool focused;
  lpage_style pen;
  bool tabs[4096], failed;
  bterm_reply reply;
  void *reply_context;
  bterm_event_sink event_sink;
  void *event_context;
  bool clipboard_read, clipboard_write;
  bt_notifications *notifications;
  bt_colors *colors; /* allocated by the first colour set or host theme */
  bool colors_changed; /* rows still to be marked, bt_colors_flush */
  uint64_t prompts;
  bt_charset charset;
  bool protect; /* new cells are written protected (DECSCA 1 / SPA) */
  uint8_t dcs, dcs_data[BT_DCS_CAPACITY];
  size_t dcs_length;
  bool dcs_overflow;
  bool checksum_report; /* DECRQCRA, off until the host allows it */
  uint8_t checksum_flags, checksum_default; /* XTCHECKSUM bits; default after a reset */
  bt_images *images; /* allocated by the first image sequence */
};
static inline bt_buffer *bt_active(bterm *t) { return &t->buffers[t->active]; }
void bt_set_pen(bterm *t, lpage_style pen);
void bt_set_link(bterm *t, llink_value value);
void bt_end_link(bterm *t);
void bt_print(bterm *t, uint32_t codepoint);
/* bt_print for a run of printable ASCII. */
void bt_print_text(bterm *t, const uint8_t *text, size_t length);
/* bt_print for a run of other text. */
void bt_print_scalars(bterm *t, const uint32_t *cps, size_t length);
void bt_index(bterm *t, bool reverse);
void bt_home(bterm *t);
void bt_move(bterm *t, int dy, int dx);
void bt_left(bterm *t, size_t count);
void bt_position(bterm *t, size_t y, size_t x);
void bt_save(bterm *t);
void bt_restore(bterm *t);
void bt_alternate(bterm *t, bool enabled, unsigned mode);
void bt_erase(bterm *t, size_t row, size_t column, size_t count);
/* Erase as ED/EL/ECH do: skip protected cells when selective is requested
 * (DECSED/DECSEL) or when ISO protection was the last mode used. */
void bt_erase_cells(bterm *t, size_t row, size_t column, size_t count, bool selective);
/* ECH: bt_erase_cells that may also clear the previous row's spacer head. */
void bt_erase_chars(bterm *t, size_t row, size_t column, size_t count);
bool bt_erase_protects(bterm *t, bool selective);
void bt_soft_reset(bterm *t);
void bt_default_saved_modes(bterm *t);
void bt_dcs_hook(bterm *t, const lvt_event *event);
void bt_dcs_put(bterm *t, uint8_t byte);
void bt_dcs_unhook(bterm *t);
/* Erase a whole row as part of a screen clear and drop its prompt mark. */
void bt_wipe_row(bterm *t, size_t row);
void bt_erase_display(bterm *t); /* ED 2 */
void bt_scroll(bterm *t, size_t top, size_t bottom, int amount, bool history);
void bt_shift_lines(bterm *t, size_t top, size_t bottom, int amount);
void bt_edit(bterm *t, size_t count, bool insert);
void bt_tab(bterm *t, size_t count, bool backward);
void bt_carriage_return(bterm *t);
/* True when DECSLRM margins are narrower than the screen. */
static inline bool bt_side_margins(const bterm *t) { return t->left || t->right + 1 != t->columns; }
void bt_reply(bterm *t, const char *bytes, size_t length);
void bt_primary_attributes(bterm *t);
void bt_csi(bterm *t, const lvt_event *event);
void bt_checksum(bterm *t, const lvt_event *event);
void bt_sgr(bterm *t, const lvt_event *event);
void bt_osc(bterm *t, const lvt_event *event);
/* Colours, bterm_color.c. True when the OSC was one of theirs. */
bool bt_osc_color(bterm *t, const uint8_t *data, size_t length, bool bel);
void bt_colors_reset(bterm *t);
void bt_colors_flush(bterm *t);
uint32_t bt_cursor_color(const bterm *t);
uint32_t bt_background_color(const bterm *t);
void bt_emit(bterm *t, const bosc_command *command);
/* Inline images, bterm_image.c. */
void bt_apc_start(bterm *t);
void bt_apc_put(bterm *t, uint8_t byte);
void bt_apc_end(bterm *t);
/* An OSC that may be an iTerm2 image: a whole one, or one too long to buffer
 * arriving byte by byte (lvt osc_stream). */
bool bt_osc_image(bterm *t, const uint8_t *data, size_t length);
void bt_osc_long_put(bterm *t, const lvt_event *event);
void bt_osc_long_end(bterm *t, const lvt_event *event);
void bt_sixel_start(bterm *t, const lvt_event *event);
void bt_sixel_put(bterm *t, uint8_t byte);
void bt_sixel_end(bterm *t);
/* Placements follow the rows they sit on. */
void bt_images_scroll(bterm *t, size_t top, size_t bottom, int amount, bool history);
void bt_images_wipe_row(bterm *t, size_t row);
void bt_images_clear_history(bterm *t);
void bt_images_shift(bterm *t, unsigned buffer, int64_t rows);
void bt_images_reset(bterm *t);
void bt_images_free(bterm *t);
/* Kitty virtual placements, for bterm_placeholder.c: the grid image id shows
 * through its placement (0: any of its virtual placements). */
bool bt_has_virtual(const bterm *t);
bool bt_virtual_grid(const bterm *t, uint32_t id, uint32_t placement, uint64_t *serial, uint32_t *columns, uint32_t *rows);
#endif
