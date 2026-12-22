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
#include <string.h>
#include <math.h>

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
 * and re-runs whisper over it as it grows. Left alone that buffer fills at
 * VOICE_MAX_SECONDS and every pass costs more than the last, so once the
 * buffer reaches VOICE_COMMIT_SECONDS the transcription thread commits a
 * prefix: it recognises the audio up to the quietest moment in the last few
 * seconds (a pause, so no word is cut in half), keeps that text, and shifts
 * the rest of the audio down. Dictation then has no length limit, and each
 * pass covers at most one whisper window.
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
#define VOICE_CUT_SEARCH ((size_t)VOICE_SAMPLE_RATE * 4)  /* look for a pause in the last 4 s */
#define VOICE_CUT_FRAME  ((size_t)VOICE_SAMPLE_RATE / 50) /* 20 ms energy frames */

typedef struct vchunk vchunk;
struct vchunk {
  float  *buf;              /* audio not yet committed; cap samples, preallocated */
  size_t  len, cap;
  size_t  dropped;          /* samples lost because buf was full */
  float  *snap;             /* the recogniser's private copy, cap samples */
  char   *committed;        /* text of the committed chunks, or NULL */
  size_t  clen;
  size_t  commit_at;        /* commit once len reaches this many samples; 0 = never */
  void  (*lock)(vchunk *);
  void  (*unlock)(vchunk *);
  /* malloc'd text for pcm[0..n), or NULL if recognition failed */
  char *(*recognize)(vchunk *, const float *pcm, size_t n);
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

/* Where to cut pcm[0..n): the middle of the quietest 20 ms frame in the last
 * VOICE_CUT_SEARCH samples. Speech pauses between words often enough that
 * 4 s nearly always holds one; if it does not, the quietest frame still
 * splits a syllable rather than the middle of a loud vowel. */
static size_t vchunk_cut_point(const float *pcm, size_t n) {
  if (n < 2 * VOICE_CUT_FRAME) return n;
  size_t from = n > VOICE_CUT_SEARCH ? n - VOICE_CUT_SEARCH : n / 2;
  size_t best = n - VOICE_CUT_FRAME;
  double best_e = -1.0;
  for (size_t at = from; at + VOICE_CUT_FRAME <= n; at += VOICE_CUT_FRAME) {
    double e = 0.0;
    for (size_t i = at; i < at + VOICE_CUT_FRAME; i++) e += (double)pcm[i] * pcm[i];
    if (best_e < 0.0 || e < best_e) { best_e = e; best = at; }
  }
  return best + VOICE_CUT_FRAME / 2;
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

/* With n samples in c->snap (n >= commit_at), recognise a prefix ending at a
 * pause, add its text to the committed transcript, and drop those samples
 * from the buffer. Only this thread removes audio, and capture only appends,
 * so buf[0..cut) is still what was snapshotted. Returns the samples
 * committed, or 0 if recognition failed (the audio stays for the next try). */
static size_t vchunk_commit(vchunk *c, size_t n) {
  size_t cut = vchunk_cut_point(c->snap, n);
  char *text = c->recognize(c, c->snap, cut);
  if (!text) return 0;
  char *joined = vchunk_join(c->committed, text);
  free(text);
  if (!joined) return 0;
  free(c->committed);
  c->committed = joined;
  c->clen = strlen(joined);
  c->lock(c);
  memmove(c->buf, c->buf + cut, (c->len - cut) * sizeof(float));
  c->len -= cut;
  c->unlock(c);
  return cut;
}

static void vchunk_reset(vchunk *c) {
  c->len = 0;
  c->dropped = 0;
  free(c->committed);
  c->committed = NULL;
  c->clen = 0;
}

/* ---- voice._chunk_selftest -------------------------------------------------
 * Feeds `seconds` of synthetic speech -- 0.9 s tone bursts with 0.3 s gaps --
 * through vchunk in 10 ms blocks, with a tick of the transcription loop every
 * `tick_ms`, the way the audio and transcription threads interleave. The
 * recogniser is fake: it returns the sample count it was given and notes any
 * cut that lands inside a burst. Returns { fed, recognized, dropped, commits,
 * loud_cuts, text }. commit_s = 0 turns chunking off, to show the old cap. */
typedef struct {
  size_t recognized;
  int    commits;
  int    loud_cuts;
  int    final_pass;
} vselftest;

static void st_nolock(vchunk *c) { (void)c; }

static char *st_recognize(vchunk *c, const float *pcm, size_t n) {
  vselftest *t = (vselftest *)c->ud;
  if (t->final_pass || c->commit_at == 0) return vchunk_join("", "x");
  if (n >= VOICE_CUT_FRAME) {
    double e = 0.0;
    for (size_t i = n - VOICE_CUT_FRAME / 2; i < n; i++) e += (double)pcm[i] * pcm[i];
    if (sqrt(e / (VOICE_CUT_FRAME / 2)) > 0.05) t->loud_cuts++;
  }
  t->recognized += n;
  t->commits++;
  char num[32];
  snprintf(num, sizeof num, "%zu", n);
  return vchunk_join("", num);
}

static int l_chunk_selftest(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_getfield(L, 1, "seconds");  double seconds  = luaL_optnumber(L, -1, 300); lua_pop(L, 1);
  lua_getfield(L, 1, "commit_s"); double commit_s = luaL_optnumber(L, -1, VOICE_COMMIT_SECONDS); lua_pop(L, 1);
  lua_getfield(L, 1, "tick_ms");  lua_Integer tick_ms = luaL_optinteger(L, -1, 500); lua_pop(L, 1);
  if (seconds <= 0 || seconds > 3600 || tick_ms <= 0) return luaL_error(L, "bad selftest arguments");

  vselftest t = {0};
  vchunk c = {0};
  c.cap = VOICE_MAX_SAMPLES;
  c.buf = (float *)malloc(c.cap * sizeof(float));
  c.snap = (float *)malloc(c.cap * sizeof(float));
  if (!c.buf || !c.snap) { free(c.buf); free(c.snap); return luaL_error(L, "out of memory"); }
  c.commit_at = (size_t)(commit_s * VOICE_SAMPLE_RATE);
  c.lock = c.unlock = st_nolock;
  c.recognize = st_recognize;
  c.ud = &t;

  const size_t block = VOICE_SAMPLE_RATE / 100;
  const size_t total = (size_t)(seconds * VOICE_SAMPLE_RATE);
  const size_t tick = (size_t)tick_ms * (VOICE_SAMPLE_RATE / 1000);
  const size_t period = VOICE_SAMPLE_RATE * 12 / 10, burst = VOICE_SAMPLE_RATE * 9 / 10;
  float pcm[VOICE_SAMPLE_RATE / 100];
  size_t fed = 0, since_tick = 0;
  while (fed < total) {
    size_t n = total - fed < block ? total - fed : block;
    for (size_t i = 0; i < n; i++) {
      size_t at = fed + i;
      pcm[i] = (at % period) < burst ? (float)(0.3 * sin(2.0 * 3.14159265358979 * 220.0 * (double)at / VOICE_SAMPLE_RATE))
                                     : 0.0f;
    }
    vchunk_append(&c, pcm, n);
    fed += n;
    since_tick += n;
    if (since_tick >= tick) {
      since_tick = 0;
      size_t have = vchunk_snapshot(&c, NULL);
      if (c.commit_at && have >= c.commit_at) vchunk_commit(&c, have);
    }
  }
  /* the final pass covers what is left */
  size_t rest = vchunk_snapshot(&c, NULL);
  t.recognized += rest;
  t.final_pass = 1;
  char *tail = rest ? c.recognize(&c, c.snap, rest) : NULL;
  char *text = vchunk_join(c.committed, tail);
  free(tail);

  lua_createtable(L, 0, 6);
  lua_pushinteger(L, (lua_Integer)fed);          lua_setfield(L, -2, "fed");
  lua_pushinteger(L, (lua_Integer)t.recognized); lua_setfield(L, -2, "recognized");
  lua_pushinteger(L, (lua_Integer)c.dropped);    lua_setfield(L, -2, "dropped");
  lua_pushinteger(L, t.commits);                 lua_setfield(L, -2, "commits");
  lua_pushinteger(L, t.loud_cuts);               lua_setfield(L, -2, "loud_cuts");
  lua_pushstring(L, text ? text : "");           lua_setfield(L, -2, "text");
  free(text);
  vchunk_reset(&c);
  free(c.buf);
  free(c.snap);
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
 * return the joined segment text (malloc'd; caller frees). The context is the
 * caller's to own -- the one-shot path loads and frees one per call, the
 * streaming path keeps one warm. `lang` is an ISO code ("en") or NULL for auto. */
static const char *whisper_run(struct whisper_context *ctx, const float *pcm, size_t n,
                               const char *lang, char **out_text) {
  *out_text = NULL;
  struct whisper_full_params wparams = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
  wparams.print_progress   = false;
  wparams.print_special    = false;
  wparams.print_realtime   = false;
  wparams.print_timestamps = false;
  wparams.translate        = false;
  wparams.single_segment   = false;
  wparams.language         = (lang && *lang) ? lang : NULL;
  wparams.n_threads        = 4;

  if (whisper_full(ctx, wparams, pcm, (int)n) != 0)
    return "whisper transcription failed";

  size_t cap = 256, len = 0;
  char *text = (char *)malloc(cap);
  if (!text) return "out of memory";
  text[0] = '\0';
  int nseg = whisper_full_n_segments(ctx);
  for (int i = 0; i < nseg; i++) {
    const char *seg = whisper_full_get_segment_text(ctx, i);
    if (!seg) continue;
    size_t sl = strlen(seg);
    if (len + sl + 1 > cap) {
      while (len + sl + 1 > cap) cap *= 2;
      char *nt = (char *)realloc(text, cap);
      if (!nt) { free(text); return "out of memory"; }
      text = nt;
    }
    memcpy(text + len, seg, sl);
    len += sl;
    text[len] = '\0';
  }
  *out_text = text;
  return NULL;
}

/* Run whisper over a finished buffer, loading and freeing the model for the
 * call. Used by the one-shot transcribe_wav; the streaming path keeps a context
 * warm instead. */
static const char *transcribe_pcm(const char *model_path, const float *pcm, size_t n,
                                  char **out_text) {
  struct whisper_context_params cparams = whisper_context_default_params();
  struct whisper_context *ctx = whisper_init_from_file_with_params(model_path, cparams);
  if (!ctx) return "failed to load whisper model";
  const char *err = whisper_run(ctx, pcm, n, "en", out_text);
  whisper_free(ctx);
  return err;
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
 * re-runs whisper over the audio not yet committed every ~0.5 s and posts the
 * committed text plus that partial; past VOICE_COMMIT_SECONDS it commits a
 * prefix (see "utterance chunking" above). Neither touches Lua: they hand text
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
  uv_mutex_t  cap_mtx;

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
static char *chunk_recognize(vchunk *c, const float *pcm, size_t n) {
  vstate *g = (vstate *)c->ud;
  char *text = NULL;
  if (whisper_run(g->ctx, pcm, n, g->lang, &text) != NULL) { free(text); return NULL; }
  return text;
}

/* miniaudio capture callback -- its own high-priority thread. Append the f32
 * mono frames to the pending audio; never allocates. Frames that do not fit
 * are counted in chunk.dropped, which the transcription thread reports. */
static void capture_cb(ma_device *dev, void *out, const void *in, ma_uint32 frames) {
  (void)out;
  vstate *g = (vstate *)dev->pUserData;
  const float *src = (const float *)in;
  if (!src || !g->chunk.buf) return;
  uv_mutex_lock(&g->cap_mtx);
  vchunk_append(&g->chunk, src, frames);
  uv_mutex_unlock(&g->cap_mtx);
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
static void emit_dropped(vstate *g, size_t dropped) {
  char msg[160];
  snprintf(msg, sizeof msg,
           "voice: transcription fell behind; %.1f s of audio was not transcribed",
           (double)dropped / VOICE_SAMPLE_RATE);
  char *dup = strdup(msg);
  uv_mutex_lock(&g->ev_mtx);
  free(g->pending_notice);
  g->pending_notice = dup;
  uv_mutex_unlock(&g->ev_mtx);
  uv_async_send(&g->async);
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

/* The transcription thread: snapshot the pending audio and re-run whisper
 * every ~0.5 s of new audio, posting committed text + the growing partial;
 * commit a prefix whenever the pending audio passes chunk.commit_at; on stop,
 * one final pass over what is left. */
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
  int seen_speech = 0, vad_done = 0;

  while (g->running) {
    size_t dropped = 0;
    size_t n = vchunk_snapshot(c, &dropped);
    if (dropped != reported) { reported = dropped; emit_dropped(g, dropped); }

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
        char *text = n > 0 ? c->recognize(c, snap, n) : NULL;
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
      char *text = c->recognize(c, snap, n);
      if (text) emit_partial(g, vchunk_join(c->committed, text));
      free(text);
      last_n = n;
    }
    uv_sleep(80);
  }

  /* Final pass for the explicit-stop path (VAD already delivered its own). */
  if (!vad_done) {
    size_t n = vchunk_snapshot(c, NULL);
    char *text = n > 0 ? c->recognize(c, snap, n) : NULL;
    g->final_text = vchunk_join(c->committed, text);   /* handed to l_stop */
    free(text);
  }
}

void boggart_voice_shutdown(void);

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
 * Partials arrive on the main thread as the user speaks; voice.stop returns the
 * finished text. The input box stays editable throughout. */
static int l_start(lua_State *L) {
#ifdef BOGGART_VOICE
  if (G.running) { lua_pushnil(L); lua_pushstring(L, "already listening"); return 2; }

  int has_opts = lua_istable(L, 1);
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

  /* open + start the capture device (16 kHz mono f32; miniaudio resamples) */
  ma_device_config cfg = ma_device_config_init(ma_device_type_capture);
  cfg.capture.format   = ma_format_f32;
  cfg.capture.channels = VOICE_CHANNELS;
  cfg.sampleRate       = VOICE_SAMPLE_RATE;
  cfg.dataCallback     = capture_cb;
  cfg.pUserData        = &G;
  if (ma_device_init(NULL, &cfg, &G.device) != MA_SUCCESS) {
    if (G.cbref != LUA_NOREF) { luaL_unref(L, LUA_REGISTRYINDEX, G.cbref); G.cbref = LUA_NOREF; }
    lua_pushnil(L); lua_pushstring(L, "no microphone available (or permission denied)"); return 2;
  }
  G.device_up = 1;
  if (ma_device_start(&G.device) != MA_SUCCESS) {
    ma_device_uninit(&G.device); G.device_up = 0;
    if (G.cbref != LUA_NOREF) { luaL_unref(L, LUA_REGISTRYINDEX, G.cbref); G.cbref = LUA_NOREF; }
    lua_pushnil(L); lua_pushstring(L, "could not start microphone capture"); return 2;
  }

  /* spin the transcription thread */
  G.running = 1;
  if (uv_thread_create(&G.thread, transcribe_thread, &G) != 0) {
    ma_device_stop(&G.device); ma_device_uninit(&G.device); G.device_up = 0;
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

  if (G.device_up) ma_device_stop(&G.device);
  G.running = 0;                    /* the thread finishes with a final pass */
  if (G.thread_up) { uv_thread_join(&G.thread); G.thread_up = 0; }
  if (G.device_up) { ma_device_uninit(&G.device); G.device_up = 0; }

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
  {"_chunk_selftest", l_chunk_selftest},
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
  if (G.running || G.thread_up) {
    if (G.device_up) ma_device_stop(&G.device);
    G.running = 0;
    if (G.thread_up) { uv_thread_join(&G.thread); G.thread_up = 0; }
    if (G.device_up) { ma_device_uninit(&G.device); G.device_up = 0; }
  }
  if (G.ctx) { whisper_free(G.ctx); G.ctx = NULL; }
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
