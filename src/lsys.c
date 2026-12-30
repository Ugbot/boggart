/* lsys.c -- small OS bindings boggart needs that the Lua stdlib lacks.
 *
 *   sys.listdir(path)            -> { name, ... }        | nil, err
 *   sys.mkdir_p(path)            -> true                  | nil, err
 *   sys.stat(path)               -> "file" | "dir" | nil
 *   sys.home()                   -> $HOME (or ".")
 *   sys.paths()                  -> { data, source, home, legacy } | nil, err
 *   sys.diskfree(path)           -> free_bytes, total_bytes | nil, err
 *   sys.clonefile(src, dst)      -> true | nil, why, "unsupported"|"failed"
 *   sys.exec                     -- installed by boot.lua from lua/proc.lua
 *   sys.readline(prompt)         -> line:string | nil (EOF/^D)
 *   sys.add_history(line)        -> (void)
 *   sys.width(s)                 -> display columns (wcwidth, not bytes)
 *   sys.wtake(s, cols)           -> prefix fitting in cols, columns used
 *   sys.cell_width(s)            -> native on-mode plain-text cells
 *   sys.cell_take(s, cols)       -> whole effective-cluster prefix, used cells
 *   sys.word_bounds(s)           -> UAX #29 word segment offsets, word flags
 *   sys.word_class(cp)           -> vim word class of a scalar (bunicode_word_class)
 *   sys.normalize(s[, form])     -> s in NFC (default), NFD, NFKC or NFKD | nil, err
 *   sys.bidi(s[, dir])           -> UAX #9 levels, visual order, paragraph level
 *   sys.proc_tree({pid...})      -> per root: cwd, descendants, TCP listeners (src/lproctree.c)
 *
 * File read/write, os.getenv, os.tmpname, io.popen etc. are already provided by
 * the Lua standard library, so we do not re-bind them.
 */
#include <sys/stat.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <limits.h>

/* POSIX regex + glob back the fast text/file helpers (sys.re_*, sys.glob) that
 * gold wraps. They are not in the Lua stdlib and Lua patterns are far weaker
 * than ERE, so this is where "call a C function instead of reimplementing it in
 * Lua" pays off. Not available on Windows; the bindings degrade to an error
 * there and gold falls back to Lua patterns. */
#ifndef _WIN32
#include <regex.h>
#include <glob.h>
#include <signal.h>
#include <sys/wait.h>
#endif
#ifdef __APPLE__
#include <errno.h>
#include <sys/clonefile.h>
#endif

#include "uv.h"

#include "lua.h"
#include "lauxlib.h"
#include "isocline.h"

#include "utf8width.h"
#include "btunicode.h"
#include "bogpaths.h"
#include "ljail.h"

int bog_sys_proc_tree(lua_State *L); /* src/lproctree.c */
extern uv_loop_t *luv_loop(lua_State *L);

/* MSVC's <sys/stat.h> defines S_IFDIR/S_IFREG but not the S_IS* predicates,
 * so test the format bits directly. uv_stat_t fills st_mode portably. */
#define BOG_ISDIR(m)  (((m) & S_IFMT) == S_IFDIR)
#define BOG_ISREG(m)  (((m) & S_IFMT) == S_IFREG)

/* All uv_fs_* calls here pass a NULL loop and NULL callback, which makes them
 * synchronous -- no event loop needed. That is deliberate: these are fast
 * metadata operations on local files, and making them async would buy nothing
 * while complicating every caller. libuv is here for the *process* work and
 * for hiding the Win32/POSIX split, not to make stat() concurrent. */
static int l_listdir(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  uv_fs_t req;
  int rc = uv_fs_scandir(NULL, &req, path, 0, NULL);
  if (rc < 0) {
    uv_fs_req_cleanup(&req);
    lua_pushnil(L);
    lua_pushstring(L, uv_strerror(rc));
    return 2;
  }
  lua_newtable(L);
  int i = 0;
  uv_dirent_t ent;
  /* uv_fs_scandir_next already filters "." and ".." on every platform. */
  while (uv_fs_scandir_next(&req, &ent) != UV_EOF) {
    lua_pushstring(L, ent.name);
    lua_rawseti(L, -2, ++i);
  }
  uv_fs_req_cleanup(&req);
  return 1;
}

/* mkdir -p. Treats an existing *directory* as success but fails if a path
 * component exists as a non-directory. Returns a libuv error code (< 0). */
static int mkdir_one(const char *p) {
  uv_fs_t req;
  int rc = uv_fs_mkdir(NULL, &req, p, 0700, NULL);
  uv_fs_req_cleanup(&req);
  if (rc == 0) return 0;
  if (rc != UV_EEXIST) return rc;
  /* Already there -- fine only if it is a directory. */
  int rs = uv_fs_stat(NULL, &req, p, NULL);
  int isdir = (rs == 0) && BOG_ISDIR(req.statbuf.st_mode);
  uv_fs_req_cleanup(&req);
  if (rs != 0) return rs;
  return isdir ? 0 : UV_ENOTDIR;
}

/* Both separators are treated as separators: Windows accepts '/' in its APIs,
 * but a caller (or a config file) may well hand us backslashes. */
static int is_sep(char c) {
#ifdef _WIN32
  return c == '/' || c == '\\';
#else
  return c == '/';
#endif
}

static int mkdir_p(const char *path) {
  char tmp[4096];
  size_t len = strlen(path);
  if (len == 0) return UV_EINVAL;
  if (len >= sizeof(tmp)) return UV_ENAMETOOLONG;
  memcpy(tmp, path, len + 1);
  while (len > 1 && is_sep(tmp[len - 1])) tmp[--len] = '\0';
  for (char *p = tmp + 1; *p; p++) {
    if (is_sep(*p)) {
      char sep = *p;
      *p = '\0';
      /* Skip a bare drive prefix ("C:") or a UNC/root fragment, which cannot
       * be created and would fail with EEXIST/EACCES on Windows. */
      int skip = (p == tmp + 1 && tmp[0] == '\0');
#ifdef _WIN32
      if (p == tmp + 2 && tmp[1] == ':') skip = 1;
#endif
      if (!skip) {
        int rc = mkdir_one(tmp);
        if (rc != 0) { *p = sep; return rc; }
      }
      *p = sep;
    }
  }
  return mkdir_one(tmp);
}

int boggart_mkdir_p(const char *path) { return mkdir_p(path); }

/* ---- where boggart's data lives (see bogpaths.h) --------------------------
 *
 * The order below is the whole policy:
 *
 *   1. $BOGGART_HOME, verbatim. One environment variable moves everything --
 *      store, credentials, overlay Lua, history -- which is what a second
 *      install, a test, or a machine with a shared /home actually needs.
 *
 *   2. An existing ~/.boggart. Anyone who has run boggart before has one, and
 *      relocating a user's sessions and memory behind their back to satisfy a
 *      packaging convention is not a fix, it is data loss with good manners.
 *      Only a *directory* counts: if ~/.boggart is a regular file the platform
 *      rule applies, and on the platforms where that rule resolves back to
 *      ~/.boggart the caller reports the file for what it is.
 *
 *   3. The platform location, for a genuinely new install:
 *
 *      Windows  %LOCALAPPDATA%\boggart. Not %APPDATA%: that roams, and a
 *               multi-megabyte SQLite store with a WAL sidecar is precisely
 *               what a roaming profile must not contain.
 *
 *      Linux    $XDG_DATA_HOME/boggart, default ~/.local/share/boggart. State
 *               that survives and matters, which is data rather than cache or
 *               config, and the desktop convention is well established.
 *
 *      macOS    ~/.boggart, and deliberately not ~/Library/Application Support.
 *               Application Support is for data a GUI app owns and the user
 *               never opens; this directory is the opposite of that. Its
 *               contents are the agent's own editable source (lua/), the
 *               tools it has written for itself, and a credential file --
 *               things people grep, diff, back up, and put under git. A path
 *               with a space in it that Finder hides is hostile to every one
 *               of those. Terminal-first tools land in $HOME on macOS (~/.ssh,
 *               ~/.aws, ~/.cargo, ~/.claude) because that is where their users
 *               look, and boggart-studio is a front end onto the same data,
 *               not a separate app with its own container. The cost is being
 *               unconventional for the GUI; the benefit is one path on the
 *               platform most of this is developed on, and nobody ever having
 *               to type "Application Support" into a shell.
 */
