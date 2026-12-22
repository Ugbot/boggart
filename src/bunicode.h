/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/unicode/grapheme.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * Width effects follow Ghostty; segmentation is an independent UAX #29 implementation.
 */
#ifndef BOGGART_BUNICODE_H
#define BOGGART_BUNICODE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define BUNICODE_VERSION "16.0.0"
/* Packed table format; kept in sync by tools/genwidth.py. */
#define BU_WIDTH_MASK 3u
#define BU_GCB_SHIFT 2u
#define BU_GCB_MASK 15u
#define BU_INCB_SHIFT 6u
#define BU_INCB_MASK 3u
#define BU_PICTOGRAPHIC (1u << 8)
#define BU_EMOJI_PRESENTATION (1u << 9)
#define BU_EMOJI_VS_BASE (1u << 10)
#define BU_ZERO_IN_GRAPHEME (1u << 11)

enum bunicode_gcb {
  BU_OTHER, BU_CR, BU_LF, BU_CONTROL, BU_EXTEND, BU_ZWJ, BU_RI,
  BU_PREPEND, BU_SPACING_MARK, BU_L, BU_V, BU_T, BU_LV, BU_LVT
};
enum bunicode_incb { BU_INCB_NONE, BU_INCB_CONSONANT, BU_INCB_EXTEND, BU_INCB_LINKER };

/* Zero initialize for start of text; pass each scalar exactly once. Returns
 * whether a boundary precedes cp, including the first scalar. End of text is
 * always a boundary. No buffer, allocation, or limits on cluster length. */
typedef struct {
  uint32_t previous;
  uint16_t properties;
  uint8_t regional_odd, ep_extend, ep_zwj, indic;
  bool started;
} bunicode_grapheme_state;

uint16_t bunicode_properties(uint32_t cp);
/* Scalar width 0/1/2; invalid scalar values measure 1. Ambiguous width is 1. */
int bunicode_width(uint32_t cp);
bool bunicode_grapheme_break(bunicode_grapheme_state *state, uint32_t cp);

typedef enum { BU_WIDTH_IGNORE, BU_WIDTH_UNCHANGED, BU_WIDTH_WIDE, BU_WIDTH_NARROW }
  bunicode_width_effect;
/* Only call after segmentation reports no boundary. Invalid emoji selectors
 * are ignored: a streaming printer must restore its previous break state. */
bunicode_width_effect bunicode_grapheme_width_effect(uint32_t previous, uint32_t cp);
/* First complete cluster in a scalar array; no input mutation. Empty => 0/0.
 * consumes ignored selectors too. This measures terminal cells, not pixels. */
int bunicode_grapheme_width(const uint32_t *cps, size_t length, size_t *consumed);

/* UAX #29 word boundaries (Unicode 16, WB1-WB999). Word_Break lives in a
 * separate byte table (bunicode_word_data.h) because the packed grapheme
 * word above has no room for 19 more classes. */
enum bunicode_wb {
  BU_WB_OTHER, BU_WB_CR, BU_WB_LF, BU_WB_NEWLINE, BU_WB_EXTEND, BU_WB_ZWJ, BU_WB_RI,
  BU_WB_FORMAT, BU_WB_KATAKANA, BU_WB_HEBREW_LETTER, BU_WB_ALETTER, BU_WB_SINGLE_QUOTE,
  BU_WB_DOUBLE_QUOTE, BU_WB_MIDNUMLET, BU_WB_MIDLETTER, BU_WB_MIDNUM, BU_WB_NUMERIC,
  BU_WB_EXTENDNUMLET, BU_WB_WSEGSPACE
};
#define BU_WB_MASK 0x1fu
/* General_Category L* or N*: ideographs and most scripts are WB Other, so
 * Word_Break alone cannot tell a CJK word from punctuation. */
#define BU_WB_ALNUM 0x20u
/* Word_Break class in the low five bits plus BU_WB_ALNUM; invalid => 0. */
uint8_t bunicode_word_properties(uint32_t cp);
/* Next word boundary after start in a scalar array. start must itself be a
 * boundary (0 or an earlier result); returns length at the end of text and
 * start when start >= length. Linear in the segment, no allocation. Invalid
 * scalars are segments of their own, as in grapheme segmentation. */
size_t bunicode_word_next(const uint32_t *cps, size_t length, size_t start);
/* Whether cps[from, to) holds a letter, digit, Katakana or connector such as
 * '_': the segments an editor's word motions stop on, as opposed to spaces,
 * punctuation and emoji. */
bool bunicode_word_like(const uint32_t *cps, size_t from, size_t to);

