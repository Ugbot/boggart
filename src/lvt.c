/* ported from ghostty@05dcf887ef51ea27821f20979493306ec3a19149 src/terminal/Parser.zig
 * Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
 * SPDX-License-Identifier: MIT; see THIRD_PARTY/ghostty-LICENSE.
 * Adaptation: ordered raw OSC events with bounded payload storage; typed OSC
 * dispatch is a separate layer. Over-long OSC strings can stream (osc_stream). UTF-8 decoding uses scalar range checks rather
 * than copying the upstream decoder's third-party DFA tables.
 */
#include "lvt.h"
#include <string.h>
#include "vt_table.h"
#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#define LVT_NEON 1
#elif defined(__SSE2__) || defined(_M_X64)
#include <emmintrin.h>
#define LVT_SSE2 1
#endif

void lvt_init(lvt_parser *p) { memset(p, 0, sizeof *p); }
lvt_effect lvt_transition(lvt_state state, uint8_t byte) {
  if ((unsigned)state >= LVT_STATE_COUNT) return (lvt_effect){ LVT_GROUND, LVT_A_IGNORE };
  unsigned char packed = lvt_table[state][byte];
  return (lvt_effect){ (lvt_state)(packed >> 4), (lvt_action)(packed & 15) };
}
static void clear(lvt_parser *p) {
  p->nintermediates = p->nparams = p->param_digits = 0;
  p->param_acc = 0; p->separators = 0;
}
static void sequence(lvt_parser *p, lvt_event *e, lvt_event_type type, uint8_t final) {
  e->type = type; e->final = final;
  e->intermediates = p->intermediates; e->nintermediates = p->nintermediates;
  e->params = p->params; e->nparams = p->nparams; e->separators = p->separators;
}
static bool finalize(lvt_parser *p) {
  if (p->nparams >= LVT_MAX_PARAMS) return false;
  if (p->param_digits) p->params[p->nparams++] = p->param_acc;
  return true;
}
static void action(lvt_parser *p, lvt_action a, uint8_t c, lvt_event *e) {
  switch (a) {
    case LVT_A_PRINT: e->type = LVT_PRINT; e->codepoint = c; break;
    case LVT_A_EXECUTE: e->type = LVT_EXECUTE; e->codepoint = c; break;
    case LVT_A_COLLECT:
      if (p->nintermediates < LVT_MAX_INTERMEDIATES) p->intermediates[p->nintermediates++] = c;
      break;
    case LVT_A_PARAM:
      if (c == ';' || c == ':') {
        if (p->nparams >= LVT_MAX_PARAMS) break;
        p->params[p->nparams] = p->param_acc;
        if (c == ':') p->separators |= UINT32_C(1) << p->nparams;
        p->nparams++; p->param_acc = 0; p->param_digits = 0;
      } else {
        uint32_t value = (uint32_t)p->param_acc * 10 + c - '0';
        p->param_acc = (uint16_t)(value > UINT16_MAX ? UINT16_MAX : value);
        p->param_digits++; /* Match the pinned parser's bounded digit counter. */
      }
      break;
    case LVT_A_ESC_DISPATCH: sequence(p, e, LVT_ESC, c); break;
    case LVT_A_CSI_DISPATCH:
      if (finalize(p) && (c == 'm' || p->separators == 0)) sequence(p, e, LVT_CSI, c);
      break;
    case LVT_A_PUT: e->type = LVT_DCS_PUT; e->codepoint = c; break;
    case LVT_A_APC_PUT: e->type = LVT_APC_PUT; e->codepoint = c; break;
    case LVT_A_OSC_PUT:
      if (p->osc_length < LVT_OSC_CAPACITY) p->osc[p->osc_length++] = c;
      else {
        p->osc_overflow = true;
        if (p->osc_stream) { e->type = LVT_OSC_PUT; e->codepoint = c; e->data = p->osc; e->length = p->osc_length; }
      }
      break;
    default: break;
  }
}
void lvt_next(lvt_parser *p, uint8_t c, lvt_event events[3]) {
  lvt_effect effect = lvt_transition(p->state, c);
  memset(events, 0, 3 * sizeof *events);
  bool changed = effect.state != p->state;
  if (changed) {
    switch (p->state) {
      case LVT_OSC_STRING:
        if (c != 0x18 && c != 0x1a && !p->osc_overflow && p->osc_length) {
          events[0].type = LVT_OSC; events[0].data = p->osc;
          events[0].length = p->osc_length; events[0].final = c;
        } else if (p->osc_overflow && p->osc_stream) { events[0].type = LVT_OSC_END; events[0].final = c; }
        break;
      case LVT_DCS_PASSTHROUGH: events[0].type = LVT_DCS_UNHOOK; break;
      case LVT_SOS_PM_APC_STRING: events[0].type = LVT_APC_END; break;
      default: break;
    }
  }
  action(p, effect.action, c, &events[1]);
  if (changed) {
    switch (effect.state) {
      case LVT_ESCAPE: case LVT_CSI_ENTRY: case LVT_DCS_ENTRY: clear(p); break;
      case LVT_OSC_STRING: p->osc_length = 0; p->osc_overflow = false; break;
      case LVT_DCS_PASSTHROUGH:
        if (finalize(p)) sequence(p, &events[2], LVT_DCS_HOOK, c);
        break;
      case LVT_SOS_PM_APC_STRING: events[2].type = LVT_APC_START; break;
      default: break;
    }
  }
  p->state = effect.state;
}
#if defined(LVT_NEON) || defined(LVT_SSE2)
static unsigned first_bit(uint64_t x) { /* x != 0 */
#if defined(__GNUC__) || defined(__clang__)
  return (unsigned)__builtin_ctzll(x);
#else
  unsigned n = 0; while (!(x & 1)) { x >>= 1; n++; } return n;
#endif
}
#endif
/* Sixteen bytes a step where the CPU has them, eight in a word elsewhere. Every
 * load stays inside data, so a run may end anywhere in a caller's buffer. */
