/* lgit.c -- git as a governed C capability, exposed to Lua as `git`.
 *
 * Why C, when boggart deliberately moved subprocess spawning out to Lua
 * (lua/proc.lua, so the agent can rewrite it): git here is the *safety* layer --
 * per-turn checkpoints and undo. The whole value of a safety net is that the
 * thing being kept safe cannot quietly cut it, so this one capability lives
 * below the line the agent can edit, and its policy is fixed in C:
 *
 *   - checkpoints only ever write hidden refs under refs/boggart/, never the
 *     user's branches or HEAD or index;
 *   - a checkpoint is taken through a throwaway index so a brand-new (untracked)
 *     file is captured too -- `git stash create` would silently drop it;
 *   - worktrees are added and removed by us, so an agent cannot leak them.
 *
 * Why uv_spawn and not libgit2: libuv is already linked, so this adds no
 * dependency and keeps the single self-contained binary. git itself must be on
 * PATH -- which any worktree workflow already assumes. Each call runs git
 * synchronously on a private, short-lived loop, so a headless run pays nothing
 * until a git op is actually used and there is no interaction with the agent's
 * own uv loop. That private loop runs on whichever thread does the op: the
 * caller's for git.run(...), a libuv pool thread for git.start("run", ...),
 * which lua/work.lua uses so an actor's git does not stop the shared loop.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <stdint.h>
#include <sys/stat.h>

#include "uv.h"
#include "lua.h"
#include "lauxlib.h"
#include "lwork.h"
#include "bogpaths.h"

/* ---- a growable byte buffer the read callbacks append into ---------------- */

typedef struct {
  char  *data;
  size_t len;
  size_t cap;
} gbuf;

static void gbuf_append(gbuf *b, const char *p, size_t n) {
  if (b->len + n + 1 > b->cap) {
    size_t cap = b->cap ? b->cap * 2 : 4096;
    while (cap < b->len + n + 1) cap *= 2;
    b->data = (char *)realloc(b->data, cap);
    b->cap = cap;
  }
  memcpy(b->data + b->len, p, n);
  b->len += n;
  b->data[b->len] = '\0';
}

/* ---- one synchronous git invocation --------------------------------------- */

typedef struct {
  gbuf out;         /* stdout and stderr, merged in arrival order */
  gbuf err;         /* stderr, when it is kept apart (gitopts.split) */
  int  split;
  long exit_status; /* git's exit code */
  int  open_pipes;  /* how many capture pipes are still open */
  int  timed_out;   /* the deadline fired and the child was killed */
  int  exited;      /* the exit callback ran */
  uv_process_t *proc;
  uv_pipe_t *pipes[2];
  uv_timer_t *timer;
} gitrun;

static void on_alloc(uv_handle_t *h, size_t suggested, uv_buf_t *buf) {
  (void)h;
  buf->base = (char *)malloc(suggested);
  buf->len = suggested;
}

static void on_read(uv_stream_t *s, ssize_t nread, const uv_buf_t *buf) {
  gitrun *r = (gitrun *)s->data;
  if (nread > 0) {
    int err = r->split && (uv_pipe_t *)s == r->pipes[1];
    gbuf_append(err ? &r->err : &r->out, buf->base, (size_t)nread);
  } else if (nread < 0) {
    uv_close((uv_handle_t *)s, NULL);
    r->open_pipes--;
  }
  free(buf->base);
}

static void on_git_exit(uv_process_t *proc, int64_t status, int term_signal) {
  gitrun *r = (gitrun *)proc->data;
  (void)term_signal;
  r->exit_status = r->timed_out ? 124 : (long)status;
  r->exited = 1;
  uv_close((uv_handle_t *)proc, NULL);
  if (r->timer && !uv_is_closing((uv_handle_t *)r->timer)) {
    uv_timer_stop(r->timer);
    uv_close((uv_handle_t *)r->timer, NULL);
  }
}

/* Every wait has a deadline (ruling ben-2026-11-25-1, BMUX-237 item 3): a
 * synchronous git call runs on the caller's thread -- often the serve loop --
 * so one that hangs (a stuck lock, a slow filesystem, a hook waiting on
 * something) must not hang the process. BOGGART_GIT_TIMEOUT_S, default
 * GIT_SYNC_TIMEOUT_S; 0 or less turns the deadline off. On expiry the child's
 * process group is killed (a hook's or an alias's own children with it), the
 * capture pipes are closed, and the call returns exit code 124 with the reason
 * in the output. */
#define GIT_SYNC_TIMEOUT_S 300
static uint64_t git_timeout_ms(void) {
  const char *e = getenv("BOGGART_GIT_TIMEOUT_S");
  double s = GIT_SYNC_TIMEOUT_S;
  if (e && *e) {
    char *end = NULL;
    double v = strtod(e, &end);
    if (end != e) s = v;
  }
  if (!(s > 0)) return 0;
  if (s > 86400.0) s = 86400.0;
  return (uint64_t)(s * 1000.0);
}

static void on_git_deadline(uv_timer_t *t) {
  gitrun *r = (gitrun *)t->data;
  uv_close((uv_handle_t *)t, NULL);
  if (r->exited) return;
  r->timed_out = 1;
  static const char msg[] = "\nboggart: git did not finish before its deadline (BOGGART_GIT_TIMEOUT_S); killed";
  gbuf_append(&r->out, msg, sizeof msg - 1);
#ifdef _WIN32
  uv_process_kill(r->proc, SIGKILL);
#else
  /* git leads its own group (UV_PROCESS_DETACHED); not reaped yet, or
   * r->exited would be set, so the pid is still its own */
  if (r->proc->pid <= 1 || kill(-r->proc->pid, SIGKILL) != 0) uv_process_kill(r->proc, SIGKILL);
#endif
  for (int i = 0; i < 2; i++) {
    uv_pipe_t *p = r->pipes[i];
    if (p && !uv_is_closing((uv_handle_t *)p)) {
      uv_read_stop((uv_stream_t *)p);
      uv_close((uv_handle_t *)p, NULL);
      r->open_pipes--;
    }
  }
}

/* Variables that redirect git to another repository, index or object store.
 * Inherited copies are never passed to a git child (BMUX-130). */
static const char *const git_scrub_vars[] = {
  "GIT_INDEX_FILE", "GIT_DIR", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_NAMESPACE", NULL
};

/* Environment names compare case-insensitively on Windows. */
static int env_name_eq(const char *a, const char *b, size_t n) {
#ifdef _WIN32
  return _strnicmp(a, b, n) == 0;
#else
  return strncmp(a, b, n) == 0;
#endif
}

static int git_env_scrubbed(const char *name) {
  size_t n = strlen(name);
  for (int i = 0; git_scrub_vars[i]; i++)
    if (strlen(git_scrub_vars[i]) == n && env_name_eq(name, git_scrub_vars[i], n)) return 1;
  return 0;
}

static void free_env(char **env) {
  if (!env) return;
  for (char **e = env; *e; e++) free(*e);
  free(env);
}

/* Build the child environment: ours, minus the variables that point git at
 * some other repository, plus the overrides ("NAME=value", NULL-terminated).
 * A boggart started from a git hook, or from a shell that exported GIT_INDEX_FILE, would otherwise hand
 * those to every child and git would read (and write) the wrong index or repo.
 * An override is the only way one of them reaches the child, and it replaces
 * any inherited entry of the same name (getenv would otherwise pick whichever
 * comes first). Returns NULL on failure: the caller must not fall back to
 * inheriting, which would drop both the scrub and the override. */
static int env_overridden(const char *name, const char *const *extra) {
  size_t n = strlen(name);
  for (; extra && *extra; extra++)
    if (strcspn(*extra, "=") == n && env_name_eq(name, *extra, n)) return 1;
  return 0;
}

static char **git_child_env(const char *const *extra) {
  uv_env_item_t *items = NULL;
  int nitems = 0;
  if (uv_os_environ(&items, &nitems) != 0) return NULL;
  size_t k = 0, nextra = 0;
  while (extra && extra[nextra]) nextra++;
  char **env = (char **)calloc((size_t)nitems + nextra + 1, sizeof(char *));
  for (int i = 0; env && i < nitems; i++) {
    const char *name = items[i].name;
    if (git_env_scrubbed(name) || env_overridden(name, extra)) continue;
    size_t nl = strlen(name), vl = strlen(items[i].value);
    char *e = (char *)malloc(nl + vl + 2);
    if (!e) { free_env(env); env = NULL; break; }
    memcpy(e, name, nl);
    e[nl] = '=';
    memcpy(e + nl + 1, items[i].value, vl + 1);
    env[k++] = e;
  }
  for (size_t i = 0; env && i < nextra; i++)
    if (!(env[k++] = strdup(extra[i]))) { free_env(env); env = NULL; }
  uv_os_free_environ(items, nitems);
  return env;
}

/* Close a private loop for good. The loop lives on the caller's stack, so it
 * must leave nothing in libuv's shared state (the signal tree): close whatever
 * is still open and run until uv_loop_close succeeds. */
