/*
 * ljail.c -- `boggart jail`: run one program inside an OS sandbox.
 *
 *   boggart jail --profile '<json>' [--print] -- argv...
 *
 * The profile is the whole policy, stated by the caller (lua/jail.lua builds it
 * for the bash tool and sys.exec):
 *
 *   write_roots  [abs path...]  the only places the program may write
 *   tmp          bool           also the user's temp and cache dirs (default true)
 *   read_deny    [glob...]      paths it may not read or write ("**" / "*" / "?")
 *   network      "allow" | "loopback" | "deny"          (default "deny")
 *   env_allow    [name...]      when given, the program's environment is exactly
 *                               these variables from ours; otherwise all of it
 *   fallback     "refuse" | "none"  what to do where there is no backend
 *                               (default "refuse": exit 125, nothing runs)
 *   ports        [1..65535...]  with network "loopback": the only TCP ports
 *                               (Seatbelt: localhost:<port>; Landlock: the port)
 *   read_roots   [abs path...]  Linux only: the only trees it may read or run
 *                               from (write_roots are readable too)
 *
 * A field that is not one of these, or a value of the wrong type, is exit 2
 * and the program is never started: a typo in a policy must not quietly turn
 * into a weaker policy.
 *
 * Why a subcommand that execs, rather than sandboxing in the parent: the
 * policy has to bind the child and everything it starts, and not the agent
 * process itself, which must go on writing its store, logs and other
 * worktrees. Applying it between fork and exec would need code in libuv's
 * spawn path; a re-exec of this binary gets the same placement with a plain
 * uv.spawn, and costs one exec.
 *
 * macOS: Seatbelt, through sandbox_init() with a generated SBPL profile. The
 * profile starts from "allow default" and takes away writes, secret reads and
 * IP networking, rather than starting from "deny default": a deny-default
 * profile has to enumerate every mach service, sysctl and framework a shell
 * and a compiler touch, and the first one it misses is a build that fails for
 * no reason anyone can see. What this jail is for is keeping a command's
 * effects inside the workspace, which is about writes and the network.
 *
 * Linux: Landlock for the filesystem and seccomp for the network, after
 * PR_SET_NO_NEW_PRIVS (both need it, and it keeps a setuid program from
 * shedding them). The limits are the kernel's, and are stated rather than
 * papered over:
 *   - Landlock is an allow-list: it cannot take one path away from a tree it
 *     allows. read_deny is therefore not enforced there; a profile that must
 *     hold reads gives read_roots, the only trees the program may read.
 *   - network "deny" is a seccomp filter: socket() for AF_INET, AF_INET6 and
 *     AF_PACKET fails with EACCES (as does io_uring, which can open sockets
 *     without socket()). AF_UNIX is untouched: those are files.
 *   - network "loopback" needs Landlock ABI 4 (TCP port rules) and a list of
 *     ports. Landlock matches ports, not addresses, so it means "TCP to these
 *     ports"; UDP and raw IP are refused by the seccomp filter. Without ABI 4
 *     or ports it is exit 2: a loopback that silently allowed everything, or
 *     nothing, would be a different policy from the one asked for.
 *
 * Elsewhere (Windows, or a Linux kernel without Landlock) there is no backend;
 * the jail refuses unless the profile says fallback "none".
 */
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE /* O_PATH */
#endif
#include "ljail.h"

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lua.h"
#include "lauxlib.h"

#ifndef _WIN32
#include <signal.h>
#include <sys/resource.h>
#include <unistd.h>
#else
#include <process.h>
#endif

#if defined(__APPLE__)
#include <sandbox.h>
#elif defined(__linux__)
#include <fcntl.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#endif

int luaopen_boggart_json(lua_State *L);

#if defined(__linux__)
static int landlock_abi(void);
#endif

const char *boggart_jail_backend(void) {
#if defined(__APPLE__)
  return "seatbelt";
#elif defined(__linux__)
  return landlock_abi() >= 1 ? "landlock" : NULL;
#else
  return NULL;
#endif
}

int boggart_jail_abi(void) {
#if defined(__linux__)
  int v = landlock_abi();
  return v > 0 ? v : 0;
#else
  return 0;
#endif
}

#define JAIL_EXIT_USAGE 2    /* bad arguments or profile: nothing ran */
#define JAIL_EXIT_REFUSED 125 /* no sandbox could be applied: nothing ran */
#define JAIL_EXIT_NOEXEC 127 /* sandboxed, but the program could not start */

#if defined(__APPLE__)
/* ---- a growable string ----------------------------------------------------- */
typedef struct { char *p; size_t n, cap; } sbuf;

static void sb_add(sbuf *b, const char *s, size_t n) {
  if (b->n + n + 1 > b->cap) {
    size_t cap = b->cap ? b->cap : 1024;
    while (b->n + n + 1 > cap) cap *= 2;
    char *p = realloc(b->p, cap);
    if (!p) { fputs("jail: out of memory\n", stderr); exit(JAIL_EXIT_REFUSED); }
    b->p = p; b->cap = cap;
  }
  memcpy(b->p + b->n, s, n);
  b->n += n;
  b->p[b->n] = 0;
}
static void sb_puts(sbuf *b, const char *s) { sb_add(b, s, strlen(s)); }

