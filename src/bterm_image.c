/* Inline images: kitty graphics (APC G), sixel (DCS q) and iTerm2 inline
 * files (OSC 1337;File=). Written for boggart from the protocol documents:
 *   https://sw.kovidgoyal.net/kitty/graphics-protocol/
 *   https://vt100.net/docs/vt3xx-gp/chapter14.html (sixel)
 *   https://iterm2.com/documentation-images.html
 *
 * The terminal stores what was sent and where it went; it decodes nothing a
 * renderer can decode better. Sixel and raw kitty pixels become RGBA here
 * because no renderer reads those formats; PNG/JPEG/GIF stay as file bytes,
 * of which only the header is read, for the size.
 *
 * Supported: kitty a=t/T/p/d/q with direct, file, temp-file and
 * shared-memory (t=d/f/t/s) transmission, zlib compression (o=z),
 * f=24/32/100, chunking (m=1), c/r sizing, z, C=1 and q; sixel with raster
 * attributes, RGB and HLS colour registers and repeats; iTerm2 File= and
 * MultipartFile/FilePart/FileEnd with inline=1 and width/height in cells, px,
 * % or auto. Not supported, answered with an error where the protocol has one:
 * kitty animation and Unicode placeholders.
 */
#include "bterm_internal.h"
#include "binflate.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

/* One image may be 64 MiB decoded (a 4096x4096 RGBA frame); all images of a
 * terminal 256 MiB, past which the oldest go. A program can send endless
 * images; the host's memory is not its to spend. */
#define BT_IMAGE_MAX ((size_t)64 << 20)
#define BT_IMAGE_QUOTA ((size_t)256 << 20)
#define BT_IMAGE_SIDE 16384u
#define BT_SIXEL_SIDE 4096u
/* Footprint cell when the host never reported its own (bterm_set_cell_size). */
#define BT_DEFAULT_CELL_W 10u
#define BT_DEFAULT_CELL_H 20u

typedef struct { uint8_t *data; size_t length, capacity, limit; bool overflow; } bt_bytes;
typedef struct { uint32_t acc; unsigned bits; } bt_base64;
typedef struct {
  uint64_t serial; uint32_t id; bool anonymous;
  bterm_image_format format; uint32_t width, height;
  uint8_t *data; size_t size;
} bt_image;
typedef struct {
  uint64_t serial, order; uint32_t placement;
  int64_t row; size_t column, columns, rows;
  uint32_t display_width, display_height, cell_width, cell_height; int32_t z;
} bt_placement;
typedef struct {
  char a, t, o, d; uint32_t f, s, v, i, p, c, r, m, q, C, S, O; int32_t z;
} bt_kitty;
enum { APC_IDLE, APC_FIRST, APC_CONTROL, APC_PAYLOAD, APC_IGNORE };
enum { ITERM_IDLE, ITERM_ARGS, ITERM_DATA, ITERM_END, ITERM_IGNORE };
enum { SIXEL_DATA, SIXEL_REPEAT, SIXEL_COLOR, SIXEL_RASTER };
typedef struct {
  uint8_t *pixels; uint32_t capacity_w, capacity_h, used_w, used_h, raster_w, raster_h;
  uint32_t x, y, palette[256], color, params[8], nparams, repeat; int mode; bool active;
} bt_sixel;
struct bt_images {
  bt_image *images; size_t count, capacity, bytes;
  bt_placement *placements[2]; size_t placed[2], placed_capacity[2];
  uint64_t serial, order, generation;
  /* kitty: the APC being read and, across m=1 chunks, the command it began */
  int apc; char control[1024]; size_t control_length;
  bt_kitty command; bool chunking; bt_bytes payload; bt_base64 decoder;
  /* iTerm2: a File= OSC, possibly longer than the parser's buffer */
  int iterm; bool iterm_streaming, multipart, multipart_ready; char args[2048]; size_t args_length;
  bt_bytes file; bt_base64 file_decoder;
  bt_sixel sixel;
};

static bt_images *images(bterm *t) {
  if (!t->images && !(t->images = calloc(1, sizeof *t->images))) t->failed = true;
  return t->images;
}
static void changed(bterm *t) {
  t->images->generation++;
  lpage_damage_all(bt_active(t)->screen);
}
static bool bytes_push(bt_bytes *b, uint8_t byte) {
  if (b->overflow) return false;
  if (b->length == b->capacity) {
    size_t want = b->capacity ? b->capacity * 2 : 4096;
    if (b->limit && want > b->limit) want = b->limit;
    if (want <= b->length) { b->overflow = true; return false; }
    uint8_t *grown = realloc(b->data, want);
    if (!grown) { b->overflow = true; return false; }
    b->data = grown; b->capacity = want;
  }
  b->data[b->length++] = byte; return true;
}
static void bytes_reset(bt_bytes *b, size_t limit) {
  free(b->data); *b = (bt_bytes){NULL, 0, 0, limit, false};
}
/* Streaming base64. '=' ends a quantum, so chunks that each carry their own
 * padding (some kitty clients pad every chunk) still decode in order. */
static void base64_put(bt_base64 *d, bt_bytes *out, uint8_t c) {
  int v;
  if (c >= 'A' && c <= 'Z') v = c - 'A';
  else if (c >= 'a' && c <= 'z') v = c - 'a' + 26;
  else if (c >= '0' && c <= '9') v = c - '0' + 52;
  else if (c == '+' || c == '-') v = 62;
  else if (c == '/' || c == '_') v = 63;
  else { if (c == '=') d->acc = d->bits = 0; return; }
  d->acc = (d->acc << 6) | (uint32_t)v; d->bits += 6;
  if (d->bits >= 8) { d->bits -= 8; bytes_push(out, (uint8_t)(d->acc >> d->bits)); d->acc &= (1u << d->bits) - 1; }
}

