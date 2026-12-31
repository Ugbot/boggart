/* lvoice.c -- native voice input: whisper.cpp transcription (+ miniaudio capture).
 *
 * "Speak and/or type." This module is the shared core behind voice dictation in
 * both front ends (the cTUI and the studio): mic capture and speech-to-text both
 * happen in-process, so there is no external `whisper` binary, no HTTP server,
 * and no temp-file round trip. The Lua surfaces call the same `voice` global and
 * insert recognised text at the cursor as the user speaks -- the box stays
 * keyboard-editable throughout (see lua/tui.lua / studio agentview.lua).
 *
 * ----------------------------------------------------------------------------
 * BUILD GUARD
 * ----------------------------------------------------------------------------
 * The whole audio stack (whisper.cpp + GGML + miniaudio) is heavy, so it is
 * opt-in behind the CMake option BOGGART_VOICE (default OFF). This translation
 * unit is ALWAYS compiled into both binaries; only the code that touches whisper
 * and miniaudio is #ifdef BOGGART_VOICE. Built without it, `voice` still exists
 * as a global -- voice.built()==false and voice.available()==false -- so the
 * front ends can hide the affordance and /voice can say how to turn it on. That
 * keeps the default build and CI free of the dependency.
 *
 * ----------------------------------------------------------------------------
 * THREADING (phase 2, capture + streaming)
 * ----------------------------------------------------------------------------
 * miniaudio's capture callback runs on its own high-priority audio thread and
 * appends PCM to a preallocated, mutex-guarded buffer (cap_mtx); a dedicated
 * transcription thread snapshots that buffer under the same mutex, runs
 * whisper over the audio not yet committed, and hands transcript deltas
 * back to the main lua_State through a uv_async bound to the main loop -- the
 * exact discipline src/lworker.c uses for worker output. Nothing off the main
 * thread ever touches a lua_State.
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <math.h>
#include <ctype.h>

#include "lua.h"
#include "lauxlib.h"

#ifdef BOGGART_VOICE
#include "whisper.h"
#include "miniaudio.h"
#include "uv.h"
/* The main loop belongs to luv (src/vendor/luv). The transcription thread hands
 * transcript deltas back to the main lua_State through a uv_async on this loop,
 * exactly as src/lworker.c delivers worker output. */
extern uv_loop_t *luv_loop(lua_State *L);
#endif

/* whisper wants 16 kHz mono f32 PCM. These are the canonical capture params
 * too, so keep them in one place. */
#define VOICE_SAMPLE_RATE 16000
#define VOICE_CHANNELS    1

/* ---- model resolution ------------------------------------------------------
 * Policy stays tiny and lives here so `voice.available()` is a single call the
 * UI can make cheaply: $BOGGART_WHISPER_MODEL wins, else the default drop point
 * ~/.boggart/models/ggml-base.en.bin. We deliberately do NOT bundle the weights
 * (~142 MB); voice.model_path() names the expected file so a /voice download can
 * fetch it and doctor can point at it. */

/* The home directory, POSIX ($HOME) and Windows (%USERPROFILE%). Mirrors the
 * fallback order in src/lsys.c without pulling that TU in. */
static const char *voice_home(void) {
  const char *h = getenv("HOME");
  if (h && *h) return h;
#ifdef _WIN32
  h = getenv("USERPROFILE");
  if (h && *h) return h;
#endif
  return NULL;
}

/* Write the resolved model path into buf (cap bytes). Returns 1 if a path was
 * produced (whether or not the file exists), 0 if even a candidate can't be
 * formed (no HOME and no override). */
static int voice_model_path(char *buf, size_t cap) {
  const char *env = getenv("BOGGART_WHISPER_MODEL");
  if (env && *env) { snprintf(buf, cap, "%s", env); return 1; }
  const char *home = voice_home();
  if (!home) return 0;
  snprintf(buf, cap, "%s/.boggart/models/ggml-base.en.bin", home);
  return 1;
}

static int file_readable(const char *path) {
  FILE *f = fopen(path, "rb");
  if (!f) return 0;
  fclose(f);
  return 1;
}

/* voice.model_path() -> string | nil
 * The path voice looks for the model at (env override or the default drop
 * point). nil only when no home directory can be determined. */
static int l_model_path(lua_State *L) {
  char path[1024];
  if (!voice_model_path(path, sizeof path)) { lua_pushnil(L); return 1; }
  lua_pushstring(L, path);
  return 1;
}

/* voice.built() -> bool -- was this binary compiled with BOGGART_VOICE? */
static int l_built(lua_State *L) {
#ifdef BOGGART_VOICE
  lua_pushboolean(L, 1);
#else
  lua_pushboolean(L, 0);
#endif
  return 1;
}

/* voice.available() -> bool -- built AND the model file is present. (Device
 * presence is checked lazily at voice.start; transcribe_wav needs no device.) */
static int l_available(lua_State *L) {
#ifdef BOGGART_VOICE
  char path[1024];
  lua_pushboolean(L, voice_model_path(path, sizeof path) && file_readable(path));
#else
  lua_pushboolean(L, 0);
#endif
  return 1;
}

/* ---- utterance chunking (always compiled) ---------------------------------
 * Live dictation keeps the audio not yet committed in one preallocated buffer
 * and re-runs whisper over it as it grows. Re-decoding everything heard so far
 * makes each pass cost more than the last, so text is committed as soon as it
 * has settled, and only the tail after it is decoded again:
 *
 *   - Segment commits. Each partial pass returns whisper's segments with their
 *     timestamps. Every segment but the last that ended at least `settle`
 *     samples before the end of the audio is finished speech: its text is
 *     committed and its audio dropped, cut at the quietest frame between it
 *     and the next segment so no word is split. A pass therefore covers the
 *     current sentence plus the settle margin, however long dictation runs.
 *   - Pause commits, the fallback for speech that whisper keeps as one long
 *     segment. Once the buffer reaches commit_at the thread recognises the
 *     audio up to the quietest moment in the last few seconds, keeps that text
 *     and shifts the rest down, so a pass never exceeds one whisper window.
 *
 * Audio is only dropped when recognition falls a whole buffer behind the mic;
 * that is counted, and the front end is told, never silent.
 *
 * This part has no whisper or miniaudio in it, so the default build can test
 * it: voice._chunk_selftest drives the same code with a synthetic signal and
 * a fake recogniser. */

/* 120 s bounds the buffer at ~7.7 MB so the audio callback never allocates. */
#define VOICE_MAX_SECONDS 120
#define VOICE_MAX_SAMPLES ((size_t)VOICE_SAMPLE_RATE * VOICE_MAX_SECONDS)
/* Under whisper's 30 s window, so a partial pass is a single window. */
#define VOICE_COMMIT_SECONDS 25
/* A segment that ended this long before the newest audio will not change on
 * the next pass: whisper has heard what follows it. */
#define VOICE_SETTLE_MS 2000
#define VOICE_CUT_SEARCH ((size_t)VOICE_SAMPLE_RATE * 4)  /* look for a pause in the last 4 s */
#define VOICE_CUT_FRAME  ((size_t)VOICE_SAMPLE_RATE / 50) /* 20 ms energy frames */
/* Whisper's segment edges are approximate; look this far either side of one
 * for the pause to cut in. */
#define VOICE_EDGE_SLACK ((size_t)VOICE_SAMPLE_RATE / 5)
#define VOICE_MAX_SEGS 64

/* One recognised segment: malloc'd text and its span in the samples that were
 * recognised. */
typedef struct {
  char  *text;
  size_t start, end;
} vseg;

typedef struct vchunk vchunk;
struct vchunk {
  float  *buf;              /* audio not yet committed; cap samples, preallocated */
  size_t  len, cap;
  size_t  dropped;          /* samples lost because buf was full */
  size_t  base;             /* samples committed (and removed) before buf[0] */
  float  *snap;             /* the recogniser's private copy, cap samples */
  char   *committed;        /* text of the committed chunks, or NULL */
  size_t  clen;
  size_t  commit_at;        /* pause-commit once len reaches this; 0 = never */
  size_t  settle;           /* segment-commit margin in samples; 0 = never */
  void  (*lock)(vchunk *);
  void  (*unlock)(vchunk *);
  /* Recognise pcm[0..n) into at most max segments, in order. Returns the
   * count (texts are malloc'd, the caller frees them), or -1 on failure. */
  int   (*recognize)(vchunk *, const float *pcm, size_t n, vseg *segs, int max);
  void   *ud;
};

/* The capture side; the caller holds the lock. Never allocates. */
static void vchunk_append(vchunk *c, const float *src, size_t n) {
  size_t room = c->cap - c->len;
  size_t take = n < room ? n : room;
  if (take) {
    memcpy(c->buf + c->len, src, take * sizeof(float));
    c->len += take;
  }
  c->dropped += n - take;
}

/* Copy the pending audio into c->snap; returns its length and the drop count. */
static size_t vchunk_snapshot(vchunk *c, size_t *dropped) {
  c->lock(c);
  size_t n = c->len;
  if (n) memcpy(c->snap, c->buf, n * sizeof(float));
  if (dropped) *dropped = c->dropped;
  c->unlock(c);
  return n;
}