static int env_dir(const char *name, char *out, size_t n, const char *leaf) {
  const char *v = getenv(name);
  if (!v || !*v) return -1;
  int w = leaf ? snprintf(out, n, "%s/%s", v, leaf) : snprintf(out, n, "%s", v);
  return (w > 0 && (size_t)w < n) ? 0 : -1;
}

static int home_dir(char *out, size_t n) {
  size_t len = n;
  return uv_os_homedir(out, &len) == 0 ? 0 : -1;
}

int boggart_legacy_dir(char *out, size_t n) {
  char home[4096];
  if (home_dir(home, sizeof(home)) != 0) return -1;
  int w = snprintf(out, n, "%s/.boggart", home);
  return (w > 0 && (size_t)w < n) ? 0 : -1;
}

static int is_dir(const char *path) {
  uv_fs_t req;
  int rc = uv_fs_stat(NULL, &req, path, NULL);
  int yes = (rc == 0) && BOG_ISDIR(req.statbuf.st_mode);
  uv_fs_req_cleanup(&req);
  return yes;
}

int boggart_data_dir(char *out, size_t n, const char **source) {
  const char *why = "";
  if (env_dir("BOGGART_HOME", out, n, NULL) == 0) {
    why = "BOGGART_HOME";
  } else {
    char home[4096];
    if (home_dir(home, sizeof(home)) != 0) return -1;
    char legacy[4096];
    int have_legacy = snprintf(legacy, sizeof(legacy), "%s/.boggart", home) > 0;
    if (have_legacy && is_dir(legacy)) {
      snprintf(out, n, "%s", legacy);
      why = "existing ~/.boggart";
    }
#ifdef _WIN32
    else if (env_dir("LOCALAPPDATA", out, n, "boggart") == 0) {
      why = "%LOCALAPPDATA%";
    } else {
      snprintf(out, n, "%s", legacy);
      why = "no %LOCALAPPDATA%, so ~/.boggart";
    }
#elif defined(__APPLE__)
    else {
      snprintf(out, n, "%s", legacy);
      why = "macOS default";
    }
#else
    else if (env_dir("XDG_DATA_HOME", out, n, "boggart") == 0) {
      why = "$XDG_DATA_HOME";
    } else {
      snprintf(out, n, "%s/.local/share/boggart", home);
      why = "XDG default";
    }
#endif
  }
  /* Trailing separators would show up in every path built by concatenation
   * ("...boggart//boggart.db"), which works but reads like a bug in `doctor`. */
  size_t len = strlen(out);
  while (len > 1 && is_sep(out[len - 1])) out[--len] = '\0';
  if (source) *source = why;
  return 0;
}

/* sys.paths() -> { data, source, home, legacy } | nil, err
 *
 * Lua asks; it does not compose this from sys.home() and a platform test. The
 * failure return is the no-home case, and it is a sentence rather than a code
 * because it is the one thing here a user might have to act on. */
static int l_paths(lua_State *L) {
  char data[4096];
  const char *source = NULL;
  if (boggart_data_dir(data, sizeof(data), &source) != 0) {
    lua_pushnil(L);
    lua_pushstring(L,
      "cannot find a home directory: $HOME is unset and this account has no "
      "entry in the password file. Set BOGGART_HOME to a directory boggart "
      "may use, or set HOME.");
    return 2;
  }
  lua_newtable(L);
  lua_pushstring(L, data);   lua_setfield(L, -2, "data");
  lua_pushstring(L, source); lua_setfield(L, -2, "source");
  char buf[4096];
  size_t len = sizeof(buf);
  if (uv_os_homedir(buf, &len) == 0) {
    lua_pushlstring(L, buf, len);
    lua_setfield(L, -2, "home");
  }
  if (boggart_legacy_dir(buf, sizeof(buf)) == 0) {
    lua_pushstring(L, buf);
    lua_setfield(L, -2, "legacy");
  }
  return 1;
}

/* sys.diskfree(path) -> free_bytes, total_bytes | nil, err
 * For `doctor`: a store that cannot grow is a failure mode with no error
 * message of its own until the moment it bites. */
static int l_diskfree(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  uv_fs_t req;
  int rc = uv_fs_statfs(NULL, &req, path, NULL);
  if (rc != 0) {
    uv_fs_req_cleanup(&req);
    lua_pushnil(L);
    lua_pushstring(L, uv_strerror(rc));
    return 2;
  }
  uv_statfs_t *s = (uv_statfs_t *)req.ptr;
  /* f_bavail, not f_bfree: the reserved blocks are not ours to spend. */
  double freeb = (double)s->f_bsize * (double)s->f_bavail;
  double total = (double)s->f_bsize * (double)s->f_blocks;
  uv_fs_req_cleanup(&req);
  lua_pushnumber(L, freeb);
  lua_pushnumber(L, total);
  return 2;
}