/* An SBPL string literal: only '"' and '\' are special inside one. */
static void sb_quoted(sbuf *b, const char *s) {
  sb_puts(b, "\"");
  for (; *s; s++) {
    if (*s == '"' || *s == '\\') sb_add(b, "\\", 1);
    sb_add(b, s, 1);
  }
  sb_puts(b, "\"");
}

#endif

/* ---- the profile ----------------------------------------------------------- */
#define MAX_LIST 256

typedef struct {
  const char *write_roots[MAX_LIST]; int n_write;
  const char *read_deny[MAX_LIST];   int n_deny;
  const char *env_allow[MAX_LIST];   int n_env; int has_env;
  const char *read_roots[MAX_LIST];  int n_read; int has_read;
  int ports[MAX_LIST];               int n_ports;
  const char *network;   /* allow | loopback | deny */
  const char *fallback;  /* refuse | none */
  int tmp;
} profile;

static int fail(int code, const char *fmt, const char *arg) {
  fputs("jail: ", stderr);
  fprintf(stderr, fmt, arg ? arg : "");
  fputc('\n', stderr);
  return code;
}

/* A list field: an array of strings. Returns 0 or an exit code. */
static int read_list(lua_State *L, const char *field, const char **out, int *n) {
  if (!lua_istable(L, -1)) return fail(JAIL_EXIT_USAGE, "profile field '%s' must be a list of strings", field);
  lua_Integer len = (lua_Integer)lua_rawlen(L, -1);
  if (len > MAX_LIST) return fail(JAIL_EXIT_USAGE, "profile field '%s' has too many entries", field);
  /* only 1..len: a JSON object here would be keys, not a list */
  lua_pushnil(L);
  while (lua_next(L, -2)) {
    lua_pop(L, 1);
    if (!lua_isinteger(L, -1)) { lua_pop(L, 1); return fail(JAIL_EXIT_USAGE, "profile field '%s' must be a list of strings", field); }
  }
  for (lua_Integer i = 1; i <= len; i++) {
    lua_rawgeti(L, -1, i);
    if (lua_type(L, -1) != LUA_TSTRING || lua_rawlen(L, -1) == 0) {
      lua_pop(L, 1);
      return fail(JAIL_EXIT_USAGE, "profile field '%s' must be a list of non-empty strings", field);
    }
    out[(*n)++] = lua_tostring(L, -1); /* the decoded table keeps it alive */
    lua_pop(L, 1);
  }
  return 0;
}

/* ports: a list of integers 1..65535. */
static int read_ports(lua_State *L, profile *p) {
  if (!lua_istable(L, -1)) return fail(JAIL_EXIT_USAGE, "profile field 'ports' must be a list of port numbers%s", "");
  lua_Integer len = (lua_Integer)lua_rawlen(L, -1);
  if (len > MAX_LIST) return fail(JAIL_EXIT_USAGE, "profile field 'ports' has too many entries%s", "");
  lua_pushnil(L);
  while (lua_next(L, -2)) {
    lua_pop(L, 1);
    if (!lua_isinteger(L, -1)) { lua_pop(L, 1); return fail(JAIL_EXIT_USAGE, "profile field 'ports' must be a list of port numbers%s", ""); }
  }
  for (lua_Integer i = 1; i <= len; i++) {
    lua_rawgeti(L, -1, i);
    int isnum = 0;
    lua_Integer v = lua_tointegerx(L, -1, &isnum);
    lua_pop(L, 1);
    if (!isnum || v < 1 || v > 65535) return fail(JAIL_EXIT_USAGE, "profile field 'ports' must be a list of port numbers 1..65535%s", "");
    p->ports[p->n_ports++] = (int)v;
  }
  return 0;
}

static int read_word(lua_State *L, const char *field, const char **out, const char *const *allowed) {
  if (lua_type(L, -1) != LUA_TSTRING) return fail(JAIL_EXIT_USAGE, "profile field '%s' must be a string", field);
  const char *v = lua_tostring(L, -1);
  for (int i = 0; allowed[i]; i++) if (!strcmp(v, allowed[i])) { *out = allowed[i]; return 0; }
  fprintf(stderr, "jail: profile field '%s' has unknown value '%s'\n", field, v);
  return JAIL_EXIT_USAGE;
}