/* The middle of the quietest 20 ms frame in pcm[from..to). */
static size_t vchunk_quietest(const float *pcm, size_t from, size_t to) {
  if (to < from + VOICE_CUT_FRAME) return to;
  size_t best = to - VOICE_CUT_FRAME;
  double best_e = -1.0;
  for (size_t at = from; at + VOICE_CUT_FRAME <= to; at += VOICE_CUT_FRAME) {
    double e = 0.0;
    for (size_t i = at; i < at + VOICE_CUT_FRAME; i++) e += (double)pcm[i] * pcm[i];
    if (best_e < 0.0 || e < best_e) { best_e = e; best = at; }
  }
  return best + VOICE_CUT_FRAME / 2;
}

/* Where to cut pcm[0..n) for a pause commit: the quietest frame in the last
 * VOICE_CUT_SEARCH samples. Speech pauses between words often enough that
 * 4 s nearly always holds one; if it does not, the quietest frame still
 * splits a syllable rather than the middle of a loud vowel. */
static size_t vchunk_cut_point(const float *pcm, size_t n) {
  if (n < 2 * VOICE_CUT_FRAME) return n;
  size_t from = n > VOICE_CUT_SEARCH ? n - VOICE_CUT_SEARCH : n / 2;
  return vchunk_quietest(pcm, from, n);
}

/* Glue two pieces of transcript with one space between them. malloc'd. */
static char *vchunk_join(const char *a, const char *b) {
  if (!a) a = "";
  if (!b) b = "";
  while (*b == ' ') b++;
  size_t la = strlen(a), lb = strlen(b);
  int sep = la && lb && a[la - 1] != ' ';
  char *out = (char *)malloc(la + (size_t)sep + lb + 1);
  if (!out) return NULL;
  memcpy(out, a, la);
  if (sep) out[la] = ' ';
  memcpy(out + la + (size_t)sep, b, lb + 1);
  return out;
}

/* `head` followed by the text of segs[from..to). malloc'd. */
static char *vsegs_join(const char *head, const vseg *segs, int from, int to) {
  char *out = vchunk_join(head, "");
  for (int i = from; out && i < to; i++) {
    char *next = vchunk_join(out, segs[i].text);
    free(out);
    out = next;
  }
  return out;
}

static void vsegs_free(vseg *segs, int k) {
  for (int i = 0; i < k; i++) { free(segs[i].text); segs[i].text = NULL; }
}

/* Text for c->snap[0..n), or NULL if recognition failed. malloc'd. */
static char *vchunk_text(vchunk *c, size_t n) {
  vseg segs[VOICE_MAX_SEGS];
  int k = c->recognize(c, c->snap, n, segs, VOICE_MAX_SEGS);
  if (k < 0) return NULL;
  char *text = vsegs_join("", segs, 0, k);
  vsegs_free(segs, k);
  return text;
}

/* Add `text` to the committed transcript and drop buf[0..cut). Only this
 * thread removes audio, and capture only appends, so buf[0..cut) is still
 * what was snapshotted. Returns 0 if the text could not be kept. */
static int vchunk_take(vchunk *c, char *joined, size_t cut) {
  if (!joined) return 0;
  free(c->committed);
  c->committed = joined;
  c->clen = strlen(joined);
  c->lock(c);
  memmove(c->buf, c->buf + cut, (c->len - cut) * sizeof(float));
  c->len -= cut;
  c->unlock(c);
  c->base += cut;
  return 1;
}

/* With n samples in c->snap (n >= commit_at), recognise a prefix ending at a
 * pause and commit it. Returns the samples committed, or 0 if recognition
 * failed (the audio stays for the next try). */
static size_t vchunk_commit(vchunk *c, size_t n) {
  size_t cut = vchunk_cut_point(c->snap, n);
  char *text = vchunk_text(c, cut);
  if (!text) return 0;
  char *joined = vchunk_join(c->committed, text);
  free(text);
  return vchunk_take(c, joined, cut) ? cut : 0;
}

/* One partial pass over c->snap[0..n): recognise it, commit the segments that
 * have settled, and return the whole transcript so far (committed text plus
 * the still-open tail), malloc'd, or NULL if recognition failed. *cut is set
 * to the samples committed, which the caller's buffer positions shift by. */
static char *vchunk_pass(vchunk *c, size_t n, size_t *cut) {
  *cut = 0;
  vseg segs[VOICE_MAX_SEGS];
  int k = c->recognize(c, c->snap, n, segs, VOICE_MAX_SEGS);
  if (k < 0) return NULL;
  /* The last segment is never settled: the speaker may still be in it. */
  int keep = 0;
  if (c->settle)
    while (keep < k - 1 && segs[keep].end + c->settle <= n) keep++;
  if (keep) {
    /* Cut in the quietest frame between the last kept segment and the next,
     * widened a little because whisper's edges are approximate. */
    size_t lo = segs[keep - 1].end, hi = segs[keep].start;
    if (hi < lo) { size_t t = lo; lo = hi; hi = t; }
    lo = lo > VOICE_EDGE_SLACK ? lo - VOICE_EDGE_SLACK : 0;
    hi = hi + VOICE_EDGE_SLACK < n ? hi + VOICE_EDGE_SLACK : n;
    size_t at = vchunk_quietest(c->snap, lo, hi);
    char *joined = vsegs_join(c->committed, segs, 0, keep);
    if (at > 0 && vchunk_take(c, joined, at)) *cut = at;
    else { free(joined); keep = 0; }
  }
  char *text = vsegs_join(c->committed, segs, keep, k);
  vsegs_free(segs, k);
  return text;
}

static void vchunk_reset(vchunk *c) {
  c->len = 0;
  c->dropped = 0;
  c->base = 0;
  free(c->committed);
  c->committed = NULL;
  c->clen = 0;
}

/* ---- voice._chunk_selftest -------------------------------------------------
 * Feeds `seconds` of synthetic speech -- 0.9 s tone bursts with 0.3 s gaps --
 * through vchunk in 10 ms blocks, with a tick of the transcription loop every
 * `tick_ms`, the way the audio and transcription threads interleave. The
 * recogniser is fake: it reports one segment per burst it hears, whose text
 * is that burst's number counted from the start of dictation, so the final
 * text says whether every burst was transcribed exactly once and in order.
 * Returns { fed, dropped, commits, loud_cuts, passes, max_pass, text };
 * max_pass is the most samples one partial pass decoded. commit_s = 0 turns
 * all chunking off, to show the old cap; settle_ms = 0 leaves only pause
 * commits. */
#define ST_PERIOD ((size_t)VOICE_SAMPLE_RATE * 12 / 10)
#define ST_BURST  ((size_t)VOICE_SAMPLE_RATE * 9 / 10)

typedef struct {
  int    commits;
  int    loud_cuts;
  int    passes;
  size_t max_pass;
} vselftest;

static void st_nolock(vchunk *c) { (void)c; }

static int st_loud_at(size_t at) { return (at % ST_PERIOD) < ST_BURST; }

static int st_recognize(vchunk *c, const float *pcm, size_t n, vseg *segs, int max) {
  int k = 0;
  size_t i = 0;
  while (i < n && k < max) {
    while (i < n && pcm[i] == 0.0f) i++;
    if (i >= n) break;
    size_t start = i;
    while (i < n && pcm[i] != 0.0f) i++;
    /* a tone crosses zero, so a burst's run may break on a zero sample; join
     * runs closer than a frame */
    while (i < n) {
      size_t j = i;
      while (j < n && pcm[j] == 0.0f && j - i < VOICE_CUT_FRAME) j++;
      if (j < n && pcm[j] != 0.0f && j - i < VOICE_CUT_FRAME) {
        i = j;
        while (i < n && pcm[i] != 0.0f) i++;
      } else break;
    }
    char num[32];
    snprintf(num, sizeof num, "%zu", (c->base + start) / ST_PERIOD);
    segs[k].text = vchunk_join("", num);
    segs[k].start = start;
    segs[k].end = i;
    k++;
  }
  return k;
}