/* ---- store ------------------------------------------------------------ */
static bt_image *find_serial(bt_images *im, uint64_t serial) {
  for (size_t i = 0; i < im->count; i++) if (im->images[i].serial == serial) return &im->images[i];
  return NULL;
}
static bt_image *find_id(bt_images *im, uint32_t id) {
  for (size_t i = 0; i < im->count; i++) if (!im->images[i].anonymous && im->images[i].id == id) return &im->images[i];
  return NULL;
}
static bool placed_anywhere(bt_images *im, uint64_t serial) {
  for (unsigned b = 0; b < 2; b++) for (size_t i = 0; i < im->placed[b]; i++)
    if (im->placements[b][i].serial == serial) return true;
  return false;
}
static void drop_image(bt_images *im, size_t index) {
  bt_image *g = &im->images[index];
  im->bytes -= g->size; free(g->data);
  memmove(g, g + 1, (im->count - index - 1) * sizeof *g); im->count--;
}
static void drop_placement(bt_images *im, unsigned buffer, size_t index) {
  bt_placement *p = &im->placements[buffer][index]; uint64_t serial = p->serial;
  memmove(p, p + 1, (im->placed[buffer] - index - 1) * sizeof *p); im->placed[buffer]--;
  /* An anonymous image (sixel, iTerm2, kitty without an id) cannot be placed
   * again, so it lives exactly as long as its placement. */
  bt_image *g = find_serial(im, serial);
  if (g && g->anonymous && !placed_anywhere(im, serial)) drop_image(im, (size_t)(g - im->images));
}
static void unplace_serial(bt_images *im, uint64_t serial) {
  for (unsigned b = 0; b < 2; b++)
    for (size_t i = im->placed[b]; i-- > 0;) if (im->placements[b][i].serial == serial) drop_placement(im, b, i);
}
static void delete_image(bt_images *im, bt_image *g) {
  uint64_t serial = g->serial; unplace_serial(im, serial);
  if ((g = find_serial(im, serial))) drop_image(im, (size_t)(g - im->images));
}
/* Takes ownership of data. Returns the new image's serial, 0 on failure. */
static uint64_t store(bterm *t, uint32_t id, bterm_image_format format, uint32_t width, uint32_t height, uint8_t *data, size_t size) {
  bt_images *im = t->images;
  if (id) { bt_image *old = find_id(im, id); if (old) delete_image(im, old); }
  /* Make room oldest first, preferring images nothing shows any more. */
  for (int pass = 0; pass < 2 && im->bytes + size > BT_IMAGE_QUOTA; pass++)
    for (size_t i = 0; i < im->count && im->bytes + size > BT_IMAGE_QUOTA;) {
      if (pass == 0 && placed_anywhere(im, im->images[i].serial)) { i++; continue; }
      size_t before = im->count; delete_image(im, &im->images[i]);
      if (im->count == before) i++;
    }
  if (im->count == im->capacity) {
    size_t want = im->capacity ? im->capacity * 2 : 8;
    bt_image *grown = realloc(im->images, want * sizeof *grown);
    if (!grown) { free(data); t->failed = true; return 0; }
    im->images = grown; im->capacity = want;
  }
  uint64_t serial = ++im->serial;
  im->images[im->count++] = (bt_image){serial, id, id == 0, format, width, height, data, size};
  im->bytes += size; return serial;
}

/* ---- placement -------------------------------------------------------- */
enum { CURSOR_STAY, CURSOR_AFTER, CURSOR_BELOW };
static uint32_t cell_w(const bterm *t) { return t->cell_width ? t->cell_width : BT_DEFAULT_CELL_W; }
static uint32_t cell_h(const bterm *t) { return t->cell_height ? t->cell_height : BT_DEFAULT_CELL_H; }
/* Anchor an image at the cursor and move the cursor over it the way each
 * protocol does: kitty and iTerm2 leave it just right of the image on its last
 * row; sixel at the image's left edge on the row below. Moving uses index, so
 * an image taller than the space left scrolls the screen, image included. */
static void place(bterm *t, uint64_t serial, uint32_t placement, uint32_t width, uint32_t height,
                  uint32_t columns, uint32_t rows, int32_t z, int cursor) {
  bt_images *im = t->images; bt_buffer *b = bt_active(t); unsigned buffer = t->active;
  uint32_t cw = cell_w(t), ch = cell_h(t);
  if (columns || rows) {
    /* kitty c/r: stretch to the given cells; a missing one keeps the aspect */
    if (!columns) columns = (uint32_t)(((uint64_t)rows * ch * width / (height ? height : 1) + cw - 1) / cw);
    if (!rows) rows = (uint32_t)(((uint64_t)columns * cw * height / (width ? width : 1) + ch - 1) / ch);
    width = columns * cw; height = rows * ch;
  } else {
    columns = (width + cw - 1) / cw; rows = (height + ch - 1) / ch;
  }
  if (!columns) columns = 1;
  if (!rows) rows = 1;
  bt_image *g = find_serial(im, serial);
  if (placement && g && !g->anonymous)
    for (size_t i = im->placed[buffer]; i-- > 0;) {
      bt_placement *p = &im->placements[buffer][i];
      if (p->serial == serial && p->placement == placement) drop_placement(im, buffer, i);
    }
  if (im->placed[buffer] == im->placed_capacity[buffer]) {
    size_t want = im->placed_capacity[buffer] ? im->placed_capacity[buffer] * 2 : 8;
    bt_placement *grown = realloc(im->placements[buffer], want * sizeof *grown);
    if (!grown) { t->failed = true; return; }
    im->placements[buffer] = grown; im->placed_capacity[buffer] = want;
  }
  size_t x = b->cursor.x;
  im->placements[buffer][im->placed[buffer]++] = (bt_placement){serial, ++im->order, placement,
    (int64_t)b->cursor.y, x, columns, rows, width, height, cw, ch, z};
  changed(t);
  if (cursor == CURSOR_STAY) return;
  for (uint32_t i = 1; i < rows; i++) bt_index(t, false);
  if (cursor == CURSOR_BELOW) { bt_index(t, false); b->cursor.x = x; return; }
  size_t after = x + columns;
  b->cursor.x = after < t->columns ? after : t->columns - 1;
  b->cursor.pending_wrap = false;
}
void bt_images_scroll(bterm *t, size_t top, size_t bottom, int amount, bool history) {
  bt_images *im = t->images; unsigned buffer = t->active;
  if (!im || !im->placed[buffer] || !amount) return;
  /* Only a scroll of the primary screen from its top row feeds history. */
  bool into_history = history && !t->active && top == 0 && amount > 0;
  int64_t kept = (int64_t)lpage_history_count(bt_active(t)->screen);
  bool moved = false;
  for (size_t i = im->placed[buffer]; i-- > 0;) {
    bt_placement *p = &im->placements[buffer][i];
    bool inside = p->row >= (int64_t)top && p->row <= (int64_t)bottom;
    if (!inside && !(into_history && p->row < 0)) continue;
    p->row -= amount; moved = true;
    if ((inside && !into_history && p->row < (int64_t)top) || p->row > (int64_t)bottom || p->row < -kept)
      drop_placement(im, buffer, i);
  }
  if (moved) im->generation++;
}
void bt_images_wipe_row(bterm *t, size_t row) {
  bt_images *im = t->images; unsigned buffer = t->active;
  if (!im || !im->placed[buffer]) return;
  bool dropped = false;
  for (size_t i = im->placed[buffer]; i-- > 0;)
    if (im->placements[buffer][i].row == (int64_t)row) { drop_placement(im, buffer, i); dropped = true; }
  if (dropped) im->generation++;
}
void bt_images_clear_history(bterm *t) {
  bt_images *im = t->images;
  if (!im) return;
  bool dropped = false;
  for (size_t i = im->placed[0]; i-- > 0;)
    if (im->placements[0][i].row < 0) { drop_placement(im, 0, i); dropped = true; }
  if (dropped) im->generation++;
}
/* A resize moves content relative to the screen top (reflow, rows pushed to
 * or pulled from history); the cursor row moves the same way, so the caller
 * passes its delta. */
