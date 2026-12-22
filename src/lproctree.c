/* lproctree.c -- sys.proc_tree: what a terminal pane's processes are doing,
 * for the bmux workspace sidebar (BMUX-45).
 *
 *   sys.proc_tree({pid, ...}) -> { [pid] = { cwd = path?, pids = {pid...},
 *                                   listen = { {port=, addr=, family=, pid=}... } } }
 *
 * For each root pid (a pane's shell): its working directory (where `cd` left
 * it, which the spawn cwd is not), its descendants, and the TCP sockets they
 * listen on (a dev server started in the pane). A root that is gone, or not
 * this user's, is absent from the result.
 *
 * Kernel reads, no child process, so the loop never waits on a `lsof`:
 * macOS uses libproc (PROC_PIDT_SHORTBSDINFO for the parent links,
 * PROC_PIDVNODEPATHINFO for the cwd, PROC_PIDLISTFDS + PROC_PIDFDSOCKETINFO
 * for sockets); Linux reads /proc/<pid>/stat, /proc/<pid>/cwd,
 * /proc/<pid>/fd and /proc/net/tcp{,6}. One call takes every root so the
 * process table is walked once per refresh, however many panes there are;
 * the caller decides when to refresh (on output, rate-limited), never a
 * fixed poll. Windows returns an empty table.
 *
 * Bounded: at most MAX_TREE descendants per root and MAX_LISTEN sockets per
 * root are reported, so a fork bomb in one pane costs a bounded scan. */
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <limits.h>
#include "lua.h"
#include "lauxlib.h"

#if defined(__APPLE__) || defined(__linux__)
#include <unistd.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#endif
#if defined(__APPLE__)
#include <libproc.h>
#include <sys/proc_info.h>
#elif defined(__linux__)
#include <dirent.h>
#include <ctype.h>
#include <sys/stat.h>
#endif

#define MAX_ROOTS 512
#define MAX_TREE 1024
#define MAX_LISTEN 64

typedef struct { int pid, ppid; } pnode;

#if defined(__APPLE__) || defined(__linux__)
typedef struct { int port; int family; char addr[INET6_ADDRSTRLEN]; int pid; } listen_t;

static int cmp_ppid(const void *a, const void *b) {
  const pnode *x = a, *y = b;
  return (x->ppid > y->ppid) - (x->ppid < y->ppid);
}

/* children of ppid in the ppid-sorted table: [lo, hi) */
static void child_range(const pnode *t, int n, int ppid, int *lo, int *hi) {
  int a = 0, b = n;
  while (a < b) { int m = (a + b) / 2; if (t[m].ppid < ppid) a = m + 1; else b = m; }
  *lo = a; b = n;
  while (a < b) { int m = (a + b) / 2; if (t[m].ppid <= ppid) a = m + 1; else b = m; }
  *hi = a;
}

/* root first, then its descendants breadth-first; returns the count */
static int descendants(const pnode *t, int n, int root, int *out, int cap) {
  int count = 0;
  out[count++] = root;
  for (int i = 0; i < count && count < cap; i++) {
    int lo, hi;
    child_range(t, n, out[i], &lo, &hi);
    for (int k = lo; k < hi && count < cap; k++) {
      /* pid 0/1 parent themselves on some kernels: never loop */
      if (t[k].pid == out[i]) continue;
      out[count++] = t[k].pid;
    }
  }
  return count;
}

static void push_listen(lua_State *L, const listen_t *ls, int nls) {
  lua_createtable(L, nls, 0);
  for (int i = 0; i < nls; i++) {
    lua_createtable(L, 0, 4);
    lua_pushinteger(L, ls[i].port); lua_setfield(L, -2, "port");
    lua_pushstring(L, ls[i].addr); lua_setfield(L, -2, "addr");
    lua_pushstring(L, ls[i].family == AF_INET6 ? "ipv6" : "ipv4"); lua_setfield(L, -2, "family");
    lua_pushinteger(L, ls[i].pid); lua_setfield(L, -2, "pid");
    lua_rawseti(L, -2, i + 1);
  }
}

/* one listening socket per (port, family, addr): a server forked into
 * workers holds the same socket in each */
static void add_listen(listen_t *ls, int *nls, int port, int family, const char *addr, int pid) {
  for (int i = 0; i < *nls; i++)
    if (ls[i].port == port && ls[i].family == family && strcmp(ls[i].addr, addr) == 0) return;
  if (*nls >= MAX_LISTEN) return;
  listen_t *l = &ls[(*nls)++];
  l->port = port; l->family = family; l->pid = pid;
  snprintf(l->addr, sizeof l->addr, "%s", addr);
}
#endif