static void walk_close(uv_handle_t *h, void *arg) {
  (void)arg;
  if (!uv_is_closing(h)) uv_close(h, NULL);
}
static void loop_close_all(uv_loop_t *loop) {
  while (uv_loop_close(loop) == UV_EBUSY) {
    uv_walk(loop, walk_close, NULL);
    uv_run(loop, UV_RUN_DEFAULT);
  }
}

/* Run argv (argv[0] is the program, git except in a wrapped git.read) in cwd.
 * o may be NULL. On success returns 0 and fills out and code; on spawn failure
 * returns the uv error and leaves a message in out. */
typedef struct {
  const char *const *env;  /* environment overrides (see git_child_env) */
  uint64_t timeout_ms;     /* 0: BOGGART_GIT_TIMEOUT_S */
  int split;               /* stderr joins out only when git exits non-zero */
} gitopts;

static int git_spawn(const char *cwd, char *const *argv, const gitopts *o,
                     gbuf *out, long *code) {
  uv_loop_t loop;
  uv_pipe_t outpipe, errpipe;
  uv_process_t proc;
  uv_process_options_t opts;
  uv_stdio_container_t stdio[3];
  gitrun run;
  int r;

  memset(&run, 0, sizeof run);
  char **child_env = git_child_env(o ? o->env : NULL);
  if (!child_env) {
    static const char msg[] = "could not build the git child environment";
    gbuf_append(&run.out, msg, sizeof msg - 1);
    *out = run.out;
    return UV_ENOMEM;
  }
  /* A loop needs files of its own, so this fails when the process has none left. */
  r = uv_loop_init(&loop);
  if (r != 0) {
    gbuf_append(&run.out, uv_strerror(r), strlen(uv_strerror(r)));
    free_env(child_env);
    *out = run.out;
    return r;
  }
  uv_pipe_init(&loop, &outpipe, 0);
  uv_pipe_init(&loop, &errpipe, 0);
  outpipe.data = &run;
  errpipe.data = &run;
  memset(&proc, 0, sizeof proc); /* type stays 0 unless uv_spawn initialises it */
  proc.data = &run;

  memset(&opts, 0, sizeof opts);
  opts.file = argv[0];
  opts.args = (char **)argv;
  opts.cwd = cwd;
  opts.env = child_env;
  opts.exit_cb = on_git_exit;
#ifndef _WIN32
  opts.flags = UV_PROCESS_DETACHED; /* its own process group, see on_git_deadline */
#endif
  opts.stdio_count = 3;
  opts.stdio = stdio;
  stdio[0].flags = UV_IGNORE;
  stdio[1].flags = (uv_stdio_flags)(UV_CREATE_PIPE | UV_WRITABLE_PIPE);
  stdio[1].data.stream = (uv_stream_t *)&outpipe;
  stdio[2].flags = (uv_stdio_flags)(UV_CREATE_PIPE | UV_WRITABLE_PIPE);
  stdio[2].data.stream = (uv_stream_t *)&errpipe;

  r = uv_spawn(&loop, &proc, &opts);
  if (r != 0) {
    gbuf_append(&run.out, uv_strerror(r), strlen(uv_strerror(r)));
    uv_close((uv_handle_t *)&outpipe, NULL);
    uv_close((uv_handle_t *)&errpipe, NULL);
    /* A spawn that failed at exec (no git on PATH) leaves the process handle
     * initialised, and the loop's SIGCHLD watcher started: it must be closed
     * like any other, or uv_loop_close refuses and never takes the watcher
     * out of libuv's process-wide signal tree -- where it would outlive this
     * stack frame and crash the next walk of the tree (at exit, on musl). */
    if (proc.type == UV_PROCESS) uv_close((uv_handle_t *)&proc, NULL);
    uv_run(&loop, UV_RUN_DEFAULT);
    loop_close_all(&loop);
    free_env(child_env);
    *out = run.out;
    return r;
  }

  run.open_pipes = 2;
  run.proc = &proc;
  run.pipes[0] = &outpipe;
  run.pipes[1] = &errpipe;
  run.split = o && o->split;
  uv_timer_t timer;
  uint64_t deadline = o && o->timeout_ms ? o->timeout_ms : git_timeout_ms();
  if (deadline > 0) {
    uv_timer_init(&loop, &timer);
    timer.data = &run;
    run.timer = &timer;
    uv_timer_start(&timer, on_git_deadline, deadline, 0);
  }
  uv_read_start((uv_stream_t *)&outpipe, on_alloc, on_read);
  uv_read_start((uv_stream_t *)&errpipe, on_alloc, on_read);
  uv_run(&loop, UV_RUN_DEFAULT);
  loop_close_all(&loop);
  free_env(child_env);

  if (run.err.len > 0 && run.exit_status != 0) gbuf_append(&run.out, run.err.data, run.err.len);
  free(run.err.data);
  *out = run.out;
  *code = run.exit_status;
  return 0;
}

/* A repository's config and hooks name programs, and a sandboxed agent can
 * write both; git started here would run them outside its sandbox. So no git
 * below ever starts an fsmonitor, and the git that is boggart's own business
 * (checkpoints, diffs, reads) runs no hook either. */
#define NO_FSMONITOR "-c", "core.fsmonitor=false"
#define NO_HOOKS     "-c", "core.hooksPath=/dev/null"

/* `git worktree add` makes its entry in the repository and then fills it. A git
 * that lists the worktrees in between (another add, a branch deleted, a fetch)
 * reads an empty commondir file and dies: "fatal: failed to read
 * .git/worktrees/X/commondir". Two agents that start at once do this to each
 * other. Nothing is wrong, and a moment later the same command works. */
#define HALF_MADE_TRIES 6
static int half_made_worktree(long code, const gbuf *out) {
  if (code == 0 || !out->data) return 0;
  const char *at = strstr(out->data, "/commondir: ");
  if (!at) return 0;
  const char *line = at;
  while (line > out->data && line[-1] != '\n') line--;
  const char *dir = strstr(line, "/worktrees/");
  return dir && dir < at;
}
static void half_made_wait(int tries) { uv_sleep(10u << tries); }   /* 310 ms in all */

/* An add that makes a branch may have made it before it died, so it cannot
 * simply be run again: GJ_WT_ADD sees to that one. */
static int adds_branch(char *const *argv) {
  if (!argv[1] || strcmp(argv[1], "worktree") != 0 || !argv[2] || strcmp(argv[2], "add") != 0) return 0;
  for (int i = 3; argv[i]; i++) if (strcmp(argv[i], "-b") == 0 || strcmp(argv[i], "-B") == 0) return 1;
  return 0;
}

/* Run argv ("git", ...) with the `set` options after "git", with an optional
 * single extra environment entry (used for GIT_INDEX_FILE; it is the only way a
 * repo-redirecting variable reaches the child, see git_scrub_vars). */
static int git_exec_with(const char *cwd, const char *const *set, char *const *argv,
                         const char *extra_env, int split, gbuf *out, long *code) {
  size_t n = 0, m = 0;
  while (argv[n]) n++;
  while (set[m]) m++;
  char **a = (char **)malloc((n + m + 1) * sizeof(char *));
  if (!a) return UV_ENOMEM;
  a[0] = argv[0];
  memcpy(a + 1, set, m * sizeof(char *));
  memcpy(a + 1 + m, argv + 1, n * sizeof(char *));   /* the NULL too */
  const char *env[] = { extra_env, NULL };
  gitopts o = { env, 0, split };
  int r;
  for (int tries = 0;; tries++) {
    r = git_spawn(cwd, a, &o, out, code);
    if (r != 0 || tries + 1 >= HALF_MADE_TRIES || !half_made_worktree(*code, out) || adds_branch(argv)) break;
    free(out->data);
    memset(out, 0, sizeof *out);
    half_made_wait(tries);
  }
  free(a);
  return r;
}

static int git_exec(const char *cwd, char *const *argv, const char *extra_env,
                    gbuf *out, long *code) {
  static const char *const set[] = { NO_FSMONITOR, NO_HOOKS, NULL };
  return git_exec_with(cwd, set, argv, extra_env, 0, out, code);
}

/* git on somebody's behalf (git.run, a worktree added): its hooks run. */
static int git_exec_user(const char *cwd, char *const *argv, int split, gbuf *out, long *code) {
  static const char *const set[] = { NO_FSMONITOR, NULL };
  return git_exec_with(cwd, set, argv, NULL, split, out, code);
}

/* Trim one trailing newline, the common git-output shape. */
static void chomp(gbuf *b) {
  while (b->len > 0 && (b->data[b->len - 1] == '\n' || b->data[b->len - 1] == '\r'))
    b->data[--b->len] = '\0';
}

/* ---- the argument the C ops share ----------------------------------------- */

static const char *repo_dir(lua_State *L, int idx) {
  return luaL_optstring(L, idx, ".");
}