void bt_images_shift(bterm *t, unsigned buffer, int64_t rows) {
  bt_images *im = t->images;
  if (!im || !im->placed[buffer] || !rows) return;
  const lpage_screen *s = t->buffers[buffer].screen;
  int64_t kept = s ? (int64_t)lpage_history_count(s) : 0, last = (int64_t)t->rows - 1;
  for (size_t i = im->placed[buffer]; i-- > 0;) {
    bt_placement *p = &im->placements[buffer][i]; p->row += rows;
    if (p->row < -kept || p->row > last) drop_placement(im, buffer, i);
  }
  im->generation++;
}
void bt_images_reset(bterm *t) {
  bt_images *im = t->images;
  if (!im) return;
  uint64_t generation = im->generation;
  bt_images_free(t);
  if ((t->images = calloc(1, sizeof *t->images))) t->images->generation = generation + 1;
}
void bt_images_free(bterm *t) {
  bt_images *im = t->images;
  if (!im) return;
  for (size_t i = 0; i < im->count; i++) free(im->images[i].data);
  free(im->images); free(im->placements[0]); free(im->placements[1]);
  free(im->payload.data); free(im->file.data); free(im->sixel.pixels);
  free(im); t->images = NULL;
}
size_t bterm_images(const bterm *t, bterm_image *out, size_t capacity) {
  const bt_images *im = t->images;
  if (!im) return 0;
  unsigned buffer = t->active; size_t n = 0;
  for (size_t i = 0; i < im->placed[buffer]; i++) {
    const bt_placement *p = &im->placements[buffer][i];
    const bt_image *g = NULL;
    for (size_t k = 0; k < im->count; k++) if (im->images[k].serial == p->serial) { g = &im->images[k]; break; }
    if (!g) continue;
    if (n++ >= capacity) continue;
    out[n - 1] = (bterm_image){g->serial, g->anonymous ? 0 : g->id, p->placement, g->format, g->width, g->height,
      g->data, g->size, p->row, p->column, p->columns, p->rows,
      p->display_width, p->display_height, p->cell_width, p->cell_height, p->z};
  }
  return n;
}
uint64_t bterm_images_generation(const bterm *t) { return t->images ? t->images->generation : 0; }

/* ---- file formats ----------------------------------------------------- */
static uint32_t be16(const uint8_t *p) { return (uint32_t)p[0] << 8 | p[1]; }
static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
/* The size from a PNG, JPEG or GIF header; 0 for anything else. */
static bterm_image_format sniff(const uint8_t *d, size_t n, uint32_t *w, uint32_t *h) {
  *w = *h = 0;
  if (n >= 24 && !memcmp(d, "\x89PNG\r\n\x1a\n", 8) && !memcmp(d + 12, "IHDR", 4)) {
    *w = be32(d + 16); *h = be32(d + 20); return BTERM_IMAGE_PNG;
  }
  if (n >= 10 && (!memcmp(d, "GIF87a", 6) || !memcmp(d, "GIF89a", 6))) {
    *w = d[6] | (uint32_t)d[7] << 8; *h = d[8] | (uint32_t)d[9] << 8; return BTERM_IMAGE_GIF;
  }
  if (n >= 4 && d[0] == 0xff && d[1] == 0xd8) {
    for (size_t i = 2; i + 9 < n;) {
      if (d[i] != 0xff) return 0;
      uint8_t m = d[i + 1];
      if (m == 0xff) { i++; continue; }
      if (m >= 0xc0 && m <= 0xcf && m != 0xc4 && m != 0xc8 && m != 0xcc) {
        *h = be16(d + i + 5); *w = be16(d + i + 7); return BTERM_IMAGE_JPEG;
      }
      if (m == 0xd9 || m == 0xda) return 0;
      i += 2 + be16(d + i + 2);
    }
  }
  return 0;
}
static bool sane(uint32_t w, uint32_t h) { return w && h && w <= BT_IMAGE_SIDE && h <= BT_IMAGE_SIDE; }