/* Decode and check the profile. The strings it points at live in L. */
static int parse_profile(lua_State *L, const char *json, profile *p) {
  static const char *const NETWORK[] = { "allow", "loopback", "deny", NULL };
  static const char *const FALLBACK[] = { "refuse", "none", NULL };
  memset(p, 0, sizeof *p);
  p->network = "deny";
  p->fallback = "refuse";
  p->tmp = 1;

  luaL_requiref(L, "json_c", luaopen_boggart_json, 0);
  lua_getfield(L, -1, "decode");
  lua_pushstring(L, json);
  if (lua_pcall(L, 1, 1, 0) != LUA_OK) return fail(JAIL_EXIT_USAGE, "profile is not valid JSON: %s", lua_tostring(L, -1));
  if (!lua_istable(L, -1)) return fail(JAIL_EXIT_USAGE, "profile must be a JSON object%s", "");
  lua_pushnil(L);
  while (lua_next(L, -2)) {
    if (lua_type(L, -2) != LUA_TSTRING) { lua_pop(L, 2); return fail(JAIL_EXIT_USAGE, "profile must be a JSON object%s", ""); }
    const char *k = lua_tostring(L, -2);
    int rc = 0;
    if (!strcmp(k, "write_roots")) {
      rc = read_list(L, k, p->write_roots, &p->n_write);
      for (int i = 0; !rc && i < p->n_write; i++)
        if (p->write_roots[i][0] != '/') rc = fail(JAIL_EXIT_USAGE, "write root '%s' is not an absolute path", p->write_roots[i]);
    } else if (!strcmp(k, "read_deny")) rc = read_list(L, k, p->read_deny, &p->n_deny);
    else if (!strcmp(k, "env_allow")) { rc = read_list(L, k, p->env_allow, &p->n_env); p->has_env = 1; }
    else if (!strcmp(k, "read_roots")) {
      rc = read_list(L, k, p->read_roots, &p->n_read);
      p->has_read = 1;
      for (int i = 0; !rc && i < p->n_read; i++)
        if (p->read_roots[i][0] != '/') rc = fail(JAIL_EXIT_USAGE, "read root '%s' is not an absolute path", p->read_roots[i]);
    }
    else if (!strcmp(k, "ports")) rc = read_ports(L, p);
    else if (!strcmp(k, "network")) rc = read_word(L, k, &p->network, NETWORK);
    else if (!strcmp(k, "fallback")) rc = read_word(L, k, &p->fallback, FALLBACK);
    else if (!strcmp(k, "tmp")) {
      if (!lua_isboolean(L, -1)) rc = fail(JAIL_EXIT_USAGE, "profile field '%s' must be true or false", k);
      else p->tmp = lua_toboolean(L, -1);
    } else rc = fail(JAIL_EXIT_USAGE, "unknown profile field '%s'", k);
    lua_pop(L, 1);
    if (rc) { lua_pop(L, 1); return rc; }
  }
  return 0; /* the decoded table stays on the stack: it owns the strings */
}

#if defined(__APPLE__)
/* ---- SBPL generation ------------------------------------------------------- */

/* Seatbelt matches the resolved path, so a root named through a link
 * (/tmp, /var on macOS) must be resolved or it never matches. A root that does
 * not exist yet is kept as written. */
static void add_subpath(sbuf *b, const char *path) {
  char real[PATH_MAX];
  const char *use = path;
#ifndef _WIN32
  if (realpath(path, real)) use = real;
#endif
  sb_puts(b, " (subpath ");
  sb_quoted(b, use);
  sb_puts(b, ")");
}

/* A read_deny glob as an anchored regex. "**" crosses '/', "*" and "?" do not;
 * a leading "**" or a relative pattern matches at any directory; "~/" is the
 * home directory. Everything else is literal. */
static void add_glob_regex(sbuf *b, const char *glob) {
  sbuf re = {0};
  const char *g = glob;
  if (g[0] == '~' && g[1] == '/') {
    const char *home = getenv("HOME");
    sb_puts(&re, "^");
    if (home) {
      char real[PATH_MAX];
      const char *h = home;
#ifndef _WIN32
      if (realpath(home, real)) h = real;
#endif
      for (; *h; h++) {
        if (*h == '"') { sb_puts(&re, "."); continue; }
        if (strchr(".[]()*+?^$|{}\\", *h)) sb_add(&re, "\\", 1);
        sb_add(&re, h, 1);
      }
    }
    g += 1; /* keep the '/' */
  } else if (g[0] == '/') {
    sb_puts(&re, "^");
  } else {
    if (!strncmp(g, "**/", 3)) g += 3;
    sb_puts(&re, "(^|/)");
  }
  for (; *g; g++) {
    if (g[0] == '/' && g[1] == '*' && g[2] == '*' && (g[3] == 0 || g[3] == '/')) {
      /* a trailing slash-star-star is the directory and all below it; one
       * between slashes is any depth, including none */
      if (g[3] == 0) { sb_puts(&re, "(/.*)?"); g += 2; }
      else { sb_puts(&re, "/(.*/)?"); g += 3; }
    } else if (g[0] == '*' && g[1] == '*') { sb_puts(&re, ".*"); g++; }
    else if (*g == '*') sb_puts(&re, "[^/]*");
    else if (*g == '?') sb_puts(&re, "[^/]");
    else if (*g == '"') sb_puts(&re, ".");
    else {
      if (strchr(".[]()+^$|{}\\", *g)) sb_add(&re, "\\", 1);
      sb_add(&re, g, 1);
    }
  }
  sb_puts(&re, "$");
  /* #"..." is a raw literal: backslashes reach the regex as written, and
   * there is no escape for '"', so it was turned into '.' above. */
  sb_puts(b, " (regex #\"");
  sb_puts(b, re.p);
  sb_puts(b, "\")");
  free(re.p);
}