/* ---- snapshot_tree: the working tree as a tree object ----------------------
 *
 * Stage the whole working tree (tracked + untracked, honouring .gitignore) into
 * a throwaway index and write a tree from it, without touching the user's own
 * index. Shared by git.checkpoint and git.snapshot.
 *
 *   - The throwaway index lives in a private mkdtemp directory under the OS temp
 *     dir, as <dir>/index. A directory rather than mkstemp: git refuses a
 *     0-byte index ("index file smaller than expected"), so the file must be
 *     absent or a real index, never an empty placeholder.
 *   - It is seeded with a copy of the real index (found with `git rev-parse
 *     --git-path index`, which is right for linked worktrees too), so git reuses
 *     the stat cache instead of rehashing every tracked file. No real index
 *     (fresh repo) -> start absent. If the seeded add fails (say, a split index
 *     the copy cannot stand alone from) it retries once from an absent index.
 *   - The index and the directory are removed on every path out, unless the
 *     caller passes `keep` (restore works on from the same index): then, on
 *     success only, they are the caller's to hand to snap_cleanup.
 *
 * Returns 0 and fills tree (40 hex) on success; -1 and a message in err. */

/* cwd-relative git output (".git/index") made absolute against the directory
 * the command ran in. */
static void path_join(char *dst, size_t cap, const char *dir, const char *rel) {
  int absolute = rel[0] == '/' || rel[0] == '\\' ||
                 (rel[0] && rel[1] == ':' && (rel[2] == '/' || rel[2] == '\\'));
  if (absolute) snprintf(dst, cap, "%s", rel);
  else snprintf(dst, cap, "%s/%s", dir, rel);
}

static void snap_cleanup(const char *idx, const char *tmpdir) {
  uv_fs_t req;
  if (idx[0]) {
    char lock[1300];
    uv_fs_unlink(NULL, &req, idx, NULL); uv_fs_req_cleanup(&req);
    /* a git child killed mid-add leaves index.lock, which would block rmdir */
    snprintf(lock, sizeof lock, "%s.lock", idx);
    uv_fs_unlink(NULL, &req, lock, NULL); uv_fs_req_cleanup(&req);
  }
  if (tmpdir[0]) { uv_fs_rmdir(NULL, &req, tmpdir, NULL); uv_fs_req_cleanup(&req); }
}

typedef struct { char tmpdir[1100], idx[1200]; } snapidx;

static int snapshot_tree(const char *dir, char tree[80], char *err, size_t errlen, snapidx *keep) {
  char base[1024];
  size_t baselen = sizeof base;
  char tmpdir[1100] = "", idx[1200] = "", envidx[1300], realidx[2048] = "";
  gbuf out; long code = -1;
  uv_fs_t req;
  int rc, seeded;

  tree[0] = '\0';
  if (errlen) err[0] = '\0';

  /* (a) a private directory for the throwaway index */
  if (uv_os_tmpdir(base, &baselen) != 0) snprintf(base, sizeof base, "/tmp");
  { char tmpl[1100];
    snprintf(tmpl, sizeof tmpl, "%s/bog-snap-XXXXXX", base);
    rc = uv_fs_mkdtemp(NULL, &req, tmpl, NULL);
    if (rc == UV_ENOENT) { /* a clean-up took the temp dir from under a long-lived process: make it again */
      uv_fs_req_cleanup(&req);
      rc = boggart_mkdir_p(base);
      if (rc == 0) rc = uv_fs_mkdtemp(NULL, &req, tmpl, NULL);
    }
    if (rc < 0) {
      uv_fs_req_cleanup(&req);
      snprintf(err, errlen, "could not create a temp index dir in %s: %s", base, uv_strerror(rc));
      return -1;
    }
    snprintf(tmpdir, sizeof tmpdir, "%s", req.path);
    uv_fs_req_cleanup(&req); }
  snprintf(idx, sizeof idx, "%s/index", tmpdir);
  snprintf(envidx, sizeof envidx, "GIT_INDEX_FILE=%s", idx);

  /* (b) seed from the real index, wherever this checkout keeps it */
  { char *a[] = { "git", "rev-parse", "--git-path", "index", NULL };
    memset(&out, 0, sizeof out);
    if (git_exec(dir, a, NULL, &out, &code) != 0 || code != 0) {
      chomp(&out);
      snprintf(err, errlen, "not a git work tree: %s", out.data ? out.data : "");
      free(out.data); snap_cleanup(idx, tmpdir); return -1; }
    chomp(&out);
    path_join(realidx, sizeof realidx, dir, out.data ? out.data : "");
    free(out.data); }
  rc = uv_fs_copyfile(NULL, &req, realidx, idx, 0, NULL);
  uv_fs_req_cleanup(&req);
  seeded = (rc == 0);
  /* git trusts a cached stat only for files modified before the index was
   * written ("racy git"). A fresh copy is stamped now, which would make a file
   * rewritten in the same second as the last commit, at the same size, look
   * clean and drop its change from the snapshot. Give the copy the real
   * index's mtime, rounded down so the comparison can only err towards
   * rehashing. */
  if (seeded && uv_fs_stat(NULL, &req, realidx, NULL) == 0) {
    double t = (double)req.statbuf.st_mtim.tv_sec;
    uv_fs_req_cleanup(&req);
    uv_fs_utime(NULL, &req, idx, t, t, NULL);
  }
  uv_fs_req_cleanup(&req);

  /* (c) stage everything, then write the tree */
  for (;;) {
    char *a[] = { "git", "add", "-A", NULL };
    memset(&out, 0, sizeof out);
    if (git_exec(dir, a, envidx, &out, &code) == 0 && code == 0) { free(out.data); break; }
    if (seeded) {  /* retry once from an absent index */
      free(out.data);
      uv_fs_unlink(NULL, &req, idx, NULL); uv_fs_req_cleanup(&req);
      seeded = 0;
      continue;
    }
    chomp(&out);
    snprintf(err, errlen, "stage failed: %s", out.data ? out.data : "");
    free(out.data); snap_cleanup(idx, tmpdir); return -1;
  }
  { char *a[] = { "git", "write-tree", NULL };
    memset(&out, 0, sizeof out);
    if (git_exec(dir, a, envidx, &out, &code) != 0 || code != 0) {
      chomp(&out);
      snprintf(err, errlen, "write-tree failed: %s", out.data ? out.data : "");
      free(out.data); snap_cleanup(idx, tmpdir); return -1; }
    chomp(&out);
    snprintf(tree, 80, "%s", out.data ? out.data : "");
    free(out.data); }

  /* (d) nothing left behind */
  if (keep && tree[0]) {
    snprintf(keep->tmpdir, sizeof keep->tmpdir, "%s", tmpdir);
    snprintf(keep->idx, sizeof keep->idx, "%s", idx);
    return 0;
  }
  snap_cleanup(idx, tmpdir);
  if (!tree[0]) { snprintf(err, errlen, "write-tree returned no tree"); return -1; }
  return 0;
}

/* The base side of a diff: `ref` as given, except that an unborn HEAD (a repo
 * with no commits yet) diffs against the empty tree instead of failing. */
static void diff_base(const char *dir, const char *ref, char *base, size_t len) {
  snprintf(base, len, "%s", ref);
  if (strcmp(ref, "HEAD") != 0) return;
  char *a[] = { "git", "rev-parse", "--verify", "-q", "HEAD^{commit}", NULL };
  gbuf out; long code = -1; memset(&out, 0, sizeof out);
  int r = git_exec(dir, a, NULL, &out, &code);
  free(out.data);
  if (r == 0 && code == 0) return;
  char *e[] = { "git", "hash-object", "-t", "tree", "/dev/null", NULL };
  memset(&out, 0, sizeof out);
  if (git_exec(dir, e, NULL, &out, &code) == 0 && code == 0 && out.data) {
    chomp(&out);
    snprintf(base, len, "%s", out.data);
  } else {
    /* sha1 repos: the well-known empty tree */
    snprintf(base, len, "4b825dc642cb6eb9a060e54bf8d69288fbee4904");
  }
  free(out.data);
}

/* ---- the ops that can leave the loop thread (BSWARM-48) -------------------
 *
 * Every op -- run, read, is_repo, current_branch, snapshot, checkpoint, restore,
 * diff, diff_stat and the worktree ones -- is split in three: the arguments are copied out of Lua into a gitjob, the git work runs
 * with no Lua at all, and the results are pushed afterwards. Called directly
 * (git.run(...)) the three run back to back on the caller's thread, exactly as
 * before. Through git.start(op, ...) the middle part runs on libuv's
 * threadpool (src/lwork.c) and the caller gets a job; lua/work.lua makes an
 * actor's git calls do that and yield, so a slow git no longer stops every
 * other agent, the TUI and the serve. git_exec's private loop is per call, so
 * two jobs on two pool threads never share one. */

enum { GJ_RUN, GJ_READ, GJ_SNAPSHOT, GJ_CHECKPOINT, GJ_RESTORE, GJ_DIFF,
       GJ_IS_REPO, GJ_BRANCH, GJ_WT_ADD, GJ_WT_REMOVE, GJ_WT_LIST };
enum { DIFF_PATCH, DIFF_NAME_STATUS, DIFF_NUMSTAT };