/* ---- kitty ------------------------------------------------------------ */
static void kitty_reply(bterm *t, const bt_kitty *k, const char *message) {
  bool ok = !strcmp(message, "OK");
  /* Replies go only to commands that named an image, and q silences them. */
  if (!k->i || (ok && k->q >= 1) || (!ok && k->q >= 2)) return;
  char reply[160]; int n;
  if (k->p) n = snprintf(reply, sizeof reply, "\033_Gi=%u,p=%u;%s\033\\", k->i, k->p, message);
  else n = snprintf(reply, sizeof reply, "\033_Gi=%u;%s\033\\", k->i, message);
  if (n > 0 && (size_t)n < sizeof reply) bt_reply(t, reply, (size_t)n);
}
static void kitty_parse(bt_kitty *k, const char *s, size_t n) {
  *k = (bt_kitty){.a = 't', .t = 'd', .d = 'a', .f = 32};
  for (size_t i = 0; i < n;) {
    size_t end = i; while (end < n && s[end] != ',') end++;
    if (end - i >= 3 && s[i + 1] == '=') {
      char key = s[i]; const char *v = s + i + 2; size_t len = end - i - 2;
      bool negative = v[0] == '-'; int64_t number = 0; bool numeric = len > (size_t)negative;
      for (size_t j = negative; j < len; j++) {
        if (v[j] < '0' || v[j] > '9') { numeric = false; break; }
        if (number < 4294967295LL) number = number * 10 + (v[j] - '0');
      }
      if (number > 4294967295LL) number = 4294967295LL;
      uint32_t u = numeric && !negative ? (uint32_t)number : 0;
      switch (key) {
        case 'a': k->a = v[0]; break;   case 't': k->t = v[0]; break;
        case 'o': k->o = v[0]; break;   case 'd': k->d = v[0]; break;
        case 'f': k->f = u; break;      case 's': k->s = u; break;
        case 'v': k->v = u; break;      case 'i': k->i = u; break;
        case 'p': k->p = u; break;      case 'c': k->c = u; break;
        case 'r': k->r = u; break;      case 'm': k->m = u; break;
        case 'q': k->q = u; break;      case 'C': k->C = u; break;
        case 'S': k->S = u; break;      case 'O': k->O = u; break;
        case 'z': if (numeric) k->z = (int32_t)(negative ? (number > 2147483648LL ? INT32_MIN : -number) : (number > INT32_MAX ? INT32_MAX : number)); break;
        default: break;
      }
    }
    i = end + 1;
  }
}
/* Kitty t=f/t=t/t=s: the payload names a file, a temporary file or a POSIX
 * shared-memory object holding the data, so a local client need not base64
 * the whole image through the pty. Replaces the payload with the bytes it
 * names (from O, S of them, or to the end); returns NULL or the error reply.
 * The rules are kitty's: regular files only, nothing under /proc, /sys or
 * /dev, a temporary file only inside a temp directory and with
 * "tty-graphics-protocol" in its name, and temporary files and shared memory
 * are removed once read. Like kitty, an application can make the terminal
 * read any file the user can; it only ever reaches the screen, never the
 * application, which learns no more than whether the image loaded. */
#ifdef _WIN32
static const char *kitty_media(const bt_kitty *k, bt_bytes *p) {
  (void)k; (void)p; return "EINVAL:only direct transmission (t=d) is supported";
}
#else
static const char *media_range(const bt_kitty *k, const uint8_t *source, size_t size, int fd, bt_bytes *p) {
  if (k->O > size) return "EINVAL:offset past the end of the data";
  size_t want = size - k->O;
  if (k->S) {
    if (k->S > want) return "ENODATA:insufficient image data";
    want = k->S;
  }
  if (want > BT_IMAGE_MAX) return "EFBIG:image too large";
  uint8_t *data = malloc(want ? want : 1);
  if (!data) return "ENOMEM:out of memory";
  if (source) memcpy(data, source + k->O, want);
  else for (size_t got = 0; got < want;) {
    ssize_t n = pread(fd, data + got, want - got, (off_t)(k->O + got));
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) { free(data); return "ENODATA:insufficient image data"; }
    got += (size_t)n;
  }
  bytes_reset(p, BT_IMAGE_MAX);
  p->data = data; p->length = p->capacity = want;
  return NULL;
}
static bool inside(const char *path, const char *directory) {
  char real[PATH_MAX];
  if (!directory || !*directory || !realpath(directory, real)) return false;
  size_t n = strlen(real);
  while (n > 1 && real[n - 1] == '/') n--;
  return !strncmp(path, real, n) && path[n] == '/';
}
static bool temporary(const char *path) {
  const char *base = strrchr(path, '/');
  if (!strstr(base ? base + 1 : path, "tty-graphics-protocol")) return false;
  return inside(path, getenv("TMPDIR")) || inside(path, "/tmp") || inside(path, "/var/tmp") || inside(path, "/dev/shm");
}
static const char *kitty_media(const bt_kitty *k, bt_bytes *p) {
  if (k->t != 'f' && k->t != 't' && k->t != 's') return "EINVAL:unknown transmission medium";
  char name[PATH_MAX];
  if (!p->length || p->length >= sizeof name || memchr(p->data, 0, p->length)) return "EINVAL:bad file name";
  memcpy(name, p->data, p->length); name[p->length] = 0;
  if (k->t == 's') {
    int fd = shm_open(name, O_RDONLY, 0);
    if (fd < 0) return "ENOENT:no such shared memory object";
    struct stat st; const char *error = NULL;
    if (fstat(fd, &st) || st.st_size <= 0) error = "ENODATA:empty shared memory object";
    else {
      void *map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_SHARED, fd, 0);
      if (map == MAP_FAILED) error = "EBADF:cannot map shared memory";
      else { error = media_range(k, map, (size_t)st.st_size, -1, p); munmap(map, (size_t)st.st_size); }
    }
    close(fd); shm_unlink(name);
    return error;
  }
  char real[PATH_MAX];
  if (name[0] != '/') return "EINVAL:the path must be absolute";
  if (!realpath(name, real)) return "ENOENT:no such file";
  if (inside(real, "/proc") || inside(real, "/sys") || inside(real, "/dev")) return "EPERM:not a regular file";
  if (k->t == 't' && !temporary(real)) return "EPERM:not a temporary file";
  /* stat before open: opening a FIFO would block the terminal */
  struct stat st;
  if (stat(real, &st) || !S_ISREG(st.st_mode)) return "EPERM:not a regular file";
  int fd = open(real, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0) return "EBADF:cannot open the file";
  const char *error = NULL;
  if (fstat(fd, &st) || !S_ISREG(st.st_mode)) error = "EPERM:not a regular file";
  else error = media_range(k, NULL, (size_t)st.st_size, fd, p);
  close(fd);
  if (k->t == 't') unlink(real);
  return error;
}
#endif
/* Turn the payload into a stored image. Returns its serial, or 0 after
 * replying with the reason. */