static int l_mkdir_p(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  int rc = mkdir_p(path);
  if (rc != 0) {
    lua_pushnil(L);
    lua_pushstring(L, uv_strerror(rc));
    return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}

static int l_stat(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  uv_fs_t req;
  int rc = uv_fs_stat(NULL, &req, path, NULL);
  if (rc < 0) {
    uv_fs_req_cleanup(&req);
    lua_pushnil(L);
    return 1;
  }
  uint64_t mode = req.statbuf.st_mode;
  /* Modification time as a second return. Additive on purpose: every existing
   * caller wants the kind and reads only the first value, while a caller that
   * needs to notice a file changing (the studio reloads agent-written panels
   * when they do) would otherwise have to re-read and compare the contents. */
  double mtime = (double)req.statbuf.st_mtim.tv_sec;
  /* Size and permission bits follow, for the same additive reason: `doctor`
   * reports how big the store has grown and whether the credential file is
   * still 0600, and neither is worth a second syscall from Lua. */
  double size = (double)req.statbuf.st_size;
  uv_fs_req_cleanup(&req);
  if (BOG_ISDIR(mode)) lua_pushstring(L, "dir");
  else if (BOG_ISREG(mode)) lua_pushstring(L, "file");
  else lua_pushstring(L, "other");
  lua_pushnumber(L, mtime);
  lua_pushnumber(L, size);
  lua_pushinteger(L, (lua_Integer)(mode & 07777));
  return 4;
}

/* sys.lstat(path) -> "dir" | "file" | "link" | "other" | nil. The kind of the
 * entry itself, a symlink not followed: a caller that deletes or writes under a
 * path it was handed checks each parent is a real directory, so a symlinked
 * directory cannot carry the operation out of the tree (BMUX-160). */
#ifndef S_IFLNK
#define S_IFLNK 0xA000
#endif
static int l_lstat(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  uv_fs_t req;
  int rc = uv_fs_lstat(NULL, &req, path, NULL);
  if (rc < 0) { uv_fs_req_cleanup(&req); lua_pushnil(L); return 1; }
  uint64_t mode = req.statbuf.st_mode;
  uv_fs_req_cleanup(&req);
  if ((mode & S_IFMT) == S_IFLNK) lua_pushstring(L, "link");
  else if (BOG_ISDIR(mode)) lua_pushstring(L, "dir");
  else if (BOG_ISREG(mode)) lua_pushstring(L, "file");
  else lua_pushstring(L, "other");
  return 1;
}

/* Recursive delete, depth-limited. Replaces the `rm -rf` shell-out that
 * boggart used for `--reset`, which has no Windows equivalent (and quoted a
 * user-supplied path into a shell, which was never a good idea).
 * Returns 0 or a libuv error code. */
#define BOG_RMTREE_MAX_DEPTH 64

static int rmtree(const char *path, int depth) {
  uv_fs_t req;
  if (depth > BOG_RMTREE_MAX_DEPTH) return UV_ELOOP;

  int rc = uv_fs_lstat(NULL, &req, path, NULL);
  if (rc < 0) { uv_fs_req_cleanup(&req); return rc; }
  int isdir = BOG_ISDIR(req.statbuf.st_mode);
  uv_fs_req_cleanup(&req);

  /* lstat, not stat: a symlink to a directory must be unlinked, never
   * descended into, or --reset could walk out of the overlay dir entirely. */
  if (!isdir) {
    rc = uv_fs_unlink(NULL, &req, path, NULL);
    uv_fs_req_cleanup(&req);
    return rc;
  }

  rc = uv_fs_scandir(NULL, &req, path, 0, NULL);
  if (rc < 0) { uv_fs_req_cleanup(&req); return rc; }
  uv_dirent_t ent;
  int err = 0;
  while (uv_fs_scandir_next(&req, &ent) != UV_EOF) {
    char child[4096];
    int n = snprintf(child, sizeof(child), "%s/%s", path, ent.name);
    if (n < 0 || (size_t)n >= sizeof(child)) { err = UV_ENAMETOOLONG; break; }
    int crc = rmtree(child, depth + 1);
    if (crc != 0 && err == 0) err = crc;
  }
  uv_fs_req_cleanup(&req);
  if (err != 0) return err;

  rc = uv_fs_rmdir(NULL, &req, path, NULL);
  uv_fs_req_cleanup(&req);
  return rc;
}

static int l_rmtree(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  /* Refuse the obviously catastrophic targets outright. Callers pass paths
   * built from bog.userdir, but this is a one-line guard against a bug there
   * turning into an unrecoverable afternoon. */
  if (path[0] == '\0' || strcmp(path, "/") == 0 || strcmp(path, ".") == 0 ||
      strcmp(path, "..") == 0) {
    lua_pushnil(L);
    lua_pushstring(L, "refusing to remove a root or relative path");
    return 2;
  }
  int rc = rmtree(path, 0);
  if (rc != 0 && rc != UV_ENOENT) { /* already-absent is success */
    lua_pushnil(L);
    lua_pushstring(L, uv_strerror(rc));
    return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}

/* sys.clonefile(src, dst) -> true | nil, why, code
 * A copy-on-write clone of a file or a whole directory tree (APFS
 * clonefile(2), one call however large the tree): no data is copied until
 * either side is written. dst must not exist. code is "unsupported" where the
 * platform or filesystem cannot clone (not macOS, not APFS, across volumes),
 * so a caller can fall back to a real copy; any other failure is "failed". */
static int l_clonefile(lua_State *L) {
  const char *src = luaL_checkstring(L, 1);
  const char *dst = luaL_checkstring(L, 2);
#ifdef __APPLE__
  if (clonefile(src, dst, CLONE_NOFOLLOW) == 0) { lua_pushboolean(L, 1); return 1; }
  int e = errno;
  lua_pushnil(L);
  lua_pushfstring(L, "clonefile %s: %s", src, strerror(e));
  lua_pushstring(L, (e == ENOTSUP || e == EXDEV) ? "unsupported" : "failed");
  return 3;
#else
  (void)src; (void)dst;
  lua_pushnil(L);
  lua_pushstring(L, "clonefile: not supported on this platform");
  lua_pushstring(L, "unsupported");
  return 3;
#endif
}

/* sys.chmod(path, mode) -> true | nil, err
 * Mode is an integer, e.g. 0x180 (0600). Used to keep the store -- which can
 * hold an API key -- readable only by its owner. A no-op on Windows, where
 * uv_fs_chmod maps onto the read-only attribute and the ACL is what matters. */
static int l_chmod(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  int mode = (int)luaL_checkinteger(L, 2);
  uv_fs_t req;
  int rc = uv_fs_chmod(NULL, &req, path, mode, NULL);
  uv_fs_req_cleanup(&req);
  if (rc != 0) {
    lua_pushnil(L);
    lua_pushstring(L, uv_strerror(rc));
    return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}

/* sys.cwd() -> path. Used to identify the project a tool belongs to. */
static int l_cwd(lua_State *L) {
  char buf[4096];
  size_t len = sizeof(buf);
  if (uv_cwd(buf, &len) == 0) lua_pushlstring(L, buf, len);
  else lua_pushstring(L, ".");
  return 1;
}

/* sys.tmpdir() -> path
 * uv_os_tmpdir consults TMPDIR/TMP/TEMP and the platform defaults in the right
 * order, so Lua never has to guess at environment variables. */
static int l_tmpdir(lua_State *L) {
  char buf[4096];
  size_t len = sizeof(buf);
  if (uv_os_tmpdir(buf, &len) == 0) lua_pushlstring(L, buf, len);
  else lua_pushstring(L, ".");
  return 1;
}

/* sys.caps() -> table of platform capabilities.
 *
 * The point of this table is that the Lua layer never asks "am I on Windows".
 * It asks whether the thing it wants to do is *available* -- can I signal a
 * process, is there a process group to kill, will a symlink work. Those are the
 * questions the code actually has, and phrasing them that way keeps the OS
 * knowledge on this side of the boundary where it belongs. A new platform then
 * means editing this function, not hunting for path-separator tests scattered
 * through the harness. */
static int l_caps(lua_State *L) {
  lua_newtable(L);
#ifdef _WIN32
  lua_pushstring(L, "cmd");   lua_setfield(L, -2, "shell_kind");
  lua_pushstring(L, "\\");    lua_setfield(L, -2, "path_sep");
  lua_pushboolean(L, 0);      lua_setfield(L, -2, "signals");
  lua_pushboolean(L, 0);      lua_setfield(L, -2, "process_groups");
  lua_pushboolean(L, 0);      lua_setfield(L, -2, "symlinks");
  lua_pushstring(L, "windows"); lua_setfield(L, -2, "name");
#else
  lua_pushstring(L, "posix"); lua_setfield(L, -2, "shell_kind");
  lua_pushstring(L, "/");     lua_setfield(L, -2, "path_sep");
  lua_pushboolean(L, 1);      lua_setfield(L, -2, "signals");
  lua_pushboolean(L, 1);      lua_setfield(L, -2, "process_groups");
  lua_pushboolean(L, 1);      lua_setfield(L, -2, "symlinks");
#if defined(__APPLE__)
  lua_pushstring(L, "macos"); lua_setfield(L, -2, "name");
#else
  lua_pushstring(L, "linux"); lua_setfield(L, -2, "name");
#endif
#endif
  /* Signal numbers as plain integers, so callers need no <signal.h> and no
   * per-platform spelling. These two are the same everywhere that has them. */
  /* The OS sandbox `boggart jail` can apply here (src/ljail.c), or absent. */
  if (boggart_jail_backend()) { lua_pushstring(L, boggart_jail_backend()); lua_setfield(L, -2, "jail"); }
  /* Landlock's ABI decides what a Linux jail can hold (TCP ports from 4). */
  if (boggart_jail_abi() > 0) { lua_pushinteger(L, boggart_jail_abi()); lua_setfield(L, -2, "jail_abi"); }
#ifndef _WIN32
  /* The limits `boggart exec-limits` can hold a child to (src/ljail.c), and the
   * signals two of them kill with. */
  lua_newtable(L);
  lua_pushboolean(L, 1); lua_setfield(L, -2, "cpu");
  lua_pushboolean(L, 1); lua_setfield(L, -2, "nofile");
  lua_pushboolean(L, 1); lua_setfield(L, -2, "fsize");
#ifndef __APPLE__
  lua_pushboolean(L, 1); lua_setfield(L, -2, "as");
#endif
  lua_setfield(L, -2, "rlimits");
  lua_pushinteger(L, SIGXCPU); lua_setfield(L, -2, "SIGXCPU");
  lua_pushinteger(L, SIGXFSZ); lua_setfield(L, -2, "SIGXFSZ");
#endif
  lua_pushinteger(L, 15); lua_setfield(L, -2, "SIGTERM");
  lua_pushinteger(L, 9);  lua_setfield(L, -2, "SIGKILL");
  return 1;
}

/* sys.kill_tree(pid, signum) -> true | nil, err
 *
 * Kill a child *and its descendants*. Shell commands routinely leave
 * grandchildren behind, so signalling only the direct child orphans them.
 * On POSIX that means negating the pid to hit the whole process group; on
 * Windows there is no process group to signal and only the named process
 * dies -- doing better needs a Job Object, which libuv does not expose.
 * Either way the caller just says "kill the tree" and this decides how. */
static int l_kill_tree(lua_State *L) {
  int pid = (int)luaL_checkinteger(L, 1);
  int sig = (int)luaL_optinteger(L, 2, 15);
#ifdef _WIN32
  int rc = uv_kill(pid, sig);
#else
  int rc = uv_kill(-pid, sig);
#endif
  if (rc != 0) {
    lua_pushnil(L);
    lua_pushstring(L, uv_strerror(rc));
    return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}

/* sys.track_group(pid, on) -> boolean. A command's process group, from its
 * start to its exit, for bog_groups_stop (see bogpaths.h). One table for every
 * Lua state, since a turn's commands may be started on a worker thread. False
 * when it is full: the command runs, and only a signal would miss it. */
#ifndef _WIN32
#define GROUPS_MAX 256
static int live_groups[GROUPS_MAX];

static int group_swap(int from, int to) {
  for (int i = 0; i < GROUPS_MAX; i++) {
    int want = from;
    if (__atomic_compare_exchange_n(&live_groups[i], &want, to, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return 1;
  }
  return 0;
}

void bog_groups_stop(void) {
  int left = 0;
  for (int i = 0; i < GROUPS_MAX; i++) {
    int pid = __atomic_load_n(&live_groups[i], __ATOMIC_ACQUIRE);
    if (pid > 1 && kill(-pid, SIGTERM) == 0) left++;
  }
  for (int tick = 0; left > 0 && tick <= 40; tick++) {
    struct timespec ts = {0, 25 * 1000 * 1000};
    nanosleep(&ts, NULL);
    left = 0;
    for (int i = 0; i < GROUPS_MAX; i++) {
      int pid = __atomic_load_n(&live_groups[i], __ATOMIC_ACQUIRE);
      if (pid <= 1) continue;
      waitpid(pid, NULL, WNOHANG); /* a dead leader would keep its group looking alive */
      if (kill(-pid, tick == 40 ? SIGKILL : 0) == 0) left++;
    }
  }
}

static void on_fatal(int sig) {
  bog_groups_stop();
  signal(sig, SIG_DFL);
  raise(sig);
}

void bog_groups_on_signal(void) {
  int sigs[] = {SIGINT, SIGTERM, SIGHUP};
  for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
    struct sigaction sa;
    /* nohup and a shell's background job ignore some of these: leave it so */
    if (sigaction(sigs[i], NULL, &sa) != 0 || (sa.sa_flags & SA_SIGINFO) || sa.sa_handler != SIG_DFL) continue;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_fatal;
    sigfillset(&sa.sa_mask);
    sigaction(sigs[i], &sa, NULL);
  }
}

static int l_track_group(lua_State *L) {
  int pid = (int)luaL_checkinteger(L, 1);
  int on = lua_toboolean(L, 2);
  lua_pushboolean(L, pid > 1 && group_swap(on ? 0 : pid, on ? pid : 0));
  return 1;
}
#else
void bog_groups_stop(void) {}
void bog_groups_on_signal(void) {}
static int l_track_group(lua_State *L) { lua_pushboolean(L, 0); return 1; }
#endif

/* sys.pid() -> integer. uv_os_getpid rather than getpid(), which MSVC spells
 * _getpid() in <process.h>. Used to keep temp filenames distinct per process. */
static int l_pid(lua_State *L) {
  lua_pushinteger(L, (lua_Integer)uv_os_getpid());
  return 1;
}

/* sys.pid_started(pid) -> string | nil. When the process started, as an
 * opaque token a later process reusing the pid does not share (BMUX-253).
 * macOS: proc_pidinfo(PROC_PIDTBSDINFO), "bsd:<sec>.<usec>". Elsewhere nil
 * (Linux reads /proc/<pid>/stat in Lua). A kernel call, no child process, so
 * the serve loop never waits on it. */
#ifdef __APPLE__
#include <unistd.h>
#include <uuid/uuid.h>
#include <libproc.h>
#include <sys/proc_info.h>
#endif
static int l_pid_started(lua_State *L) {
  lua_Integer pid = luaL_checkinteger(L, 1);
#ifdef __APPLE__
  struct proc_bsdinfo bi;
  if (pid > 0 && pid <= INT_MAX) {
    int n = proc_pidinfo((int)pid, PROC_PIDTBSDINFO, 0, &bi, (int)sizeof bi);
    if (n == (int)sizeof bi) {
      lua_pushfstring(L, "bsd:%d.%d", (int)bi.pbi_start_tvsec, (int)bi.pbi_start_tvusec);
      return 1;
    }
  }
#else
  (void)pid;
#endif
  lua_pushnil(L);
  return 1;
}

/* sys.marked_procs(marker, dir[, fd...]) -> { {pid=, pgid=, via=, name=}... }
 *
 * The processes of this user, other than this one, that carry
 * BOGGART_RUN_MARKER=<marker> in their environment, whose working directory
 * is <dir> or below it, or that hold a file under <dir> open (the step's
 * test.log, which a backgrounded child inherits as stdout): what a test step
 * left running after its process group was killed (a `setsid` or
 * double-forked daemon leaves the group). The test runner kills and reports
 * them (lua/testrun/sched.lua, BTEST-12).
 *
 * Linux reads /proc/<pid>/environ, /proc/<pid>/cwd and /proc/<pid>/fd. macOS
 * reads the environment with sysctl(KERN_PROCARGS2), which carries argv and
 * then envp, the cwd with proc_pidinfo(PROC_PIDVNODEPATHINFO) and open files
 * with PROC_PIDLISTFDS + PROC_PIDFDVNODEPATHINFO; all answer for the caller's
 * own processes without root. On macOS 26 KERN_PROCARGS2 leaves the
 * environment out for Apple platform binaries (/bin/sleep, /usr/bin/perl),
 * which is why the cwd and open-file checks exist, and why on macOS the
 * caller may pass its own ends of the step's stdout/stderr (libuv makes them
 * socketpairs): a process holding the other end is the step's ("stdio").
 * via is "marker", "cwd", "fd" or "stdio". A process none of the
 * three reach (another user's, a zombie, a daemon that clears its
 * environment, chdirs to / and closes its fds) is not matched: this finds what
 * a step left behind, it is not a security boundary. dir may be nil. */
#if !defined(_WIN32)
#include <unistd.h>
#endif
#if defined(__APPLE__)
#include <sys/sysctl.h>
#elif defined(__linux__)
#include <dirent.h>
#endif

#if !defined(_WIN32)
/* Does a block of NUL-separated "NAME=value" strings hold want exactly? */
static int env_block_has(const char *p, size_t n, const char *want, size_t wn) {
  size_t i = 0;
  while (i < n) {
    size_t len = strnlen(p + i, n - i);
    if (len == wn && memcmp(p + i, want, wn) == 0) return 1;
    i += len + 1;
  }
  return 0;
}

static int path_under(const char *path, const char *dir, size_t dn) {
  return dn > 0 && strncmp(path, dir, dn) == 0 && (path[dn] == 0 || path[dn] == '/');
}

static void push_proc(lua_State *L, int *n, int pid, const char *via, const char *name) {
  lua_createtable(L, 0, 4);
  lua_pushinteger(L, pid); lua_setfield(L, -2, "pid");
  /* the caller tells a process it already killed with the group from one
   * that left it */
  lua_pushinteger(L, (lua_Integer)getpgid(pid)); lua_setfield(L, -2, "pgid");
  lua_pushstring(L, via); lua_setfield(L, -2, "via");
  if (name && name[0]) { lua_pushstring(L, name); lua_setfield(L, -2, "name"); }
  lua_rawseti(L, -2, ++*n);
}
#endif

static int l_marked_procs(lua_State *L) {
  const char *marker = luaL_checkstring(L, 1);
  const char *dir_in = luaL_optstring(L, 2, NULL);
  int nargs = lua_gettop(L); /* fds from 3 on; macOS reads them */
  (void)nargs;
  lua_newtable(L);
#if !defined(_WIN32)
  char want[PATH_MAX + 32];
  int wn = snprintf(want, sizeof want, "BOGGART_RUN_MARKER=%s", marker);
  if (wn <= 0 || (size_t)wn >= sizeof want || marker[0] == 0) return 1;
  char dir[PATH_MAX] = "";
  if (dir_in && dir_in[0]) {
    /* the kernel reports a resolved cwd (/private/var on macOS) */
    if (!realpath(dir_in, dir)) snprintf(dir, sizeof dir, "%s", dir_in);
  }
  size_t dn = strlen(dir);
  while (dn > 1 && dir[dn - 1] == '/') dir[--dn] = 0;
  int self = (int)getpid(), n = 0;
  uid_t uid = getuid();
#if defined(__APPLE__)
  int cap = proc_listallpids(NULL, 0);
  if (cap <= 0) return 1;
  cap += 64;
  pid_t *pids = malloc(sizeof(pid_t) * (size_t)cap);
  if (!pids) return 1;
  int count = proc_listallpids(pids, (int)(sizeof(pid_t) * (size_t)cap));
  int argmax = 0;
  size_t amsz = sizeof argmax;
  int mib_am[2] = { CTL_KERN, KERN_ARGMAX };
  if (sysctl(mib_am, 2, &argmax, &amsz, NULL, 0) != 0 || argmax <= 0) argmax = 1 << 20;
  char *buf = malloc((size_t)argmax);
  /* the kernel's (permuted, but stable) address of each of our stdio ends */
  uint64_t ours[8];
  int n_ours = 0;
  for (int a = 3; a <= nargs && n_ours < 8; a++) {
    struct socket_fdinfo si;
    int fd = (int)luaL_checkinteger(L, a);
    if (proc_pidfdinfo(self, fd, PROC_PIDFDSOCKETINFO, &si, (int)sizeof si) == (int)sizeof si &&
        si.psi.soi_kind == SOCKINFO_UN)
      ours[n_ours++] = si.psi.soi_pcb;
  }
  for (int i = 0; buf && i < count; i++) {
    int pid = pids[i];
    if (pid <= 0 || pid == self) continue;
    struct proc_bsdinfo bi;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bi, (int)sizeof bi) != (int)sizeof bi) continue;
    if (bi.pbi_uid != uid) continue;
    const char *via = NULL;
    int mib[3] = { CTL_KERN, KERN_PROCARGS2, pid };
    size_t sz = (size_t)argmax;
    if (sysctl(mib, 3, buf, &sz, NULL, 0) == 0 && sz > sizeof(int)) {
      /* argc, the exec path, padding NULs, argv[argc], then envp */
      int argc;
      memcpy(&argc, buf, sizeof argc);
      size_t off = sizeof argc;
      off += strnlen(buf + off, sz - off);
      while (off < sz && buf[off] == 0) off++;
      for (int a = 0; a < argc && off < sz; a++) off += strnlen(buf + off, sz - off) + 1;
      if (off < sz && env_block_has(buf + off, sz - off, want, (size_t)wn)) via = "marker";
    }
    if (!via && dn > 0) {
      struct proc_vnodepathinfo vpi;
      if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, (int)sizeof vpi) == (int)sizeof vpi &&
          path_under(vpi.pvi_cdir.vip_path, dir, dn))
        via = "cwd";
    }
    if (!via && (dn > 0 || n_ours > 0)) {
      int fsz = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
      struct proc_fdinfo *fds = fsz > 0 ? malloc((size_t)fsz) : NULL;
      if (fds) {
        fsz = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, fsz);
        int nf = fsz > 0 ? fsz / (int)sizeof(struct proc_fdinfo) : 0;
        for (int k = 0; k < nf && !via; k++) {
          if (fds[k].proc_fdtype == PROX_FDTYPE_SOCKET && n_ours > 0) {
            struct socket_fdinfo si;
            if (proc_pidfdinfo(pid, fds[k].proc_fd, PROC_PIDFDSOCKETINFO, &si, (int)sizeof si) == (int)sizeof si &&
                si.psi.soi_kind == SOCKINFO_UN)
              for (int o = 0; o < n_ours; o++)
                if (si.psi.soi_proto.pri_un.unsi_conn_pcb == ours[o]) via = "stdio";
            continue;
          }
          if (fds[k].proc_fdtype != PROX_FDTYPE_VNODE || dn == 0) continue;
          struct vnode_fdinfowithpath vi;
          if (proc_pidfdinfo(pid, fds[k].proc_fd, PROC_PIDFDVNODEPATHINFO, &vi, (int)sizeof vi) == (int)sizeof vi &&
              path_under(vi.pvip.vip_path, dir, dn))
            via = "fd";
        }
        free(fds);
      }
    }
    if (via) push_proc(L, &n, pid, via, bi.pbi_name[0] ? bi.pbi_name : bi.pbi_comm);
  }
  free(buf);
  free(pids);
#elif defined(__linux__)
  DIR *d = opendir("/proc");
  if (!d) return 1;
  struct dirent *e;
  char path[64], *buf = NULL;
  size_t bcap = 0;
  while ((e = readdir(d)) != NULL) {
    char *end;
    long pid = strtol(e->d_name, &end, 10);
    if (*end || pid <= 0 || pid == self) continue;
    struct stat st;
    snprintf(path, sizeof path, "/proc/%ld", pid);
    if (stat(path, &st) != 0 || st.st_uid != uid) continue;
    const char *via = NULL;
    snprintf(path, sizeof path, "/proc/%ld/environ", pid);
    FILE *f = fopen(path, "rb");
    if (f) {
      size_t len = 0, r;
      for (;;) {
        if (len + 4096 > bcap) {
          size_t nc = bcap ? bcap * 2 : 65536;
          char *nb = realloc(buf, nc);
          if (!nb) break;
          buf = nb; bcap = nc;
        }
        r = fread(buf + len, 1, bcap - len, f);
        if (r == 0) break;
        len += r;
      }
      fclose(f);
      if (buf && env_block_has(buf, len, want, (size_t)wn)) via = "marker";
    }
    if (!via && dn > 0) {
      char cwd[PATH_MAX];
      snprintf(path, sizeof path, "/proc/%ld/cwd", pid);
      ssize_t k = readlink(path, cwd, sizeof cwd - 1);
      if (k > 0) { cwd[k] = 0; if (path_under(cwd, dir, dn)) via = "cwd"; }
    }
    if (!via && dn > 0) {
      char fdp[64];
      snprintf(fdp, sizeof fdp, "/proc/%ld/fd", pid);
      DIR *fd = opendir(fdp);
      struct dirent *fe;
      while (fd && !via && (fe = readdir(fd)) != NULL) {
        if (fe->d_name[0] == '.') continue;
        char lp[96], target[PATH_MAX];
        snprintf(lp, sizeof lp, "%s/%s", fdp, fe->d_name);
        ssize_t k = readlink(lp, target, sizeof target - 1);
        if (k > 0) { target[k] = 0; if (path_under(target, dir, dn)) via = "fd"; }
      }
      if (fd) closedir(fd);
    }
    if (via) {
      char comm[64] = "";
      snprintf(path, sizeof path, "/proc/%ld/comm", pid);
      FILE *c = fopen(path, "r");
      if (c) { if (fgets(comm, sizeof comm, c)) comm[strcspn(comm, "\n")] = 0; fclose(c); }
      push_proc(L, &n, (int)pid, via, comm);
    }
  }
  free(buf);
  closedir(d);
#else
  (void)dn; (void)self; (void)uid; (void)n;
#endif
#else
  (void)marker; (void)dir_in;
#endif
  return 1;
}