static char *build_sbpl(const profile *p) {
  sbuf b = {0};
  sb_puts(&b, "(version 1)\n(allow default)\n");
  /* Writes: nowhere, then the roots. The last matching rule wins in SBPL. */
  sb_puts(&b, "(deny file-write*)\n(allow file-write*");
  for (int i = 0; i < p->n_write; i++) add_subpath(&b, p->write_roots[i]);
  /* the devices every shell writes to; a tty for a command that opens one */
  sb_puts(&b, " (literal \"/dev/null\") (literal \"/dev/zero\") (literal \"/dev/tty\")"
              " (literal \"/dev/dtracehelper\") (subpath \"/dev/fd\") (regex #\"^/dev/ttys[0-9]+$\")");
  if (p->tmp) {
    const char *t = getenv("TMPDIR");
    if (t && t[0] == '/') add_subpath(&b, t);
    add_subpath(&b, "/tmp");
#if defined(__APPLE__)
    /* Compilers and xcrun keep caches in the per-user dirs confstr names
     * (clang's module cache); a build in the workspace needs them. */
    char dir[PATH_MAX];
    if (confstr(_CS_DARWIN_USER_TEMP_DIR, dir, sizeof dir) > 0) add_subpath(&b, dir);
    if (confstr(_CS_DARWIN_USER_CACHE_DIR, dir, sizeof dir) > 0) add_subpath(&b, dir);
#endif
  }
  sb_puts(&b, ")\n");
  /* Secrets: after the write allow, so they cannot be written either. */
  if (p->n_deny > 0) {
    sb_puts(&b, "(deny file-read* file-write*");
    for (int i = 0; i < p->n_deny; i++) add_glob_regex(&b, p->read_deny[i]);
    sb_puts(&b, ")\n");
  }
  /* IP only: unix sockets (an ssh agent, a local daemon) are files, and the
   * write rules above already decide which of those can be created. */
  if (strcmp(p->network, "allow") != 0) {
    int loopback = !strcmp(p->network, "loopback");
    if (!loopback || p->n_ports == 0)
      sb_puts(&b, "(deny network-outbound (remote ip))\n(deny network-inbound (local ip))\n(deny network-bind (local ip))\n");
    if (loopback) {
      if (p->n_ports == 0) {
        sb_puts(&b, "(allow network-outbound (remote ip \"localhost:*\"))\n"
                    "(allow network-inbound (local ip \"localhost:*\"))\n"
                    "(allow network-bind (local ip \"localhost:*\"))\n");
      } else {
        /* the same three rules, narrowed to the listed ports. An allow of one
         * port after a deny of (remote ip) does not hold for about one port in
         * five: 5434 and 8003 stay refused, always. After a deny of the whole
         * operation it holds for every port, so unix sockets are let back in. */
        static const char *const OP[] = { "network-outbound", "network-inbound", "network-bind" };
        static const char *const ADDR[] = { "remote", "local", "local" };
        for (int r = 0; r < 3; r++) {
          char one[96];
          snprintf(one, sizeof one, "(deny %s)\n(allow %s (%s unix-socket)", OP[r], OP[r], ADDR[r]);
          sb_puts(&b, one);
          for (int i = 0; i < p->n_ports; i++) {
            snprintf(one, sizeof one, " (%s ip \"localhost:%d\")", ADDR[r], p->ports[i]);
            sb_puts(&b, one);
          }
          sb_puts(&b, ")\n");
        }
      }
    }
  }
  return b.p;
}
#endif

/* ---- running it ------------------------------------------------------------ */

#ifndef _WIN32
extern char **environ;
#endif

/* Keep only the env_allow variables. execvp searches PATH in the environment
 * it runs in, which is the reduced one: a profile that wants PATH lists it. */
static void restrict_env(const profile *p) {
#ifndef _WIN32
  static char *kept[MAX_LIST + 1];
  int n = 0;
  for (int i = 0; i < p->n_env; i++) {
    size_t len = strlen(p->env_allow[i]);
    for (char **e = environ; e && *e; e++) {
      if (!strncmp(*e, p->env_allow[i], len) && (*e)[len] == '=') { kept[n++] = *e; break; }
    }
  }
  kept[n] = NULL;
  environ = kept;
#else
  (void)p;
#endif
}

static int run(char **argv) {
#ifndef _WIN32
  execvp(argv[0], argv);
#else
  _execvp(argv[0], (const char *const *)argv);
#endif
  fprintf(stderr, "jail: cannot run %s: %s\n", argv[0], strerror(errno));
  return JAIL_EXIT_NOEXEC;
}

static int usage(void) {
  fputs("usage: boggart jail --profile <json> [--print] -- program [args...]\n"
        "  Runs the program inside an OS sandbox described by the profile:\n"
        "  write_roots, tmp, read_deny, network (allow|loopback|deny), env_allow,\n"
        "  fallback (refuse|none). --print shows the generated policy instead.\n", stderr);
  return JAIL_EXIT_USAGE;
}

