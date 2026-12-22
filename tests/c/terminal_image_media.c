/* BMUX-330: the parts of inline images a Lua test cannot reach: kitty t=s
 * (POSIX shared memory) and the inflater's edge cases. */
#include "binflate.h"
#include "bterm.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#endif
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

typedef struct { char bytes[4096]; size_t length; } replies;
static bool reply(void *ctx, const uint8_t *bytes, size_t length) {
  replies *r = ctx;
  if (length > sizeof r->bytes - 1 - r->length) return false;
  memcpy(r->bytes + r->length, bytes, length); r->length += length; r->bytes[r->length] = 0; return true;
}
static void feed(bterm *t, const char *s) { CHECK(bterm_feed(t, (const uint8_t *)s, strlen(s))); }
static void base64(const uint8_t *in, size_t n, char *out) {
  static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  size_t o = 0;
  for (size_t i = 0; i < n; i += 3) {
    uint32_t v = (uint32_t)in[i] << 16 | (i + 1 < n ? (uint32_t)in[i + 1] << 8 : 0) | (i + 2 < n ? in[i + 2] : 0);
    out[o++] = alphabet[v >> 18 & 63]; out[o++] = alphabet[v >> 12 & 63];
    out[o++] = i + 1 < n ? alphabet[v >> 6 & 63] : '=';
    out[o++] = i + 2 < n ? alphabet[v & 63] : '=';
  }
  out[o] = 0;
}

static void inflate_edges(void) {
  uint8_t *out; size_t n;
  /* zlib's own fixed-Huffman stream of "hello hello hello" (a back-reference) */
  static const uint8_t hello[] = {0x78, 0xda, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0xc8, 0x40, 0x90, 0x00,
                                  0x3a, 0x2e, 0x06, 0x7d};
  CHECK(binflate_zlib(hello, sizeof hello, 1 << 20, &out, &n) == BINFLATE_OK);
  CHECK(n == 17 && !memcmp(out, "hello hello hello", 17));
  free(out);
  CHECK(binflate_zlib(hello, sizeof hello, 16, &out, &n) == BINFLATE_TOO_BIG && !out);
  CHECK(binflate_zlib(hello, sizeof hello - 1, 1 << 20, &out, &n) == BINFLATE_BAD && !out); /* truncated trailer */
  CHECK(binflate_zlib(hello, 8, 1 << 20, &out, &n) == BINFLATE_BAD && !out);                /* truncated data */
  uint8_t header[sizeof hello]; memcpy(header, hello, sizeof hello);
  header[1] ^= 1; CHECK(binflate_zlib(header, sizeof header, 1 << 20, &out, &n) == BINFLATE_BAD); /* header check */
  memcpy(header, hello, sizeof hello); header[0] = 0x79;
  CHECK(binflate_zlib(header, sizeof header, 1 << 20, &out, &n) == BINFLATE_BAD); /* not deflate */
  /* a stored block whose NLEN is not ~LEN; and block type 3 */
  static const uint8_t nlen[] = {0x78, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 'x', 0, 0, 0, 0};
  CHECK(binflate_zlib(nlen, sizeof nlen, 64, &out, &n) == BINFLATE_BAD);
  static const uint8_t reserved[] = {0x78, 0x01, 0x07, 0, 0, 0, 0, 0};
  CHECK(binflate_zlib(reserved, sizeof reserved, 64, &out, &n) == BINFLATE_BAD);
  /* an empty stored block: empty output, Adler-32 of nothing is 1 */
  static const uint8_t empty[] = {0x78, 0x01, 0x01, 0x00, 0x00, 0xff, 0xff, 0, 0, 0, 1};
  CHECK(binflate_zlib(empty, sizeof empty, 64, &out, &n) == BINFLATE_OK && n == 0);
  free(out);
  /* a distance reaching before the start of the output: fixed block, literal
   * 'a', then length 3 at distance 2 */
  static const uint8_t far[] = {0x78, 0x9c, 0x4b, 0x04, 0x42, 0x00, 0x00, 0x00, 0x00, 0x00};
  CHECK(binflate_zlib(far, sizeof far, 64, &out, &n) == BINFLATE_BAD);
}

#ifndef _WIN32
static void shared_memory(void) {
  replies r = {{0}, 0};
  bterm *t = bterm_create(20, 5, 10, reply, &r);
  CHECK(t);
  bterm_set_cell_size(t, 10, 20);
  char name[64]; snprintf(name, sizeof name, "/boggart-test-%ld", (long)getpid());
  shm_unlink(name);
  int fd = shm_open(name, O_CREAT | O_RDWR | O_EXCL, 0600);
  CHECK(fd >= 0);
  static const uint8_t rgb[] = {255, 0, 0, 0, 255, 0};
  CHECK(ftruncate(fd, sizeof rgb) == 0);
  uint8_t *map = mmap(NULL, sizeof rgb, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  CHECK(map != MAP_FAILED);
  memcpy(map, rgb, sizeof rgb); munmap(map, sizeof rgb); close(fd);
  char encoded[128], command[256];
  base64((const uint8_t *)name, strlen(name), encoded);
  /* no S: macOS may report the object rounded up to a page, and the extra is ignored */
  snprintf(command, sizeof command, "\033_Ga=T,t=s,f=24,s=2,v=1,i=3;%s\033\\", encoded);
  feed(t, command);
  CHECK(!strcmp(r.bytes, "\033_Gi=3;OK\033\\"));
  bterm_image image;
  CHECK(bterm_images(t, &image, 1) == 1 && image.format == BTERM_IMAGE_RGBA && image.width == 2 && image.size == 8);
  CHECK(!memcmp(image.data, "\xff\x00\x00\xff\x00\xff\x00\xff", 8));
  /* the terminal unlinks the object once read */
  CHECK(shm_open(name, O_RDONLY, 0) < 0);
  r.length = 0; r.bytes[0] = 0;
  feed(t, command);
  CHECK(strstr(r.bytes, "ENOENT"));
  bterm_destroy(t);
}
#endif

int main(void) {
  inflate_edges();
#ifndef _WIN32
  shared_memory();
#endif
  puts("terminal image media: ok");
  return 0;
}
