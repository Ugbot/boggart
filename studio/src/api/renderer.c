#include "api.h"
#include "renderer.h"
#include "rencache.h"
#include <stdlib.h>
#include <math.h>
void terminalrender_open(lua_State *L);
int f_image_decode(lua_State *L); /* imagedecode.c */


static RenColor checkcolor(lua_State *L, int idx, int def) {
  RenColor color;
  if (lua_isnoneornil(L, idx)) {
    return (RenColor) { def, def, def, 255 };
  }
  lua_rawgeti(L, idx, 1);
  lua_rawgeti(L, idx, 2);
  lua_rawgeti(L, idx, 3);
  lua_rawgeti(L, idx, 4);
  color.r = luaL_checknumber(L, -4);
  color.g = luaL_checknumber(L, -3);
  color.b = luaL_checknumber(L, -2);
  color.a = luaL_optnumber(L, -1, 255);
  lua_pop(L, 4);
  return color;
}


static int f_show_debug(lua_State *L) {
  luaL_checkany(L, 1);
  rencache_show_debug(lua_toboolean(L, 1));
  return 0;
}


static int f_get_size(lua_State *L) {
  int w, h;
  ren_get_size(&w, &h);
  lua_pushnumber(L, w);
  lua_pushnumber(L, h);
  return 2;
}


/* renderer.select_window(id) -> true | nil, err. Where the next frame draws:
 * a pop-out's id (system.open_window), or 0 for the main window. */