/* ---- Linux: Landlock + seccomp ---------------------------------------------- */
#if defined(__linux__)
/* The Landlock ABI is spelled out here rather than taken from
 * <linux/landlock.h>: a build host's headers can be older than the kernel the
 * binary runs on, and the syscall numbers and structs are fixed by the kernel's
 * ABI (444..446 on every architecture). */
#define LL_CREATE_RULESET 444
#define LL_ADD_RULE 445
#define LL_RESTRICT_SELF 446
#define LL_CREATE_RULESET_VERSION (1U << 0)
#define LL_RULE_PATH_BENEATH 1
#define LL_RULE_NET_PORT 2

#define LL_FS_EXECUTE (1ULL << 0)
#define LL_FS_WRITE_FILE (1ULL << 1)
#define LL_FS_READ_FILE (1ULL << 2)
#define LL_FS_READ_DIR (1ULL << 3)
#define LL_FS_REMOVE_DIR (1ULL << 4)
#define LL_FS_REMOVE_FILE (1ULL << 5)
#define LL_FS_MAKE_CHAR (1ULL << 6)
#define LL_FS_MAKE_DIR (1ULL << 7)
#define LL_FS_MAKE_REG (1ULL << 8)
#define LL_FS_MAKE_SOCK (1ULL << 9)
#define LL_FS_MAKE_FIFO (1ULL << 10)
#define LL_FS_MAKE_BLOCK (1ULL << 11)
#define LL_FS_MAKE_SYM (1ULL << 12)
#define LL_FS_REFER (1ULL << 13)    /* ABI 2 */
#define LL_FS_TRUNCATE (1ULL << 14) /* ABI 3 */
#define LL_NET_BIND_TCP (1ULL << 0)    /* ABI 4 */
#define LL_NET_CONNECT_TCP (1ULL << 1) /* ABI 4 */

struct ll_ruleset_attr { uint64_t handled_access_fs; uint64_t handled_access_net; };
struct ll_path_beneath { uint64_t allowed_access; int32_t parent_fd; } __attribute__((packed));
struct ll_net_port { uint64_t allowed_access; uint64_t port; };

static int landlock_abi(void) {
  static int cached = -2;
  if (cached == -2) {
    long v = syscall(LL_CREATE_RULESET, NULL, 0, LL_CREATE_RULESET_VERSION);
    cached = v < 0 ? 0 : (int)v;
  }
  return cached;
}

/* The rights that apply to a file, as opposed to a directory: a rule on a
 * file that names a directory right is EINVAL. */
#define LL_FILE_RIGHTS (LL_FS_EXECUTE | LL_FS_WRITE_FILE | LL_FS_READ_FILE | LL_FS_TRUNCATE)

typedef struct { int fd; uint64_t write, read; } ll_ctx;

/* One path_beneath rule. A path that does not exist is skipped: nothing can
 * be written under a directory that is not there, and its parent is not
 * writable unless it is itself a root. */
static int ll_allow(ll_ctx *c, const char *path, uint64_t access) {
  int pfd = open(path, O_PATH | O_CLOEXEC);
  if (pfd < 0) return 0;
  /* a right the ruleset does not handle is EINVAL; it is unrestricted anyway */
  access &= c->write | c->read;
  struct stat st;
  if (fstat(pfd, &st) == 0 && !S_ISDIR(st.st_mode)) access &= LL_FILE_RIGHTS;
  struct ll_path_beneath pb = { .allowed_access = access, .parent_fd = pfd };
  long rc = access ? syscall(LL_ADD_RULE, c->fd, LL_RULE_PATH_BENEATH, &pb, 0) : 0;
  int e = errno;
  close(pfd);
  if (rc != 0) { fprintf(stderr, "jail: landlock rule for %s: %s\n", path, strerror(e)); return JAIL_EXIT_REFUSED; }
  return 0;
}

/* The temp and cache dirs a build writes to, as on macOS: $TMPDIR, /tmp,
 * /var/tmp, /dev/shm and the XDG cache dir (compilers, ccache, go). */
static int ll_allow_tmp(ll_ctx *c, uint64_t access) {
  int rc = 0;
  const char *t = getenv("TMPDIR");
  if (t && t[0] == '/') rc |= ll_allow(c, t, access);
  rc |= ll_allow(c, "/tmp", access);
  rc |= ll_allow(c, "/var/tmp", access);
  rc |= ll_allow(c, "/dev/shm", access);
  char cache[PATH_MAX];
  const char *x = getenv("XDG_CACHE_HOME"), *home = getenv("HOME");
  if (x && x[0] == '/') rc |= ll_allow(c, x, access);
  else if (home && home[0] == '/' && snprintf(cache, sizeof cache, "%s/.cache", home) < (int)sizeof cache)
    rc |= ll_allow(c, cache, access);
  return rc ? JAIL_EXIT_REFUSED : 0;
}

#if defined(__x86_64__)
#define JAIL_AUDIT_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define JAIL_AUDIT_ARCH AUDIT_ARCH_AARCH64
#endif
#ifndef __NR_io_uring_setup
#define __NR_io_uring_setup 425
#endif
#define JAIL_MSG_FASTOPEN 0x20000000 /* MSG_FASTOPEN, which some libc headers leave out */