typedef struct {
  int op, mode;          /* mode: DIFF_* for GJ_DIFF */
  char *dir, *ref;       /* ref: checkpoint ref, restore source, diff base,
                          * worktree_add's ref */
  char *path, *branch;   /* worktree_add/remove's path, worktree_add's branch */
  char **args; int nargs;/* run, read: git's arguments; diff: pathspecs */
  char **wrap; int nwrap;/* read: the command git is run through, if any */
  uint64_t timeout_ms;   /* read: its deadline, 0 for the default */
  int raw;               /* run: the output byte for byte */
  int failed;            /* msg holds the reason */
  gbuf msg;
  int rc; long code;     /* git_exec's return and git's exit code */
  gbuf out;
  char sha[80];          /* snapshot tree / checkpoint commit */
  char safety[96];       /* restore: the ref holding the tree before it */
  int removed, written;  /* restore: files removed / written */
} gitjob;

static char *dupstr(const char *s) {
  size_t n = strlen(s) + 1;
  char *d = (char *)malloc(n);
  if (d) memcpy(d, s, n);
  return d;
}

static void gj_fail(gitjob *j, const char *fmt, const char *a) {
  if (!a) a = "";
  /* sized to fit: git's own message (a worktree add's stderr) can be long */
  int n = snprintf(NULL, 0, fmt, a);
  char *buf = (char *)malloc(n > 0 ? (size_t)n + 1 : 1);
  j->failed = 1;
  if (!buf) return;
  snprintf(buf, (size_t)n + 1, fmt, a);
  gbuf_append(&j->msg, buf, (size_t)n);
  free(buf);
}

static void gitjob_free(void *p) {
  gitjob *j = (gitjob *)p;
  free(j->dir); free(j->ref); free(j->path); free(j->branch);
  for (int i = 0; i < j->nargs; i++) free(j->args[i]);
  free(j->args);
  for (int i = 0; i < j->nwrap; i++) free(j->wrap[i]);
  free(j->wrap);
  free(j->msg.data); free(j->out.data);
  free(j);
}

/* Copy the Lua list of strings at idx into j->args. A bad element frees the
 * job before raising, as nothing else owns it yet. */
static void gj_args(lua_State *L, gitjob *j, int idx, int n) {
  j->args = (char **)calloc((size_t)n + 1, sizeof(char *));
  if (!j->args) { gitjob_free(j); luaL_error(L, "git: out of memory"); return; }
  for (int i = 1; i <= n; i++) {
    lua_geti(L, idx, i);
    const char *a = lua_tostring(L, -1);
    if (!a) { gitjob_free(j); luaL_error(L, "git: argument %d is not a string", i); return; }
    j->args[j->nargs++] = dupstr(a);
    lua_pop(L, 1);
  }
}

static gitjob *gj_new(lua_State *L, int op, int dir_idx) {
  const char *dir = repo_dir(L, dir_idx);
  gitjob *j = (gitjob *)calloc(1, sizeof *j);
  if (!j) { luaL_error(L, "git: out of memory"); return NULL; }
  j->op = op;
  j->code = -1;
  j->dir = dupstr(dir);
  return j;
}

/* Exit code of one git invocation, or -1 if git could not be run. */
static long git_status(const char *dir, char *const *argv) {
  gbuf out; long code = -1; memset(&out, 0, sizeof out);
  int r = git_exec(dir, argv, NULL, &out, &code);
  free(out.data);
  return r == 0 ? code : -1;
}

/* Commit `tree` as a checkpoint on the hidden ref `ref`; j->sha is the commit.
 * 0, or -1 with the job failed. */
static int commit_checkpoint(gitjob *j, char *tree, char *ref) {
  gbuf out; long code = -1;
  /* commit that tree with HEAD as parent (best-effort parent) */
  char head[80] = "";
  { char *a[] = { "git", "rev-parse", "HEAD", NULL };
    memset(&out, 0, sizeof out);
    if (git_exec(j->dir, a, NULL, &out, &code) == 0 && code == 0) {
      chomp(&out); snprintf(head, sizeof head, "%s", out.data ? out.data : ""); }
    free(out.data); }
  char commit[80];
  { char *with_parent[] = { "git", "commit-tree", tree, "-p", head, "-m", "boggart checkpoint", NULL };
    char *no_parent[]   = { "git", "commit-tree", tree, "-m", "boggart checkpoint", NULL };
    /* A checkpoint is boggart's own commit, on a hidden ref: it must not
     * need the user to have told git who they are. Where git has no
     * identity and cannot guess one (a container, a CI runner), try again
     * under ours; a configured identity is never overridden. */
    char *as_us_parent[] = { "git", "-c", "user.name=boggart", "-c", "user.email=boggart@localhost",
                             "commit-tree", tree, "-p", head, "-m", "boggart checkpoint", NULL };
    char *as_us[] = { "git", "-c", "user.name=boggart", "-c", "user.email=boggart@localhost",
                      "commit-tree", tree, "-m", "boggart checkpoint", NULL };
    char **a = head[0] ? with_parent : no_parent;
    memset(&out, 0, sizeof out);
    if (git_exec(j->dir, a, NULL, &out, &code) == 0 && code != 0) {
      free(out.data); memset(&out, 0, sizeof out); code = -1;
      a = head[0] ? as_us_parent : as_us;
      if (git_exec(j->dir, a, NULL, &out, &code) != 0) code = -1;
    }
    if (code != 0) {
      gj_fail(j, "checkpoint commit-tree failed: %s", out.data); free(out.data); return -1; }
    chomp(&out);
    snprintf(commit, sizeof commit, "%s", out.data ? out.data : "");
    free(out.data); }
  /* point the hidden ref at it */
  { char *a[] = { "git", "update-ref", ref, commit, NULL };
    memset(&out, 0, sizeof out);
    if (git_exec(j->dir, a, NULL, &out, &code) != 0 || code != 0) {
      gj_fail(j, "checkpoint update-ref failed: %s", out.data); free(out.data); return -1; }
    free(out.data); }
  snprintf(j->sha, sizeof j->sha, "%s", commit);
  return 0;
}

/* What stands at top/rel: 0 nothing, 1 a file or link, 2 a directory. Where a
 * parent of the path is itself a file or a link, that is what stands there (1):
 * what lies beyond a link is not in this tree. For a file or link, *st is its
 * stat and *len how much of rel names it. */
static int tree_path_kind(const char *top, const char *rel, uv_stat_t *st, size_t *len) {
  size_t tl = strlen(top), rl = strlen(rel);
  char *p = (char *)malloc(tl + rl + 2);
  int kind = 0;
  if (!p) return 0;
  memcpy(p, top, tl); p[tl] = '/';
  memcpy(p + tl + 1, rel, rl + 1);
  for (char *c = p + tl + 1; ; c++) {
    char was = *c;
    if (was != '/' && was != '\0') continue;
    *c = '\0';
    uv_fs_t req;
    int r = uv_fs_lstat(NULL, &req, p, NULL);
    kind = r != 0 ? 0 : (req.statbuf.st_mode & S_IFMT) == S_IFDIR ? 2 : 1;
    if (kind == 1) { *st = req.statbuf; *len = (size_t)(c - (p + tl + 1)); }
    uv_fs_req_cleanup(&req);
    *c = was;
    if (was == '\0' || kind != 2) break;
  }
  free(p);
  return kind;
}

/* Files on disk by identity, sorted. */
typedef struct { uint64_t dev, ino; } fileid;

static int fileid_cmp(const void *a, const void *b) {
  const fileid *x = (const fileid *)a, *y = (const fileid *)b;
  if (x->dev != y->dev) return x->dev < y->dev ? -1 : 1;
  return x->ino < y->ino ? -1 : x->ino > y->ino;
}

/* The files on disk that `list` (diff-tree --name-status -z) marks as added,
 * into *ids. Returns how many, or -1 when out of memory. */
static int added_fileids(const char *top, const gbuf *list, fileid **ids) {
  int n = 0, cap = 0;
  *ids = NULL;
  for (size_t i = 0; list->data && i < list->len; ) {
    const char *path = list->data + i + 2;   /* "<status>\0<path>\0" */
    size_t len;
    uv_stat_t st;
    if (list->data[i] == 'A' && tree_path_kind(top, path, &st, &len) == 1) {
      if (n == cap) {
        fileid *g = (fileid *)realloc(*ids, (size_t)(cap = cap ? cap * 2 : 64) * sizeof **ids);
        if (!g) { free(*ids); *ids = NULL; return -1; }
        *ids = g;
      }
      (*ids)[n].dev = st.st_dev;
      (*ids)[n++].ino = st.st_ino;
    }
    i += 2 + strlen(path) + 1;
  }
  if (n > 1) qsort(*ids, (size_t)n, sizeof **ids, fileid_cmp);
  return n;
}

enum { RESTORE_BATCH = 200 };

/* Run argv (its first `fixed` entries) plus the collected paths under the
 * snapshot index. */
