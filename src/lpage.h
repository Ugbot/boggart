/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/page.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/PageList.zig
 * ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/Screen.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 */
#ifndef BOGGART_LPAGE_H
#define BOGGART_LPAGE_H
#include "lstyle.h"
#include "llink.h"
#include "lgrapheme.h"
#define LP_CELL_WIDE_TAIL 1
#define LP_CELL_PROTECTED 2
#define LP_CELL_WIDE_HEAD 4
#define LP_CELL_GRAPHEME 8
typedef struct {
  /* codepoint is a pool ID when GRAPHEME is set. Use the accessors below. */
  uint32_t codepoint, style, hyperlink;
  uint8_t width, flags;
  uint16_t reserved;
} lpage_cell;
/* OSC 133 semantic prompt marks, one per row (BMUX-27). A row's mark rides
 * with the row through history push, height transfer and reflow; a mark on a
 * wrapped line belongs to its first row. Erasing cells keeps it (a line editor
 * redrawing its prompt erases the line without re-marking it); a recycled row
 * starts with none. The terminal clears it where a screen clear (ED, RIS)
 * wipes the row, so later output on that row is not taken for a prompt. */
#define LP_MARK_NONE 0
#define LP_MARK_PROMPT 1 /* a prompt starts on this row: 133;A, N or P */
#define LP_MARK_OUTPUT 2 /* command output starts on this row: 133;C */
typedef struct {
  const lpage_cell *cells; size_t columns; bool wrapped;
  uint8_t mark; /* LP_MARK_* */
  /* The row above wrapped onto this one. It can outlive the wrap, or lack one:
   * lines inserted between the two leave the row above wrapped onto a new line
   * that is no part of it. */
  bool continued;
  /* Content generation is independent of consumable damage flags. Multiple
   * renderers may acknowledge damage without invalidating another's cache. */
  uint64_t revision;
} lpage_row;
typedef struct lpage_screen lpage_screen;
typedef struct { size_t x, y; bool pending_wrap; } lpage_position;
typedef struct {
  size_t columns, rows;
  bool reflow, pull_scrollback;
  lpage_position cursor, saved;
  bool saved_valid;
} lpage_resize_options;
typedef struct lpage_resize lpage_resize;
/* Prepare retains copied cell references, or borrows unchanged-width rows,
 * without publishing geometry or changing source ownership.
 * The source must not mutate before commit/abort. Both consume the candidate;
 * commit cannot allocate. Failure leaves the source and its refs unchanged. */
lpage_resize *lpage_resize_prepare(lpage_screen *screen, lpage_resize_options options);
lpage_position lpage_resize_cursor(const lpage_resize *resize);
lpage_position lpage_resize_saved(const lpage_resize *resize);
void lpage_resize_commit(lpage_resize *resize);
void lpage_resize_abort(lpage_resize *resize);
typedef struct { size_t pages, row_capacity, history_rows, styles, bytes, links, link_bytes, graphemes, grapheme_bytes; } lpage_stats;
lpage_screen *lpage_create(size_t columns, size_t rows, size_t history_limit);
void lpage_destroy(lpage_screen *screen);
size_t lpage_columns(const lpage_screen *screen);
size_t lpage_rows(const lpage_screen *screen);
lstyle_pool *lpage_styles(lpage_screen *screen);
llink_pool *lpage_links(lpage_screen *screen);
lgrapheme_pool *lpage_graphemes(lpage_screen *screen);
uint32_t lpage_codepoint(const lpage_screen *screen, const lpage_cell *cell);
lgrapheme_value lpage_grapheme(const lpage_screen *screen, const lpage_cell *cell);
/* Hold a copied cell across mutations of its screen. Release exactly once
 * after a successful retain. lpage_put retains its own copy, not this hold. */
bool lpage_retain_cell(lpage_screen *screen, lpage_cell cell);
void lpage_release_cell(lpage_screen *screen, lpage_cell cell);
/* Attach one scalar and update the glyph's width; only bases own graphemes. */
bool lpage_append_grapheme(lpage_screen *screen, size_t row, size_t column, uint32_t cp, unsigned width);
/* lpage_append_grapheme for a scalar that makes the glyph two columns wide.
 * The new second half takes tail's style, hyperlink and protection: a terminal
 * writes it as a fresh print, with the pen of now and not of the base glyph.
 * Half of another wide glyph it breaks takes blank_style. */
