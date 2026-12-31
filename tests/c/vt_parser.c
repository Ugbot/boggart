#include "lvt.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
typedef struct {
  int type;
  uint32_t codepoint, separators;
  unsigned char final, intermediates[4], data[64];
  uint16_t params[24];
  size_t nparams, nintermediates, length;
} saved_event;
typedef struct { saved_event events[64]; size_t count; } log_events;

/* osc_stream: what arrives for an OSC longer than the parser's buffer. */
typedef struct { size_t puts, ends, prefix; uint8_t last, final; bool prefix_ok; } stream_log;
static void stream(void *context, const lvt_event *event) {
  stream_log *log = context;
  if (event->type == LVT_OSC_PUT) {
    if (!log->puts++) log->prefix_ok = event->length == LVT_OSC_CAPACITY && event->data[0] == '1' && event->data[LVT_OSC_CAPACITY - 1] == 'a';
    log->prefix = event->length; log->last = (uint8_t)event->codepoint;
  } else if (event->type == LVT_OSC_END) { log->ends++; log->final = event->final; }
  else CHECK(event->type == LVT_PRINT || event->type == LVT_ESC || event->type == LVT_EXECUTE);
}
static void record(void *context, const lvt_event *event) {
  log_events *log = context;
  CHECK(log->count < 64);
  saved_event *saved = &log->events[log->count++];
  memset(saved, 0, sizeof *saved);
  saved->type = event->type;
  saved->codepoint = event->codepoint;
  saved->final = event->final;
  saved->separators = event->separators;
  saved->nparams = event->nparams;
  saved->nintermediates = event->nintermediates;
  saved->length = event->length;
  CHECK(event->length <= sizeof saved->data);
  if (event->length) memcpy(saved->data, event->data, event->length);
  if (event->nparams) memcpy(saved->params, event->params, event->nparams * sizeof(uint16_t));
  if (event->nintermediates) memcpy(saved->intermediates, event->intermediates, event->nintermediates);
}
static void text(lvt_parser *p, log_events *log, const char *s) {
  lvt_feed(p, (const unsigned char *)s, strlen(s), record, log);
}
static void start(lvt_parser *p, log_events *log) {
  lvt_init(p); memset(log, 0, sizeof *log);
}

/* Runs stand for the prints they replace: with them undone, a stream gives the
 * same events whole, in pieces, or byte by byte through lvt_next's path. */