static int l_chunk_selftest(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_getfield(L, 1, "seconds");   double seconds  = luaL_optnumber(L, -1, 300); lua_pop(L, 1);
  lua_getfield(L, 1, "commit_s");  double commit_s = luaL_optnumber(L, -1, VOICE_COMMIT_SECONDS); lua_pop(L, 1);
  lua_getfield(L, 1, "settle_ms"); lua_Integer settle_ms = luaL_optinteger(L, -1, VOICE_SETTLE_MS); lua_pop(L, 1);
  lua_getfield(L, 1, "tick_ms");   lua_Integer tick_ms = luaL_optinteger(L, -1, 500); lua_pop(L, 1);
  if (seconds <= 0 || seconds > 3600 || tick_ms <= 0 || settle_ms < 0)
    return luaL_error(L, "bad selftest arguments");

  vselftest t = {0};
  vchunk c = {0};
  c.cap = VOICE_MAX_SAMPLES;
  c.buf = (float *)malloc(c.cap * sizeof(float));
  c.snap = (float *)malloc(c.cap * sizeof(float));
  if (!c.buf || !c.snap) { free(c.buf); free(c.snap); return luaL_error(L, "out of memory"); }
  c.commit_at = (size_t)(commit_s * VOICE_SAMPLE_RATE);
  c.settle = c.commit_at ? (size_t)settle_ms * (VOICE_SAMPLE_RATE / 1000) : 0;
  c.lock = c.unlock = st_nolock;
  c.recognize = st_recognize;
  c.ud = &t;

  const size_t block = VOICE_SAMPLE_RATE / 100;
  const size_t total = (size_t)(seconds * VOICE_SAMPLE_RATE);
  const size_t tick = (size_t)tick_ms * (VOICE_SAMPLE_RATE / 1000);
  float pcm[VOICE_SAMPLE_RATE / 100];
  size_t fed = 0, since_tick = 0;
  while (fed < total) {
    size_t n = total - fed < block ? total - fed : block;
    for (size_t i = 0; i < n; i++) {
      size_t at = fed + i;
      pcm[i] = st_loud_at(at) ? (float)(0.3 * sin(2.0 * 3.14159265358979 * 220.0 * (double)at / VOICE_SAMPLE_RATE))
                              : 0.0f;
    }
    vchunk_append(&c, pcm, n);
    fed += n;
    since_tick += n;
    if (since_tick < tick) continue;
    since_tick = 0;
    /* the same order as transcribe_thread: pause commit first, then a pass */
    size_t have = vchunk_snapshot(&c, NULL);
    size_t was = c.base;
    if (c.commit_at && have >= c.commit_at && vchunk_commit(&c, have)) {
      t.commits++;
      have = vchunk_snapshot(&c, NULL);
    }
    if (have) {
      size_t cut = 0;
      t.passes++;
      if (have > t.max_pass) t.max_pass = have;
      free(vchunk_pass(&c, have, &cut));
      if (cut) t.commits++;
    }
    if (c.base != was && st_loud_at(c.base)) t.loud_cuts++;
  }
  /* the final pass covers what is left */
  size_t rest = vchunk_snapshot(&c, NULL);
  char *tail = rest ? vchunk_text(&c, rest) : NULL;
  char *text = vchunk_join(c.committed, tail);
  free(tail);

  lua_createtable(L, 0, 7);
  lua_pushinteger(L, (lua_Integer)fed);          lua_setfield(L, -2, "fed");
  lua_pushinteger(L, (lua_Integer)c.dropped);    lua_setfield(L, -2, "dropped");
  lua_pushinteger(L, t.commits);                 lua_setfield(L, -2, "commits");
  lua_pushinteger(L, t.loud_cuts);               lua_setfield(L, -2, "loud_cuts");
  lua_pushinteger(L, t.passes);                  lua_setfield(L, -2, "passes");
  lua_pushinteger(L, (lua_Integer)t.max_pass);   lua_setfield(L, -2, "max_pass");
  lua_pushstring(L, text ? text : "");           lua_setfield(L, -2, "text");
  free(text);
  vchunk_reset(&c);
  free(c.buf);
  free(c.snap);
  return 1;
}

/* ---- capture devices (matching is always compiled) -------------------------
 * voice.start{device=...} and $BOGGART_VOICE_DEVICE name an input by its
 * exact name, by its 1-based position in voice.devices(), or by a
 * case-insensitive part of its name that only one device contains -- so
 * "blackhole" finds "BlackHole 2ch" without the user copying the full name. */

static int ci_contains(const char *hay, const char *needle) {
  size_t nl = strlen(needle);
  if (nl == 0) return 0;
  for (; *hay; hay++) {
    size_t i = 0;
    while (i < nl && hay[i] &&
           tolower((unsigned char)hay[i]) == tolower((unsigned char)needle[i])) i++;
    if (i == nl) return 1;
  }
  return 0;
}

/* Index into names[0..n) for `want`; -1 when nothing matches, -2 when a
 * partial name matches more than one device. */
static int voice_pick_device(const char *const *names, int n, const char *want) {
  if (!want || !*want) return -1;
  for (int i = 0; i < n; i++) if (strcmp(names[i], want) == 0) return i;
  char *end = NULL;
  long pos = strtol(want, &end, 10);
  if (end && *end == '\0' && end != want) return (pos >= 1 && pos <= n) ? (int)pos - 1 : -1;
  int found = -1;
  for (int i = 0; i < n; i++) {
    if (!ci_contains(names[i], want)) continue;
    if (found >= 0) return -2;
    found = i;
  }
  return found;
}

/* The error for a device that could not be chosen, on the Lua stack. */
static int push_device_error(lua_State *L, int why, const char *want) {
  lua_pushnil(L);
  if (why == -2)
    lua_pushfstring(L, "voice: '%s' matches more than one input device; voice.devices() lists them", want);
  else
    lua_pushfstring(L, "voice: no input device matches '%s'; voice.devices() lists them", want);
  return 2;
}

/* voice._pick_device(names, want) -> index | nil, err -- the matcher alone,
 * so the default build can test it without an audio stack. */
static int l_pick_device(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  const char *want = luaL_checkstring(L, 2);
  int n = (int)lua_rawlen(L, 1);
  if (n > 256) n = 256;
  const char *names[256];
  for (int i = 0; i < n; i++) {
    lua_rawgeti(L, 1, i + 1);
    names[i] = lua_isstring(L, -1) ? lua_tostring(L, -1) : "";
    lua_pop(L, 1);   /* the table still holds the string */
  }
  int i = voice_pick_device(names, n, want);
  if (i < 0) return push_device_error(L, i, want);
  lua_pushinteger(L, i + 1);
  return 1;
}
/* ---- capture sources (always compiled) --------------------------------------
 * voice.start{source=...} records the microphone ("mic", the default) or what
 * the speakers play ("system"): a call, a video, a meeting in the browser.
 * System audio has no device to pick: it is a tap on the output mix
 * (src/voice_systap_mac.m on macOS 14.2+) or WASAPI loopback on Windows. */
enum { VOICE_SRC_MIC = 0, VOICE_SRC_SYSTEM = 1 };

static int voice_parse_source(const char *s) {
  if (!s || !*s || strcmp(s, "mic") == 0) return VOICE_SRC_MIC;
  if (strcmp(s, "system") == 0) return VOICE_SRC_SYSTEM;
  return -1;
}

#if defined(BOGGART_VOICE) && defined(BOGGART_SYSTAP)
#include "voice_systap.h"
#endif

/* NULL when system audio can be captured in this build on this machine,
 * else why not. Permission is not known until capture starts. */
static const char *voice_system_unsupported(void) {
#if !defined(BOGGART_VOICE)
  return "voice support not built (configure with -DBOGGART_VOICE=ON)";
#elif defined(BOGGART_SYSTAP)
  return boggart_systap_unsupported();
#elif defined(_WIN32)
  return NULL;
#else
  return "system audio capture is not supported on this platform yet (macOS 14.2+ and Windows only)";
#endif
}

/* ---- streaming resampler (always compiled) ----------------------------------
 * The microphone is opened at 16 kHz mono and miniaudio converts, but system
 * audio arrives at the output device's own rate (44.1 or 48 kHz, stereo) in
 * blocks of whatever size Core Audio chooses. This turns it into whisper's
 * 16 kHz mono on the IO thread: down-mix by averaging channels, then linear
 * interpolation, carrying the last frame and the fractional position across
 * blocks so block boundaries leave no clicks or gaps. Never allocates. */
typedef struct {
  double step;      /* input frames per output sample */
  double pos;       /* next output's position, in frames from the block start */
  float  prev;      /* the previous block's last mono frame (position -1) */
} vresamp;

static void vresamp_init(vresamp *r, double in_rate) {
  r->step = in_rate / (double)VOICE_SAMPLE_RATE;
  r->pos = 0.0;
  r->prev = 0.0f;
}

static float vresamp_frame(const vresamp *r, const float *in, uint32_t ch, long i) {
  if (i < 0) return r->prev;
  const float *f = in + (size_t)i * ch;
  float s = 0.0f;
  for (uint32_t c = 0; c < ch; c++) s += f[c];
  return ch > 1 ? s / (float)ch : s;
}

/* Convert `frames` interleaved frames; writes at most `cap` samples to out
 * and returns how many. An output sample needs the frame after it, so one
 * that falls in the last frame waits for the next block. */
static size_t vresamp_push(vresamp *r, const float *in, uint32_t frames, uint32_t ch,
                           float *out, size_t cap) {
  if (frames == 0 || ch == 0) return 0;
  size_t n = 0;
  while (n < cap && r->pos < (double)(frames - 1)) {
    double fl = floor(r->pos);
    long i0 = (long)fl;
    float a = vresamp_frame(r, in, ch, i0), b = vresamp_frame(r, in, ch, i0 + 1);
    out[n++] = a + (float)(r->pos - fl) * (b - a);
    r->pos += r->step;
  }
  r->pos -= (double)frames;
  r->prev = vresamp_frame(r, in, ch, (long)frames - 1);
  return n;
}

/* voice._resample_selftest{rate=, channels=, seconds=, freq=}
 * Streams a sine (the same on every channel) through vresamp in irregular
 * blocks of 1..1024 frames, as Core Audio delivers them, and compares the
 * output to the same sine sampled at 16 kHz. Returns { fed, out, expected,
 * max_err }: out == expected says nothing was lost or doubled at a block
 * boundary, and max_err that the waveform survived. */