static int f_select_window(lua_State *L) {
  if (!ren_window_select((SDL_WindowID)luaL_checkinteger(L, 1))) {
    lua_pushnil(L); lua_pushstring(L, SDL_GetError()); return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}


static int f_begin_frame(lua_State *L) {
  rencache_begin_frame();
  return 0;
}


static int f_end_frame(lua_State *L) {
  rencache_end_frame();
  return 0;
}

static int f_terminal_replay_stats(lua_State *L) {
  RenCacheStats stats = rencache_stats();
  RenGlyphStats glyphs=stats.glyphs;
  lua_createtable(L,0,11);
  lua_pushinteger(L,(lua_Integer)stats.rows_queued); lua_setfield(L,-2,"rows_queued");
  lua_pushinteger(L,(lua_Integer)stats.rows_replayed); lua_setfield(L,-2,"rows_replayed");
  lua_pushinteger(L,(lua_Integer)stats.rows_skipped); lua_setfield(L,-2,"rows_skipped");
  lua_pushinteger(L,stats.dirty_rects); lua_setfield(L,-2,"dirty_rects");
  lua_pushinteger(L,(lua_Integer)glyphs.quads); lua_setfield(L,-2,"glyph_quads");
  lua_pushinteger(L,(lua_Integer)glyphs.batches); lua_setfield(L,-2,"glyph_batches");
  lua_pushinteger(L,(lua_Integer)glyphs.texture_switches); lua_setfield(L,-2,"glyph_texture_switches");
  lua_pushboolean(L,glyphs.shared_style_atlases); lua_setfield(L,-2,"shared_style_atlases");
  lua_pushinteger(L,(lua_Integer)glyphs.shared_atlas_bytes);lua_setfield(L,-2,"shared_atlas_bytes");
  lua_pushinteger(L,(lua_Integer)glyphs.standalone_atlas_bytes);lua_setfield(L,-2,"standalone_atlas_bytes");
  lua_pushstring(L,glyphs.backend ? glyphs.backend : "unknown");lua_setfield(L,-2,"renderer_backend");
  return 1;
}
static int f_test_cluster_shaping(lua_State *L) {
  luaL_checktype(L,1,LUA_TBOOLEAN);
  lua_pushboolean(L,ren_test_cluster_shaping(lua_toboolean(L,1)));return 1;
}
static int f_test_style_atlas_sharing(lua_State *L) {
  luaL_checktype(L,1,LUA_TBOOLEAN);
  lua_pushboolean(L,ren_test_style_atlas_sharing(lua_toboolean(L,1)));return 1;
}


static int f_set_clip_rect(lua_State *L) {
  RenRect rect;
  rect.x = luaL_checknumber(L, 1);
  rect.y = luaL_checknumber(L, 2);
  rect.width = luaL_checknumber(L, 3);
  rect.height = luaL_checknumber(L, 4);
  rencache_set_clip_rect(rect);
  return 0;
}


static int f_draw_rect(lua_State *L) {
  RenRect rect;
  rect.x = luaL_checknumber(L, 1);
  rect.y = luaL_checknumber(L, 2);
  rect.width = luaL_checknumber(L, 3);
  rect.height = luaL_checknumber(L, 4);
  RenColor color = checkcolor(L, 5, 255);
  rencache_draw_rect(rect, color);
  return 0;
}


static int f_draw_line(lua_State *L) {
  float x0 = luaL_checknumber(L, 1);
  float y0 = luaL_checknumber(L, 2);
  float x1 = luaL_checknumber(L, 3);
  float y1 = luaL_checknumber(L, 4);
  RenColor color = checkcolor(L, 5, 255);
  float thickness = luaL_optnumber(L, 6, 1.0);
  rencache_draw_line(x0, y0, x1, y1, thickness, color);
  return 0;
}


static int f_draw_text(lua_State *L) {
  RenFont **font = luaL_checkudata(L, 1, API_TYPE_FONT);
  const char *text = luaL_checkstring(L, 2);
  int x = luaL_checknumber(L, 3);
  int y = luaL_checknumber(L, 4);
  RenColor color = checkcolor(L, 5, 255);
  luaL_argcheck(L,*font!=NULL,1,"closed font");
  x = rencache_draw_text(*font, text, x, y, color);
  lua_pushnumber(L, x);
  return 1;
}
static int f_draw_grid(lua_State *L) {
  RenFont **font=luaL_checkudata(L,1,API_TYPE_FONT);
  size_t length;const char *text=luaL_checklstring(L,2,&length);
  double x=luaL_checknumber(L,3),y=luaL_checknumber(L,4);
  luaL_argcheck(L,isfinite(x) && x>=-100000000 && x<=100000000,3,"position out of range");
  luaL_argcheck(L,isfinite(y) && y>=-100000000 && y<=100000000,4,"position out of range");
  RenColor color=checkcolor(L,5,255);
  luaL_argcheck(L,*font!=NULL,1,"closed font");int end;
  if(!rencache_draw_grid(*font,text,length,(int)x,(int)y,color,&end))return luaL_error(L,"cannot prepare grid text");
  lua_pushinteger(L,end);return 1;
}


/* ---- images ---------------------------------------------------------------
 * renderer.image_from_rgba(bytes, w, h) -> Image, renderer.draw_image(img, ...).
 * The pixels come from Lua (a decoded PNG/JPG, or a rasterised PDF page later)
 * as a tightly-packed RGBA byte string; RenColor is BGRA, so channels are
 * reordered on upload. The Image is a GC userdata that frees its RenImage; the
 * VIEW must keep a reference for as long as it draws it (rencache commands are
 * pushed and consumed within one frame, so the pixels only need to outlive the
 * draw() that referenced them). */
static int f_image_from_rgba(lua_State *L) {
  size_t len;
  const char *data = luaL_checklstring(L, 1, &len);
  int w = luaL_checkinteger(L, 2);
  int h = luaL_checkinteger(L, 3);
  if (w <= 0 || h <= 0) { return luaL_error(L, "image dimensions must be positive"); }
  if (len < (size_t) w * (size_t) h * 4) {
    return luaL_error(L, "rgba buffer too small: need %d bytes, got %d", w * h * 4, (int) len);
  }
  RenImage **ud = lua_newuserdata(L, sizeof(RenImage *));
  *ud = NULL;
  luaL_setmetatable(L, API_TYPE_IMAGE);
  RenImage *img = ren_new_image(w, h);
  const unsigned char *p = (const unsigned char *) data;
  int n = w * h;
  for (int i = 0; i < n; i++) {
    img->pixels[i].r = p[i * 4 + 0];
    img->pixels[i].g = p[i * 4 + 1];
    img->pixels[i].b = p[i * 4 + 2];
    img->pixels[i].a = p[i * 4 + 3];
  }
  *ud = img;
  return 1;
}

/* stb_image, from studio/src/stbimage.c. Declared here so this TU need not pull
 * in the 7k-line header. */
unsigned char *stbi_load(const char *filename, int *x, int *y, int *comp, int req_comp);
void stbi_image_free(void *retval_from_stbi_load);
const char *stbi_failure_reason(void);

/* renderer.image_from_file(path) -> Image | nil, err. Decodes PNG/JPEG/... to
 * RGBA (used for inline Markdown images). */
static int f_image_from_file(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  int w, h, comp;
  unsigned char *data = stbi_load(path, &w, &h, &comp, 4); /* force 4-channel RGBA */
  if (!data) {
    const char *why = stbi_failure_reason();
    lua_pushnil(L);
    lua_pushstring(L, why ? why : "could not decode image");
    return 2;
  }
  RenImage **ud = lua_newuserdata(L, sizeof(RenImage *));
  *ud = NULL;
  luaL_setmetatable(L, API_TYPE_IMAGE);
  RenImage *img = ren_new_image(w, h);
  int n = w * h;
  for (int i = 0; i < n; i++) {
    img->pixels[i].r = data[i * 4 + 0];
    img->pixels[i].g = data[i * 4 + 1];
    img->pixels[i].b = data[i * 4 + 2];
    img->pixels[i].a = data[i * 4 + 3];
  }
  stbi_image_free(data);
  *ud = img;
  return 1;
}

unsigned char *stbi_load_from_memory(const unsigned char *buffer, int len, int *x, int *y,
                                     int *comp, int req_comp);

/* renderer.image_from_bytes(bytes [, max_w, max_h]) -> Image | nil, err.
 * Decodes an in-memory PNG/JPEG/GIF (a pasted screenshot, an image block of
 * the transcript) and, given a box, shrinks it to fit by averaging. The
 * shrink is why this exists beside image_from_file: draw_image uploads the
 * whole RenImage every frame, so a 4000px screenshot drawn as a thumbnail
 * would push 64 MB to the GPU per frame. Never enlarges. */
static int f_image_from_bytes(lua_State *L) {
  size_t len;
  const char *bytes = luaL_checklstring(L, 1, &len);
  lua_Integer max_w = luaL_optinteger(L, 2, 0);
  lua_Integer max_h = luaL_optinteger(L, 3, 0);
  if (len == 0 || len > 0x7fffffff) {
    lua_pushnil(L); lua_pushstring(L, "no image bytes"); return 2;
  }
  int w, h, comp;
  unsigned char *data = stbi_load_from_memory((const unsigned char *) bytes, (int) len, &w, &h, &comp, 4);
  if (!data) {
    const char *why = stbi_failure_reason();
    lua_pushnil(L);
    lua_pushstring(L, why ? why : "could not decode image");
    return 2;
  }
  int tw = w, th = h;
  if (max_w > 0 && tw > max_w) { th = (int) ((double) th * max_w / tw); tw = (int) max_w; }
  if (max_h > 0 && th > max_h) { tw = (int) ((double) tw * max_h / th); th = (int) max_h; }
  if (tw < 1) { tw = 1; }
  if (th < 1) { th = 1; }
  RenImage **ud = lua_newuserdata(L, sizeof(RenImage *));
  *ud = NULL;
  luaL_setmetatable(L, API_TYPE_IMAGE);
  RenImage *img = ren_new_image(tw, th);
  for (int ty = 0; ty < th; ty++) {
    int y0 = (int) ((long long) ty * h / th), y1 = (int) ((long long) (ty + 1) * h / th);
    if (y1 <= y0) { y1 = y0 + 1; }
    for (int tx = 0; tx < tw; tx++) {
      int x0 = (int) ((long long) tx * w / tw), x1 = (int) ((long long) (tx + 1) * w / tw);
      if (x1 <= x0) { x1 = x0 + 1; }
      unsigned long long acc[4] = { 0, 0, 0, 0 }, n = 0;
      for (int sy = y0; sy < y1; sy++) {
        const unsigned char *p = data + ((size_t) sy * w + x0) * 4;
        for (int sx = x0; sx < x1; sx++, p += 4, n++) {
          acc[0] += p[0]; acc[1] += p[1]; acc[2] += p[2]; acc[3] += p[3];
        }
      }
      RenColor *out = &img->pixels[ty * tw + tx];
      out->r = (unsigned char) (acc[0] / n);
      out->g = (unsigned char) (acc[1] / n);
      out->b = (unsigned char) (acc[2] / n);
      out->a = (unsigned char) (acc[3] / n);
    }
  }
  stbi_image_free(data);
  *ud = img;
  lua_pushinteger(L, w);
  lua_pushinteger(L, h);
  return 3;
}

static int f_image_gc(lua_State *L) {
  RenImage **ud = luaL_checkudata(L, 1, API_TYPE_IMAGE);
  if (*ud) { ren_free_image(*ud); *ud = NULL; }
  return 0;
}

/* image:close() frees the pixels now. The collector sees a few bytes of userdata
 * and is in no hurry for what may be 16 MB behind it. Not from a draw(): the
 * frame being built still points at what it has drawn. */
static int f_image_close(lua_State *L) { return f_image_gc(L); }

static int f_image_size(lua_State *L) {
  RenImage **ud = luaL_checkudata(L, 1, API_TYPE_IMAGE);
  if (!*ud) { return 0; }
  lua_pushinteger(L, (*ud)->width);
  lua_pushinteger(L, (*ud)->height);
  return 2;
}

/* renderer.draw_image(image, x, y [, w, h [, color]]) -- scaled to w x h. */
static int f_draw_image(lua_State *L) {
  RenImage **ud = luaL_checkudata(L, 1, API_TYPE_IMAGE);
  RenImage *img = *ud;
  if (!img) { return 0; }
  RenRect dst;
  dst.x = luaL_checknumber(L, 2);
  dst.y = luaL_checknumber(L, 3);
  dst.width  = luaL_optnumber(L, 4, img->width);
  dst.height = luaL_optnumber(L, 5, img->height);
  RenColor color = checkcolor(L, 6, 255);
  RenRect sub = { 0, 0, img->width, img->height };
  rencache_draw_image(img, sub, dst, color);
  return 0;
}


static const luaL_Reg lib[] = {
  { "show_debug",      f_show_debug      },
  { "get_size",        f_get_size        },
  { "select_window",   f_select_window   },
  { "begin_frame",     f_begin_frame     },
  { "end_frame",       f_end_frame       },
  { "terminal_replay_stats", f_terminal_replay_stats },
  { "set_clip_rect",   f_set_clip_rect   },
  { "draw_rect",       f_draw_rect       },
  { "draw_line",       f_draw_line       },
  { "draw_text",       f_draw_text       },
  { "draw_grid",       f_draw_grid       },
  { "image_from_rgba", f_image_from_rgba },
  { "image_from_file", f_image_from_file },
  { "image_from_bytes", f_image_from_bytes },
  { "image_decode",    f_image_decode    },
  { "draw_image",      f_draw_image      },
  { NULL,              NULL              }
};


int luaopen_renderer_font(lua_State *L);

int luaopen_renderer(lua_State *L) {
  luaL_newlib(L, lib);
  if(getenv("BOGGART_STUDIO_SCRIPT")) {
    lua_pushcfunction(L,f_test_cluster_shaping);lua_setfield(L,-2,"_test_cluster_shaping");
    lua_pushcfunction(L,f_test_style_atlas_sharing);lua_setfield(L,-2,"_test_style_atlas_sharing");
  }
  terminalrender_open(L);

  /* the Image userdata metatype: frees its RenImage on GC, and answers :size(). */
  luaL_newmetatable(L, API_TYPE_IMAGE);
  lua_pushcfunction(L, f_image_gc);
  lua_setfield(L, -2, "__gc");
  lua_newtable(L);
  lua_pushcfunction(L, f_image_size);
  lua_setfield(L, -2, "size");
  lua_pushcfunction(L, f_image_close);
  lua_setfield(L, -2, "close");
  lua_setfield(L, -2, "__index");
  lua_pop(L, 1);

  luaopen_renderer_font(L);
  lua_setfield(L, -2, "font");
  return 1;
}