static int restore_batch(const char *top, char **argv, int fixed, char **paths, int n,
                         const char *envidx, gbuf *out) {
  long code = -1;
  for (int i = 0; i < n; i++) argv[fixed + i] = paths[i];
  argv[fixed + n] = NULL;
  memset(out, 0, sizeof *out);
  return git_exec(top, argv, envidx, out, &code) == 0 && code == 0 ? 0 : -1;
}

/* Put the working tree back to exactly what j->ref holds.
 *
 * The current tree is snapshotted first, onto refs/boggart/checkpoints/
 * pre-restore-<time>, so a restore can itself be undone. The move from that
 * snapshot to the target is then git's own two-tree merge, in the throwaway
 * index: files added since are removed (and directories that empties), changed
 * and missing ones are written, untouched ones are not rewritten, and git
 * refuses before changing anything if an untracked file is in the way. The
 * user's index, HEAD and branch are never touched. */
static void restore_tree(gitjob *j) {
  char err[1024], target[80] = "", tree[80], top[2048] = "", envidx[1300];
  gbuf out; long code = -1;
  snapidx si;

  /* the target, before anything is written: a bad ref changes nothing */
  { size_t n = strlen(j->ref) + sizeof "^{tree}";
    char *spec = (char *)malloc(n);
    if (!spec) { gj_fail(j, "restore failed: %s", "out of memory"); return; }
    snprintf(spec, n, "%s^{tree}", j->ref);
    char *a[] = { "git", "rev-parse", "--verify", "-q", spec, NULL };
    memset(&out, 0, sizeof out);
    if (j->ref[0] != '-' && git_exec(j->dir, a, NULL, &out, &code) == 0 && code == 0) {
      chomp(&out);
      snprintf(target, sizeof target, "%s", out.data ? out.data : "");
    }
    free(out.data); free(spec); }
  if (!target[0]) { gj_fail(j, "restore failed: '%s' is not a checkpoint, commit or ref", j->ref); return; }
  { char *a[] = { "git", "rev-parse", "--show-toplevel", NULL };
    memset(&out, 0, sizeof out);
    if (git_exec(j->dir, a, NULL, &out, &code) != 0 || code != 0) {
      gj_fail(j, "restore failed: %s", out.data); free(out.data); return; }
    chomp(&out);
    snprintf(top, sizeof top, "%s", out.data ? out.data : "");
    free(out.data); }

  if (snapshot_tree(j->dir, tree, err, sizeof err, &si) != 0) { gj_fail(j, "restore failed: %s", err); return; }
  snprintf(envidx, sizeof envidx, "GIT_INDEX_FILE=%s", si.idx);

  /* Target paths the snapshot does not have but where the disk has something:
   * a file ignored since the checkpoint, there or in place of a parent
   * directory. It is about to be overwritten, so the snapshot takes it too --
   * unless the snapshot has that very file under another name. Then the disk
   * ignores case and the file was renamed by case only: with both names in the
   * snapshot, git would delete the one and take the other for up to date. A
   * directory in such a place may hold ignored files that git would delete
   * with it: refuse that instead (looked for in any case, as the disk may
   * spell the directory differently). */
  { char *a[] = { "git", "diff-tree", "-r", "-z", "--name-status", "--no-renames", "--diff-filter=AD",
                  target, tree, NULL };
    gbuf miss; memset(&miss, 0, sizeof miss);
    if (git_exec(j->dir, a, NULL, &miss, &code) != 0 || code != 0) {
      gj_fail(j, "restore failed: %s", miss.data); free(miss.data); goto done; }
    char *add[RESTORE_BATCH + 8] = { "git", "update-index", "--add", "--" };
    char *look[RESTORE_BATCH + 8] = { "git", "ls-files", "-o", "-i", "--exclude-standard", "--" };
    char *files[RESTORE_BATCH], *dirs[RESTORE_BATCH];
    int nf = 0, nd = 0, added = 0, nids = -1;
    fileid *ids = NULL;
    for (size_t i = 0; miss.data && i <= miss.len && !j->failed; ) {
      int last = i == miss.len;
      if (!last) {
        char *path = miss.data + i + 2;   /* "<status>\0<path>\0" */
        size_t len, next = i + 2 + strlen(path) + 1;
        uv_stat_t st;
        int kind = miss.data[i] == 'D' ? tree_path_kind(top, path, &st, &len) : 0;
        if (kind == 1) {
          if (nids < 0 && (nids = added_fileids(top, &miss, &ids)) < 0) {
            gj_fail(j, "restore failed: %s", "out of memory"); break; }
          path[len] = '\0';   /* only now: added_fileids walks the same list */
          fileid id = { st.st_dev, st.st_ino };
          if ((nids == 0 || !bsearch(&id, ids, (size_t)nids, sizeof id, fileid_cmp)) &&
              (nf == 0 || strcmp(files[nf - 1], path) != 0)) files[nf++] = path;
        }
        if (kind == 2) {
          size_t n = strlen(path) + sizeof ":(literal,icase)";
          if (!(dirs[nd] = (char *)malloc(n))) { gj_fail(j, "restore failed: %s", "out of memory"); break; }
          snprintf(dirs[nd++], n, ":(literal,icase)%s", path);
        }
        i = next;
      }
      if (nf == RESTORE_BATCH || (last && nf > 0)) {
        if (restore_batch(top, add, 4, files, nf, envidx, &out) != 0) gj_fail(j, "restore failed: %s", out.data);
        free(out.data); nf = 0; added = 1;
      }
      if (!j->failed && (nd == RESTORE_BATCH || (last && nd > 0))) {
        if (restore_batch(top, look, 6, dirs, nd, envidx, &out) != 0) gj_fail(j, "restore failed: %s", out.data);
        else if (out.len > 0) { chomp(&out); gj_fail(j, "restore failed: ignored files are in the way:\n%s", out.data); }
        free(out.data);
        while (nd > 0) free(dirs[--nd]);
      }
      if (last) break;
    }
    while (nd > 0) free(dirs[--nd]);
    free(ids);
    free(miss.data);
    if (j->failed) goto done;
    if (added) {
      char *w[] = { "git", "write-tree", NULL };
      memset(&out, 0, sizeof out);
      if (git_exec(j->dir, w, envidx, &out, &code) != 0 || code != 0) {
        gj_fail(j, "restore failed: %s", out.data); free(out.data); goto done; }
      chomp(&out);
      snprintf(tree, sizeof tree, "%s", out.data ? out.data : "");
      free(out.data);
    } }

  /* the safety checkpoint, on a name no earlier restore holds */
  { uv_timeval64_t now = { 0, 0 };
    uv_gettimeofday(&now);
    for (int k = 1; ; k++) {
      if (k == 1) snprintf(j->safety, sizeof j->safety, "refs/boggart/checkpoints/pre-restore-%lld", (long long)now.tv_sec);
      else snprintf(j->safety, sizeof j->safety, "refs/boggart/checkpoints/pre-restore-%lld-%d", (long long)now.tv_sec, k);
      char *a[] = { "git", "show-ref", "--verify", "--quiet", j->safety, NULL };
      if (git_status(j->dir, a) != 0) break;
    }
    if (commit_checkpoint(j, tree, j->safety) != 0) goto done; }

  { char *a[] = { "git", "diff-tree", "-r", "-z", "--raw", "--no-renames", tree, target, NULL };
    memset(&out, 0, sizeof out);
    if (git_exec(j->dir, a, NULL, &out, &code) != 0 || code != 0) {
      gj_fail(j, "restore failed: %s", out.data); free(out.data); goto done; }
    /* ":<old mode> <new mode> <sha> <sha> <status>\0<path>\0" records. Only
     * files count: a nested repository or worktree (mode 160000) is left as it
     * is, whatever the trees say. */
    for (size_t i = 0; out.data && i < out.len; ) {
      long from = strtol(out.data + i + 1, NULL, 8), to = strtol(out.data + i + 8, NULL, 8);
      if (to != 0 && to != 0160000) j->written++;
      else if (from != 0 && from != 0160000) j->removed++;
      i += strlen(out.data + i) + 1;
      if (i < out.len) i += strlen(out.data + i) + 1;
    }
    free(out.data); }
  { char *a[] = { "git", "-c", "submodule.recurse=false", "read-tree", "-m", "-u", tree, target, NULL };
    memset(&out, 0, sizeof out);
    if (git_exec(j->dir, a, envidx, &out, &code) != 0 || code != 0) {
      gj_fail(j, "restore failed: %s", out.data);
      char note[160];
      snprintf(note, sizeof note, "\n(the tree before it is %s)", j->safety);
      gbuf_append(&j->msg, note, strlen(note));
    }
    free(out.data); }
done:
  snap_cleanup(si.idx, si.tmpdir);
}

/* ---- git.read: look at a repository without running anything it names -------
 *
 * status and diff on a work tree normally run what .git/config says: the
 * fsmonitor, a clean filter on each changed file, textconv and external diff
 * drivers, the same again inside every submodule, and in a partial clone a
 * fetch (an ssh command, a remote helper) for a missing object. A read that
 * boggart does by itself, in a directory an agent can write, runs none of it.
 *
 * Filters have no off switch, only a value per driver name, so the drivers
 * are asked for first and those the repository itself sets are overridden: by
 * the user's own value from their global config when there is one (a global
 * git-lfs keeps working), else by nothing, and then a file the filter would
 * have changed reads as modified. The config can change between the question
 * and the read, so for a directory a sandboxed agent works in the caller also
 * passes `wrap`, a jail, and no filter runs at all. */