static int l_resample_selftest(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_getfield(L, 1, "rate");     double rate    = luaL_optnumber(L, -1, 48000); lua_pop(L, 1);
  lua_getfield(L, 1, "channels"); lua_Integer ch = luaL_optinteger(L, -1, 2);    lua_pop(L, 1);
  lua_getfield(L, 1, "seconds");  double seconds = luaL_optnumber(L, -1, 2);     lua_pop(L, 1);
  lua_getfield(L, 1, "freq");     double freq    = luaL_optnumber(L, -1, 440);   lua_pop(L, 1);
  if (rate < 8000 || rate > 192000 || ch < 1 || ch > 8 || seconds <= 0 || seconds > 60)
    return luaL_error(L, "bad selftest arguments");

  vresamp r;
  vresamp_init(&r, rate);
  const double tau = 2.0 * 3.14159265358979323846;
  const size_t total = (size_t)(seconds * rate);
  float in[1024 * 8], out[4096];
  size_t fed = 0, made = 0;
  double max_err = 0.0;
  unsigned lcg = 12345u;
  while (fed < total) {
    lcg = lcg * 1103515245u + 12345u;
    size_t n = 1 + (lcg >> 16) % 1024;
    if (n > total - fed) n = total - fed;
    for (size_t i = 0; i < n; i++) {
      float v = (float)(0.5 * sin(tau * freq * (double)(fed + i) / rate));
      for (lua_Integer c = 0; c < ch; c++) in[i * (size_t)ch + (size_t)c] = v;
    }
    size_t got = vresamp_push(&r, in, (uint32_t)n, (uint32_t)ch, out, sizeof out / sizeof out[0]);
    for (size_t k = 0; k < got; k++) {
      double want = 0.5 * sin(tau * freq * (double)(made + k) / VOICE_SAMPLE_RATE);
      double e = fabs((double)out[k] - want);
      if (e > max_err) max_err = e;
    }
    made += got;
    fed += n;
  }
  /* outputs at k*step for every k with k*step < total-1 */
  double step = rate / (double)VOICE_SAMPLE_RATE;
  size_t expected = total > 1 ? (size_t)ceil((double)(total - 1) / step) : 0;

  lua_createtable(L, 0, 4);
  lua_pushinteger(L, (lua_Integer)fed);      lua_setfield(L, -2, "fed");
  lua_pushinteger(L, (lua_Integer)made);     lua_setfield(L, -2, "out");
  lua_pushinteger(L, (lua_Integer)expected); lua_setfield(L, -2, "expected");
  lua_pushnumber(L, max_err);                lua_setfield(L, -2, "max_err");
  return 1;
}

/* voice.sources() -> { {name=, available=bool, why=string|nil}, ... }
 * What voice.start{source=...} accepts and whether each can work here. */
static int l_sources(lua_State *L) {
  lua_createtable(L, 2, 0);
  lua_createtable(L, 0, 3);
  lua_pushstring(L, "mic"); lua_setfield(L, -2, "name");
#ifdef BOGGART_VOICE
  lua_pushboolean(L, 1); lua_setfield(L, -2, "available");
#else
  lua_pushboolean(L, 0); lua_setfield(L, -2, "available");
  lua_pushstring(L, "voice support not built (configure with -DBOGGART_VOICE=ON)"); lua_setfield(L, -2, "why");
#endif
  lua_rawseti(L, -2, 1);
  const char *why = voice_system_unsupported();
  lua_createtable(L, 0, 3);
  lua_pushstring(L, "system"); lua_setfield(L, -2, "name");
  lua_pushboolean(L, why == NULL); lua_setfield(L, -2, "available");
  if (why) { lua_pushstring(L, why); lua_setfield(L, -2, "why"); }
  lua_rawseti(L, -2, 2);
  return 1;
}

#ifdef BOGGART_VOICE

/* ---- a small, self-contained WAV reader ------------------------------------
 * Just enough of RIFF/WAVE to load the offline smoke-test fixture and any clip a
 * user hands transcribe_wav: PCM16 or IEEE-float32, mono or stereo (down-mixed),
 * any sample rate (linearly resampled to 16 kHz). Not a general decoder -- no
 * compressed formats -- which is all whisper needs. Returns a malloc'd f32 mono
 * 16 kHz buffer in *out (caller frees) and its length in *out_n, or an error
 * string (static) on failure. */
