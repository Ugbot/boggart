/*
 * sqlite_wasm_os.c -- SQLite's OS layer for the WASM step core.
 *
 * The step core keeps a session as a SQLite image the host stores between
 * turns (lua/stepcore.lua): it is loaded with db.deserialize, worked on in
 * memory, and handed back with conn:serialize. Nothing is ever a file, so the
 * build sets SQLITE_OS_OTHER and this supplies the one VFS SQLite still needs
 * underneath: randomness, the time and sleep, which the in-memory database
 * (and the memdb VFS deserialize uses) borrow from the default VFS.
 *
 * Opening a real file fails with SQLITE_CANTOPEN. The module has no
 * filesystem (no WASI preopens) and must not grow one by accident: state
 * leaves the core only as a store.put effect the host performs.
 */
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "sqlite3.h"

static int no_open(sqlite3_vfs *vfs, sqlite3_filename name, sqlite3_file *f, int flags, int *out) {
  (void)vfs; (void)name; (void)flags; (void)out;
  f->pMethods = NULL; /* tells SQLite there is nothing to close */
  return SQLITE_CANTOPEN;
}

static int no_delete(sqlite3_vfs *vfs, const char *name, int sync) {
  (void)vfs; (void)name; (void)sync;
  return SQLITE_IOERR_DELETE;
}

static int no_access(sqlite3_vfs *vfs, const char *name, int flags, int *out) {
  (void)vfs; (void)name; (void)flags;
  *out = 0;
  return SQLITE_OK;
}

static int full_pathname(sqlite3_vfs *vfs, const char *name, int n, char *out) {
  (void)vfs;
  sqlite3_snprintf(n, out, "%s", name);
  return SQLITE_OK;
}

/* WASI random_get, through getentropy's 256-byte limit. */
static int randomness(sqlite3_vfs *vfs, int n, char *out) {
  (void)vfs;
  int done = 0;
  while (done < n) {
    int chunk = n - done > 256 ? 256 : n - done;
    if (getentropy(out + done, (size_t)chunk) != 0) {
      memset(out + done, 0, (size_t)(n - done));
      break;
    }
    done += chunk;
  }
  return n;
}

/* Nothing in the core waits on a lock (one connection, in memory), so a
 * busy-wait sleep would only burn the host's time. */
static int no_sleep(sqlite3_vfs *vfs, int us) { (void)vfs; return us; }

/* Julian day in milliseconds, which is what SQLite's date functions want. */
static int current_time_ms(sqlite3_vfs *vfs, sqlite3_int64 *out) {
  (void)vfs;
  struct timespec ts;
  if (clock_gettime(CLOCK_REALTIME, &ts) != 0) return SQLITE_ERROR;
  *out = (sqlite3_int64)210866760000000LL + (sqlite3_int64)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
  return SQLITE_OK;
}

static int current_time(sqlite3_vfs *vfs, double *out) {
  sqlite3_int64 ms = 0;
  int rc = current_time_ms(vfs, &ms);
  *out = (double)ms / 86400000.0;
  return rc;
}

static int last_error(sqlite3_vfs *vfs, int n, char *out) {
  (void)vfs;
  if (n > 0) out[0] = '\0';
  return 0;
}

static sqlite3_vfs core_vfs = {
  2, (int)sizeof(sqlite3_file), 512, NULL, "boggart-core", NULL,
  no_open, no_delete, no_access, full_pathname,
  NULL, NULL, NULL, NULL,
  randomness, no_sleep, current_time, last_error, current_time_ms,
  NULL, NULL, NULL };

int sqlite3_os_init(void) { return sqlite3_vfs_register(&core_vfs, 1); }
int sqlite3_os_end(void) { return SQLITE_OK; }