/* What may open a socket. deny: only AF_UNIX (a file, held by the write rules)
 * and AF_NETLINK (this machine's own kernel, which getaddrinfo asks). loopback:
 * also IP, but only a TCP stream, since Landlock's port rules see nothing else:
 * UDP, raw, SCTP and MPTCP would connect past them, and so would TCP Fast Open,
 * which connects from a send. Every other family is refused by not being named:
 * some carry IP (AF_SMC falls back to TCP) or leave a VM (AF_VSOCK).
 * io_uring_setup is EACCES, since io_uring can open a socket without calling
 * socket(). Another architecture's syscall table (x32, a 32-bit binary) would
 * read the numbers differently, so it is killed. */
static int install_net_filter(const char *network) {
#if defined(JAIL_AUDIT_ARCH) && defined(__NR_socket)
  int loopback = !strcmp(network, "loopback");
  const unsigned deny = SECCOMP_RET_ERRNO | (EACCES & SECCOMP_RET_DATA);
  struct sock_filter f[] = {
    /* 0 */ BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
    /* 1 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, JAIL_AUDIT_ARCH, 1, 0),
    /* 2 */ BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
    /* 3 */ BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
#if defined(__x86_64__)
    /* 4 */ BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000u, 0, 1), /* x32 */
#else
    /* 4 */ BPF_STMT(BPF_JMP | BPF_JA, 1),
#endif
    /* 5 */ BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
    /* 6 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_io_uring_setup, 20, 0), /* -> 27 deny */
    /* 7 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_socket, 8, 0),      /* -> 16 */
    /* 8 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_sendto, 3, 0),      /* -> 12 */
    /* 9 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_sendmmsg, 2, 0),    /* -> 12 */
    /* 10 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_sendmsg, 3, 0),    /* -> 14 */
    /* 11 */ BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    /* the flags of a send; args are read by their low word: LE only */
    /* 12 */ BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[3])),
    /* 13 */ BPF_STMT(BPF_JMP | BPF_JA, 1),
    /* 14 */ BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[2])),
    /* 15 */ BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, JAIL_MSG_FASTOPEN, 11, 12),
    /* socket(family, type, protocol) */
    /* 16 */ BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0])),
    /* 17 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 10, 0),        /* -> 28 allow */
    /* 18 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_NETLINK, 9, 0),      /* -> 28 allow */
    /* 19 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_INET, 1, 0),         /* -> 21 */
    /* 20 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_INET6, 0, 6),        /* else -> 27 deny */
    /* 21 */ BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[1])),
    /* 22 */ BPF_STMT(BPF_ALU | BPF_AND | BPF_K, 0xf), /* the type without SOCK_NONBLOCK/CLOEXEC */
    /* 23 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SOCK_STREAM, (unsigned char)(loopback ? 0 : 3), 3),
    /* 24 */ BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[2])),
    /* 25 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 2, 0),               /* -> 28 allow */
    /* 26 */ BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, IPPROTO_TCP, 1, 0),     /* -> 28 allow */
    /* 27 */ BPF_STMT(BPF_RET | BPF_K, deny),
    /* 28 */ BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
  };
  struct sock_fprog prog = { .len = (unsigned short)(sizeof f / sizeof f[0]), .filter = f };
  if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog, 0, 0) != 0) {
    fprintf(stderr, "jail: the network filter could not be applied: %s\n", strerror(errno));
    return JAIL_EXIT_REFUSED;
  }
  return 0;
#else
  (void)network;
  fputs("jail: network deny/loopback needs a seccomp filter this architecture's build does not have\n", stderr);
  return JAIL_EXIT_REFUSED;
#endif
}

/* Checks that need no kernel change; exit 2 (a policy this backend cannot
 * state) before anything is applied. */
static int landlock_check(const profile *p) {
  if (!strcmp(p->network, "loopback") && (landlock_abi() < 4 || p->n_ports == 0))
    return fail(JAIL_EXIT_USAGE, "loopback needs landlock abi>=4 and ports%s", "");
  return 0;
}

static void landlock_print(const profile *p) {
  int abi = landlock_abi();
  printf("backend landlock abi %d\n", abi);
  for (int i = 0; i < p->n_write; i++) printf("write %s\n", p->write_roots[i]);
  if (p->tmp) puts("write (temp dirs: $TMPDIR /tmp /var/tmp /dev/shm $XDG_CACHE_HOME)");
  if (p->has_read) for (int i = 0; i < p->n_read; i++) printf("read %s\n", p->read_roots[i]);
  else puts("read (everywhere)");
  if (p->n_deny > 0 && !p->has_read)
    puts("read_deny not enforced: landlock is an allow-list; give read_roots to hold reads");
  printf("network %s", p->network);
  if (!strcmp(p->network, "loopback")) for (int i = 0; i < p->n_ports; i++) printf(" %d", p->ports[i]);
  putchar('\n');
}