static uint32_t rd_u32(const unsigned char *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint16_t rd_u16(const unsigned char *p) {
  return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static const char *wav_load_f32_mono16k(const char *path, float **out, size_t *out_n) {
  *out = NULL; *out_n = 0;
  FILE *f = fopen(path, "rb");
  if (!f) return "cannot open file";
  fseek(f, 0, SEEK_END);
  long fsz = ftell(f);
  fseek(f, 0, SEEK_SET);
  if (fsz < 44) { fclose(f); return "not a WAV file (too small)"; }
  unsigned char *buf = (unsigned char *)malloc((size_t)fsz);
  if (!buf) { fclose(f); return "out of memory"; }
  if (fread(buf, 1, (size_t)fsz, f) != (size_t)fsz) { free(buf); fclose(f); return "short read"; }
  fclose(f);

  if (memcmp(buf, "RIFF", 4) != 0 || memcmp(buf + 8, "WAVE", 4) != 0) {
    free(buf); return "not a RIFF/WAVE file";
  }

  /* Walk chunks for `fmt ` and `data`. */
  uint16_t fmt = 0, channels = 0, bits = 0;
  uint32_t rate = 0;
  const unsigned char *data = NULL;
  uint32_t data_len = 0;
  size_t off = 12;
  while (off + 8 <= (size_t)fsz) {
    const unsigned char *ck = buf + off;
    uint32_t cklen = rd_u32(ck + 4);
    const unsigned char *body = ck + 8;
    if (memcmp(ck, "fmt ", 4) == 0 && cklen >= 16 && off + 8 + 16 <= (size_t)fsz) {
      fmt = rd_u16(body);        /* 1 = PCM, 3 = IEEE float */
      channels = rd_u16(body + 2);
      rate = rd_u32(body + 4);
      bits = rd_u16(body + 14);
    } else if (memcmp(ck, "data", 4) == 0) {
      data = body;
      data_len = cklen;
      if (off + 8 + (size_t)cklen > (size_t)fsz) data_len = (uint32_t)((size_t)fsz - (off + 8));
    }
    off += 8 + cklen + (cklen & 1); /* chunks are word-aligned */
  }
  if (!data || channels == 0 || rate == 0) { free(buf); return "WAV missing fmt/data"; }
  if (!((fmt == 1 && (bits == 16 || bits == 8)) || (fmt == 3 && bits == 32))) {
    free(buf); return "unsupported WAV encoding (need PCM8/16 or float32)";
  }

  size_t bytes_per_sample = bits / 8;
  size_t frame_bytes = bytes_per_sample * channels;
  size_t frames = frame_bytes ? (data_len / frame_bytes) : 0;
  if (frames == 0) { free(buf); return "WAV has no audio frames"; }

  /* Decode + down-mix to mono f32 at the source rate. */
  float *mono = (float *)malloc(frames * sizeof(float));
  if (!mono) { free(buf); return "out of memory"; }
  for (size_t i = 0; i < frames; i++) {
    double acc = 0.0;
    const unsigned char *fp = data + i * frame_bytes;
    for (uint16_t c = 0; c < channels; c++) {
      const unsigned char *sp = fp + c * bytes_per_sample;
      double v = 0.0;
      if (fmt == 1 && bits == 16) {
        int16_t s = (int16_t)rd_u16(sp);
        v = s / 32768.0;
      } else if (fmt == 1 && bits == 8) {
        v = ((int)sp[0] - 128) / 128.0;   /* 8-bit PCM is unsigned */
      } else { /* float32 */
        uint32_t u = rd_u32(sp);
        float fv; memcpy(&fv, &u, sizeof fv);
        v = fv;
      }
      acc += v;
    }
    mono[i] = (float)(acc / channels);
  }
  free(buf);

  /* Resample to 16 kHz if needed (linear -- fine for speech recognition). */
  if (rate == VOICE_SAMPLE_RATE) {
    *out = mono; *out_n = frames;
    return NULL;
  }
  size_t out_frames = (size_t)((double)frames * VOICE_SAMPLE_RATE / (double)rate);
  if (out_frames == 0) out_frames = 1;
  float *res = (float *)malloc(out_frames * sizeof(float));
  if (!res) { free(mono); return "out of memory"; }
  for (size_t i = 0; i < out_frames; i++) {
    double src = (double)i * (double)rate / (double)VOICE_SAMPLE_RATE;
    size_t i0 = (size_t)src;
    double frac = src - (double)i0;
    size_t i1 = i0 + 1 < frames ? i0 + 1 : frames - 1;
    res[i] = (float)(mono[i0] * (1.0 - frac) + mono[i1] * frac);
  }
  free(mono);
  *out = res; *out_n = out_frames;
  return NULL;
}

/* Run whisper over an f32/16k/mono buffer on an already-loaded context and
 * return its segments: up to max, each with malloc'd text and its span in
 * samples (extra segments are folded into the last). Returns the count, or -1
 * with *err set. The context is the caller's to own -- the one-shot path loads
 * and frees one per call, the streaming path keeps one warm. `lang` is an ISO
 * code ("en") or NULL for auto. */
static int whisper_segments(struct whisper_context *ctx, const float *pcm, size_t n,
                            const char *lang, vseg *segs, int max, const char **err) {
  struct whisper_full_params wparams = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
  wparams.print_progress   = false;
  wparams.print_special    = false;
  wparams.print_realtime   = false;
  wparams.print_timestamps = false;
  wparams.translate        = false;
  wparams.single_segment   = false;
  wparams.language         = (lang && *lang) ? lang : NULL;
  wparams.n_threads        = 4;

  if (whisper_full(ctx, wparams, pcm, (int)n) != 0) {
    *err = "whisper transcription failed";
    return -1;
  }
  int nseg = whisper_full_n_segments(ctx), k = 0;
  for (int i = 0; i < nseg; i++) {
    const char *text = whisper_full_get_segment_text(ctx, i);
    if (!text) continue;
    /* t0/t1 are in 10 ms units */
    int64_t t0 = whisper_full_get_segment_t0(ctx, i) * (VOICE_SAMPLE_RATE / 100);
    int64_t t1 = whisper_full_get_segment_t1(ctx, i) * (VOICE_SAMPLE_RATE / 100);
    size_t start = t0 < 0 ? 0 : (size_t)t0 > n ? n : (size_t)t0;
    size_t end = t1 < 0 ? 0 : (size_t)t1 > n ? n : (size_t)t1;
    if (k == max) {
      char *more = vchunk_join(segs[k - 1].text, text);
      if (!more) { vsegs_free(segs, k); *err = "out of memory"; return -1; }
      free(segs[k - 1].text);
      segs[k - 1].text = more;
      segs[k - 1].end = end;
      continue;
    }
    segs[k].text = strdup(text);
    if (!segs[k].text) { vsegs_free(segs, k); *err = "out of memory"; return -1; }
    segs[k].start = start;
    segs[k].end = end;
    k++;
  }
  return k;
}

/* Run whisper over a finished buffer, loading and freeing the model for the
 * call, and return the joined text (malloc'd). Used by the one-shot
 * transcribe_wav; the streaming path keeps a context warm instead. */
static const char *transcribe_pcm(const char *model_path, const float *pcm, size_t n,
                                  char **out_text) {
  *out_text = NULL;
  struct whisper_context_params cparams = whisper_context_default_params();
  struct whisper_context *ctx = whisper_init_from_file_with_params(model_path, cparams);
  if (!ctx) return "failed to load whisper model";
  vseg segs[VOICE_MAX_SEGS];
  const char *err = NULL;
  int k = whisper_segments(ctx, pcm, n, "en", segs, VOICE_MAX_SEGS, &err);
  whisper_free(ctx);
  if (k < 0) return err;
  /* whisper's own segment text carries its leading space; keep it as is */
  size_t len = 0;
  for (int i = 0; i < k; i++) len += strlen(segs[i].text);
  char *text = (char *)malloc(len + 1);
  if (!text) { vsegs_free(segs, k); return "out of memory"; }
  len = 0;
  for (int i = 0; i < k; i++) {
    size_t sl = strlen(segs[i].text);
    memcpy(text + len, segs[i].text, sl);
    len += sl;
  }
  text[len] = '\0';
  vsegs_free(segs, k);
  *out_text = text;
  return NULL;
}

/* ---- streaming: capture + live transcription -------------------------------
 * voice.start opens a mic, spins a transcription thread, and delivers a growing
 * partial transcript to the main lua_State as the user speaks; voice.stop ends
 * capture, runs a final pass, and returns the finished text. The recognised text
 * is inserted at the cursor by the front ends -- the box stays editable, so you
 * can type and dictate in the same line ("speak and/or type").
 *
 * Three threads, one lua_State. miniaudio's capture callback (its own audio
 * thread) appends f32 samples to a mutex-guarded buffer. A transcription thread
 * runs whisper over the audio not yet committed every ~0.5 s, commits the
 * segments that have settled, and posts the committed text plus the open tail
 * (see "utterance chunking" above). Neither touches Lua: they hand text
 * to the main thread through a uv_async, whose callback (on the main loop)
 * calls the registered Lua handler. The whisper context is loaded once and
 * kept warm across start/stop. */

typedef struct {
  /* warm model, reused across start/stop; reloaded only if the path changes */
  struct whisper_context *ctx;
  char        model[1024];
  char        lang[16];

  /* capture: miniaudio thread appends, transcription thread snapshots and
   * commits (chunk.buf and chunk.snap are preallocated by voice.start) */
  ma_device   device;
  int         device_up;
  vchunk      chunk;

  /* device enumeration and a chosen input: the context outlives any device
   * opened through it, so it is made once and kept */
  ma_context  mactx;
  int         mactx_up;
  ma_device_id dev_id;
  uv_mutex_t  cap_mtx;

  /* system audio (source="system"): on macOS a process tap whose IO thread
   * resamples into chunk; on Windows a miniaudio loopback device. sys_heard
   * turns 1 at the first non-zero sample, because a tap macOS has not been
   * allowed to read delivers exact zeros instead of failing. */
  int         source;
  int         sys_up;
  vresamp     rs;
  volatile int sys_heard;

  /* transcription thread */
  uv_thread_t thread;
  int         thread_up;
  volatile int running;
  char       *final_text;   /* set by the thread on stop; l_stop reads + frees */

  /* energy VAD: auto-stop after silence_samples of quiet once speech was heard.
   * 0 disables (manual toggle only). Off by default -- opt in per start or via
   * $BOGGART_VOICE_SILENCE_MS -- so it can never cut off the toggle UX untuned. */
  long        silence_samples;
  double      vad_threshold;

  /* delivery to the main thread */
  uv_async_t  async;
  int         async_up;
  lua_State  *L;
  int         cbref;        /* Lua handler: function(kind, text) | LUA_NOREF */
  uv_mutex_t  ev_mtx;
  char       *pending_partial; /* coalesced: only the latest partial matters */
  char       *pending_final;
  char       *pending_notice;  /* "some audio was not transcribed" */

  int         mtx_up;       /* the two mutexes are init'd once, lazily */
} vstate;

static vstate G = { .cbref = LUA_NOREF };

static void chunk_lock(vchunk *c)   { uv_mutex_lock(&((vstate *)c->ud)->cap_mtx); }
static void chunk_unlock(vchunk *c) { uv_mutex_unlock(&((vstate *)c->ud)->cap_mtx); }
static int chunk_recognize(vchunk *c, const float *pcm, size_t n, vseg *segs, int max) {
  vstate *g = (vstate *)c->ud;
  const char *err = NULL;
  return whisper_segments(g->ctx, pcm, n, g->lang, segs, max, &err);
}

/* miniaudio capture callback -- its own high-priority thread. Append the f32
 * mono frames to the pending audio; never allocates. Frames that do not fit
 * are counted in chunk.dropped, which the transcription thread reports. */
static void note_heard(vstate *g, const float *pcm, size_t n) {
  if (g->sys_heard) return;
  for (size_t i = 0; i < n; i++) if (pcm[i] != 0.0f) { g->sys_heard = 1; return; }
}

static void capture_cb(ma_device *dev, void *out, const void *in, ma_uint32 frames) {
  (void)out;
  vstate *g = (vstate *)dev->pUserData;
  const float *src = (const float *)in;
  if (!src || !g->chunk.buf) return;
  if (g->source == VOICE_SRC_SYSTEM) note_heard(g, src, frames);
  uv_mutex_lock(&g->cap_mtx);
  vchunk_append(&g->chunk, src, frames);
  uv_mutex_unlock(&g->cap_mtx);
}

#ifdef BOGGART_SYSTAP
/* The macOS tap's IO thread: system audio at the output rate, interleaved.
 * Resampled in blocks small enough that one block's output always fits. */
static void systap_cb(void *ud, const float *pcm, uint32_t frames, uint32_t ch, double rate) {
  vstate *g = (vstate *)ud;
  if (!pcm || !g->chunk.buf || rate < 4000) return;
  /* the IO thread starts before boggart_systap_start returns, so the rate is
   * taken from the stream itself rather than handed over afterwards */
  if (g->rs.step != rate / VOICE_SAMPLE_RATE) vresamp_init(&g->rs, rate);
  float out[4096];   /* 1024 frames at >= 4 kHz in never make more */
  while (frames) {
    uint32_t n = frames > 1024 ? 1024 : frames;
    size_t got = vresamp_push(&g->rs, pcm, n, ch, out, sizeof out / sizeof out[0]);
    note_heard(g, out, got);
    uv_mutex_lock(&g->cap_mtx);
    vchunk_append(&g->chunk, out, got);
    uv_mutex_unlock(&g->cap_mtx);
    pcm += (size_t)n * ch;
    frames -= n;
  }
}
#endif

/* Stop audio arriving, whichever source is open. After it returns no
 * callback touches chunk; capture_close releases the device. */
static void capture_halt(vstate *g) {
#ifdef BOGGART_SYSTAP
  if (g->sys_up) { boggart_systap_stop(); g->sys_up = 0; }
#endif
  if (g->device_up) ma_device_stop(&g->device);
}

static void capture_close(vstate *g) {
  if (g->device_up) { ma_device_uninit(&g->device); g->device_up = 0; }
}

/* Post the latest partial to the main thread (coalescing: a still-undelivered
 * partial is replaced, since the front end rewrites the whole dictated span).
 * Takes ownership of text. */
static void emit_partial(vstate *g, char *text) {
  uv_mutex_lock(&g->ev_mtx);
  free(g->pending_partial);
  g->pending_partial = text;
  uv_mutex_unlock(&g->ev_mtx);
  uv_async_send(&g->async);
}

/* Tell the front end audio was lost. Coalesced like partials: the latest
 * total is the one worth showing. */
static void emit_notice(vstate *g, const char *msg) {
  char *dup = strdup(msg);
  uv_mutex_lock(&g->ev_mtx);
  free(g->pending_notice);
  g->pending_notice = dup;
  uv_mutex_unlock(&g->ev_mtx);
  uv_async_send(&g->async);
}

static void emit_dropped(vstate *g, size_t dropped) {
  char msg[160];
  snprintf(msg, sizeof msg,
           "voice: transcription fell behind; %.1f s of audio was not transcribed",
           (double)dropped / VOICE_SAMPLE_RATE);
  emit_notice(g, msg);
}

/* The async callback, on the main loop: drain the pending partial/final and
 * hand each to the Lua handler. Errors in the handler are swallowed -- it runs
 * off a wakeup and must never propagate. */
static void deliver(vstate *g, const char *kind, char *text) {
  if (!text) return;
  if (g->L && g->cbref != LUA_NOREF) {
    lua_State *L = g->L;
    int top = lua_gettop(L);
    lua_rawgeti(L, LUA_REGISTRYINDEX, g->cbref);
    if (lua_isfunction(L, -1)) {
      lua_pushstring(L, kind);
      lua_pushstring(L, text);
      (void)lua_pcall(L, 2, 0, 0);
    }
    lua_settop(L, top);
  }
  free(text);
}

static void voice_async_cb(uv_async_t *a) {
  (void)a;                 /* state is the file-scope singleton, not a->data */
  vstate *g = &G;
  uv_mutex_lock(&g->ev_mtx);
  char *p = g->pending_partial; g->pending_partial = NULL;
  char *f = g->pending_final;   g->pending_final = NULL;
  char *w = g->pending_notice;  g->pending_notice = NULL;
  uv_mutex_unlock(&g->ev_mtx);
  deliver(g, "notice", w);
  deliver(g, "partial", p);
  deliver(g, "final", f);
}

/* The transcription thread: snapshot the pending audio and run whisper over
 * it every ~0.5 s of new audio, committing settled segments and posting the
 * committed text + the open tail; pause-commit a prefix whenever the pending
 * audio passes chunk.commit_at; on stop, one final pass over what is left. */
static void transcribe_thread(void *arg) {
  vstate *g = (vstate *)arg;
  vchunk *c = &g->chunk;
  const size_t step = VOICE_SAMPLE_RATE / 2;      /* re-transcribe per 0.5 s */
  const size_t minn = VOICE_SAMPLE_RATE / 3;      /* need ~0.33 s before a pass */
  float *snap = c->snap;
  size_t last_n = 0, reported = 0;
  /* energy-VAD bookkeeping (thread-local): scan newly-arrived samples for level,
   * remember when speech was last heard, and end after a quiet gap. Positions
   * are in the pending buffer, so a commit shifts them down. */
  size_t vad_pos = 0, last_speech_n = 0;
  int seen_speech = 0, vad_done = 0, told_silent = 0;
  /* Exact zeros for this long from system audio is a tap macOS has not been
   * allowed to read (or nothing playing at all); either way the user should
   * hear about it rather than wait for text that will not come. */
  const size_t silent_after = (size_t)VOICE_SAMPLE_RATE * 5;

  while (g->running) {
    size_t dropped = 0;
    size_t n = vchunk_snapshot(c, &dropped);
    if (dropped != reported) { reported = dropped; emit_dropped(g, dropped); }
    if (g->source == VOICE_SRC_SYSTEM && !told_silent && !g->sys_heard &&
        c->base + n + dropped >= silent_after) {
      told_silent = 1;
#ifdef __APPLE__
      emit_notice(g, "voice: system audio has been silent for 5 s. If something is playing, "
                     "allow recording under System Settings > Privacy & Security > "
                     "Screen & System Audio Recording, then start again");
#else
      emit_notice(g, "voice: system audio has been silent for 5 s; is anything playing?");
#endif
    }

    if (c->commit_at && n >= c->commit_at) {
      size_t cut = vchunk_commit(c, n);
      if (cut) {
        vad_pos       = vad_pos > cut ? vad_pos - cut : 0;
        last_speech_n = last_speech_n > cut ? last_speech_n - cut : 0;
        last_n        = last_n > cut ? last_n - cut : 0;
        continue;                                 /* re-snapshot what is left */
      }
    }

    /* VAD: RMS of the newest chunk. Above threshold is speech; a long enough
     * gap after speech auto-stops (only when enabled). */
    if (g->silence_samples > 0 && n > vad_pos) {
      double sum = 0.0;
      for (size_t i = vad_pos; i < n; i++) sum += (double)snap[i] * snap[i];
      double rms = (n > vad_pos) ? sqrt(sum / (double)(n - vad_pos)) : 0.0;
      if (rms > g->vad_threshold) { seen_speech = 1; last_speech_n = n; }
      vad_pos = n;
      if (seen_speech && (long)(n - last_speech_n) >= g->silence_samples) {
        char *text = n > 0 ? vchunk_text(c, n) : NULL;
        char *all = vchunk_join(c->committed, text);
        free(text);
        if (all && *all) {
          uv_mutex_lock(&g->ev_mtx);
          free(g->pending_final); g->pending_final = all;
          uv_mutex_unlock(&g->ev_mtx);
          uv_async_send(&g->async);   /* deliver "final"; the UI tears down */
        } else {
          free(all);
        }
        g->running = 0;
        vad_done = 1;
        break;
      }
    }

    if (n >= minn && n >= last_n + step) {
      size_t cut = 0;
      char *text = vchunk_pass(c, n, &cut);
      if (text) emit_partial(g, text);
      vad_pos       = vad_pos > cut ? vad_pos - cut : 0;
      last_speech_n = last_speech_n > cut ? last_speech_n - cut : 0;
      last_n        = n - cut;
    }
    uv_sleep(80);
  }

  /* Final pass for the explicit-stop path (VAD already delivered its own). */
  if (!vad_done) {
    size_t n = vchunk_snapshot(c, NULL);
    char *text = n > 0 ? vchunk_text(c, n) : NULL;
    g->final_text = vchunk_join(c->committed, text);   /* handed to l_stop */
    free(text);
  }
}

void boggart_voice_shutdown(void);

/* End a recording: no more audio, the thread's last pass, the device closed. */
static void voice_wind_down(void) {
  capture_halt(&G);
  G.running = 0;                    /* the thread finishes with a final pass */
  if (G.thread_up) { uv_thread_join(&G.thread); G.thread_up = 0; }
  capture_close(&G);
}

/* The audio context devices are listed and opened through. */
static const char *voice_context(void) {
  if (G.mactx_up) return NULL;
  if (ma_context_init(NULL, 0, NULL, &G.mactx) != MA_SUCCESS) return "voice: no audio backend available";
  G.mactx_up = 1;
  return NULL;
}

/* The capture devices; NULL with *err when they cannot be listed. The array
 * belongs to the context and stays valid until the next enumeration. */
static ma_device_info *voice_inputs(ma_uint32 *count, const char **err) {
  *count = 0;
  *err = voice_context();
  if (*err) return NULL;
  ma_device_info *caps = NULL;
  if (ma_context_get_devices(&G.mactx, NULL, NULL, &caps, count) != MA_SUCCESS) {
    *err = "voice: could not list input devices";
    return NULL;
  }
  return caps;
}

/* Load (or reuse a warm) whisper context for `model`. Returns NULL on success
 * with G.ctx valid, else an error string. */
static const char *voice_warm_ctx(const char *model) {
  if (G.ctx && strcmp(G.model, model) == 0) return NULL; /* already warm */
  if (G.ctx) { whisper_free(G.ctx); G.ctx = NULL; }
  struct whisper_context_params cparams = whisper_context_default_params();
  G.ctx = whisper_init_from_file_with_params(model, cparams);
  if (!G.ctx) return "failed to load whisper model";
  /* main() frees the context before returning, but not every exit returns
   * through main(): the studio quits via Lua's os.exit(), and so can anything
   * an agent runs. libc exit() then ran GGML's static Metal device destructors
   * with whisper still holding residency sets, and ggml_metal_rsets_free
   * aborted (the studio's crash on quit). exit handlers run in reverse
   * registration order, and GGML registered its destructors while the context
   * above was being built, so registering here runs this one first. Once. */
  static int exit_hook = 0;
  if (!exit_hook) { exit_hook = 1; atexit(boggart_voice_shutdown); }
  snprintf(G.model, sizeof G.model, "%s", model);
  return NULL;
}

#endif /* BOGGART_VOICE */

/* voice.transcribe_wav(path[, model_path]) -> text | nil, err
 * Offline transcription of a WAV file -- the smoke test, and a useful primitive
 * on its own. model_path defaults to voice.model_path(). */
static int l_transcribe_wav(lua_State *L) {
#ifdef BOGGART_VOICE
  const char *wav = luaL_checkstring(L, 1);
  char modelbuf[1024];
  const char *model = luaL_optstring(L, 2, NULL);
  if (!model) {
    if (!voice_model_path(modelbuf, sizeof modelbuf)) {
      lua_pushnil(L); lua_pushstring(L, "no model path (set BOGGART_WHISPER_MODEL or $HOME)");
      return 2;
    }
    model = modelbuf;
  }
  if (!file_readable(model)) {
    lua_pushnil(L);
    lua_pushfstring(L, "whisper model not found at %s (run /voice download)", model);
    return 2;
  }
  float *pcm = NULL; size_t n = 0;
  const char *err = wav_load_f32_mono16k(wav, &pcm, &n);
  if (err) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  char *text = NULL;
  err = transcribe_pcm(model, pcm, n, &text);
  free(pcm);
  if (err) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  lua_pushstring(L, text ? text : "");
  free(text);
  return 1;
#else
  (void)L;
  lua_pushnil(L);
  lua_pushstring(L, "voice support not built (configure with -DBOGGART_VOICE=ON)");
  return 2;
#endif
}

/* voice.start(opts) -> true | nil, err
 * Open the mic and begin live transcription. opts (all optional):
 *   on_event = function(kind, text)  -- kind is "partial" (live), "final", or
 *                                       "notice" (a message for the user, e.g.
 *                                       audio lost; not transcript text)
 *   model    = path to a ggml model  (default voice.model_path())
 *   language = ISO code like "en"    (default "en"; "" or "auto" for detect)
 *   device   = input device: exact name, 1-based index into voice.devices(),
 *              or a unique part of a name (default $BOGGART_VOICE_DEVICE,
 *              else the system default). No match is nil, err.
 *   source   = "mic" (default) or "system": what the speakers play, for
 *              transcribing a call or video. voice.sources() says whether
 *              this machine can; device does not apply to it. On macOS the
 *              first use asks for the system audio recording permission.
 * Partials arrive on the main thread as the user speaks; voice.stop returns the
 * finished text. The input box stays editable throughout. */
static int l_start(lua_State *L) {
  int has_opts = lua_istable(L, 1);
  /* the source is checked in every build, so a typo is named as one rather
   * than reported as missing voice support */
  int source = VOICE_SRC_MIC;
  if (has_opts) {
    lua_getfield(L, 1, "source");
    if (!lua_isnil(L, -1)) {
      const char *s = lua_isstring(L, -1) ? lua_tostring(L, -1) : "?";
      source = voice_parse_source(s);
      if (source < 0) {
        lua_pushnil(L);
        lua_pushfstring(L, "voice: unknown source '%s' (mic or system)", s);
        return 2;
      }
    }
    lua_pop(L, 1);
  }
  if (source == VOICE_SRC_SYSTEM) {
    const char *why = voice_system_unsupported();
    if (why) { lua_pushnil(L); lua_pushstring(L, why); return 2; }
  }
#ifdef BOGGART_VOICE
  if (G.running) { lua_pushnil(L); lua_pushstring(L, "already listening"); return 2; }
  /* a recogniser that ended itself at a pause, with nobody calling stop, still
   * has its thread and its open device */
  if (G.thread_up) voice_wind_down();

  /* input device: opts.device, else $BOGGART_VOICE_DEVICE, else the system
   * default. Resolved before anything is loaded, so a wrong name fails fast
   * and says so instead of quietly recording from the default mic. */
  char want[256] = "";
  if (has_opts && source == VOICE_SRC_MIC) {
    lua_getfield(L, 1, "device");
    if (lua_isstring(L, -1)) snprintf(want, sizeof want, "%s", lua_tostring(L, -1));
    lua_pop(L, 1);
  }
  if (!want[0] && source == VOICE_SRC_MIC) {
    const char *env = getenv("BOGGART_VOICE_DEVICE");
    if (env && *env) snprintf(want, sizeof want, "%s", env);
  }
  int use_dev = 0;
  if (want[0]) {
    ma_uint32 count = 0;
    const char *derr = NULL;
    ma_device_info *caps = voice_inputs(&count, &derr);
    if (!caps && derr) { lua_pushnil(L); lua_pushstring(L, derr); return 2; }
    if (count > 256) count = 256;
    const char *names[256];
    for (ma_uint32 i = 0; i < count; i++) names[i] = caps[i].name;
    int at = voice_pick_device(names, (int)count, want);
    if (at < 0) return push_device_error(L, at, want);
    G.dev_id = caps[at].id;
    use_dev = 1;
  }
  char modelbuf[1024];
  const char *model = NULL;
  if (has_opts) {
    lua_getfield(L, 1, "model");
    if (lua_isstring(L, -1)) { snprintf(modelbuf, sizeof modelbuf, "%s", lua_tostring(L, -1)); model = modelbuf; }
    lua_pop(L, 1);
  }
  if (!model) {
    if (!voice_model_path(modelbuf, sizeof modelbuf)) {
      lua_pushnil(L); lua_pushstring(L, "no model path (set BOGGART_WHISPER_MODEL or $HOME)"); return 2;
    }
    model = modelbuf;
  }
  if (!file_readable(model)) {
    lua_pushnil(L);
    lua_pushfstring(L, "whisper model not found at %s (run /voice download)", model);
    return 2;
  }

  /* language: opts.language, else $BOGGART_WHISPER_LANG, else "en"; "auto" (or
   * empty) lets whisper detect it. */
  G.lang[0] = '\0';
  const char *lang = NULL;
  if (has_opts) {
    lua_getfield(L, 1, "language");
    if (lua_isstring(L, -1)) lang = lua_tostring(L, -1);
    /* leave the value on the stack until copied below */
  }
  if (!lang) {
    const char *env = getenv("BOGGART_WHISPER_LANG");
    lang = (env && *env) ? env : "en";
  }
  if (strcmp(lang, "auto") != 0) snprintf(G.lang, sizeof G.lang, "%s", lang);
  if (has_opts) lua_pop(L, 1);

  /* energy VAD (opt-in): opts.silence_ms or $BOGGART_VOICE_SILENCE_MS, in ms of
   * silence after speech; opts.silence_threshold overrides the RMS gate. 0 = off
   * (the default) so the toggle UX is never cut off by an untuned detector. */
  long silence_ms = 0;
  if (has_opts) {
    lua_getfield(L, 1, "silence_ms");
    if (lua_isnumber(L, -1)) silence_ms = (long)lua_tointeger(L, -1);
    lua_pop(L, 1);
  }
  if (silence_ms == 0) {
    const char *env = getenv("BOGGART_VOICE_SILENCE_MS");
    if (env && *env) silence_ms = strtol(env, NULL, 10);
  }
  G.silence_samples = silence_ms > 0 ? silence_ms * (VOICE_SAMPLE_RATE / 1000) : 0;
  G.vad_threshold = 0.012;
  if (has_opts) {
    lua_getfield(L, 1, "silence_threshold");
    if (lua_isnumber(L, -1)) G.vad_threshold = lua_tonumber(L, -1);
    lua_pop(L, 1);
  }

  /* One-time resource init (the mutexes; the async is bound to this loop). */
  if (!G.mtx_up) {
    if (uv_mutex_init(&G.cap_mtx) != 0 || uv_mutex_init(&G.ev_mtx) != 0) {
      lua_pushnil(L); lua_pushstring(L, "voice: mutex init failed"); return 2;
    }
    G.mtx_up = 1;
  }
  if (!G.async_up) {
    if (uv_async_init(luv_loop(L), &G.async, voice_async_cb) != 0) {
      lua_pushnil(L); lua_pushstring(L, "voice: async init failed"); return 2;
    }
    /* .data stays NULL on purpose: if the state shuts down before this closes,
     * luv's loop_gc uv_close()es every handle with luv_close_cb, which returns
     * early on NULL data instead of misreading ours as a luv handle and
     * crashing (the same discipline as src/lworker.c's delivery async). */
    G.async.data = NULL;
    uv_unref((uv_handle_t *)&G.async); /* deliveries must not hold the loop open */
    G.async_up = 1;
  }

  const char *err = voice_warm_ctx(model);
  if (err) { lua_pushnil(L); lua_pushstring(L, err); return 2; }

  /* handler ref */
  G.L = L;
  if (G.cbref != LUA_NOREF) { luaL_unref(L, LUA_REGISTRYINDEX, G.cbref); G.cbref = LUA_NOREF; }
  if (has_opts) {
    lua_getfield(L, 1, "on_event");
    if (lua_isfunction(L, -1)) { G.cbref = luaL_ref(L, LUA_REGISTRYINDEX); }
    else lua_pop(L, 1);
  }

  /* capture buffer and the recogniser's copy, preallocated so the audio
   * callback never allocates */
  if (!G.chunk.buf) G.chunk.buf = (float *)malloc(VOICE_MAX_SAMPLES * sizeof(float));
  if (!G.chunk.snap) G.chunk.snap = (float *)malloc(VOICE_MAX_SAMPLES * sizeof(float));
  if (!G.chunk.buf || !G.chunk.snap) {
    if (G.cbref != LUA_NOREF) { luaL_unref(L, LUA_REGISTRYINDEX, G.cbref); G.cbref = LUA_NOREF; }
    lua_pushnil(L); lua_pushstring(L, "voice: out of memory"); return 2;
  }
  G.chunk.cap       = VOICE_MAX_SAMPLES;
  G.chunk.commit_at = (size_t)VOICE_SAMPLE_RATE * VOICE_COMMIT_SECONDS;
  G.chunk.settle    = (size_t)VOICE_SETTLE_MS * (VOICE_SAMPLE_RATE / 1000);
  G.chunk.lock      = chunk_lock;
  G.chunk.unlock    = chunk_unlock;
  G.chunk.recognize = chunk_recognize;
  G.chunk.ud        = &G;
  vchunk_reset(&G.chunk);
  free(G.final_text); G.final_text = NULL;
  uv_mutex_lock(&G.ev_mtx);
  free(G.pending_partial); G.pending_partial = NULL;
  free(G.pending_final);   G.pending_final = NULL;
  free(G.pending_notice);  G.pending_notice = NULL;
  uv_mutex_unlock(&G.ev_mtx);

  G.source = source;
  G.sys_heard = 0;
#ifdef BOGGART_SYSTAP
  if (source == VOICE_SRC_SYSTEM) {
    /* systap_cb sets the resampler up from the first block's rate */
    G.rs.step = 0.0;
    const char *serr = boggart_systap_start(systap_cb, &G);
    if (serr) {
      if (G.cbref != LUA_NOREF) { luaL_unref(L, LUA_REGISTRYINDEX, G.cbref); G.cbref = LUA_NOREF; }
      lua_pushnil(L); lua_pushfstring(L, "voice: %s", serr); return 2;
    }
    G.sys_up = 1;
  } else
#endif
  {
  /* open + start the capture device (16 kHz mono f32; miniaudio resamples).
   * System audio elsewhere is WASAPI loopback: the same capture path, with
   * miniaudio reading the default output instead of an input. */
  ma_device_config cfg = ma_device_config_init(
      source == VOICE_SRC_SYSTEM ? ma_device_type_loopback : ma_device_type_capture);
  cfg.capture.format   = ma_format_f32;
  cfg.capture.channels = VOICE_CHANNELS;
  cfg.sampleRate       = VOICE_SAMPLE_RATE;
  cfg.dataCallback     = capture_cb;
  cfg.pUserData        = &G;
  if (use_dev) cfg.capture.pDeviceID = &G.dev_id;
  if (ma_device_init(use_dev ? &G.mactx : NULL, &cfg, &G.device) != MA_SUCCESS) {
    if (G.cbref != LUA_NOREF) { luaL_unref(L, LUA_REGISTRYINDEX, G.cbref); G.cbref = LUA_NOREF; }
    lua_pushnil(L);
    lua_pushstring(L, source == VOICE_SRC_SYSTEM ? "voice: could not open system audio loopback"
                                                 : "no microphone available (or permission denied)");
    return 2;
  }
  G.device_up = 1;
  if (ma_device_start(&G.device) != MA_SUCCESS) {
    ma_device_uninit(&G.device); G.device_up = 0;
    if (G.cbref != LUA_NOREF) { luaL_unref(L, LUA_REGISTRYINDEX, G.cbref); G.cbref = LUA_NOREF; }
    lua_pushnil(L); lua_pushstring(L, "could not start microphone capture"); return 2;
  }
  }

  /* spin the transcription thread */
  G.running = 1;
  if (uv_thread_create(&G.thread, transcribe_thread, &G) != 0) {
    capture_halt(&G); capture_close(&G);
    G.running = 0;
    if (G.cbref != LUA_NOREF) { luaL_unref(L, LUA_REGISTRYINDEX, G.cbref); G.cbref = LUA_NOREF; }
    lua_pushnil(L); lua_pushstring(L, "voice: could not start transcription thread"); return 2;
  }
  G.thread_up = 1;

  lua_pushboolean(L, 1);
  return 1;
#else
  (void)L;
  lua_pushnil(L);
  lua_pushstring(L, "voice support not built (configure with -DBOGGART_VOICE=ON)");
  return 2;
#endif
}

/* voice.stop() -> final_text[, dropped_seconds] | nil
 * Stop capture, run the final transcription pass, and return the finished text,
 * plus how many seconds of audio were lost if transcription fell a whole buffer
 * behind. nil if we were not listening. The warm model stays loaded. */
static int l_stop(lua_State *L) {
#ifdef BOGGART_VOICE
  if (!G.running && !G.thread_up) { lua_pushnil(L); return 1; }

  voice_wind_down();

  /* The final supersedes any last partial still queued. A queued notice is
   * dropped with them; stop() returns the loss in its second value instead. */
  uv_mutex_lock(&G.ev_mtx);
  free(G.pending_partial); G.pending_partial = NULL;
  free(G.pending_final);   G.pending_final = NULL;
  free(G.pending_notice);  G.pending_notice = NULL;
  uv_mutex_unlock(&G.ev_mtx);

  if (G.cbref != LUA_NOREF) { luaL_unref(L, LUA_REGISTRYINDEX, G.cbref); G.cbref = LUA_NOREF; }

  char *f = G.final_text; G.final_text = NULL;
  lua_pushstring(L, f ? f : "");
  free(f);
  size_t dropped = G.chunk.dropped;
  vchunk_reset(&G.chunk);
  if (dropped) {
    lua_pushnumber(L, (double)dropped / VOICE_SAMPLE_RATE);
    return 2;
  }
  return 1;
#else
  (void)L;
  lua_pushnil(L);
  return 1;
#endif
}

/* voice.devices() -> { {name=, default=bool}, ... } | nil, err
 * The capture devices, in the order voice.start{device=<index>} counts them. */
static int l_devices(lua_State *L) {
#ifdef BOGGART_VOICE
  ma_uint32 count = 0;
  const char *err = NULL;
  ma_device_info *caps = voice_inputs(&count, &err);
  if (!caps && err) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  lua_createtable(L, (int)count, 0);
  for (ma_uint32 i = 0; i < count; i++) {
    lua_createtable(L, 0, 2);
    lua_pushstring(L, caps[i].name);           lua_setfield(L, -2, "name");
    lua_pushboolean(L, caps[i].isDefault != 0); lua_setfield(L, -2, "default");
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  return 1;
#else
  lua_pushnil(L);
  lua_pushstring(L, "voice support not built (configure with -DBOGGART_VOICE=ON)");
  return 2;
#endif
}

/* voice.listening() -> bool */
static int l_listening(lua_State *L) {
#ifdef BOGGART_VOICE
  lua_pushboolean(L, G.running ? 1 : 0);
#else
  lua_pushboolean(L, 0);
#endif
  return 1;
}

static const luaL_Reg voice_lib[] = {
  {"built",          l_built},
  {"available",      l_available},
  {"model_path",     l_model_path},
  {"transcribe_wav", l_transcribe_wav},
  {"start",          l_start},
  {"stop",           l_stop},
  {"listening",      l_listening},
  {"devices",        l_devices},
  {"_chunk_selftest", l_chunk_selftest},
  {"_pick_device",   l_pick_device},
  {"sources",        l_sources},
  {"_resample_selftest", l_resample_selftest},
  {NULL, NULL},
};

/* Release the warm whisper context (and any live capture) before the process
 * tears down. This MUST run before GGML's Metal device destructors at exit:
 * whisper holds Metal residency sets that ggml_metal_device_free asserts have
 * all been released (GGML_ASSERT([rsets->data count] == 0)). Called from main()
 * just before lua_close, exactly like boggart_http_shutdown. Idempotent, and a
 * no-op when built without voice. */
void boggart_voice_shutdown(void) {
#ifdef BOGGART_VOICE
  if (G.running || G.thread_up) voice_wind_down();
  if (G.ctx) { whisper_free(G.ctx); G.ctx = NULL; }
  if (G.mactx_up) { ma_context_uninit(&G.mactx); G.mactx_up = 0; }
  vchunk_reset(&G.chunk);
  free(G.chunk.buf);       G.chunk.buf = NULL;
  free(G.chunk.snap);      G.chunk.snap = NULL;
  free(G.pending_notice);  G.pending_notice = NULL;
  free(G.final_text);      G.final_text = NULL;
  free(G.pending_partial); G.pending_partial = NULL;
  free(G.pending_final);   G.pending_final = NULL;
#endif
}

int luaopen_boggart_voice(lua_State *L) {
  luaL_newlib(L, voice_lib);
  return 1;
}
