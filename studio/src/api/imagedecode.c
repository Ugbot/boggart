/* renderer.image_decode(bytes [, base64]) -> job. A picture that is replaced many
 * times a second (a web page shown in a pane): a JPEG for a Retina pane takes
 * longer to decode than one frame lasts, so it is done on libuv's pool
 * (src/lwork.c). job:done(), then job:result() -> Image | nil, why. The loop is
 * woken when it is done. */
#include <limits.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include "api.h"
#include "renderer.h"
#include "../../../src/lwork.h"

#define DECODE_MAX_BYTES (64 * 1024 * 1024)
#define DECODE_MAX_PIXELS (64 * 1024 * 1024)

/* stb_image, from studio/src/stbimage.c */
unsigned char *stbi_load_from_memory(const unsigned char *, int, int *, int *, int *, int);
int stbi_info_from_memory(const unsigned char *, int, int *, int *, int *);
void stbi_image_free(void *);

typedef struct {
  unsigned char *bytes;
  size_t len;
  bool base64;
  RenImage *image;
  const char *why;
} Decode;

static int sextet(unsigned char c) {
  if (c >= 'A' && c <= 'Z') { return c - 'A'; }
  if (c >= 'a' && c <= 'z') { return c - 'a' + 26; }
  if (c >= '0' && c <= '9') { return c - '0' + 52; }
  return c == '+' ? 62 : c == '/' ? 63 : -1;
}

/* In place: three bytes out for four in, so the output never catches up. */
static bool unbase64(unsigned char *s, size_t *len) {
  signed char table[256];
  for (int i = 0; i < 256; i++) { table[i] = (signed char)sextet((unsigned char)i); }
  size_t n = *len, out = 0;
  while (n && s[n - 1] == '=' && *len - n < 2) { n--; }
  unsigned acc = 0; int bits = 0;
  for (size_t i = 0; i < n; i++) {
    int v = table[s[i]];
    if (v < 0) { return false; }
    acc = acc << 6 | (unsigned)v;
    bits += 6;
    if (bits >= 8) { bits -= 8; s[out++] = (unsigned char)(acc >> bits); acc &= (1u << bits) - 1; }
  }
  *len = out;
  return true;
}

/* On a pool thread: no lua_State, no renderer. */
static void decode_run(void *ctx) {
  Decode *d = ctx;
  int w = 0, h = 0, comp = 0;
  if (d->base64 && !unbase64(d->bytes, &d->len)) { d->why = "not base64"; return; }
  if (!stbi_info_from_memory(d->bytes, (int)d->len, &w, &h, &comp) || w <= 0 || h <= 0) { d->why = "not a picture"; return; }
  if ((long long)w * h > DECODE_MAX_PIXELS) { d->why = "picture too large"; return; }
  unsigned char *rgba = stbi_load_from_memory(d->bytes, (int)d->len, &w, &h, &comp, 4);
  if (!rgba) { d->why = "could not decode picture"; return; }
  /* stb's block becomes the picture: a page is 14 MB of pixels at 2x, many times a
   * second, and there is no need for a second copy. */
  RenColor *pixels = (RenColor *)rgba;
  size_t n = (size_t)w * (size_t)h;
  for (size_t i = 0; i < n; i++) {
    const unsigned char *p = rgba + i * 4;
    RenColor c = { .r = p[0], .g = p[1], .b = p[2], .a = p[3] };
    pixels[i] = c;
  }
  d->image = ren_adopt_image(pixels, w, h, stbi_image_free);
  d->image->keep = true;
  d->image->opaque = comp == 1 || comp == 3;
}

static int decode_push(lua_State *L, void *ctx) {
  Decode *d = ctx;
  if (!d->image) { lua_pushnil(L); lua_pushstring(L, d->why); return 2; }
  RenImage **ud = lua_newuserdata(L, sizeof(RenImage *));
  *ud = NULL;
  luaL_setmetatable(L, API_TYPE_IMAGE);
  *ud = d->image;
  d->image = NULL;
  return 1;
}

static void decode_free(void *ctx) {
  Decode *d = ctx;
  if (d->image) { ren_free_image(d->image); }
  free(d->bytes);
  free(d);
}

int f_image_decode(lua_State *L) {
  size_t len;
  const char *bytes = luaL_checklstring(L, 1, &len);
  bool base64 = lua_toboolean(L, 2);
  luaL_argcheck(L, len > 0 && len <= DECODE_MAX_BYTES, 1, "no picture, or one too large");
  Decode *d = calloc(1, sizeof *d);
  if (d) { d->bytes = malloc(len); }
  if (!d || !d->bytes) { free(d); return luaL_error(L, "out of memory"); }
  memcpy(d->bytes, bytes, len);
  d->len = len; d->base64 = base64;
  return bogjob_call(L, 1, d, decode_run, decode_push, decode_free);
}