static uint64_t kitty_load(bterm *t, const bt_kitty *k, bool keep) {
  bt_images *im = t->images; bt_bytes *p = &im->payload;
  if (p->overflow) { kitty_reply(t, k, "EFBIG:image too large"); return 0; }
  if (k->t != 'd') {
    const char *error = kitty_media(k, p);
    if (error) { kitty_reply(t, k, error); return 0; }
  }
  if (k->o && k->o != 'z') { kitty_reply(t, k, "EINVAL:unknown compression"); return 0; }
  if (k->o == 'z') {
    uint8_t *plain; size_t plain_length;
    binflate_status r = binflate_zlib(p->data, p->length, BT_IMAGE_MAX, &plain, &plain_length);
    if (r == BINFLATE_NOMEM) { t->failed = true; return 0; }
    if (r == BINFLATE_TOO_BIG) { kitty_reply(t, k, "EFBIG:image too large"); return 0; }
    if (r != BINFLATE_OK) { kitty_reply(t, k, "EINVAL:bad zlib data"); return 0; }
    bytes_reset(p, BT_IMAGE_MAX);
    p->data = plain; p->length = p->capacity = plain_length;
  }
  uint32_t w = k->s, h = k->v; bterm_image_format format = BTERM_IMAGE_RGBA;
  uint8_t *data; size_t size;
  if (k->f == 100) {
    if (sniff(p->data, p->length, &w, &h) != BTERM_IMAGE_PNG || !sane(w, h)) { kitty_reply(t, k, "EBADPNG:not a PNG image"); return 0; }
    format = BTERM_IMAGE_PNG; size = p->length;
    data = p->data; p->data = NULL; p->length = p->capacity = 0;
  } else if (k->f == 24 || k->f == 32) {
    unsigned depth = k->f / 8;
    if (!sane(w, h) || (uint64_t)w * h * 4 > BT_IMAGE_MAX) { kitty_reply(t, k, "EINVAL:bad image size"); return 0; }
    /* A file or shared-memory object may be longer than the image (macOS
     * rounds shared memory to whole pages), and kitty reads only the front. */
    uint64_t need = (uint64_t)w * h * depth;
    if (need > p->length || (k->t == 'd' && need != p->length)) { kitty_reply(t, k, "ENODATA:insufficient image data"); return 0; }
    p->length = (size_t)need;
    size = (size_t)w * h * 4;
    if (depth == 4) { data = p->data; p->data = NULL; p->length = p->capacity = 0; }
    else {
      if (!(data = malloc(size))) { t->failed = true; return 0; }
      for (size_t i = 0, n = (size_t)w * h; i < n; i++) {
        memcpy(data + i * 4, p->data + i * 3, 3); data[i * 4 + 3] = 255;
      }
    }
  } else { kitty_reply(t, k, "EINVAL:unknown format"); return 0; }
  if (!keep) { free(data); return 1; }
  uint64_t serial = store(t, k->i, format, w, h, data, size);
  if (serial) changed(t);
  return serial;
}
static void kitty_delete(bterm *t, const bt_kitty *k) {
  bt_images *im = t->images; unsigned buffer = t->active; char d = k->d ? k->d : 'a';
  bool everything = d >= 'A' && d <= 'Z'; char what = (char)(everything ? d - 'A' + 'a' : d);
  bt_cursor c = bt_active(t)->cursor;
  for (size_t i = im->placed[buffer]; i-- > 0;) {
    bt_placement *p = &im->placements[buffer][i]; bt_image *g = find_serial(im, p->serial);
    bool hit = false;
    switch (what) {
      case 'a': hit = p->row >= 0; break;
      case 'i': hit = g && !g->anonymous && g->id == k->i && (!k->p || p->placement == k->p); break;
      case 'c': hit = (int64_t)c.y >= p->row && (int64_t)c.y < p->row + (int64_t)p->rows
                   && c.x >= p->column && c.x < p->column + p->columns; break;
      case 'z': hit = p->z == k->z; break;
      default: break;
    }
    if (hit) drop_placement(im, buffer, i);
  }
  if (everything) /* uppercase also frees the data nothing shows any more */
    for (size_t i = im->count; i-- > 0;) {
      bt_image *g = &im->images[i];
      if (!placed_anywhere(im, g->serial) && (what != 'i' || (!g->anonymous && g->id == k->i))) drop_image(im, i);
    }
  changed(t);
}
static void kitty_run(bterm *t) {
  bt_images *im = t->images; const bt_kitty *k = &im->command;
  switch (k->a) {
    case 'q': if (kitty_load(t, k, false)) kitty_reply(t, k, "OK"); break;
    /* Stored without an id nothing could place it later: check it, keep nothing. */
    case 't': if (kitty_load(t, k, k->i != 0)) kitty_reply(t, k, "OK"); break;
    case 'T': case 'p': {
      uint64_t serial = 0;
      if (k->a == 'T') serial = kitty_load(t, k, true);
      else {
        bt_image *g = k->i ? find_id(im, k->i) : NULL;
        if (!g) { kitty_reply(t, k, "ENOENT:no such image"); break; }
        serial = g->serial;
      }
      bt_image *g = serial ? find_serial(im, serial) : NULL;
      if (!g) break;
      place(t, serial, k->p, g->width, g->height, k->c, k->r, k->z, k->C == 1 ? CURSOR_STAY : CURSOR_AFTER);
      kitty_reply(t, k, "OK");
      break;
    }
    case 'd': kitty_delete(t, k); break;
    default: kitty_reply(t, k, "EINVAL:unsupported action"); break;
  }
  bytes_reset(&im->payload, BT_IMAGE_MAX);
}
static void kitty_begin(bterm *t) {
  bt_images *im = t->images; bt_kitty k;
  kitty_parse(&k, im->control, im->control_length);
  if (im->chunking) {
    /* a continuation carries only m (and maybe q); the first chunk's keys stand */
    im->command.m = k.m;
    return;
  }
  im->command = k; im->decoder = (bt_base64){0, 0};
  bytes_reset(&im->payload, BT_IMAGE_MAX);
}
static void kitty_chunk_end(bterm *t) {
  bt_images *im = t->images;
  if (im->command.m == 1) { im->chunking = true; return; }
  im->chunking = false; kitty_run(t);
}
void bt_apc_start(bterm *t) { if (images(t)) t->images->apc = APC_FIRST; }
void bt_apc_put(bterm *t, uint8_t byte) {
  bt_images *im = t->images;
  if (!im) return;
  switch (im->apc) {
    case APC_FIRST: im->apc = byte == 'G' ? APC_CONTROL : APC_IGNORE; im->control_length = 0; break;
    case APC_CONTROL:
      if (byte == ';') { kitty_begin(t); im->apc = APC_PAYLOAD; }
      else if (im->control_length < sizeof im->control) im->control[im->control_length++] = (char)byte;
      else im->apc = APC_IGNORE;
      break;
    case APC_PAYLOAD: base64_put(&im->decoder, &im->payload, byte); break;
    default: break;
  }
}
void bt_apc_end(bterm *t) {
  bt_images *im = t->images;
  if (!im) return;
  int state = im->apc; im->apc = APC_IDLE;
  if (state == APC_CONTROL) { kitty_begin(t); kitty_chunk_end(t); }
  else if (state == APC_PAYLOAD) kitty_chunk_end(t);
}