size_t lvt_text_length(const uint8_t *data, size_t length) {
  size_t i = 0;
#ifdef LVT_NEON
  for (; length - i >= 16; i += 16) {
    uint8x16_t stop = vcgeq_u8(vsubq_u8(vld1q_u8(data + i), vdupq_n_u8(0x20)), vdupq_n_u8(0x5f));
    /* Four bits per byte: AArch64 has no movemask. */
    uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(stop), 4)), 0);
    if (mask) return i + first_bit(mask) / 4;
  }
#elif defined(LVT_SSE2)
  for (; length - i >= 16; i += 16) {
    __m128i v = _mm_loadu_si128((const __m128i *)(const void *)(data + i));
    /* Signed compares: a byte from 0x80 up is negative and fails the first. */
    __m128i ok = _mm_and_si128(_mm_cmpgt_epi8(v, _mm_set1_epi8(0x1f)), _mm_cmplt_epi8(v, _mm_set1_epi8(0x7f)));
    unsigned mask = (unsigned)_mm_movemask_epi8(ok) ^ 0xffffu;
    if (mask) return i + first_bit(mask);
  }
#endif
  const uint64_t ones = UINT64_C(0x0101010101010101), high = ones * 0x80;
  for (; length - i >= 8; i += 8) {
    uint64_t v; memcpy(&v, data + i, 8);
    /* Bit 7 of each byte. A carry out of 0xff can only mark a byte after one
     * that ends the run anyway, and the byte loop below finds the exact end. */
    uint64_t above = v | (v + ones), below = ((v | high) - ones * 0x20) ^ high;
    if ((above | below) & high) break;
  }
  while (i < length && data[i] >= 0x20 && data[i] < 0x7f) i++;
  return i;
}
/* A CSI from the byte after its introducer, without an event per byte: the
 * table and actions of lvt_next, which takes over at the first byte that is not
 * a parameter, a collected byte or the final one. Returns the bytes used and
 * leaves the parser in the state it would have reached byte by byte. */
static size_t csi(lvt_parser *p, const uint8_t *data, size_t length, lvt_event *e) {
  size_t i = 0; unsigned state = LVT_CSI_ENTRY;
  clear(p);
  while (i < length) {
    uint8_t c = data[i];
    unsigned packed = lvt_table[state][c]; lvt_action a = (lvt_action)(packed & 15);
    if (a == LVT_A_PARAM && c <= '9') {
      uint32_t value = p->param_acc; uint8_t digits = p->param_digits;
      do {
        value = value * 10 + c - '0'; if (value > UINT16_MAX) value = UINT16_MAX;
        digits++; c = ++i < length ? data[i] : 0;
      } while (c >= '0' && c <= '9');
      p->param_acc = (uint16_t)value; p->param_digits = digits; state = packed >> 4;
      continue;
    }
    if (a != LVT_A_PARAM && a != LVT_A_COLLECT && a != LVT_A_CSI_DISPATCH) break;
    action(p, a, c, e); state = packed >> 4; i++;
    if (a == LVT_A_CSI_DISPATCH) break;
  }
  p->state = (lvt_state)state; return i;
}
/* One whole valid scalar of two bytes or more. Returns its length, or 0 when it
 * is malformed or cut by the end of the feed: the byte-wise path below knows
 * what to do with those. */
static size_t scalar(const uint8_t *d, size_t length, uint32_t *cp) {
  uint8_t c = d[0];
  if (length < 2 || (d[1] & 0xc0) != 0x80) return 0;
  if (c >= 0xc2 && c <= 0xdf) { *cp = (uint32_t)(c & 31) << 6 | (d[1] & 63); return 2; }
  if (length < 3 || (d[2] & 0xc0) != 0x80) return 0;
  if (c >= 0xe0 && c <= 0xef) {
    *cp = (uint32_t)(c & 15) << 12 | (uint32_t)(d[1] & 63) << 6 | (d[2] & 63);
    return *cp >= 0x800 && (*cp < 0xd800 || *cp > 0xdfff) ? 3 : 0;
  }
  if (length < 4 || (d[3] & 0xc0) != 0x80 || c < 0xf0 || c > 0xf4) return 0;
  *cp = (uint32_t)(c & 7) << 18 | (uint32_t)(d[1] & 63) << 12 | (uint32_t)(d[2] & 63) << 6 | (d[3] & 63);
  return *cp >= 0x10000 && *cp <= 0x10ffff ? 4 : 0;
}
/* Whole valid scalars from data[0] >= 0x80 on, with the ASCII between them until
 * a stretch long enough to go faster as LVT_TEXT. Returns the bytes used. */