bool lpage_widen_grapheme(lpage_screen *screen, size_t row, size_t column, uint32_t cp, lpage_cell tail, uint32_t blank_style);
const llink_value *lpage_link(const lpage_screen *screen, uint32_t id);
/* All rows/cells are borrowed, and may move/recycle on the next mutation. The
 * first read of a cleared row writes its blanks, so one thread at a time holds a
 * screen, for reading too. */
const lpage_row *lpage_visible(const lpage_screen *screen, size_t row);
const lpage_cell *lpage_get(const lpage_screen *screen, size_t row, size_t column);
/* Writes a whole glyph. Width 2 creates its continuation atomically with
 * respect to geometry/ID validation; callers cannot put a tail directly.
 * Overwriting either half clears the old pair. Width 2 must fit the row.
 * WIDE_HEAD is a blank at the last column of a wrapped row, preceding a wide
 * glyph on the next row. Erase/edit repair every pair crossing their bounds. */
bool lpage_put(lpage_screen *screen, size_t row, size_t column, lpage_cell cell);
/* lpage_put, but the half of a broken pair left behind takes blank_style
 * rather than the new cell's: a terminal print clears it the way an erase
 * would, with the pen's background only. */
bool lpage_put_over(lpage_screen *screen, size_t row, size_t column, lpage_cell cell, uint32_t blank_style);
/* lpage_put_over for a wide glyph whose halves differ: tail supplies the second
 * half's style, hyperlink and protection. Copying a pair needs this, since a
 * cluster that widened keeps each half's own. */
bool lpage_put_pair(lpage_screen *screen, size_t row, size_t column, lpage_cell head, lpage_cell tail, uint32_t blank_style);
/* lpage_put for count codepoints below 0x80, each a copy of cell with its own
 * text: a run of plain printing. It stops before a cell whose replacement does
 * more than drop its references (half of a wide glyph, a cluster), and written
 * says how far it came; put that one with lpage_put_over and go on. */
bool lpage_put_text(lpage_screen *screen, size_t row, size_t column, const uint8_t *text, size_t count,
                    const lpage_cell *cell, size_t *written);
/* The same for count ready cells that share a style, hyperlink and protection:
 * single scalars, each of width 2 followed by its tail. It never stops between
 * the two. */
bool lpage_put_cells(lpage_screen *screen, size_t row, size_t column, const lpage_cell *cells, size_t count,
                     size_t *written);
bool lpage_erase(lpage_screen *screen, size_t row, size_t column, size_t count, uint32_t blank_style);
/* lpage_erase confined to its row: a wide glyph wrapped onto column 0 loses
 * its pair but the previous row keeps its spacer head. Ghostty's EL, ED and
 * DECALN clear that way; only ECH and DCH reach back (BMUX-23). */
bool lpage_clear(lpage_screen *screen, size_t row, size_t column, size_t count, uint32_t blank_style);
bool lpage_insert_cells(lpage_screen *screen, size_t row, size_t column, size_t count, uint32_t blank_style);
bool lpage_delete_cells(lpage_screen *screen, size_t row, size_t column, size_t count, uint32_t blank_style);
/* Positive count scrolls up. Only an upward scroll of a region starting at row 0
 * may save history; rows below the region stay put. */
/* Every row, history included, counts as changed: something outside the cells
 * (a palette) changed how all of them look. */
void lpage_touch(lpage_screen *screen);
bool lpage_scroll(lpage_screen *screen, size_t top, size_t bottom, int count,
                  bool save_history, uint32_t blank_style);
size_t lpage_history_count(const lpage_screen *screen);
const lpage_row *lpage_history(const lpage_screen *screen, size_t index);
void lpage_clear_history(lpage_screen *screen);
void lpage_wrap(lpage_screen *screen, size_t row, bool wrapped);
void lpage_continue(lpage_screen *screen, size_t row, bool continued);
/* Cut the wide glyph over a cell in two, or turn the spacer head there into an
 * ordinary cell. Each half becomes a blank that keeps its own style, hyperlink and
 * protection. */
void lpage_split(lpage_screen *screen, size_t row, size_t column);
/* Set a visible row's semantic mark (LP_MARK_*); out-of-range rows and marks
 * are ignored. Changing it bumps the row's revision so replicas resend it. */
void lpage_mark(lpage_screen *screen, size_t row, uint8_t mark);
bool lpage_dirty(const lpage_screen *screen, size_t row);
void lpage_damage_all(lpage_screen *screen);
void lpage_ack_damage(lpage_screen *screen);
lpage_stats lpage_usage(const lpage_screen *screen);
#endif