/* ---- iTerm2 ----------------------------------------------------------- */
static const char FILE_PREFIX[] = "1337;File=";
/* One width/height argument as pixels; 0 means auto. */
static uint32_t iterm_length(const char *v, size_t n, uint32_t cell, uint32_t whole) {
  uint64_t number = 0; size_t i = 0;
  while (i < n && v[i] >= '0' && v[i] <= '9') { if (number < 1000000) number = number * 10 + (uint64_t)(v[i] - '0'); i++; }
  if (!i) return 0;
  if (i == n) number *= cell;
  else if (n - i == 2 && !memcmp(v + i, "px", 2)) {}
  else if (n - i == 1 && v[i] == '%') number = number * whole / 100;
  else return 0;
  return number > BT_IMAGE_SIDE ? BT_IMAGE_SIDE : (uint32_t)number;
}
static void iterm_show(bterm *t) {
  bt_images *im = t->images; const char *a = im->args; size_t n = im->args_length;
  bool show = false, aspect = true; uint32_t want_w = 0, want_h = 0;
  uint32_t cw = cell_w(t), ch = cell_h(t), screen_w = (uint32_t)t->columns * cw, screen_h = (uint32_t)t->rows * ch;
  for (size_t i = 0; i < n;) {
    size_t end = i; while (end < n && a[end] != ';') end++;
    const char *eq = memchr(a + i, '=', end - i);
    if (eq) {
      size_t key = (size_t)(eq - (a + i)), len = (size_t)(a + end - eq - 1); const char *v = eq + 1;
      if (key == 6 && !memcmp(a + i, "inline", 6)) show = len == 1 && v[0] == '1';
      else if (key == 5 && !memcmp(a + i, "width", 5)) want_w = iterm_length(v, len, cw, screen_w);
      else if (key == 6 && !memcmp(a + i, "height", 6)) want_h = iterm_length(v, len, ch, screen_h);
      else if (key == 19 && !memcmp(a + i, "preserveAspectRatio", 19)) aspect = !(len == 1 && v[0] == '0');
    }
    i = end + 1;
  }
  bt_bytes *f = &im->file; uint32_t w, h;
  /* inline=0 is a download; this terminal has nowhere to save it. */
  if (!show || f->overflow) return;
  bterm_image_format format = sniff(f->data, f->length, &w, &h);
  if (!format || !sane(w, h)) return;
  uint32_t dw = want_w ? want_w : w, dh = want_h ? want_h : h;
  if (aspect) {
    if (want_w && !want_h) dh = (uint32_t)((uint64_t)dw * h / w);
    else if (want_h && !want_w) dw = (uint32_t)((uint64_t)dh * w / h);
    else if (want_w && want_h) {
      if ((uint64_t)want_w * h <= (uint64_t)want_h * w) dh = (uint32_t)((uint64_t)want_w * h / w);
      else dw = (uint32_t)((uint64_t)want_h * w / h);
    }
  }
  /* Like iTerm2, an image wider than the screen is shrunk to fit it. */
  if (dw > screen_w) { dh = (uint32_t)((uint64_t)dh * screen_w / dw); dw = screen_w; }
  if (!dw) dw = 1;
  if (!dh) dh = 1;
  uint8_t *data = f->data; size_t size = f->length; f->data = NULL; f->length = f->capacity = 0;
  uint64_t serial = store(t, 0, format, w, h, data, size);
  if (serial) place(t, serial, 0, dw, dh, 0, 0, 0, CURSOR_AFTER);
}
/* iTerm2 sends a large file either as one File= OSC or, since 3.5, as
 * MultipartFile=<args>, any number of FilePart=<base64> and a FileEnd, so no
 * single OSC need be huge. The parts accumulate into the same buffer. */