#if defined(__APPLE__)
static pnode *proc_table(int *n_out) {
  *n_out = 0;
  int cap = proc_listallpids(NULL, 0);
  if (cap <= 0) return NULL;
  cap += 64;
  pid_t *pids = malloc(sizeof(pid_t) * (size_t)cap);
  pnode *t = malloc(sizeof(pnode) * (size_t)cap);
  if (!pids || !t) { free(pids); free(t); return NULL; }
  int count = proc_listallpids(pids, (int)(sizeof(pid_t) * (size_t)cap));
  uid_t uid = getuid();
  int n = 0;
  for (int i = 0; i < count && i < cap; i++) {
    struct proc_bsdshortinfo si;
    if (pids[i] <= 0) continue;
    if (proc_pidinfo(pids[i], PROC_PIDT_SHORTBSDINFO, 0, &si, (int)sizeof si) != (int)sizeof si) continue;
    if (si.pbsi_uid != uid) continue;
    t[n].pid = pids[i]; t[n].ppid = (int)si.pbsi_ppid; n++;
  }
  free(pids);
  *n_out = n;
  return t;
}

static int root_cwd(int pid, char *buf, size_t len) {
  struct proc_vnodepathinfo vpi;
  if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, (int)sizeof vpi) != (int)sizeof vpi) return 0;
  if (!vpi.pvi_cdir.vip_path[0]) return 0;
  snprintf(buf, len, "%s", vpi.pvi_cdir.vip_path);
  return 1;
}

static void scan_sockets(const int *tree, int nt, listen_t *ls, int *nls) {
  for (int p = 0; p < nt; p++) {
    int pid = tree[p];
    int fsz = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (fsz <= 0) continue;
    struct proc_fdinfo *fds = malloc((size_t)fsz);
    if (!fds) continue;
    fsz = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, fsz);
    int nf = fsz > 0 ? fsz / (int)sizeof(struct proc_fdinfo) : 0;
    for (int k = 0; k < nf; k++) {
      if (fds[k].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
      struct socket_fdinfo si;
      if (proc_pidfdinfo(pid, fds[k].proc_fd, PROC_PIDFDSOCKETINFO, &si, (int)sizeof si) != (int)sizeof si) continue;
      if (si.psi.soi_kind != SOCKINFO_TCP) continue;
      if (si.psi.soi_proto.pri_tcp.tcpsi_state != TSI_S_LISTEN) continue;
      struct in_sockinfo *in = &si.psi.soi_proto.pri_tcp.tcpsi_ini;
      int port = ntohs((uint16_t)in->insi_lport);
      char addr[INET6_ADDRSTRLEN] = "";
      int family = si.psi.soi_family;
      if (family == AF_INET6 && !(in->insi_vflag & INI_IPV4))
        inet_ntop(AF_INET6, &in->insi_laddr.ina_6, addr, sizeof addr);
      else { family = AF_INET; inet_ntop(AF_INET, &in->insi_laddr.ina_46.i46a_addr4, addr, sizeof addr); }
      add_listen(ls, nls, port, family, addr, pid);
    }
    free(fds);
  }
}

#elif defined(__linux__)
static pnode *proc_table(int *n_out) {
  *n_out = 0;
  DIR *d = opendir("/proc");
  if (!d) return NULL;
  int cap = 1024, n = 0;
  pnode *t = malloc(sizeof(pnode) * (size_t)cap);
  uid_t uid = getuid();
  struct dirent *e;
  while (t && (e = readdir(d))) {
    if (!isdigit((unsigned char)e->d_name[0])) continue;
    char path[64], buf[512];
    snprintf(path, sizeof path, "/proc/%s/stat", e->d_name);
    FILE *f = fopen(path, "r");
    if (!f) continue;
    size_t r = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[r] = 0;
    /* the command name is in parentheses and may itself hold ") " */
    char *close = strrchr(buf, ')');
    char state; int ppid;
    if (!close || sscanf(close + 1, " %c %d", &state, &ppid) != 2) continue;
    snprintf(path, sizeof path, "/proc/%s", e->d_name);
    struct stat st;
    if (stat(path, &st) != 0 || st.st_uid != uid) continue;
    if (n == cap) {
      pnode *g = realloc(t, sizeof(pnode) * (size_t)cap * 2);
      if (!g) break;
      t = g; cap *= 2;
    }
    t[n].pid = atoi(e->d_name); t[n].ppid = ppid; n++;
  }
  closedir(d);
  *n_out = n;
  return t;
}

static int root_cwd(int pid, char *buf, size_t len) {
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/cwd", pid);
  ssize_t r = readlink(path, buf, len - 1);
  if (r <= 0) return 0;
  buf[r] = 0;
  return 1;
}

typedef struct { unsigned long inode; int pid; } sockref;

