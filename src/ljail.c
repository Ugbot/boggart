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
 * Elsewhere there is no backend yet (Linux Landlock is the next one); the
 * jail refuses unless the profile says fallback "none".
 */
#include "ljail.h"

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lua.h"
#include "lauxlib.h"

#ifndef _WIN32
#include <unistd.h>
#else
#include <process.h>
#endif

#if defined(__APPLE__)
#include <sandbox.h>
#define JAIL_BACKEND "seatbelt"
#else
#define JAIL_BACKEND NULL
#endif

int luaopen_boggart_json(lua_State *L);

const char *boggart_jail_backend(void) { return JAIL_BACKEND; }

#define JAIL_EXIT_USAGE 2    /* bad arguments or profile: nothing ran */
#define JAIL_EXIT_REFUSED 125 /* no sandbox could be applied: nothing ran */
#define JAIL_EXIT_NOEXEC 127 /* sandboxed, but the program could not start */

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

/* ---- the profile ----------------------------------------------------------- */
#define MAX_LIST 256

typedef struct {
  const char *write_roots[MAX_LIST]; int n_write;
  const char *read_deny[MAX_LIST];   int n_deny;
  const char *env_allow[MAX_LIST];   int n_env; int has_env;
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
    sb_puts(&b, "(deny network-outbound (remote ip))\n(deny network-inbound (local ip))\n(deny network-bind (local ip))\n");
    if (!strcmp(p->network, "loopback"))
      sb_puts(&b, "(allow network-outbound (remote ip \"localhost:*\"))\n"
                  "(allow network-inbound (local ip \"localhost:*\"))\n"
                  "(allow network-bind (local ip \"localhost:*\"))\n");
  }
  return b.p;
}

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

  if (!JAIL_BACKEND) {
    if (print) { lua_close(L); return fail(JAIL_EXIT_REFUSED, "no sandbox backend on this platform%s", ""); }
    if (strcmp(p.fallback, "none") != 0) {
      lua_close(L);
      return fail(JAIL_EXIT_REFUSED, "no sandbox backend on this platform; nothing was run"
                                     " (profile fallback \"none\" runs it unsandboxed)%s", "");
    }
    if (p.has_env) restrict_env(&p);
    return run(argv + i); /* L is not closed: restrict_env points into it */
  }

  char *sbpl = build_sbpl(&p);
  if (print) {
    fputs(sbpl, stdout);
    free(sbpl);
    lua_close(L);
    return 0;
  }
#if defined(__APPLE__)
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
#endif
  free(sbpl);
  if (p.has_env) restrict_env(&p);
  return run(argv + i);
}