/* Editor word classes in vim's numbering (vim's utf_class): 0 blank, 1
 * punctuation, 2 word, 3 emoji, and for Hiragana, Katakana, CJK ideographs
 * and Hangul syllables the first scalar of the block (0x3040, 0x30a0,
 * 0x4e00, 0xac00). w/b/e stop wherever the class changes. Built on the
 * Word_Break and L* and N* data above rather than vim's hand-made range table. */
enum { BU_CLASS_BLANK, BU_CLASS_PUNCT, BU_CLASS_WORD, BU_CLASS_EMOJI };
int bunicode_word_class(uint32_t cp);

/* Unicode normalization (UAX #15). Canonical_Combining_Class of a scalar, 0
 * for starters and invalid values. */
typedef enum { BU_NFD, BU_NFC, BU_NFKD, BU_NFKC } bunicode_form;
uint8_t bunicode_ccc(uint32_t cp);
/* The decomposed length of in: enough output for bunicode_normalize in any
 * form of the same compatibility (composition only shortens). SIZE_MAX if it
 * would overflow. */
size_t bunicode_normalize_bound(bunicode_form form, const uint32_t *in, size_t length);
/* Normalize in into out; returns the output length, or SIZE_MAX (writing
 * part of out) when capacity is below the bound. Values that are not scalars
 * pass through as starters. No allocation except a scratch copy for runs of
 * over 32 combining marks. in and out must not overlap. */
size_t bunicode_normalize(bunicode_form form, const uint32_t *in, size_t length, uint32_t *out, size_t capacity);

/* Bidirectional text (UAX #9). Bidi_Class values in the order of UAX #9
 * table 4. */
enum bunicode_bidi_class {
  BU_BIDI_L, BU_BIDI_R, BU_BIDI_AL, BU_BIDI_EN, BU_BIDI_ES, BU_BIDI_ET, BU_BIDI_AN,
  BU_BIDI_CS, BU_BIDI_NSM, BU_BIDI_BN, BU_BIDI_B, BU_BIDI_S, BU_BIDI_WS, BU_BIDI_ON,
  BU_BIDI_LRE, BU_BIDI_LRO, BU_BIDI_RLE, BU_BIDI_RLO, BU_BIDI_PDF,
  BU_BIDI_LRI, BU_BIDI_RLI, BU_BIDI_FSI, BU_BIDI_PDI
};
/* Bidi_Class of a scalar, including the R/AL/ET/BN defaults for unassigned
 * code points; invalid values are L. */
uint8_t bunicode_bidi_class(uint32_t cp);
/* Bidi_Mirroring_Glyph (rule L4), or cp itself when it has none. */
uint32_t bunicode_bidi_mirror(uint32_t cp);
/* Whether a scalar is X9-removed: embeddings, overrides, PDF and BN. Their
 * levels from bunicode_bidi_levels are only a placeholder (the previous
 * character's), so a renderer draws them nowhere. */
bool bunicode_bidi_removed(uint8_t bidi_class);
typedef enum { BU_BIDI_AUTO = -1, BU_BIDI_LTR = 0, BU_BIDI_RTL = 1 } bunicode_bidi_direction;
/* Resolve the embedding level of each of n characters (P1-P3, X1-X10,
 * W1-W7, N0-N2, I1-I2, then L1 treating each paragraph as one line).
 * classes holds each character's Bidi_Class, usually from
 * bunicode_bidi_class, so a caller may override some; cps (may be NULL)
 * supplies the scalars N0 needs to pair brackets. A B character ends a
 * paragraph; with BU_BIDI_AUTO each paragraph takes its own direction from
 * its first strong character (LTR if none). Returns the first paragraph's
 * level, 0 or 1, or -1 when scratch memory cannot be allocated. */
int bunicode_bidi_levels(const uint8_t *classes, const uint32_t *cps, size_t n,
                         bunicode_bidi_direction direction, uint8_t *levels);
/* Rule L2 over one line: order[v] is the logical index drawn at visual
 * position v, left to right. */
void bunicode_bidi_reorder(const uint8_t *levels, size_t n, size_t *order);

/* Decode one scalar. end may be NULL for NUL-terminated input. An invalid or
 * truncated encoding yields U+FFFD and consumes exactly one byte. At an empty
 * bounded input (or a NUL terminator without end), returns p and sets cp to 0. */
const char *bunicode_utf8_next(const char *p, const char *end, uint32_t *cp);
/* Encode a scalar into four available bytes; invalid values become U+FFFD.
 * Returns 0 for NULL output, otherwise 1-4. Embedded NUL is one byte. */
size_t bunicode_utf8_put(uint32_t cp,char *out);
/* Compatibility measurement: sum scalar widths, saturating at INT_MAX.
 * These deliberately do not collapse clusters until the renderers do. */
int bunicode_str_width(const char *s, size_t length);
size_t bunicode_str_take(const char *s, size_t length, int columns, int *used);
#endif