enum { OSC_NONE, OSC_FILE, OSC_MULTIPART, OSC_PART, OSC_END };
static int iterm_kind(const uint8_t *data, size_t length) {
  static const struct { const char *prefix; int kind; } kinds[] = {
    {"1337;File=", OSC_FILE}, {"1337;MultipartFile=", OSC_MULTIPART},
    {"1337;FilePart=", OSC_PART}, {"1337;FileEnd", OSC_END}};
  for (size_t i = 0; i < sizeof kinds / sizeof kinds[0]; i++) {
    size_t n = strlen(kinds[i].prefix);
    if (length >= n && !memcmp(data, kinds[i].prefix, n)) {
      if (kinds[i].kind == OSC_END && length != n) return OSC_NONE;
      return kinds[i].kind;
    }
  }
  return OSC_NONE;
}
static void iterm_put(bterm *t, uint8_t byte) {
  bt_images *im = t->images;
  if (im->iterm == ITERM_ARGS) {
    if (byte == ':' && !im->multipart) { im->iterm = ITERM_DATA; im->file_decoder = (bt_base64){0, 0}; bytes_reset(&im->file, BT_IMAGE_MAX); }
    else if (im->args_length < sizeof im->args) im->args[im->args_length++] = (char)byte;
    else im->iterm = ITERM_IGNORE;
  } else if (im->iterm == ITERM_DATA) base64_put(&im->file_decoder, &im->file, byte);
}
static void iterm_cancel(bt_images *im) {
  im->iterm = ITERM_IDLE; im->multipart = false; bytes_reset(&im->file, BT_IMAGE_MAX);
}
static void iterm_begin(bterm *t, const uint8_t *data, size_t length) {
  bt_images *im = t->images; int kind = iterm_kind(data, length);
  size_t skip = 0;
  switch (kind) {
    case OSC_FILE: case OSC_MULTIPART:
      /* a new file abandons any multipart one left unfinished */
      iterm_cancel(im); im->multipart = kind == OSC_MULTIPART;
      im->iterm = ITERM_ARGS; im->args_length = 0;
      skip = kind == OSC_FILE ? sizeof "1337;File=" - 1 : sizeof "1337;MultipartFile=" - 1;
      break;
    case OSC_PART:
      im->iterm = im->multipart && im->multipart_ready ? ITERM_DATA : ITERM_IGNORE;
      skip = sizeof "1337;FilePart=" - 1;
      break;
    case OSC_END: im->iterm = ITERM_END; return;
    default: im->iterm = ITERM_IGNORE; return;
  }
  for (size_t i = skip; i < length; i++) iterm_put(t, data[i]);
}
static void iterm_finish(bterm *t) {
  bt_images *im = t->images;
  switch (im->iterm) {
    case ITERM_DATA:
      if (im->multipart) break; /* a part: wait for the rest */
      iterm_show(t); iterm_cancel(im); break;
    case ITERM_ARGS:
      if (im->multipart) {
        im->multipart_ready = true; im->file_decoder = (bt_base64){0, 0}; bytes_reset(&im->file, BT_IMAGE_MAX);
      } else iterm_cancel(im);
      break;
    case ITERM_END:
      if (im->multipart && im->multipart_ready) iterm_show(t);
      iterm_cancel(im); break;
    default: break;
  }
  if (!im->multipart) im->multipart_ready = false;
  im->iterm = ITERM_IDLE;
}
bool bt_osc_image(bterm *t, const uint8_t *data, size_t length) {
  if (!iterm_kind(data, length)) return false;
  if (images(t)) { iterm_begin(t, data, length); iterm_finish(t); }
  return true;
}
void bt_osc_long_put(bterm *t, const lvt_event *e) {
  if (!images(t)) return;
  bt_images *im = t->images;
  if (!im->iterm_streaming) {
    /* the first byte past the parser's buffer: the buffer says what this is */
    im->iterm_streaming = true;
    iterm_begin(t, e->data, e->length);
  }
  iterm_put(t, (uint8_t)e->codepoint);
}
void bt_osc_long_end(bterm *t, const lvt_event *e) {
  bt_images *im = t->images;
  if (!im) return;
  im->iterm_streaming = false;
  if (e->final == 0x18 || e->final == 0x1a) { iterm_cancel(im); im->multipart_ready = false; return; }
  iterm_finish(t);
}

/* ---- sixel ------------------------------------------------------------ */
static uint32_t rgb(uint32_t r, uint32_t g, uint32_t b) { return r << 16 | g << 8 | b; }
static uint32_t percent(uint32_t v) { return (v > 100 ? 100 : v) * 255 / 100; }
/* VT340 default colour registers, as percentages (VT3xx manual table 2-3). */
static const uint8_t vt340[16][3] = {
  {0,0,0},{20,20,80},{80,13,13},{20,80,20},{80,20,80},{20,80,80},{80,80,20},{53,53,53},
  {26,26,26},{33,33,60},{60,26,26},{33,60,33},{60,33,60},{33,60,60},{60,60,33},{80,80,80}};