/* sys.machine_id() -> string | nil. A stable id for this machine that, unlike
 * the hostname, does not change when macOS renames the host on a network
 * change (BMUX-235 (c)): a process owner recorded with it is recognised as
 * "this machine" after a rename, so a dead owner's pid is probed at once
 * instead of being trusted until its deadline. macOS: gethostuuid() (the
 * platform UUID), "mac:<32 hex>". Linux and other systems: /etc/machine-id,
 * else /var/lib/dbus/machine-id, "mid:<hex>". nil when neither exists. A
 * kernel call or a small file read, no child process. */
static int l_machine_id(lua_State *L) {
#if defined(__APPLE__)
  uuid_t u;
  struct timespec wait = { 1, 0 };
  if (gethostuuid(u, &wait) == 0) {
    char hex[33];
    for (int i = 0; i < 16; i++) snprintf(hex + i * 2, 3, "%02x", (unsigned)u[i]);
    lua_pushfstring(L, "mac:%s", hex);
    return 1;
  }
#elif !defined(_WIN32)
  static const char *paths[] = { "/etc/machine-id", "/var/lib/dbus/machine-id" };
  for (size_t p = 0; p < sizeof paths / sizeof paths[0]; p++) {
    FILE *f = fopen(paths[p], "r");
    if (!f) continue;
    char buf[128];
    size_t n = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    size_t k = 0;
    while (k < n && ((buf[k] >= '0' && buf[k] <= '9') || (buf[k] >= 'a' && buf[k] <= 'f'))) k++;
    if (k >= 16) {
      buf[k] = 0;
      lua_pushfstring(L, "mid:%s", buf);
      return 1;
    }
  }
#endif
  lua_pushnil(L);
  return 1;
}