#define SCALARS 64
static size_t scalars(const uint8_t *data, size_t length, lvt_emit emit, void *context) {
  uint32_t cps[SCALARS + 8]; size_t i = 0, count = 0;
  while (i < length && count < SCALARS) {
    if (data[i] >= 0x80) {
      uint32_t cp; size_t n = scalar(data + i, length - i, &cp);
      if (!n) break;
      i += n; if (cp > 0x9f) cps[count++] = cp;
    } else {
      size_t n = lvt_text_length(data + i, length - i < 8 ? length - i : 8);
      if (!n || n == 8) break;
      while (n--) cps[count++] = data[i++];
    }
  }
  if (count) { lvt_event e = {0}; e.type = LVT_SCALARS; e.scalars = cps; e.length = count; emit(context, &e); }
  return i;
}
static void print(lvt_emit emit, void *context, uint32_t cp) {
  if (emit) { lvt_event e = {0}; e.type = LVT_PRINT; e.codepoint = cp; emit(context, &e); }
}
void lvt_feed(lvt_parser *p, const uint8_t *data, size_t length, lvt_emit emit, void *context) {
  for (size_t i = 0; i < length; i++) {
    uint8_t c = data[i];
    if (p->state == LVT_GROUND) {
      if (c < 0x80 && !p->utf8_need && emit) {
        if (c >= 0x20 && c < 0x7f && p->text_runs) {
          lvt_event e = {0}; e.type = LVT_TEXT; e.data = data + i;
          e.length = lvt_text_length(data + i, length - i);
          i += e.length - 1; emit(context, &e); continue;
        }
        /* In ground every C0 but ESC executes and stays there. */
        if (c < 0x20 && c != 0x1b) {
          lvt_event e = {0}; e.type = LVT_EXECUTE; e.codepoint = c; emit(context, &e); continue;
        }
        if (c == 0x1b && length - i > 2 && data[i + 1] == '[') {
          lvt_event e = {0}; i += 1 + csi(p, data + i + 2, length - i - 2, &e);
          if (e.type != LVT_NONE) emit(context, &e);
          continue;
        }
      }
      if (p->utf8_need) {
        if (c >= p->utf8_low && c <= p->utf8_high) {
          p->utf8_acc = (p->utf8_acc << 6) | (c & 63);
          p->utf8_low = 0x80; p->utf8_high = 0xbf;
          /* A C1 control that arrives UTF-8 encoded (U+0080..U+009F) is
           * dropped, as xterm and Ghostty do: it is neither a control nor a
           * glyph, and printing it would put an invisible cell on screen. */
          if (--p->utf8_need == 0) {
            if (p->utf8_acc < 0x80 || p->utf8_acc > 0x9f) print(emit, context, p->utf8_acc);
            p->utf8_acc = 0;
          }
          continue;
        }
        /* Reject without consuming the offending byte: ESC/C0 must still
         * reach the state machine when a producer truncates a UTF-8 scalar. */
        p->utf8_need = 0; p->utf8_acc = 0; print(emit, context, 0xfffd);
      }
      if (c >= 0x80) {
        p->utf8_low = 0x80; p->utf8_high = 0xbf;
        if (emit && p->text_runs) {
          size_t n = scalars(data + i, length - i, emit, context);
          if (n) { i += n - 1; continue; }
        }
        if (c >= 0xc2 && c <= 0xdf) { p->utf8_need = 1; p->utf8_acc = c & 31; }
        else if (c >= 0xe0 && c <= 0xef) {
          p->utf8_need = 2; p->utf8_acc = c & 15;
          if (c == 0xe0) p->utf8_low = 0xa0;
          if (c == 0xed) p->utf8_high = 0x9f;
        } else if (c >= 0xf0 && c <= 0xf4) {
          p->utf8_need = 3; p->utf8_acc = c & 7;
          if (c == 0xf0) p->utf8_low = 0x90;
          if (c == 0xf4) p->utf8_high = 0x8f;
        } else print(emit, context, 0xfffd);
        continue;
      }
      if (c >= 0x20 && c < 0x7f) { print(emit, context, c); continue; }
      if (c == 0x7f) continue; /* Ground DEL is ignored by UTF-8 terminals. */
    }
    lvt_event events[3]; lvt_next(p, c, events);
    if (emit) for (int j = 0; j < 3; j++) if (events[j].type != LVT_NONE) emit(context, &events[j]);
  }
}
void lvt_finish(lvt_parser *p, lvt_emit emit, void *context) {
  if (p->utf8_need) { p->utf8_need = 0; p->utf8_acc = 0; print(emit, context, 0xfffd); }
}