#define FILTER_KEYS "^filter\\..*\\.(clean|smudge|process|required)$"

static char *read_path_opt(const char *sub, int k) {
  static char *const status[] = { "--ignore-submodules=dirty", NULL };
  static char *const diff[] = { "--ignore-submodules=dirty", "--submodule=short", "--no-ext-diff", "--no-textconv", NULL };
  if (!strcmp(sub, "status")) return status[k];
  return !strcmp(sub, "diff") || !strcmp(sub, "log") || !strcmp(sub, "show") ? diff[k] : NULL;
}

static void git_read(gitjob *j) {
  static const char *const env[] = { "GIT_OPTIONAL_LOCKS=0", "GIT_NO_LAZY_FETCH=1", "GIT_ALLOW_PROTOCOL=none", NULL };
  gitopts o = { env, j->timeout_ms, 1 };
  char *ask[] = { "git", "config", "-z", "--get-regexp", FILTER_KEYS, NULL };
  char *ask_scope[] = { "git", "config", "--show-scope", "-z", "--get-regexp", FILTER_KEYS, NULL };
  gbuf cfg; memset(&cfg, 0, sizeof cfg);
  long code = -1;
  size_t fields = 2;
  j->rc = git_spawn(j->dir, ask_scope, &o, &cfg, &code);
  if (j->rc == 0 && code == 129) {   /* git before 2.26 has no --show-scope: every filter is then suspect */
    fields = 1;
    free(cfg.data); memset(&cfg, 0, sizeof cfg);
    j->rc = git_spawn(j->dir, ask, &o, &cfg, &code);
  }
  if (j->rc != 0 || (code != 0 && code != 1)) { j->out = cfg; j->code = code; return; }
  if (code == 1) cfg.len = 0;   /* no filter is configured */

  /* "<scope>\0<key>\n<value>\0" records, in the order git applies them */
  size_t nrec = 0;
  for (size_t i = 0; i < cfg.len; i++) nrec += cfg.data[i] == '\0';
  nrec /= fields;
  char **scope = (char **)calloc(nrec + 1, sizeof(char *)), **key = (char **)calloc(nrec + 1, sizeof(char *));
  char **argv = (char **)calloc((size_t)j->nwrap + 2 * nrec + (size_t)j->nargs + 16, sizeof(char *));
  char **set = (char **)calloc(nrec + 1, sizeof(char *));
  size_t n = 0, nset = 0;
  if (!scope || !key || !argv || !set) { j->rc = UV_ENOMEM; goto done; }
  if (nrec > 1000) {
    static const char msg[] = "too many filters in the git config";
    gbuf_append(&j->out, msg, sizeof msg - 1); j->code = 128; goto done;
  }
  { char *p = cfg.data;
    for (size_t i = 0; i < nrec; i++) {
      scope[i] = fields == 2 ? p : "";
      if (fields == 2) p += strlen(p) + 1;
      key[i] = p; p += strlen(p) + 1;
    } }

  for (int i = 0; i < j->nwrap; i++) argv[n++] = j->wrap[i];
  { char *base[] = { "git", "--no-pager", NO_FSMONITOR, NO_HOOKS };
    for (size_t i = 0; i < sizeof base / sizeof *base; i++) argv[n++] = base[i]; }
  for (size_t i = 0; i < nrec; i++) {
    int trusted = !strcmp(scope[i], "system") || !strcmp(scope[i], "global") || !strcmp(scope[i], "command");
    if (trusted && !j->nwrap) continue;
    size_t kl = strcspn(key[i], "\n");
    /* -c splits at the first "=", so this name could not be overridden */
    if (memchr(key[i], '=', kl)) {
      static const char msg[] = "a filter in the repository's config has a name with = in it";
      gbuf_append(&j->out, msg, sizeof msg - 1); j->code = 128; goto done;
    }
    const char *v = kl > 9 && !strncmp(key[i] + kl - 9, ".required", 9) ? "false" : "";
    for (size_t k = 0; k < nrec && !j->nwrap; k++)
      if ((!strcmp(scope[k], "system") || !strcmp(scope[k], "global")) && strcspn(key[k], "\n") == kl && !strncmp(key[k], key[i], kl))
        v = key[k][kl] ? key[k] + kl + 1 : "true";
    char *c = (char *)malloc(kl + strlen(v) + 2);
    if (!c) { j->rc = UV_ENOMEM; goto done; }
    memcpy(c, key[i], kl); c[kl] = '='; strcpy(c + kl + 1, v);
    set[nset++] = c;
    argv[n++] = "-c"; argv[n++] = c;
  }
  { int sub = 0;   /* the subcommand: the first word that is not a global option */
    while (sub < j->nargs && j->args[sub][0] == '-')
      sub += !strcmp(j->args[sub], "-c") || !strcmp(j->args[sub], "-C") ? 2 : 1;
    for (int i = 0; i < j->nargs; i++) {
      argv[n++] = j->args[i];
      if (i == sub) for (int k = 0; read_path_opt(j->args[i], k); k++) argv[n++] = read_path_opt(j->args[i], k);
    } }
  j->rc = git_spawn(j->dir, argv, &o, &j->out, &j->code);
done:
  while (nset > 0) free(set[--nset]);
  free(set); free(scope); free(key); free(argv); free(cfg.data);
}

static void gitjob_run(void *p) {
  gitjob *j = (gitjob *)p;
  if (j->failed) return;   /* refused while the arguments were read */
  char err[1024];
  switch (j->op) {
  case GJ_RUN: {
    char **argv = (char **)calloc((size_t)j->nargs + 2, sizeof(char *));
    if (!argv) { j->rc = UV_ENOMEM; return; }
    argv[0] = "git";
    for (int i = 0; i < j->nargs; i++) argv[i + 1] = j->args[i];
    /* raw output is a patch to apply: a warning of git's must not land in it */
    j->rc = git_exec_user(j->dir, argv, j->raw, &j->out, &j->code);
    free(argv);
    return; }
  case GJ_READ:
    git_read(j);
    return;
  case GJ_SNAPSHOT:
    if (snapshot_tree(j->dir, j->sha, err, sizeof err, NULL) != 0) gj_fail(j, "%s", err);
    return;
  case GJ_RESTORE:
    restore_tree(j);
    return;
  case GJ_CHECKPOINT: {
    /* 1-2. the working tree as a tree object, via a throwaway index */
    char tree[80];
    if (snapshot_tree(j->dir, tree, err, sizeof err, NULL) != 0) { gj_fail(j, "checkpoint %s", err); return; }
    commit_checkpoint(j, tree, j->ref);
    return; }
  case GJ_IS_REPO: {
    char *argv[] = { "git", "rev-parse", "--is-inside-work-tree", NULL };
    j->code = git_status(j->dir, argv);
    return; }
  case GJ_BRANCH: {
    char *argv[] = { "git", "branch", "--show-current", NULL };
    j->rc = git_exec(j->dir, argv, NULL, &j->out, &j->code);
    return; }
  case GJ_WT_ADD: {
    /* With a branch, the worktree is created ON a new branch (`-b`) starting
     * at ref. Policy: the name must be a valid branch name, and an existing
     * branch is refused -- never -B, which would silently reset someone's
     * work. Both checks run before git touches the filesystem, so a refusal
     * leaves no directory behind. */
    char *refname = NULL;
    if (j->branch) {
      char *chk[] = { "git", "check-ref-format", "--branch", j->branch, NULL };
      if (j->branch[0] == '\0' || j->branch[0] == '-' || git_status(j->dir, chk) != 0) {
        gj_fail(j, "invalid branch name: %s", j->branch); return;
      }
      size_t rl = strlen(j->branch) + sizeof "refs/heads/";
      refname = (char *)malloc(rl);
      if (!refname) { gj_fail(j, "worktree add failed: %s", "out of memory"); return; }
      snprintf(refname, rl, "refs/heads/%s", j->branch);
    }
    char *show[] = { "git", "show-ref", "--verify", "--quiet", refname, NULL };
    if (j->branch && git_status(j->dir, show) == 0) {
      free(refname);
      gj_fail(j, "branch exists: %s", j->branch); return;
    }
    uv_fs_t req;
    int fresh = uv_fs_lstat(NULL, &req, j->path, NULL) != 0; /* nothing there before us */
    uv_fs_req_cleanup(&req);
    char *argv_b[] = { "git", "worktree", "add", "-b", j->branch, j->path, j->ref, NULL };
    char *argv_d[] = { "git", "worktree", "add", j->path, j->ref, NULL };
    char *argv_m[] = { "git", "worktree", "add", j->path, j->branch, NULL };
    gbuf out; long code = -1; int made = 0; memset(&out, 0, sizeof out);
    for (int tries = 0;; tries++) {
      int r = git_exec_user(j->dir, made ? argv_m : j->branch ? argv_b : argv_d, 0, &out, &code);
      if (r == 0 && code == 0) break;
      int again = r == 0 && j->branch && !made && half_made_worktree(code, &out);
      /* the branch was not there before, so this add made it: check it out */
      if (again) made = git_status(j->dir, show) == 0;
      if (!again || tries + 1 >= HALF_MADE_TRIES) {
        gj_fail(j, "worktree add failed: %s", out.data ? out.data : "");
        char *drop[] = { "git", "update-ref", "-d", refname, NULL };
        if (made) git_status(j->dir, drop);
        break;
      }
      free(out.data);
      memset(&out, 0, sizeof out);
      half_made_wait(tries);
    }
    free(out.data);
    free(refname);
    /* Killed at the deadline, it may leave the worktree registered (locked,
     * if it was still being filled: hence the second --force) and the new
     * branch, which nothing would ever collect. */
    if (j->failed && code == 124 && fresh) {
      char *rmwt[] = { "git", "worktree", "remove", "--force", "--force", j->path, NULL };
      char *rmbr[] = { "git", "branch", "-D", j->branch, NULL };
      git_status(j->dir, rmwt);
      if (j->branch) git_status(j->dir, rmbr);
    }
    return; }
  case GJ_WT_REMOVE: {
    char *argv[] = { "git", "worktree", "remove", "--force", j->path, NULL };
    gbuf out; long code = -1; memset(&out, 0, sizeof out);
    if (git_exec(j->dir, argv, NULL, &out, &code) != 0 || code != 0)
      gj_fail(j, "worktree remove failed: %s", out.data);
    free(out.data);
    return; }
  case GJ_WT_LIST: {
    char *argv[] = { "git", "worktree", "list", NULL };
    j->rc = git_exec(j->dir, argv, NULL, &j->out, &j->code);
    return; }
  case GJ_DIFF: {
    /* Two-tree diff: ref versus a snapshot tree of the working tree, so new
     * (untracked) files show as added and a checkpoint that captured
     * untracked files does not report them as deleted. */
    char tree[80];
    if (snapshot_tree(j->dir, tree, err, sizeof err, NULL) != 0) { gj_fail(j, "%s", err); return; }
    char base[256];
    diff_base(j->dir, j->ref, base, sizeof base);
    char **argv = (char **)calloc((size_t)j->nargs + 12, sizeof(char *));
    if (!argv) { j->rc = UV_ENOMEM; return; }
    int n = 0;
    argv[n++] = "git"; argv[n++] = "--no-pager"; argv[n++] = "diff";
    argv[n++] = "--no-ext-diff"; argv[n++] = "--no-renames";
    if (j->mode == DIFF_NAME_STATUS) argv[n++] = "--name-status";
    if (j->mode == DIFF_NUMSTAT) { argv[n++] = "--numstat"; argv[n++] = "-z"; }
    argv[n++] = base; argv[n++] = tree;
    if (j->nargs > 0) {
      argv[n++] = "--";
      for (int i = 0; i < j->nargs; i++) argv[n++] = j->args[i];
    }
    argv[n] = NULL;
    j->rc = git_exec(j->dir, argv, NULL, &j->out, &j->code);
    free(argv);
    return; }
  }
}