/* sys.shell() -> exe, flag
 * The platform shell, so Lua never hardcodes /bin/sh. prompt.lua uses this to
 * tell the model which shell it is writing commands for -- getting that wrong
 * is a correctness bug (the model will happily emit `ls | grep` into cmd.exe). */
static int l_shell(lua_State *L) {
#ifdef _WIN32
  const char *exe = getenv("COMSPEC");
  lua_pushstring(L, exe && *exe ? exe : "cmd.exe");
  lua_pushstring(L, "/c");
#else
  lua_pushstring(L, "/bin/sh");
  lua_pushstring(L, "-c");
#endif
  return 2;
}

/* sys.uv_version() -> "1.52.1"
 * The first real call into libuv. Beyond diagnostics, this is what proves the
 * vendored static lib is genuinely linked: nothing else references uv_* yet,
 * so the linker would otherwise discard the archive entirely. */
static int l_uv_version(lua_State *L) {
  lua_pushstring(L, uv_version_string());
  return 1;
}

/* uv_os_homedir checks $HOME then falls back to the password database on
 * POSIX, and %USERPROFILE% then the Win32 token API on Windows -- which is
 * exactly the portability the old getenv("HOME") lacked. */
static int l_home(lua_State *L) {
  char buf[4096];
  size_t len = sizeof(buf);
  if (uv_os_homedir(buf, &len) == 0) lua_pushlstring(L, buf, len);
  else lua_pushstring(L, ".");
  return 1;
}