static int landlock_apply(const profile *p) {
  int abi = landlock_abi();
  uint64_t write = LL_FS_WRITE_FILE | LL_FS_REMOVE_DIR | LL_FS_REMOVE_FILE | LL_FS_MAKE_CHAR | LL_FS_MAKE_DIR |
                   LL_FS_MAKE_REG | LL_FS_MAKE_SOCK | LL_FS_MAKE_FIFO | LL_FS_MAKE_BLOCK | LL_FS_MAKE_SYM;
  if (abi >= 2) write |= LL_FS_REFER;
  if (abi >= 3) write |= LL_FS_TRUNCATE;
  uint64_t read = p->has_read ? (LL_FS_READ_FILE | LL_FS_READ_DIR | LL_FS_EXECUTE) : 0;
  int net_rules = !strcmp(p->network, "loopback");

  struct ll_ruleset_attr attr = { .handled_access_fs = write | read,
                                  .handled_access_net = net_rules ? (LL_NET_BIND_TCP | LL_NET_CONNECT_TCP) : 0 };
  /* an ABI below 4 rejects the larger struct: pass only what it knows */
  size_t attr_size = net_rules ? sizeof attr : sizeof attr.handled_access_fs;

  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
    fprintf(stderr, "jail: PR_SET_NO_NEW_PRIVS: %s\n", strerror(errno));
    return JAIL_EXIT_REFUSED;
  }
  ll_ctx c = { .fd = (int)syscall(LL_CREATE_RULESET, &attr, attr_size, 0), .write = write, .read = read };
  if (c.fd < 0) { fprintf(stderr, "jail: landlock ruleset: %s\n", strerror(errno)); return JAIL_EXIT_REFUSED; }

  int rc = 0;
  for (int i = 0; !rc && i < p->n_write; i++) rc = ll_allow(&c, p->write_roots[i], write | read);
  for (int i = 0; !rc && i < p->n_read; i++) rc = ll_allow(&c, p->read_roots[i], read);
  if (!rc && p->tmp) rc = ll_allow_tmp(&c, write | read);
  /* the devices every shell writes to, and a terminal */
  static const char *const DEVS[] = { "/dev/null", "/dev/zero", "/dev/full", "/dev/tty", "/dev/pts", NULL };
  for (int i = 0; !rc && DEVS[i]; i++) rc = ll_allow(&c, DEVS[i], LL_FS_WRITE_FILE | LL_FS_READ_FILE | (abi >= 3 ? LL_FS_TRUNCATE : 0));
  /* with read_roots, the rest of /dev and /proc stay readable: a dynamic
   * loader, a shell and getcwd need /proc/self, and /dev/urandom */
  if (!rc && p->has_read) { rc = ll_allow(&c, "/proc", LL_FS_READ_FILE | LL_FS_READ_DIR); }
  if (!rc && p->has_read) { rc = ll_allow(&c, "/dev", LL_FS_READ_FILE | LL_FS_READ_DIR); }
  for (int i = 0; !rc && net_rules && i < p->n_ports; i++) {
    struct ll_net_port np = { .allowed_access = LL_NET_BIND_TCP | LL_NET_CONNECT_TCP, .port = (uint64_t)p->ports[i] };
    if (syscall(LL_ADD_RULE, c.fd, LL_RULE_NET_PORT, &np, 0) != 0) {
      fprintf(stderr, "jail: landlock port %d: %s\n", p->ports[i], strerror(errno));
      rc = JAIL_EXIT_REFUSED;
    }
  }
  if (!rc && syscall(LL_RESTRICT_SELF, c.fd, 0) != 0) {
    fprintf(stderr, "jail: landlock could not be applied: %s\n", strerror(errno));
    rc = JAIL_EXIT_REFUSED;
  }
  close(c.fd);
  if (!rc && strcmp(p->network, "allow") != 0) rc = install_net_filter(p->network);
  return rc;
}
#endif

