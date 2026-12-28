/* The patch to vendored libuv's fsevents.c (BTEST-43): when FSEvents says it
 * dropped events, every watcher on the loop hears that something changed, with
 * no file name, instead of nothing. The file is compiled in here so the test
 * can hand its stream callback a drop flag, which no real load does on cue.
 * It watches the directory it runs in and writes nothing. Closing a watcher
 * does not wait for the stream to be rebuilt either, however long that takes. */
#include "../../src/vendor/libuv/src/unix/fsevents.c"
#include <stdio.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

static int unnamed[2];
static void changed(uv_fs_event_t *h, const char *name, int events, int status) {
  CHECK(status == 0 && events != 0);
  if (!name) unnamed[(size_t)h->data]++;
}
static void late(uv_timer_t *t) { (void)t; fprintf(stderr, "no event for the drop\n"); exit(1); }

static void (*real_stop)(FSEventStreamRef);
static void slow_stop(FSEventStreamRef ref) { uv_sleep(1500); real_stop(ref); }

int main(void) {
  uv_loop_t loop;
  uv_fs_event_t watcher[2];
  uv_timer_t guard;
  CHECK(uv_loop_init(&loop) == 0);
  for (size_t i = 0; i < 2; i++) {
    CHECK(uv_fs_event_init(&loop, &watcher[i]) == 0);
    watcher[i].data = (void *)i;
    CHECK(uv_fs_event_start(&watcher[i], changed, ".", i ? UV_FS_EVENT_RECURSIVE : 0) == 0);
  }
  uv_timer_init(&loop, &guard);
  uv_timer_start(&guard, late, 30000, 0);

  /* A drop names no file: its path is the root of the volume. */
  static const FSEventStreamEventFlags drops[] = {
    kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped };
  for (size_t i = 0; i < sizeof drops / sizeof *drops; i++) {
    int a = unnamed[0], b = unnamed[1];
    char root[] = "/";
    void *paths[] = { root };
    FSEventStreamEventId id = 1;
    uv__fsevents_event_cb(NULL, &loop, 1, paths, &drops[i], &id);
    while (unnamed[0] == a || unnamed[1] == b) uv_run(&loop, UV_RUN_ONCE);
  }

  real_stop = pFSEventStreamStop;
  pFSEventStreamStop = slow_stop;
  uint64_t t0 = uv_hrtime();
  for (size_t i = 0; i < 2; i++) uv_close((uv_handle_t *)&watcher[i], NULL);
  CHECK(uv_hrtime() - t0 < 1000 * 1000 * 1000ull);
  uv_close((uv_handle_t *)&guard, NULL);
  uv_run(&loop, UV_RUN_DEFAULT);
  CHECK(uv_loop_close(&loop) == 0);
  puts("fsevents_drop: dropped events reach every watcher as an unnamed change, and a close does not wait");
  return 0;
}