static void scan_table(const char *file, int family, const sockref *refs, int nrefs, listen_t *ls, int *nls) {
  FILE *f = fopen(file, "r");
  if (!f) return;
  char line[512];
  if (!fgets(line, sizeof line, f)) { fclose(f); return; }
  while (fgets(line, sizeof line, f)) {
    char local[64]; unsigned st; unsigned long inode;
    /* sl local rem st tx:rx tr:when retrnsmt uid timeout inode */
    if (sscanf(line, " %*d: %63s %*s %x %*s %*s %*s %*u %*d %lu", local, &st, &inode) != 3) continue;
    if (st != 0x0A) continue; /* TCP_LISTEN */
    int pid = 0;
    for (int i = 0; i < nrefs; i++) if (refs[i].inode == inode) { pid = refs[i].pid; break; }
    if (!pid) continue;
    char *colon = strchr(local, ':');
    if (!colon) continue;
    *colon = 0;
    int port = (int)strtol(colon + 1, NULL, 16);
    char addr[INET6_ADDRSTRLEN] = "";
    if (family == AF_INET) {
      struct in_addr a; a.s_addr = (uint32_t)strtoul(local, NULL, 16);
      inet_ntop(AF_INET, &a, addr, sizeof addr);
    } else if (strlen(local) == 32) {
      /* four host-order 32-bit words */
      struct in6_addr a;
      for (int w = 0; w < 4; w++) {
        char word[9]; memcpy(word, local + w * 8, 8); word[8] = 0;
        uint32_t v = (uint32_t)strtoul(word, NULL, 16);
        memcpy(&a.s6_addr[w * 4], &v, 4);
      }
      inet_ntop(AF_INET6, &a, addr, sizeof addr);
    }
    add_listen(ls, nls, port, family, addr, pid);
  }
  fclose(f);
}

static void scan_sockets(const int *tree, int nt, listen_t *ls, int *nls) {
  int cap = 64, n = 0;
  sockref *refs = malloc(sizeof(sockref) * (size_t)cap);
  for (int p = 0; refs && p < nt; p++) {
    char dir[64];
    snprintf(dir, sizeof dir, "/proc/%d/fd", tree[p]);
    DIR *d = opendir(dir);
    if (!d) continue;
    struct dirent *e;
    while ((e = readdir(d))) {
      if (e->d_name[0] == '.') continue;
      char path[128], target[64];
      snprintf(path, sizeof path, "%s/%s", dir, e->d_name);
      ssize_t r = readlink(path, target, sizeof target - 1);
      if (r <= 0) continue;
      target[r] = 0;
      unsigned long inode;
      if (sscanf(target, "socket:[%lu]", &inode) != 1) continue;
      if (n == cap) {
        sockref *g = realloc(refs, sizeof(sockref) * (size_t)cap * 2);
        if (!g) break;
        refs = g; cap *= 2;
      }
      refs[n].inode = inode; refs[n].pid = tree[p]; n++;
    }
    closedir(d);
  }
  if (refs && n > 0) {
    scan_table("/proc/net/tcp", AF_INET, refs, n, ls, nls);
    scan_table("/proc/net/tcp6", AF_INET6, refs, n, ls, nls);
  }
  free(refs);
}
#endif

int bog_sys_proc_tree(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  int nroots = (int)luaL_len(L, 1);
  if (nroots > MAX_ROOTS) nroots = MAX_ROOTS;
  lua_newtable(L);
#if defined(__APPLE__) || defined(__linux__)
  if (nroots <= 0) return 1;
  int n = 0;
  pnode *t = proc_table(&n);
  if (!t) return 1;
  qsort(t, (size_t)n, sizeof *t, cmp_ppid);
  int *tree = malloc(sizeof(int) * MAX_TREE);
  listen_t *ls = malloc(sizeof(listen_t) * MAX_LISTEN);
  for (int r = 1; tree && ls && r <= nroots; r++) {
    lua_rawgeti(L, 1, r);
    lua_Integer root = lua_tointeger(L, -1);
    lua_pop(L, 1);
    if (root <= 0 || root > INT_MAX) continue;
    int known = 0;
    for (int i = 0; i < n && !known; i++) known = t[i].pid == (int)root;
    if (!known) continue;
    int nt = descendants(t, n, (int)root, tree, MAX_TREE);
    int nls = 0;
    scan_sockets(tree, nt, ls, &nls);
    lua_createtable(L, 0, 3);
    char cwd[PATH_MAX];
    if (root_cwd((int)root, cwd, sizeof cwd)) { lua_pushstring(L, cwd); lua_setfield(L, -2, "cwd"); }
    lua_createtable(L, nt, 0);
    for (int i = 0; i < nt; i++) { lua_pushinteger(L, tree[i]); lua_rawseti(L, -2, i + 1); }
    lua_setfield(L, -2, "pids");
    push_listen(L, ls, nls);
    lua_setfield(L, -2, "listen");
    lua_rawseti(L, -2, root);
  }
  free(tree);
  free(ls);
  free(t);
#endif
  return 1;
}