int boggart_jail_main(int argc, char **argv) {
  const char *json = NULL;
  int print = 0, i = 0;
  for (; i < argc; i++) {
    if (!strcmp(argv[i], "--profile") && i + 1 < argc) json = argv[++i];
    else if (!strcmp(argv[i], "--print")) print = 1;
    else if (!strcmp(argv[i], "--")) { i++; break; }
    else if (!strcmp(argv[i], "--help") || !strcmp(argv[i], "-h")) { usage(); return 0; }
    else return usage();
  }
  if (!json) return usage();
  if (!print && i >= argc) return usage();

  lua_State *L = luaL_newstate();
  if (!L) return fail(JAIL_EXIT_REFUSED, "cannot create a Lua state%s", "");
  profile p;
  int rc = parse_profile(L, json, &p);
  if (rc) { lua_close(L); return rc; }

  if (!boggart_jail_backend()) {
    if (print) { lua_close(L); return fail(JAIL_EXIT_REFUSED, "no sandbox backend on this platform%s", ""); }
    if (strcmp(p.fallback, "none") != 0) {
      lua_close(L);
      return fail(JAIL_EXIT_REFUSED, "no sandbox backend on this platform; nothing was run"
                                     " (profile fallback \"none\" runs it unsandboxed)%s", "");
    }
    if (p.has_env) restrict_env(&p);
    return run(argv + i); /* L is not closed: restrict_env points into it */
  }

#if defined(__APPLE__)
  if (p.has_read) {
    lua_close(L);
    /* Seatbelt profiles here start from allow-default; read_deny is how reads
     * are held on macOS. Accepting read_roots and ignoring it would be a
     * weaker policy than the one written. */
    return fail(JAIL_EXIT_USAGE, "read_roots is a Landlock (Linux) field; on macOS use read_deny%s", "");
  }
  char *sbpl = build_sbpl(&p);
  if (print) {
    fputs(sbpl, stdout);
    free(sbpl);
    lua_close(L);
    return 0;
  }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  /* sandbox_init is marked deprecated but is what sandbox-exec(1) itself
   * calls; with flags 0 the profile argument is SBPL source. */
  char *err = NULL;
  if (sandbox_init(sbpl, 0, &err) != 0) {
    fprintf(stderr, "jail: sandbox could not be applied: %s\n", err ? err : "unknown error");
    if (err) sandbox_free_error(err);
    free(sbpl);
    lua_close(L);
    return JAIL_EXIT_REFUSED;
  }
#pragma clang diagnostic pop
  free(sbpl);
#elif defined(__linux__)
  rc = landlock_check(&p);
  if (rc) { lua_close(L); return rc; }
  if (print) { landlock_print(&p); lua_close(L); return 0; }
  rc = landlock_apply(&p);
  if (rc) { lua_close(L); return rc; }
#endif
  if (p.has_env) restrict_env(&p);
  return run(argv + i);
}

/* ---- `boggart exec-limits`: run one program under resource limits -----------
 *
 *   boggart exec-limits [--cpu=SECONDS] [--as=BYTES] [--nofile=N] [--fsize=BYTES] -- argv...
 *
 * How proc.start{ rlimits = } (lua/proc.lua) puts a limit on the child and not
 * on us: like the jail, it re-execs this binary, which sets the limits on itself
 * and becomes the program. What it cannot set it does not run (exit 125).
 *
 * Each limit holds for every process of the child by itself, not for their
 * sum. Over cpu the kernel sends SIGXCPU and, on Linux, SIGKILL two seconds
 * later; a write past fsize gets SIGXFSZ. macOS has no RLIMIT_AS that holds, so
 * --as is refused there and the caller says so (sys.caps().rlimits). */
int boggart_limits_main(int argc, char **argv) {
#ifdef _WIN32
  (void)argc; (void)argv;
  fputs("limits: this platform has no resource limits; nothing was run\n", stderr);
  return JAIL_EXIT_REFUSED;
#else
  static const struct { const char *name; int what; } KNOWN[] = {
    { "--cpu=", RLIMIT_CPU },
#ifndef __APPLE__
    { "--as=", RLIMIT_AS },
#endif
    { "--nofile=", RLIMIT_NOFILE }, { "--fsize=", RLIMIT_FSIZE },
  };
  int i = 0;
  for (; i < argc && strcmp(argv[i], "--") != 0; i++) {
    size_t k = 0, n = sizeof KNOWN / sizeof KNOWN[0];
    while (k < n && strncmp(argv[i], KNOWN[k].name, strlen(KNOWN[k].name)) != 0) k++;
    const char *digits = k < n ? argv[i] + strlen(KNOWN[k].name) : "";
    char *end = NULL;
    errno = 0;
    unsigned long long v = *digits >= '0' && *digits <= '9' ? strtoull(digits, &end, 10) : 0;
    if (v == 0 || errno || *end || v > LLONG_MAX) {
      fprintf(stderr, "limits: %s is not a limit this platform holds; nothing was run\n", argv[i]);
      return JAIL_EXIT_REFUSED;
    }
    struct rlimit r;
    if (getrlimit(KNOWN[k].what, &r) != 0) { perror("limits: getrlimit"); return JAIL_EXIT_REFUSED; }
    /* never above what we are held to ourselves */
    rlim_t soft = (rlim_t)v, hard = soft + (KNOWN[k].what == RLIMIT_CPU ? 2 : 0);
    if (r.rlim_max != RLIM_INFINITY && hard > r.rlim_max) hard = r.rlim_max;
    r.rlim_cur = soft < hard ? soft : hard;
    r.rlim_max = hard;
    if (setrlimit(KNOWN[k].what, &r) != 0) {
      fprintf(stderr, "limits: %s: %s; nothing was run\n", argv[i], strerror(errno));
      return JAIL_EXIT_REFUSED;
    }
  }
  if (i + 1 >= argc) {
    fputs("usage: boggart exec-limits [--cpu=N] [--as=N] [--nofile=N] [--fsize=N] -- program [args...]\n", stderr);
    return JAIL_EXIT_REFUSED;
  }
  /* an ignored signal stays ignored across exec, and the limit with it */
  signal(SIGXCPU, SIG_DFL);
  signal(SIGXFSZ, SIG_DFL);
  execvp(argv[i + 1], argv + i + 1);
  fprintf(stderr, "limits: cannot run %s: %s\n", argv[i + 1], strerror(errno));
  return JAIL_EXIT_NOEXEC;
#endif
}