/* Run cmd via /bin/sh -c, capturing stdout+stderr, with an optional wall-clock
 * timeout. Runs in its own process group so a timeout kills the whole tree. */
/* sys.exec used to live here: a fork/execl/pipe/poll/waitpid implementation,
 * ~115 lines of POSIX that had no Windows counterpart and blocked its caller
 * for the whole life of the child. It is gone. lua/proc.lua does the same job
 * on the libuv loop -- portable, and able to yield to the scheduler -- and
 * boot.lua installs it as sys.exec so every existing caller is unchanged.
 *
 * Removing it is what takes the last fork/exec/poll/waitpid out of this file,
 * and with them <unistd.h>, <sys/wait.h>, <poll.h>, <dirent.h>, <fcntl.h>,
 * <signal.h> and <sys/types.h>. */

/* isocline rather than linenoise: linenoise is termios/ioctl throughout with
 * no Windows port, so the REPL had no line editor there at all. isocline
 * carries a console-API backend alongside the POSIX one and keeps history,
 * completion, multi-line editing and UTF-8.
 *
 * NOTE: ic_readline() blocks until the user presses Enter, so the uv loop does
 * not turn while input is being typed. That matches the previous behaviour and
 * is fine while the REPL has nothing to do meanwhile; if it ever needs
 * background work (live agents, a status line), the fix is to run the editor on
 * its own thread and hand the finished line back via uv_async_send -- the same
 * ownership-transfer pattern as src/jwriter.c. */
/* The read blocks this thread for as long as the person takes, and libuv arms a
 * timer from the clock it cached on its last turn. Without the refresh, every
 * timeout begun after the read is short by the time spent at the prompt. */
static int l_readline(lua_State *L) {
  const char *prompt = luaL_optstring(L, 1, "");
  char *line = ic_readline(prompt);
  uv_loop_t *loop = luv_loop(L);
  if (loop) uv_update_time(loop);
  if (line == NULL) {
    lua_pushnil(L);
    return 1;
  }
  lua_pushstring(L, line);
  ic_free(line);
  return 1;
}

/* sys.history_file(path [, max]) -- persist REPL history across sessions.
 * linenoise never had this wired up; isocline gives it for one call. */
static int l_history_file(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  long max = (long)luaL_optinteger(L, 2, 500);
  ic_set_history(path, max);
  return 0;
}

static int l_add_history(lua_State *L) {
  const char *line = luaL_checkstring(L, 1);
  if (line[0]) ic_history_add(line);
  return 0;
}

/* sys.width(s) -> columns
 *
 * How many monospace cells `s` occupies. Not #s, which is bytes, and not
 * utf8.len(s), which is characters: a Japanese ideograph is one character,
 * three bytes and two columns, and Lua can compute the first two of those and
 * not the third. The shared Unicode table lives in bunicode_data.h, which is
 * why this is here rather than in the harness -- both the studio's renderer
 * and lua/swarmfeed.lua's line arithmetic have to agree, and a table transcribed
 * into Lua would be a second copy to keep in step.
 *
 * See utf8width.h for what this does not answer: no grapheme clustering, so a
 * ZWJ emoji sequence measures as its parts. */
static int l_width(lua_State *L) {
  size_t len = 0;
  const char *s = luaL_checklstring(L, 1, &len);
  lua_pushinteger(L, bog_str_width(s, len));
  return 1;
}

/* sys.wtake(s, cols) -> prefix, columns_used
 *
 * The longest prefix of `s` that fits in `cols` columns, cut on a character
 * boundary. Two returns because they are not the same number: a double-width
 * character straddling the limit is left out whole, so the prefix can be a
 * column short, and a caller padding a row to a fixed width needs to know by
 * how much. Slicing this in Lua means measuring character by character; doing
 * it here is one pass and no garbage. */
static int l_wtake(lua_State *L) {
  size_t len = 0;
  const char *s = luaL_checklstring(L, 1, &len);
  lua_Integer cols = luaL_checkinteger(L, 2);
  if (cols < 0) { cols = 0; }
  if (cols > INT_MAX) { cols = INT_MAX; }
  int used = 0;
  size_t n = bog_str_take(s, len, (int) cols, &used);
  lua_pushlstring(L, s, n);
  lua_pushinteger(L, used);
  return 2;
}
/* Native plain-text cell policy, paired with Studio grid text. Scalar helpers
 * above remain for their existing renderers. No VT escape/tab interpretation. */
static int l_cell_width(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,1,&length);
  lua_pushinteger(L,btunicode_text_width(text,length,true));return 1;
}
static int l_cell_take(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,1,&length);
  lua_Integer columns=luaL_checkinteger(L,2);
  if(columns<0)columns=0;if(columns>INT_MAX)columns=INT_MAX;
  int used;size_t bytes=btunicode_text_take(text,length,(int)columns,true,&used);
  lua_pushlstring(L,text,bytes);lua_pushinteger(L,used);return 2;
}
static int l_cell_first(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,1,&length);
  size_t bytes=btunicode_text_next(text,length,true,NULL);
  lua_pushlstring(L,text,bytes);return 1;
}
/* Offset iterator: no Lua substring or result-string allocation. The caller
 * may bound a physical line so ignored controls never swallow its newline. */
static int l_cell_next(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,1,&length);
  luaL_argcheck(L,length<(size_t)LUA_MAXINTEGER,1,"text too long");
  lua_Integer pos=luaL_checkinteger(L,2);
  lua_Integer end=luaL_optinteger(L,3,(lua_Integer)length+1);
  luaL_argcheck(L,end>=1 && (lua_Unsigned)end<=length+1,3,"end outside text");
  luaL_argcheck(L,pos>=1 && pos<=end,2,"position outside range");
  size_t start=(size_t)pos-1,remaining=(size_t)(end-pos);
  size_t bytes=btunicode_text_next(text+start,remaining,true,NULL);
  lua_pushinteger(L,pos+(lua_Integer)bytes);return 1;
}
/* sys.word_bounds(s) -> offsets, words
 *
 * UAX #29 word segmentation of s. offsets holds the 1-based byte position of
 * each segment start followed by #s+1; words[i] says whether segment i holds
 * a letter, digit or connector (what Alt-b/Alt-f stop on) rather than space,
 * punctuation or emoji. One call returns the whole line so an editor can
 * binary-search both directions; boundaries need lookahead and lookbehind,
 * which a byte-at-a-time iterator would have to redo on every call.
 * Malformed UTF-8 bytes are segments of their own. */
static int l_word_bounds(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,1,&length);
  luaL_argcheck(L,length<(size_t)LUA_MAXINTEGER && length<=SIZE_MAX/(sizeof(uint32_t)+sizeof(size_t)),1,"text too long");
  /* One scalar per byte at most; rooted userdata so a Lua error mid-build
   * leaks nothing. */
  size_t *starts=lua_newuserdatauv(L,length*(sizeof(uint32_t)+sizeof(size_t))+1,0);
  uint32_t *cps=(uint32_t *)(starts+length);size_t n=0;
  for(const char *p=text,*end=text+length;p<end;) {
    uint32_t cp;const char *next=bunicode_utf8_next(p,end,&cp);
    /* A decoded U+FFFD that was not spelled EF BF BD is a bad byte: give it
     * an invalid scalar so segmentation isolates it. */
    if(cp==0xfffd && (next-p!=3 || memcmp(p,"\xef\xbf\xbd",3)))cp=UINT32_MAX;
    starts[n]=(size_t)(p-text);cps[n++]=cp;p=next;
  }
  lua_createtable(L,0,0);lua_createtable(L,0,0);
  lua_Integer count=0;
  for(size_t at=0;at<n;) {
    size_t next=bunicode_word_next(cps,n,at);
    lua_pushinteger(L,(lua_Integer)starts[at]+1);lua_rawseti(L,-3,++count);
    lua_pushboolean(L,bunicode_word_like(cps,at,next));lua_rawseti(L,-2,count);
    at=next;
  }
  lua_pushinteger(L,(lua_Integer)length+1);lua_rawseti(L,-3,count+1);
  return 2;
}
/* sys.word_class(cp) -> integer: the class vim's w/b/e compare (see
 * bunicode_word_class). Out-of-range values are punctuation, never an error:
 * an editor asks about whatever is under the caret. */