/* Sixel HLS puts blue at 0 degrees and red at 120: standard hue less 120. */
static uint32_t hls(uint32_t hue, uint32_t lightness, uint32_t saturation) {
  double h = (double)((hue + 240) % 360) / 360.0, l = (lightness > 100 ? 100 : lightness) / 100.0,
         s = (saturation > 100 ? 100 : saturation) / 100.0;
  if (s == 0) { uint32_t v = (uint32_t)(l * 255 + 0.5); return rgb(v, v, v); }
  double q = l < 0.5 ? l * (1 + s) : l + s - l * s, p = 2 * l - q, c[3];
  for (int i = 0; i < 3; i++) {
    double x = h + (1 - i) / 3.0; if (x < 0) x += 1; if (x > 1) x -= 1;
    c[i] = x < 1 / 6.0 ? p + (q - p) * 6 * x : x < 0.5 ? q : x < 2 / 3.0 ? p + (q - p) * (2 / 3.0 - x) * 6 : p;
  }
  return rgb((uint32_t)(c[0] * 255 + 0.5), (uint32_t)(c[1] * 255 + 0.5), (uint32_t)(c[2] * 255 + 0.5));
}
static bool sixel_grow(bt_sixel *s, uint32_t w, uint32_t h) {
  if (w <= s->capacity_w && h <= s->capacity_h) return true;
  if (w > BT_SIXEL_SIDE || h > BT_SIXEL_SIDE) return false;
  uint32_t nw = s->capacity_w, nh = s->capacity_h;
  while (nw < w) nw = nw ? nw * 2 : 64;
  while (nh < h) nh = nh ? nh * 2 : 64;
  if (nw > BT_SIXEL_SIDE) nw = BT_SIXEL_SIDE;
  if (nh > BT_SIXEL_SIDE) nh = BT_SIXEL_SIDE;
  uint8_t *p = calloc((size_t)nw * nh, 4);
  if (!p) return false;
  for (uint32_t y = 0; y < s->capacity_h; y++)
    memcpy(p + (size_t)y * nw * 4, s->pixels + (size_t)y * s->capacity_w * 4, (size_t)s->capacity_w * 4);
  free(s->pixels); s->pixels = p; s->capacity_w = nw; s->capacity_h = nh; return true;
}
static void sixel_draw(bt_sixel *s, uint8_t bits, uint32_t count) {
  if (!count) count = 1;
  if (s->x >= BT_SIXEL_SIDE) return;
  if (count > BT_SIXEL_SIDE - s->x) count = BT_SIXEL_SIDE - s->x;
  if (bits && sixel_grow(s, s->x + count, s->y + 6)) {
    uint32_t c = s->palette[s->color];
    for (unsigned b = 0; b < 6; b++) if (bits & (1u << b)) {
      uint8_t *row = s->pixels + ((size_t)(s->y + b) * s->capacity_w + s->x) * 4;
      for (uint32_t i = 0; i < count; i++) {
        row[i * 4] = (uint8_t)(c >> 16); row[i * 4 + 1] = (uint8_t)(c >> 8); row[i * 4 + 2] = (uint8_t)c; row[i * 4 + 3] = 255;
      }
      if (s->y + b + 1 > s->used_h) s->used_h = s->y + b + 1;
    }
    if (s->x + count > s->used_w) s->used_w = s->x + count;
  }
  s->x += count;
}
static void sixel_params_done(bt_sixel *s) {
  if (s->mode == SIXEL_COLOR && s->nparams) {
    uint32_t reg = s->params[0] & 255;
    if (s->nparams >= 5) {
      uint32_t *p = s->params;
      if (p[1] == 1) s->palette[reg] = hls(p[2], p[3], p[4]);
      else if (p[1] == 2) s->palette[reg] = rgb(percent(p[2]), percent(p[3]), percent(p[4]));
    }
    s->color = reg;
  } else if (s->mode == SIXEL_RASTER && s->nparams >= 4) {
    s->raster_w = s->params[2] < BT_SIXEL_SIDE ? s->params[2] : BT_SIXEL_SIDE;
    s->raster_h = s->params[3] < BT_SIXEL_SIDE ? s->params[3] : BT_SIXEL_SIDE;
  }
  s->mode = SIXEL_DATA;
}
void bt_sixel_start(bterm *t, const lvt_event *e) {
  (void)e;
  if (!images(t)) return;
  bt_sixel *s = &t->images->sixel;
  free(s->pixels); memset(s, 0, sizeof *s); s->active = true;
  for (int i = 0; i < 16; i++) s->palette[i] = rgb(percent(vt340[i][0]), percent(vt340[i][1]), percent(vt340[i][2]));
}
void bt_sixel_put(bterm *t, uint8_t c) {
  if (!t->images || !t->images->sixel.active) return;
  bt_sixel *s = &t->images->sixel;
  if (s->mode != SIXEL_DATA) {
    if (c >= '0' && c <= '9') {
      if (s->mode == SIXEL_REPEAT) { if (s->repeat < 100000) s->repeat = s->repeat * 10 + (c - '0'); return; }
      if (!s->nparams) s->nparams = 1;
      uint32_t *p = &s->params[s->nparams - 1]; if (*p < 100000) *p = *p * 10 + (uint32_t)(c - '0');
      return;
    }
    if (c == ';' && s->mode != SIXEL_REPEAT) {
      if (!s->nparams) s->nparams = 1;
      if (s->nparams < 8) s->params[s->nparams++] = 0;
      return;
    }
    if (s->mode == SIXEL_REPEAT) {
      s->mode = SIXEL_DATA;
      if (c >= 0x3f && c <= 0x7e) { sixel_draw(s, (uint8_t)(c - 0x3f), s->repeat); return; }
    } else sixel_params_done(s);
  }
  if (c >= 0x3f && c <= 0x7e) sixel_draw(s, (uint8_t)(c - 0x3f), 1);
  else if (c == '!') { s->mode = SIXEL_REPEAT; s->repeat = 0; }
  else if (c == '#' || c == '"') { s->mode = c == '#' ? SIXEL_COLOR : SIXEL_RASTER; s->nparams = 0; memset(s->params, 0, sizeof s->params); }
  else if (c == '$') s->x = 0;
  else if (c == '-') { s->x = 0; if (s->y + 6 < BT_SIXEL_SIDE) s->y += 6; }
}
void bt_sixel_end(bterm *t) {
  if (!t->images || !t->images->sixel.active) return;
  bt_sixel *s = &t->images->sixel;
  if (s->mode != SIXEL_DATA && s->mode != SIXEL_REPEAT) sixel_params_done(s);
  s->active = false;
  uint32_t w = s->used_w > s->raster_w ? s->used_w : s->raster_w;
  uint32_t h = s->used_h > s->raster_h ? s->used_h : s->raster_h;
  /* Pixels never drawn stay transparent: the pane's own background shows,
   * which is what P2=1 asks for and close to what P2=0 gives elsewhere. */
  if (!w || !h || !sixel_grow(s, w, h)) { free(s->pixels); s->pixels = NULL; s->capacity_w = s->capacity_h = 0; return; }
  uint8_t *data = malloc((size_t)w * h * 4);
  if (!data) { t->failed = true; return; }
  for (uint32_t y = 0; y < h; y++) memcpy(data + (size_t)y * w * 4, s->pixels + (size_t)y * s->capacity_w * 4, (size_t)w * 4);
  free(s->pixels); s->pixels = NULL; s->capacity_w = s->capacity_h = 0;
  uint64_t serial = store(t, 0, BTERM_IMAGE_RGBA, w, h, data, (size_t)w * h * 4);
  if (serial) place(t, serial, 0, w, h, 0, 0, 0, CURSOR_BELOW);
}