typedef struct { uint64_t hash; size_t events, runs; } digest;
static void mix(digest *d, uint64_t v) { d->hash = (d->hash ^ v) * UINT64_C(0x9e3779b97f4a7c15); d->hash ^= d->hash >> 29; }
static void digest_print(digest *d, uint32_t cp) { mix(d, LVT_PRINT); mix(d, cp); d->events++; }
static void digest_event(void *context, const lvt_event *e) {
  digest *d = context;
  if (e->type == LVT_TEXT || e->type == LVT_SCALARS) {
    CHECK(e->length); d->runs++;
    for (size_t i = 0; i < e->length; i++) digest_print(d, e->type == LVT_TEXT ? e->data[i] : e->scalars[i]);
    return;
  }
  if (e->type == LVT_PRINT) { digest_print(d, e->codepoint); return; }
  d->events++; mix(d, e->type); mix(d, e->codepoint); mix(d, e->final); mix(d, e->separators); mix(d, e->nparams); mix(d, e->nintermediates);
  for (size_t i = 0; i < e->nparams; i++) mix(d, e->params[i]);
  for (size_t i = 0; i < e->nintermediates; i++) mix(d, e->intermediates[i]);
  for (size_t i = 0; i < e->length; i++) mix(d, e->data[i]);
}
static void same_parser(const lvt_parser *a, const lvt_parser *b) {
  CHECK(a->state == b->state && a->nparams == b->nparams && a->nintermediates == b->nintermediates);
  CHECK(a->param_acc == b->param_acc && a->param_digits == b->param_digits && a->separators == b->separators);
  CHECK(!memcmp(a->params, b->params, a->nparams * sizeof *a->params) && !memcmp(a->intermediates, b->intermediates, a->nintermediates));
  CHECK(a->utf8_need == b->utf8_need && a->utf8_acc == b->utf8_acc && a->osc_length == b->osc_length);
}
static void runs(void) {
  static const char *const pieces[] = {"plain text, longer than one step of the scan", "a", "~", "\177", " ", "\r\n", "\007", "\033",
    "\033[", "\033[1;31m", "\033[38:2::1:2:3m", "\033[?25", "\033[99999999999;5H", "\033[1\n2m", "\033[ q", "\033[1$", "\033[<3m",
    "\033[1;2;3;4;5;6;7;8;9;10;11;12;13;14;15;16;17;18;19;20;21;22;23;24;25;26m", "\033[;;m", "\033[:::m", "\033[1:2:3H", "\033[1?m", "\033[\0305",
    "\033]0;t\007", "\033P1$r", "\033\\", "\xc3\xa9", "\xe6\x97\xa5\xe6\x9c\xac", "\xf0\x9f\x92\xbb", "\xc2\x9b", "\xc3", "\xe6\x97", "\xf0\x9f\x92",
    "\xed\xa0\x80", "\xe0\x80\x80", "\xf4\x90\x80\x80", "\xff", "\xce\xb1 \xce\xb2 and then some ASCII text \xce\xb3"};
  uint8_t stream[8192]; uint32_t random = 99; size_t seen = 0;
#define NEXT(n) ((random = random * 1664525u + 1013904223u) >> 12) % (uint32_t)(n)
  for (unsigned round = 0; round < 3000; round++) {
    size_t length = 0, count = NEXT(60);
    while (count--) {
      const char *s = pieces[NEXT(sizeof pieces / sizeof *pieces)]; size_t n = strlen(s);
      if (NEXT(8) == 0) n = NEXT(n) + 1;
      memcpy(stream + length, s, n); length += n;
    }
    lvt_parser whole, parts, slow; digest a = {0}, b = {0}, c = {0};
    lvt_init(&whole); lvt_init(&parts); lvt_init(&slow); whole.text_runs = parts.text_runs = true;
    lvt_feed(&whole, stream, length, digest_event, &a);
    size_t most = 1 + NEXT(round & 1 ? 5 : 90);
    for (size_t i = 0, n; i < length; i += n) { n = 1 + NEXT(most); if (n > length - i) n = length - i; lvt_feed(&parts, stream + i, n, digest_event, &b); }
    for (size_t i = 0; i < length; i++) lvt_feed(&slow, stream + i, 1, digest_event, &c);
    CHECK(a.hash == c.hash && a.events == c.events && b.hash == c.hash && b.events == c.events && !c.runs);
    same_parser(&whole, &slow); same_parser(&parts, &slow); seen += a.runs;
  }
  CHECK(seen > 1000);
  /* More digits than their counter holds: 256 of them read as none. */
  for (size_t digits = 254; digits < 260; digits++) {
    lvt_parser whole, slow; digest a = {0}, b = {0}; size_t length = 2 + digits;
    memcpy(stream, "\033[", 2); memset(stream + 2, '1', digits); stream[length++] = 'H';
    lvt_init(&whole); lvt_init(&slow); lvt_feed(&whole, stream, length, digest_event, &a);
    for (size_t i = 0; i < length; i++) lvt_feed(&slow, stream + i, 1, digest_event, &b);
    CHECK(a.hash == b.hash && a.events == 1 && b.events == 1); same_parser(&whole, &slow);
  }
  /* The scan, for every byte that ends it, at every length and alignment. */
  uint8_t bytes[80];
  for (size_t from = 0; from < 9; from++) for (size_t length = 0; length <= 64; length++) for (size_t at = 0; at <= length; at++) {
    static const uint8_t ends[] = {0, 0x1b, 0x1f, 0x7f, 0x80, 0xc3, 0xff};
    for (size_t e = 0; e < sizeof ends; e++) {
      for (size_t i = 0; i < sizeof bytes; i++) bytes[i] = (uint8_t)(0x20 + (i * 31 + length) % 95);
      bytes[from + at] = ends[e];
      CHECK(lvt_text_length(bytes + from, length) == at);
    }
  }
  for (unsigned c = 0; c < 256; c++) { memset(bytes, (int)c, 40); CHECK(lvt_text_length(bytes, 40) == (c >= 0x20 && c < 0x7f ? 40u : 0u)); }
#undef NEXT
}
int main(void) {
  runs();
  lvt_parser p, other;
  log_events log, full, pieces;
  lvt_event actions[3];
  /* Every state must honour cancellation and restart, including string states
   * whose high-byte rules override the common C1 transitions. */
  for (unsigned state = 0; state < LVT_STATE_COUNT; state++) {
    for (unsigned c = 0; c < 256; c++) {
      lvt_effect effect = lvt_transition((lvt_state)state, (uint8_t)c);
      CHECK(effect.state < LVT_STATE_COUNT && effect.action < LVT_ACTION_COUNT);
    }
    CHECK(lvt_transition((lvt_state)state, 0x18).state == LVT_GROUND);
    CHECK(lvt_transition((lvt_state)state, 0x1a).state == LVT_GROUND);
    CHECK(lvt_transition((lvt_state)state, 0x1b).state == LVT_ESCAPE);
    for (unsigned c = 0x80; c < 256; c++) {
      CHECK(lvt_transition(LVT_DCS_PASSTHROUGH, (uint8_t)c).action == LVT_A_PUT);
      CHECK(lvt_transition(LVT_DCS_IGNORE, (uint8_t)c).state == LVT_DCS_IGNORE);
    }
  }
  CHECK(lvt_transition(LVT_CSI_ENTRY, ':').state == LVT_CSI_IGNORE);
  CHECK(lvt_transition(LVT_CSI_PARAM, ':').action == LVT_A_PARAM);
  CHECK(lvt_transition(LVT_OSC_STRING, 7).state == LVT_GROUND);

  start(&p, &log);
  text(&p, &log, "\033(B\033[1;4H\033[38:2::1:2:3m");
  CHECK(log.count == 3 && log.events[0].type == LVT_ESC);
  CHECK(log.events[0].intermediates[0] == '(' && log.events[0].final == 'B');
  CHECK(log.events[1].type == LVT_CSI && log.events[1].nparams == 2);
  CHECK(log.events[1].params[0] == 1 && log.events[1].params[1] == 4);
  CHECK(log.events[2].nparams == 6 && log.events[2].params[2] == 0);
  CHECK(log.events[2].separators == 31);
  text(&p, &log, "\033[1:2H");
  CHECK(log.count == 3); /* Colons only dispatch on SGR. */
  text(&p, &log, "\033[999999999999999999999999m");
  CHECK(log.events[3].params[0] == 65535);
  start(&p, &log);
  text(&p, &log, "\033[");
  for (int i = 0; i < 25; i++) text(&p, &log, "1;");
  text(&p, &log, "mX");
  CHECK(log.count == 1 && log.events[0].codepoint == 'X');

  start(&p, &log);
  text(&p, &log, "\033P1;2q");
  CHECK(log.count == 1 && log.events[0].type == LVT_DCS_HOOK);
  CHECK(log.events[0].params[1] == 2 && log.events[0].final == 'q');
  const unsigned char payload[] = { 0xc3, 0x9c, 0x18 };
  lvt_feed(&p, payload, sizeof payload, record, &log);
  CHECK(log.count == 5 && log.events[1].type == LVT_DCS_PUT);
  CHECK(log.events[2].codepoint == 0x9c && log.events[3].type == LVT_DCS_UNHOOK);
  CHECK(log.events[4].type == LVT_EXECUTE); /* Exit before transition. */
  start(&p, &log);
  text(&p, &log, "\033_abc\033\\");
  CHECK(log.events[0].type == LVT_APC_START && log.events[4].type == LVT_APC_END);
  CHECK(log.events[5].type == LVT_ESC && log.events[5].final == '\\');
  start(&p, &log);
  text(&p, &log, "\033]2;title\007\033]7;cancel\030X");
  CHECK(log.count == 3 && log.events[0].type == LVT_OSC);
  CHECK(log.events[0].length == 7 && memcmp(log.events[0].data, "2;title", 7) == 0);
  CHECK(log.events[1].type == LVT_EXECUTE && log.events[2].codepoint == 'X');
  start(&p, &log);
  text(&p, &log, "\033]");
  for (unsigned i = 0; i <= LVT_OSC_CAPACITY; i++) text(&p, &log, "a");
  text(&p, &log, "\007X");
  CHECK(log.count == 1 && log.events[0].codepoint == 'X');
  /* With osc_stream (BMUX-330) the same string is delivered, not dropped:
   * the buffer as a prefix, every later byte, and the terminator. */
  for (int cancel = 0; cancel < 2; cancel++) {
    stream_log sl = {0}; lvt_init(&p); p.osc_stream = true;
    lvt_feed(&p, (const uint8_t *)"\033]1", 3, stream, &sl);
    for (unsigned i = 1; i < LVT_OSC_CAPACITY + 10; i++) lvt_feed(&p, (const uint8_t *)(i == LVT_OSC_CAPACITY + 9 ? "z" : "a"), 1, stream, &sl);
    lvt_feed(&p, (const uint8_t *)(cancel ? "\030" : "\007"), 1, stream, &sl);
    CHECK(sl.puts == 10 && sl.prefix_ok && sl.prefix == LVT_OSC_CAPACITY && sl.last == 'z');
    CHECK(sl.ends == 1 && sl.final == (cancel ? 0x18 : 0x07) && p.state == LVT_GROUND);
  }

  const unsigned char utf[] = { 'A', 0xc3, 0xa9, 0xe6, 0x97, 0xa5, 0xf0, 0x9f, 0x92, 0xbb };
  start(&p, &full);
  lvt_feed(&p, utf, sizeof utf, record, &full);
  CHECK(full.count == 4 && full.events[1].codepoint == 0xe9);
  CHECK(full.events[2].codepoint == 0x65e5 && full.events[3].codepoint == 0x1f4bb);
  for (size_t chunk = 1; chunk <= sizeof utf; chunk++) {
    start(&p, &pieces);
    for (size_t i = 0; i < sizeof utf; i += chunk) {
      size_t n = sizeof utf - i < chunk ? sizeof utf - i : chunk;
      lvt_feed(&p, utf + i, n, record, &pieces);
    }
    CHECK(memcmp(&full, &pieces, sizeof full) == 0);
  }
  start(&p, &log);
  const unsigned char malformed[] = { 0xc0, 0xaf, 0xed, 0xa0, 0x80, 0xc3, 0x1b, '[', 'H', 'X' };
  lvt_feed(&p, malformed, sizeof malformed, record, &log);
  CHECK(log.count == 8);
  for (size_t i = 0; i < 6; i++) CHECK(log.events[i].codepoint == 0xfffd);
  CHECK(log.events[6].type == LVT_CSI && log.events[7].codepoint == 'X');
  start(&p, &log);
  lvt_feed(&p, utf + 6, 2, record, &log);
  CHECK(log.count == 0);
  lvt_finish(&p, record, &log);
  CHECK(log.count == 1 && log.events[0].codepoint == 0xfffd);

  start(&p, &log); lvt_init(&other);
  text(&p, &log, "\033[31");
  lvt_feed(&other, (const unsigned char *)"hello", 5, NULL, NULL);
  text(&p, &log, "m");
  CHECK(log.count == 1 && log.events[0].params[0] == 31 && other.state == LVT_GROUND);
  /* Exercise every transition with fresh storage and random adversarial input.
   * This also gives sanitizer builds meaningful bounded-buffer coverage. */
  for (unsigned state = 0; state < LVT_STATE_COUNT; state++) {
    for (unsigned c = 0; c < 256; c++) {
      lvt_init(&p); p.state = (lvt_state)state;
      lvt_next(&p, (uint8_t)c, actions);
      CHECK(p.state == lvt_transition((lvt_state)state, (uint8_t)c).state);
    }
  }
  uint32_t random = 42;
  lvt_init(&p);
  for (unsigned i = 0; i < 1000000; i++) {
    random = random * 1664525u + 1013904223u;
    unsigned char c = (unsigned char)(random >> 24);
    lvt_feed(&p, &c, 1, NULL, NULL);
  }
  puts("VT parser: 3584 transitions, ordered events, UTF-8 and overflow checks passed");
  return 0;
}