static int l_word_class(lua_State *L) {
  lua_Integer cp=luaL_checkinteger(L,1);
  lua_pushinteger(L,cp<0 || cp>0x10ffff ? BU_CLASS_PUNCT : bunicode_word_class((uint32_t)cp));
  return 1;
}
/* sys.normalize(s[, form]) -> normalized | nil, err
 *
 * UAX #15 normalization: form is "NFC" (the default), "NFD", "NFKC" or
 * "NFKD". Malformed UTF-8 is an error rather than silently replaced: a
 * normalizer that changed bytes it could not read would make two different
 * strings compare equal. */
static int l_normalize(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,1,&length);
  static const char *const names[]={"NFC","NFD","NFKC","NFKD",NULL};
  static const bunicode_form forms[]={BU_NFC,BU_NFD,BU_NFKC,BU_NFKD};
  bunicode_form form=forms[luaL_checkoption(L,2,"NFC",names)];
  luaL_argcheck(L,length<=SIZE_MAX/sizeof(uint32_t)-1,1,"text too long");
  uint32_t *cps=lua_newuserdatauv(L,(length+1)*sizeof *cps,0);size_t n=0;
  for(const char *p=text,*end=text+length;p<end;) {
    uint32_t cp;const char *next=bunicode_utf8_next(p,end,&cp);
    if(cp==0xfffd && (next-p!=3 || memcmp(p,"\xef\xbf\xbd",3))) {
      lua_pushnil(L);lua_pushfstring(L,"invalid UTF-8 at byte %d",(int)(p-text)+1);return 2;
    }
    cps[n++]=cp;p=next;
  }
  size_t bound=bunicode_normalize_bound(form,cps,n);
  luaL_argcheck(L,bound<=SIZE_MAX/sizeof(uint32_t)/2,1,"text too long");
  uint32_t *out=lua_newuserdatauv(L,(bound+1)*sizeof *out,0);
  size_t count=bunicode_normalize(form,cps,n,out,bound);
  luaL_Buffer b;luaL_buffinit(L,&b);
  for(size_t i=0;i<count;i++) {
    char encoded[4];size_t k=bunicode_utf8_put(out[i],encoded);luaL_addlstring(&b,encoded,k);
  }
  luaL_pushresult(&b);return 1;
}
/* sys.bidi(s[, dir]) -> levels, order, paragraph_level
 *
 * UAX #9 over one line of UTF-8 (each paragraph separator starts a new
 * paragraph). dir is "auto" (the default: first strong character, LTR if
 * none), "ltr" or "rtl". levels[i] is the embedding level of the i-th scalar;
 * order lists scalar indices (1-based) left to right as they are drawn, with
 * the invisible formatting characters X9 removes left out. Malformed bytes
 * decode as U+FFFD, one per byte, as the renderer draws them. */
static int l_bidi(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,1,&length);
  static const char *const names[]={"auto","ltr","rtl",NULL};
  static const bunicode_bidi_direction dirs[]={BU_BIDI_AUTO,BU_BIDI_LTR,BU_BIDI_RTL};
  bunicode_bidi_direction dir=dirs[luaL_checkoption(L,2,"auto",names)];
  size_t unit=sizeof(uint32_t)+2+sizeof(size_t);
  luaL_argcheck(L,length<=SIZE_MAX/unit-1,1,"text too long");
  /* Widest element first so every array stays aligned. */
  size_t *order=lua_newuserdatauv(L,(length+1)*unit,0);
  uint32_t *cps=(uint32_t *)(order+length+1);
  uint8_t *classes=(uint8_t *)(cps+length+1),*levels=classes+length+1;
  size_t n=0;
  for(const char *p=text,*end=text+length;p<end;n++) {
    p=bunicode_utf8_next(p,end,&cps[n]);classes[n]=bunicode_bidi_class(cps[n]);
  }
  int para=bunicode_bidi_levels(classes,cps,n,dir,levels);
  if(para<0) return luaL_error(L,"sys.bidi: out of memory");
  bunicode_bidi_reorder(levels,n,order);
  lua_createtable(L,(int)(n<INT_MAX?n:INT_MAX),0);
  for(size_t i=0;i<n;i++){lua_pushinteger(L,levels[i]);lua_rawseti(L,-2,(lua_Integer)i+1);}
  lua_createtable(L,(int)(n<INT_MAX?n:INT_MAX),0);
  lua_Integer k=0;
  for(size_t v=0;v<n;v++) if(!bunicode_bidi_removed(classes[order[v]])) {
    lua_pushinteger(L,(lua_Integer)order[v]+1);lua_rawseti(L,-2,++k);
  }
  lua_pushinteger(L,para);
  return 3;
}
typedef struct { size_t start,length,owner; } cell_span;
/* Partition whole text by native clusters and the token owning each head.
 * End offsets and ranges live in rooted userdata before any result allocation;
 * source bytes remain exact, including ignored/over-cap suffixes for copying. */
static int l_cell_partition(lua_State *L) {
  size_t length;const char *text=luaL_checklstring(L,1,&length);
  luaL_checktype(L,2,LUA_TTABLE);size_t count=lua_rawlen(L,2);
  luaL_argcheck(L,count<=SIZE_MAX/(sizeof(size_t)+sizeof(cell_span)),2,"too many token boundaries");
  size_t *ends=lua_newuserdatauv(L,count*(sizeof(size_t)+sizeof(cell_span)),0);
  cell_span *spans=(cell_span *)(ends+count);size_t previous=0;
  for(size_t i=0;i<count;i++) {
    lua_rawgeti(L,2,(lua_Integer)i+1);lua_Integer value=luaL_checkinteger(L,-1);lua_pop(L,1);
    luaL_argcheck(L,value>=0 && (lua_Unsigned)value<=length && (size_t)value>=previous,2,"invalid token boundary");
    ends[i]=previous=(size_t)value;
  }
  luaL_argcheck(L,previous==length && (!length || count),2,"token boundaries must cover text");
  size_t used=0,owner=0;
  for(size_t p=0;p<length;) {
    while(owner<count && ends[owner]<=p)owner++;
    size_t next=p+btunicode_text_next(text+p,length-p,true,NULL);
    if(used && spans[used-1].owner==owner+1)spans[used-1].length=next-spans[used-1].start;
    else spans[used++]=(cell_span){p,next-p,owner+1};
    p=next;
  }
  lua_createtable(L,0,0);
  for(size_t i=0;i<used;i++) {
    lua_createtable(L,2,0);lua_pushinteger(L,(lua_Integer)spans[i].owner);lua_rawseti(L,-2,1);
    lua_pushlstring(L,text+spans[i].start,spans[i].length);lua_rawseti(L,-2,2);
    lua_rawseti(L,-2,(lua_Integer)i+1);
  }
  return 1;
}

/* sys.pattern_budget(steps) -> steps left under the previous budget (0: none)
 * Sets the step budget the vendored Lua pattern matcher charges (a boggart
 * patch in src/vendor/lua/src/lstrlib.c); steps <= 0 turns it off. lua/tools.lua
 * brackets each sandboxed string.find/match/gmatch/gsub call with it. */
extern long long bog_strlib_budget(long long steps);
static int l_pattern_budget(lua_State *L) {
  lua_Integer steps = luaL_optinteger(L, 1, 0);
  lua_pushinteger(L, (lua_Integer)bog_strlib_budget((long long)steps));
  return 1;
}

/* ---- POSIX regex + glob (sys.re_find, sys.re_gsub, sys.glob) --------------
 *
 * Real extended regular expressions and shell globbing, in C, so gold does not
 * have to fake them in Lua patterns. On Windows these libc facilities are
 * absent, so each returns (nil, err) and gold's wrapper falls back.            */