/* git.diff_stat's numstat table from git's -z records:
 * "<added>\t<removed>\t<path>\0" (no renames: --no-renames). */
static void push_numstat(lua_State *L, const gbuf *raw) {
  lua_newtable(L);                /* result */
  lua_newtable(L);                /* files */
  lua_Integer tadd = 0, trem = 0;
  int nf = 0;
  size_t i = 0;
  while (raw->data && i < raw->len) {
    const char *rec = raw->data + i;
    size_t rl = strlen(rec);
    i += rl + 1;
    const char *t1 = strchr(rec, '\t');
    const char *t2 = t1 ? strchr(t1 + 1, '\t') : NULL;
    if (!t1 || !t2) continue;
    int binary = rec[0] == '-';
    lua_Integer a = binary ? 0 : (lua_Integer)strtoll(rec, NULL, 10);
    lua_Integer d = binary ? 0 : (lua_Integer)strtoll(t1 + 1, NULL, 10);
    lua_createtable(L, 0, 4);
    lua_pushstring(L, t2 + 1); lua_setfield(L, -2, "path");
    lua_pushinteger(L, a); lua_setfield(L, -2, "added");
    lua_pushinteger(L, d); lua_setfield(L, -2, "removed");
    lua_pushboolean(L, binary); lua_setfield(L, -2, "binary");
    lua_rawseti(L, -2, ++nf);
    tadd += a; trem += d;
  }
  lua_setfield(L, -2, "files");
  lua_pushinteger(L, tadd); lua_setfield(L, -2, "added");
  lua_pushinteger(L, trem); lua_setfield(L, -2, "removed");
}

static int gitjob_push(lua_State *L, void *p) {
  gitjob *j = (gitjob *)p;
  if (j->failed) {
    lua_pushnil(L);
    lua_pushlstring(L, j->msg.data ? j->msg.data : "", j->msg.len);
    return 2;
  }
  if (j->op == GJ_SNAPSHOT || j->op == GJ_CHECKPOINT) { lua_pushstring(L, j->sha); return 1; }
  if (j->op == GJ_RESTORE) {
    lua_createtable(L, 0, 3);
    lua_pushinteger(L, j->removed); lua_setfield(L, -2, "removed");
    lua_pushinteger(L, j->written); lua_setfield(L, -2, "written");
    lua_pushstring(L, j->safety);   lua_setfield(L, -2, "safety");
    return 1;
  }
  if (j->op == GJ_WT_ADD || j->op == GJ_WT_REMOVE) { lua_pushboolean(L, 1); return 1; }
  if (j->op == GJ_IS_REPO) { lua_pushboolean(L, j->code == 0); return 1; }
  if (j->op == GJ_BRANCH) {
    if (j->rc != 0 || j->code != 0) { lua_pushnil(L); return 1; }
    chomp(&j->out);
    if (j->out.len == 0) lua_pushnil(L); else lua_pushlstring(L, j->out.data, j->out.len);
    return 1;
  }
  if (j->op == GJ_DIFF && j->mode == DIFF_NUMSTAT) {
    if (j->rc != 0 || j->code != 0) {
      lua_pushnil(L);
      lua_pushfstring(L, "diff failed: %s", j->out.data ? j->out.data : "");
      return 2;
    }
    push_numstat(L, &j->out);
    return 1;
  }
  /* git.run's shape; a patch or name-status diff too, except that there a
   * non-zero exit (a bad ref) is an error, not a diff */
  if (j->rc != 0) {
    lua_pushnil(L);
    lua_pushfstring(L, "could not run git: %s", j->out.data ? j->out.data : "spawn failed");
    return 2;
  }
  if (!j->raw) chomp(&j->out);
  if (j->op == GJ_DIFF && j->code != 0) {
    lua_pushnil(L);
    lua_pushfstring(L, "diff failed: %s", j->out.data ? j->out.data : "");
    return 2;
  }
  lua_pushlstring(L, j->out.data ? j->out.data : "", j->out.len);
  lua_pushinteger(L, j->code);
  return 2;
}

static int gj_call(lua_State *L, gitjob *j, int async) {
  return bogjob_call(L, async, j, gitjob_run, gitjob_push, gitjob_free);
}

/* git.run(dir, {args...}, opts?) -> output, exit_code | nil, err
 * The escape hatch: any git subcommand, argv-safe (no shell). git.read is the
 * one for status and diff. Compound ops
 * below are built on git_exec directly, with policy baked in. The output's
 * last line ends are dropped; opts.raw keeps them, for a patch, which is
 * corrupt without its last newline (BMUX-358). */
static int op_run(lua_State *L, int async) {
  luaL_checktype(L, 2, LUA_TTABLE);
  int n = (int)luaL_len(L, 2);
  if (n < 1) return luaL_error(L, "git.run needs at least one argument");
  int raw = 0;
  if (lua_istable(L, 3)) { lua_getfield(L, 3, "raw"); raw = lua_toboolean(L, -1); lua_pop(L, 1); }
  gitjob *j = gj_new(L, GJ_RUN, 1);
  j->raw = raw;
  gj_args(L, j, 2, n);
  return gj_call(L, j, async);
}

/* git.read(dir, {args...}, opts?) -> output, exit_code | nil, err
 * git.run for looking (status, diff, log, show and the ones that print no diff): nothing the repository's config names is started (see
 * git_read), no lock is taken, and stderr is in the output only when git
 * failed. opts: wrap = {program, args...}, a command to run git through (a
 * jail); timeout_s. */