#ifndef _WIN32
#define BOG_MAXGROUPS 64

static int bog_reflags(const char *f) {
  int flags = REG_EXTENDED;
  for (; f && *f; f++) {
    if (*f == 'i')      flags |= REG_ICASE;
    else if (*f == 'm') flags |= REG_NEWLINE; /* ^/$ match at line breaks */
  }
  return flags;
}

/* sys.re_find(subject, pattern[, flags[, init]]) -> s, e, cap1, ... | nil
 *                                                 | nil, err  (bad pattern)
 * Byte offsets are 1-based and inclusive, like string.find. `init` resumes the
 * search (used by gold.re.gmatch); when > 1, ^ does not anchor at that point. */
static int l_re_find(lua_State *L) {
  size_t slen;
  const char *s = luaL_checklstring(L, 1, &slen);
  const char *pat = luaL_checkstring(L, 2);
  const char *flags = luaL_optstring(L, 3, "");
  lua_Integer init = luaL_optinteger(L, 4, 1);
  if (init < 1) init = 1;
  if ((size_t)(init - 1) > slen) { lua_pushnil(L); return 1; }

  regex_t re;
  int rc = regcomp(&re, pat, bog_reflags(flags));
  if (rc != 0) {
    char buf[256];
    regerror(rc, &re, buf, sizeof buf);
    lua_pushnil(L);
    lua_pushstring(L, buf);
    return 2;
  }
  size_t ngroups = re.re_nsub + 1;
  if (ngroups > BOG_MAXGROUPS) ngroups = BOG_MAXGROUPS;
  regmatch_t m[BOG_MAXGROUPS];
  const char *base = s + (init - 1);
  int eflags = (init > 1) ? REG_NOTBOL : 0;
  rc = regexec(&re, base, ngroups, m, eflags);
  if (rc != 0) { regfree(&re); lua_pushnil(L); return 1; }

  lua_Integer off = init - 1;
  lua_pushinteger(L, off + m[0].rm_so + 1);
  lua_pushinteger(L, off + m[0].rm_eo);
  int nret = 2;
  for (size_t i = 1; i < ngroups; i++) {
    if (m[i].rm_so < 0) lua_pushnil(L);
    else lua_pushlstring(L, base + m[i].rm_so, (size_t)(m[i].rm_eo - m[i].rm_so));
    nret++;
  }
  regfree(&re);
  return nret;
}

/* sys.re_gsub(subject, pattern, repl[, flags[, max]]) -> result, count | nil,err
 * `repl` supports \0..\9 backreferences and \\ for a literal backslash. `max`
 * < 0 replaces all. Operates on NUL-terminated text (POSIX regexec's limit). */
static int l_re_gsub(lua_State *L) {
  size_t slen, rlen;
  const char *s = luaL_checklstring(L, 1, &slen);
  const char *pat = luaL_checkstring(L, 2);
  const char *repl = luaL_checklstring(L, 3, &rlen);
  const char *flags = luaL_optstring(L, 4, "");
  lua_Integer maxn = luaL_optinteger(L, 5, -1);

  regex_t re;
  int rc = regcomp(&re, pat, bog_reflags(flags));
  if (rc != 0) {
    char buf[256];
    regerror(rc, &re, buf, sizeof buf);
    lua_pushnil(L);
    lua_pushstring(L, buf);
    return 2;
  }
  size_t ngroups = re.re_nsub + 1;
  if (ngroups > BOG_MAXGROUPS) ngroups = BOG_MAXGROUPS;
  regmatch_t m[BOG_MAXGROUPS];

  luaL_Buffer B;
  luaL_buffinit(L, &B);
  const char *cur = s, *end = s + slen;
  long count = 0;
  int eflags = 0;
  while (maxn < 0 || count < maxn) {
    rc = regexec(&re, cur, ngroups, m, eflags);
    if (rc != 0) break;
    luaL_addlstring(&B, cur, (size_t)m[0].rm_so);
    for (size_t i = 0; i < rlen; i++) {
      if (repl[i] == '\\' && i + 1 < rlen) {
        char c = repl[i + 1];
        if (c >= '0' && c <= '9') {
          size_t g = (size_t)(c - '0');
          if (g < ngroups && m[g].rm_so >= 0)
            luaL_addlstring(&B, cur + m[g].rm_so, (size_t)(m[g].rm_eo - m[g].rm_so));
          i++; continue;
        }
        if (c == '\\') { luaL_addchar(&B, '\\'); i++; continue; }
      }
      luaL_addchar(&B, repl[i]);
    }
    count++;
    regoff_t adv = m[0].rm_eo;
    if (m[0].rm_eo == m[0].rm_so) { /* empty match: emit one char, don't loop */
      if (cur + m[0].rm_eo < end) luaL_addchar(&B, cur[m[0].rm_eo]);
      adv = m[0].rm_eo + 1;
    }
    if (cur + adv > end) { cur = end; break; }
    cur += adv;
    eflags = REG_NOTBOL;
    if (cur >= end) break;
  }
  luaL_addlstring(&B, cur, (size_t)(end - cur));
  luaL_pushresult(&B);
  lua_pushinteger(L, count);
  regfree(&re);
  return 2;
}

/* sys.glob(pattern) -> { path, ... }  (empty table if nothing matches)
 *                    | nil, err */
static int l_glob(lua_State *L) {
  const char *pat = luaL_checkstring(L, 1);
  glob_t g;
  int rc = glob(pat, 0, NULL, &g);
  if (rc == GLOB_NOMATCH) { lua_newtable(L); globfree(&g); return 1; }
  if (rc != 0) {
    globfree(&g);
    lua_pushnil(L);
    lua_pushstring(L, rc == GLOB_NOSPACE ? "glob: out of memory"
                    : rc == GLOB_ABORTED ? "glob: read error" : "glob: error");
    return 2;
  }
  lua_newtable(L);
  for (size_t i = 0; i < g.gl_pathc; i++) {
    lua_pushstring(L, g.gl_pathv[i]);
    lua_rawseti(L, -2, (int)(i + 1));
  }
  globfree(&g);
  return 1;
}
#else /* _WIN32 */
static int l_re_find(lua_State *L) {
  (void)L; lua_pushnil(L);
  lua_pushstring(L, "sys.re_find: POSIX regex not available on Windows");
  return 2;
}
static int l_re_gsub(lua_State *L) {
  (void)L; lua_pushnil(L);
  lua_pushstring(L, "sys.re_gsub: POSIX regex not available on Windows");
  return 2;
}
static int l_glob(lua_State *L) {
  (void)L; lua_pushnil(L);
  lua_pushstring(L, "sys.glob: POSIX glob not available on Windows");
  return 2;
}
#endif

static const luaL_Reg sys_lib[] = {
  {"listdir", l_listdir},
  {"re_find", l_re_find},
  {"re_gsub", l_re_gsub},
  {"pattern_budget", l_pattern_budget},
  {"glob", l_glob},
  {"mkdir_p", l_mkdir_p},
  {"stat", l_stat},
  {"lstat", l_lstat},
  {"home", l_home},
  {"paths", l_paths},
  {"diskfree", l_diskfree},
  {"readline", l_readline},
  {"add_history", l_add_history},
  {"history_file", l_history_file},
  {"rmtree", l_rmtree},
  {"shell", l_shell},
  {"pid", l_pid},
  {"pid_started", l_pid_started},
  {"machine_id", l_machine_id},
  {"tmpdir", l_tmpdir},
  {"cwd", l_cwd},
  {"chmod", l_chmod},
  {"clonefile", l_clonefile},
  {"caps", l_caps},
  {"kill_tree", l_kill_tree},
  {"track_group", l_track_group},
  {"proc_tree", bog_sys_proc_tree},
  {"marked_procs", l_marked_procs},
  {"uv_version", l_uv_version},
  {"width", l_width},
  {"wtake", l_wtake},
  {"cell_width", l_cell_width},
  {"cell_take", l_cell_take},
  {"cell_first", l_cell_first},
  {"cell_next", l_cell_next},
  {"word_bounds", l_word_bounds},
  {"word_class", l_word_class},
  {"normalize", l_normalize},
  {"bidi", l_bidi},
  {"cell_partition", l_cell_partition},
  {NULL, NULL},
};

int luaopen_boggart_sys(lua_State *L) {
  luaL_newlib(L, sys_lib);
  return 1;
}