static int op_read(lua_State *L, int async) {
  luaL_checktype(L, 2, LUA_TTABLE);
  int n = (int)luaL_len(L, 2), nwrap = 0;
  if (n < 1) return luaL_error(L, "git.read needs at least one argument");
  double timeout = 0;
  lua_settop(L, 3);
  if (!lua_isnil(L, 3)) {
    luaL_checktype(L, 3, LUA_TTABLE);
    lua_getfield(L, 3, "timeout_s"); timeout = luaL_optnumber(L, -1, 0);
    lua_getfield(L, 3, "wrap");
    if (!lua_isnil(L, -1)) { luaL_checktype(L, -1, LUA_TTABLE); nwrap = (int)luaL_len(L, -1); }
  }
  gitjob *j = gj_new(L, GJ_READ, 1);
  if (timeout > 0) j->timeout_ms = (uint64_t)((timeout < 86400 ? timeout : 86400) * 1000.0);
  if (nwrap > 0) {
    gj_args(L, j, lua_gettop(L), nwrap);
    j->wrap = j->args; j->nwrap = j->nargs;
    j->args = NULL; j->nargs = 0;
  }
  gj_args(L, j, 2, n);
  return gj_call(L, j, async);
}

/* git.snapshot(dir) -> tree | nil, err
 * The working tree (tracked + untracked, minus ignored) as a tree object: no
 * ref written, the user's index untouched. */
static int op_snapshot(lua_State *L, int async) {
  return gj_call(L, gj_new(L, GJ_SNAPSHOT, 1), async);
}

/* git.checkpoint(dir, refname) -> sha | nil, err
 * Snapshot the whole working tree (INCLUDING untracked files) to a hidden ref
 * under refs/boggart/, touching nothing else. Done through a throwaway index so
 * new files are captured too. */
static int op_checkpoint(lua_State *L, int async) {
  const char *refname = luaL_checkstring(L, 2);
  if (strncmp(refname, "refs/boggart/", 13) != 0)
    return luaL_error(L, "checkpoint ref must live under refs/boggart/");
  gitjob *j = gj_new(L, GJ_CHECKPOINT, 1);
  j->ref = dupstr(refname);
  return gj_call(L, j, async);
}

/* git.restore(dir, sha_or_ref) -> {removed, written, safety} | nil, err
 * Return the whole working tree to a checkpoint: files added since are removed
 * (ignored ones are kept), and the index, HEAD and the branch are not touched
 * -- an undo, not a history rewrite. safety is the ref holding the tree as it
 * was before (see restore_tree). */
static int op_restore(lua_State *L, int async) {
  const char *src = luaL_checkstring(L, 2);
  gitjob *j = gj_new(L, GJ_RESTORE, 1);
  j->ref = dupstr(src);
  return gj_call(L, j, async);
}

/* Shared argument reading of git.diff / git.diff_stat: (dir, ref?, paths?). */
static int op_diff_mode(lua_State *L, int mode, int async) {
  const char *ref = luaL_optstring(L, 2, "HEAD");
  if (ref[0] == '\0') ref = "HEAD";
  int npaths = 0;
  if (lua_istable(L, 3)) npaths = (int)luaL_len(L, 3);
  else if (!lua_isnoneornil(L, 3)) luaL_checktype(L, 3, LUA_TTABLE);
  gitjob *j = gj_new(L, GJ_DIFF, 1);
  j->mode = mode;
  j->ref = dupstr(ref);
  if (ref[0] == '-') gj_fail(j, "diff: '%s' is not a ref", ref);
  else if (npaths > 0) gj_args(L, j, 3, npaths);
  return gj_call(L, j, async);
}

/* git.diff(dir, ref?, paths?) -> text, 0 | nil, err
 * The working tree (INCLUDING untracked files) versus ref (default HEAD; an
 * unborn HEAD is the empty tree). Never writes the user's index. paths is an
 * optional list of pathspecs. */
static int op_diff(lua_State *L, int async) { return op_diff_mode(L, DIFF_PATCH, async); }

/* git.diff_stat(dir, ref?, opts?) -> text | {files, added, removed} | nil, err
 * Default: `--name-status` lines ("M\ta.txt", "A\tnew.txt", ...).
 * opts.numstat = true: a table { files = { {path, added, removed, binary} },
 * added = total, removed = total }. opts.paths narrows like git.diff's paths. */
static int op_diff_stat(lua_State *L, int async) {
  int numstat = 0;
  lua_settop(L, 3);
  if (lua_istable(L, 3)) {
    lua_getfield(L, 3, "numstat");
    numstat = lua_toboolean(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 3, "paths");
    lua_replace(L, 3);            /* paths (or nil) takes the opts slot */
  }
  return op_diff_mode(L, numstat ? DIFF_NUMSTAT : DIFF_NAME_STATUS, async);
}

static int l_run(lua_State *L)        { return op_run(L, 0); }
static int l_read(lua_State *L)       { return op_read(L, 0); }
static int l_snapshot(lua_State *L)   { return op_snapshot(L, 0); }
static int l_checkpoint(lua_State *L) { return op_checkpoint(L, 0); }
static int l_restore(lua_State *L)    { return op_restore(L, 0); }
static int l_diff(lua_State *L)       { return op_diff(L, 0); }
static int l_diff_stat(lua_State *L)  { return op_diff_stat(L, 0); }

/* git.start(op, ...) -> job: the op's work on the threadpool. Same arguments
 * and, from job:result(), the same results as git.<op>(...). */
static int op_is_repo(lua_State *L, int async);
static int op_current_branch(lua_State *L, int async);
static int op_worktree_add(lua_State *L, int async);
static int op_worktree_remove(lua_State *L, int async);
static int op_worktree_list(lua_State *L, int async);

static int l_start(lua_State *L) {
  static const char *const names[] = { "run", "read", "snapshot", "checkpoint", "restore", "diff", "diff_stat",
    "is_repo", "current_branch", "worktree_add", "worktree_remove", "worktree_list", NULL };
  static int (*const ops[])(lua_State *, int) = { op_run, op_read, op_snapshot, op_checkpoint, op_restore, op_diff,
    op_diff_stat, op_is_repo, op_current_branch, op_worktree_add, op_worktree_remove, op_worktree_list };
  int i = luaL_checkoption(L, 1, NULL, names);
  lua_remove(L, 1);
  return ops[i](L, 1);
}

/* git.is_repo(dir) -> bool */
static int op_is_repo(lua_State *L, int async) {
  return gj_call(L, gj_new(L, GJ_IS_REPO, 1), async);
}

/* git.current_branch(dir) -> name | nil */
static int op_current_branch(lua_State *L, int async) {
  return gj_call(L, gj_new(L, GJ_BRANCH, 1), async);
}

/* git.worktree_add(dir, path, ref?, branch?) -> true | nil, err
 * With a branch, a new branch (`-b`) at ref, so work done there is
 * committable and pushable as is; an invalid or existing branch is refused
 * before git touches the filesystem (see GJ_WT_ADD). Without a branch it is
 * plain `git worktree add <path> <ref>` (detached unless ref names a branch
 * that is free to check out). The refusal messages start "invalid branch
 * name:" and "branch exists:" so callers can tell a bad request from a git
 * failure. */
static int op_worktree_add(lua_State *L, int async) {
  const char *path = luaL_checkstring(L, 2);
  const char *ref = luaL_optstring(L, 3, "HEAD");
  const char *branch = luaL_optstring(L, 4, NULL);
  gitjob *j = gj_new(L, GJ_WT_ADD, 1);
  j->path = dupstr(path);
  j->ref = dupstr(ref);
  if (branch) j->branch = dupstr(branch);
  return gj_call(L, j, async);
}

/* git.worktree_remove(dir, path) -> true | nil, err  (force, so a dirty scratch
 * worktree still tears down; the checkpoint is the safety net, not the tree) */
static int op_worktree_remove(lua_State *L, int async) {
  const char *path = luaL_checkstring(L, 2);
  gitjob *j = gj_new(L, GJ_WT_REMOVE, 1);
  j->path = dupstr(path);
  return gj_call(L, j, async);
}

/* git.worktree_list(dir) -> text, exit_code | nil, err */
static int op_worktree_list(lua_State *L, int async) {
  return gj_call(L, gj_new(L, GJ_WT_LIST, 1), async);
}

static int l_is_repo(lua_State *L)         { return op_is_repo(L, 0); }
static int l_current_branch(lua_State *L)  { return op_current_branch(L, 0); }
static int l_worktree_add(lua_State *L)    { return op_worktree_add(L, 0); }
static int l_worktree_remove(lua_State *L) { return op_worktree_remove(L, 0); }
static int l_worktree_list(lua_State *L)   { return op_worktree_list(L, 0); }

static const luaL_Reg git_lib[] = {
  { "run",             l_run },
  { "read",            l_read },
  { "is_repo",         l_is_repo },
  { "current_branch",  l_current_branch },
  { "checkpoint",      l_checkpoint },
  { "snapshot",        l_snapshot },
  { "restore",         l_restore },
  { "diff",            l_diff },
  { "diff_stat",       l_diff_stat },
  { "worktree_add",    l_worktree_add },
  { "worktree_remove", l_worktree_remove },
  { "worktree_list",   l_worktree_list },
  { "start",           l_start },
  { NULL, NULL },
};

int luaopen_boggart_git(lua_State *L) {
  luaL_newlib(L, git_lib);
  return 1;
}
