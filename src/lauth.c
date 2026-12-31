/* lauth.c -- credentials, owned by the C side.
 *
 * The rule established elsewhere in this codebase is that capabilities live in
 * C with their policy attached and Lua composes them. A credential is a
 * capability like any other, and it was the one still being handled in Lua: the
 * key was read into a Lua string, concatenated into a header, and kept in the
 * kv table where the `sql` tool could dump it.
 *
 * Here the secret never enters the Lua state at all. Lua can set it, clear it,
 * and ask whether one exists; it cannot read it back. The header is attached
 * inside lhttp.c (see boggart_auth_header) when a request asks for auth, so the
 * value goes straight from this file to libcurl.
 *
 * What this does and does not buy, stated plainly:
 *
 *   It removes the routine exposure -- the key is not a Lua global, not in a
 *   table the model can SELECT, and completely unreachable from the sandboxed
 *   environment a generated tool runs in. That is the leak that actually
 *   happens: a model dumping kv contents into its context, and thence into a
 *   log or a transcript.
 *
 *   It is NOT a defence against a determined agent. boggart gives the model
 *   bash and an unrestricted read tool, so it can read ~/.boggart/auth
 *   directly, and it can edit the harness. Anyone claiming otherwise would be
 *   selling you a sandbox that is not there. The point is to stop accidents,
 *   not to contain an adversary who already has a shell.
 *
 * Storage is a plain file, not the SQLite store: the store is what the `sql`
 * tool reads, and keeping the secret out of it is most of the exercise. The
 * file is created 0600 inside a 0700 directory.
 *
 * The secret values in that file are sealed with AES-256-GCM (BBONE-148). A
 * copy of the file -- a backup, a dotfiles commit, a `cat` pasted into an
 * issue, a model reading it with the read tool -- no longer carries usable
 * keys. The master key lives OUTSIDE the file: in a key file beside it
 * (auth.key, 0600, or $BOGGART_AUTH_KEYFILE) or, on macOS when chosen, in the
 * login Keychain. Each value's record name ("key.anthropic") is the GCM
 * associated data, so a sealed value moved to another record fails to open
 * rather than authenticating as a different provider's key. A missing key or
 * a value that fails to open locks the store: nothing sealed is used, and no
 * write is allowed that would replace the sealed values with a file the old
 * key can no longer recover. See "the sealed store" below.
 */
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "uv.h"
#include "lua.h"
#include "lauxlib.h"
#include "bogassert.h"
#include "bogpaths.h"
#include "ldb.h"      /* boggart_db_handle: the providers table is the slot registry */
#include "lauth.h"    /* BOGGART_SECRET_MAX */
#include "lhash.h"    /* bog_sha256, for approval_id */

/* mbedTLS is built for every target but Windows (see CMakeLists.txt), where
 * the file stays as it was. */
#if !defined(_WIN32)
#define AUTH_CRYPTO 1
#include "mbedtls/gcm.h"
#include "mbedtls/base64.h"
#include "mbedtls/platform_util.h"
#include "mbedtls/ecdsa.h"
#include "mbedtls/sha256.h"
#include "mbedtls/ecdh.h"
#endif
#if defined(AUTH_CRYPTO) && defined(__APPLE__)
#define AUTH_KEYCHAIN 1
#include <Security/Security.h>
#endif

/* One lock for all credential state (BOG-6). Sub-agents make HTTP requests on
 * pool threads, and every request asks this file for its header -- while the
 * main thread may be reloading the shared file or storing a key. The lock is
 * recursive because entry points call one another (header -> provider), and
 * it is NEVER held across a call into Lua that can raise: a Lua error longjmps
 * past the unlock, so every l_* reads its arguments first, copies what it
 * needs under the lock, unlocks, and only then pushes results. */
static uv_mutex_t g_mu;
static uv_once_t g_mu_once = UV_ONCE_INIT;
static void mu_init(void) { uv_mutex_init_recursive(&g_mu); }
#define AUTH_LOCK() do { uv_once(&g_mu_once, mu_init); uv_mutex_lock(&g_mu); } while (0)
#define AUTH_UNLOCK() uv_mutex_unlock(&g_mu)

/* Values handed to C callers (the header, the provider name) live in
 * per-thread buffers: a static shared one could be overwritten by another
 * thread between the return and the caller's copy. */
#if defined(_MSC_VER)
#define BOG_TLS __declspec(thread)
#else
#define BOG_TLS _Thread_local
#endif

#define AUTH_MAX 4096

/* The three settings. Only api_key is secret; the other two are configuration
 * and are readable from Lua so the endpoint and model can be resolved there. */
static char g_base_url[AUTH_MAX];
static char g_model[AUTH_MAX];
/* Wire protocol for the endpoint: "" / "anthropic" (the default -- POST
 * /v1/messages) or "openai" (POST /v1/chat/completions). Lets boggart talk to a
 * local OpenAI-compatible server (llama.cpp, vLLM, LM Studio) directly, since a
 * base URL alone can't say which shape a self-hosted server speaks. */
static char g_wire[AUTH_MAX];

/* Credentials, one per provider.
 *
 * One key was enough while there was one endpoint. There is more than one now
 * -- DeepSeek publishes an Anthropic-compatible endpoint, so boggart reaches
 * it with no new client but a different credential -- and a single slot meant
 * configuring the second provider destroyed the first one's key.
 *
 * Deliberately a table keyed by name rather than a field per vendor: adding a
 * provider should be a base URL and a name, which is data, not an edit to this
 * file. The provider is DERIVED FROM THE ENDPOINT rather than stored, because
 * a stored provider can disagree with the URL the request is actually going
 * to, and that disagreement is invisible at exactly the moment it matters. */
/* One slot per provider. Eight was enough for "Anthropic, DeepSeek, a local
 * server"; a catalog that knows about a dozen vendors is not unusual, and
 * running out silently would mean a key quietly failing to store. */
#define AUTH_MAX_PROVIDERS 24
#define AUTH_NAME_MAX 32
static struct { char name[AUTH_NAME_MAX]; char value[AUTH_MAX]; }
  g_keys[AUTH_MAX_PROVIDERS];

/* Named secrets (BMUX-224): values an MCP server's env or headers refer to as
 * ${NAME}. Same rule as the keys: Lua can set, clear, list the names and ask
 * whether one exists, never read one back. src/lmcp.c substitutes them into a
 * child's environment block and into header lines, so a value goes from this
 * file to the child or to libcurl without passing through the Lua state, the
 * store, GET /mcp, or a log line. Names are [A-Za-z_][A-Za-z0-9_]*. */
#define AUTH_MAX_SECRETS 64
#define AUTH_SECRET_NAME_MAX 64
/* rev: which writing of the value this is (note_rev), "" for a plaintext one. */
#define AUTH_REV 17
static struct { char name[AUTH_SECRET_NAME_MAX]; char value[BOGGART_SECRET_MAX]; char rev[AUTH_REV]; }
  g_secrets[AUTH_MAX_SECRETS];

/* Team secrets (BTEAM-75): a named secret that belongs to teams rather than
 * to this machine's user. It is sealed like any other value, with its team
 * list inside the sealed text ("ops,eng|value"), so widening the teams means
 * opening it with the master key: editing the file by hand fails to
 * authenticate and locks the store. It is handed out only to a caller that
 * names teams meeting its own (src/lmcp.c, for the principal that starts an
 * MCP server), and only in C: Lua can set, clear and list names and teams,
 * never read a value. */
#define AUTH_MAX_TSECRETS 64
#define AUTH_TEAMS_MAX 512
static struct { char name[AUTH_SECRET_NAME_MAX]; char teams[AUTH_TEAMS_MAX]; char value[AUTH_MAX]; char rev[AUTH_REV]; }
  g_tsecrets[AUTH_MAX_TSECRETS];

/* Signing keys (BTEAM-18): one ECDSA P-256 private key per principal, for
 * signing skill packs. Kept here, sealed like the other values, so the key
 * never leaves C: Lua asks for a principal's public key and for a signature
 * over a message, never for the private scalar. Stored as 64 hex digits. */
#define AUTH_MAX_SKEYS 16
#define AUTH_SKEY_HEX 64
static struct { char name[64]; char value[AUTH_SKEY_HEX + 1]; } g_skeys[AUTH_MAX_SKEYS];

/* A principal id as a record name: "human:ana", "agent:reviewer". */
static int skey_name_ok(const char *n) {
  size_t len = n ? strlen(n) : 0;
  if (len == 0 || len >= 64) return 0;
  for (size_t i = 0; i < len; i++) {
    char c = n[i];
    if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == ':' || c == '.' || c == '_' || c == '-'))
      return 0;
  }
  return 1;
}

static int skey_index(const char *name, int create) {
  for (int i = 0; i < AUTH_MAX_SKEYS; i++) {
    if (g_skeys[i].name[0] && strcmp(g_skeys[i].name, name) == 0) return i;
  }
  if (!create) return -1;
  for (int i = 0; i < AUTH_MAX_SKEYS; i++) {
    if (g_skeys[i].name[0] == '\0') {
      snprintf(g_skeys[i].name, sizeof(g_skeys[i].name), "%s", name);
      return i;
    }
  }
  return -1;
}

static int secret_name_ok(const char *n) {
  if (!n || !*n) return 0;
  size_t len = strlen(n);
  if (len >= AUTH_SECRET_NAME_MAX) return 0;
  if (!((n[0] >= 'A' && n[0] <= 'Z') || (n[0] >= 'a' && n[0] <= 'z') || n[0] == '_')) return 0;
  for (size_t i = 1; i < len; i++) {
    char c = n[i];
    if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'))
      return 0;
  }
  return 1;
}

/* The key of a provider account (lua/provideraccounts.lua) is kept as a named
 * or team secret under this prefix. It goes to a model request made for that
 * account and nowhere else: not to a server's env, a header line or an API
 * tool that spells its name. */
static int account_name(const char *n) {
  return n && strncmp(n, "PROVIDER_ACCOUNT_", 17) == 0;
}

static char *secret_slot(const char *name, int create) {
  for (int i = 0; i < AUTH_MAX_SECRETS; i++) {
    if (g_secrets[i].name[0] && strcmp(g_secrets[i].name, name) == 0) return g_secrets[i].value;
  }
  if (!create) return NULL;
  for (int i = 0; i < AUTH_MAX_SECRETS; i++) {
    if (g_secrets[i].name[0] == '\0') {
      snprintf(g_secrets[i].name, AUTH_SECRET_NAME_MAX, "%s", name);
      return g_secrets[i].value;
    }
  }
  return NULL;
}

static int tsecret_index(const char *name, int create) {
  for (int i = 0; i < AUTH_MAX_TSECRETS; i++) {
    if (g_tsecrets[i].name[0] && strcmp(g_tsecrets[i].name, name) == 0) return i;
  }
  if (!create) return -1;
  for (int i = 0; i < AUTH_MAX_TSECRETS; i++) {
    if (g_tsecrets[i].name[0] == '\0') {
      snprintf(g_tsecrets[i].name, AUTH_SECRET_NAME_MAX, "%s", name);
      return i;
    }
  }
  return -1;
}

/* One team name, as lua/access.lua's valid_team: [A-Za-z0-9][A-Za-z0-9_.-]*,
 * at most 64. */
static int team_name_ok(const char *t, size_t n) {
  if (n == 0 || n > 64) return 0;
  for (size_t i = 0; i < n; i++) {
    char c = t[i];
    int alnum = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
    if (!alnum && (i == 0 || (c != '_' && c != '.' && c != '-'))) return 0;
  }
  return 1;
}

/* Is every comma-separated entry of csv a team name, with at least one? */
static int teams_ok(const char *csv) {
  if (!csv || !*csv || strlen(csv) >= AUTH_TEAMS_MAX) return 0;
  const char *p = csv;
  for (;;) {
    size_t n = strcspn(p, ",");
    if (!team_name_ok(p, n)) return 0;
    if (!p[n]) return 1;
    p += n + 1;
  }
}

/* Do two comma-separated team lists share a name? */
static int teams_meet(const char *a, const char *b) {
  if (!a || !b || !*a || !*b) return 0;
  for (const char *p = a; *p; ) {
    size_t n = strcspn(p, ",");
    for (const char *q = b; *q; ) {
      size_t m = strcspn(q, ",");
      if (n == m && n > 0 && strncmp(p, q, n) == 0) return 1;
      q += m; if (*q) q++;
    }
    p += n; if (*p) p++;
  }
  return 0;
}

/* The provider a URL belongs to: the registrable part of the host, lowercased.
 * api.deepseek.com -> "deepseek", api.anthropic.com -> "anthropic",
 * 127.0.0.1:8000 -> "local". No vendor is named here; a new one costs nothing.
 */
static void provider_of(const char *base, char *out, size_t n) {
  snprintf(out, n, "%s", "anthropic");
  if (!base || !*base) return;                 /* the built-in default */

  const char *h = strstr(base, "://");
  h = h ? h + 3 : base;
  size_t len = strcspn(h, ":/");               /* host, without port or path */
  if (len == 0) return;

  char host[256];
  if (len >= sizeof(host)) len = sizeof(host) - 1;
  memcpy(host, h, len);
  host[len] = '\0';
  for (char *p = host; *p; p++) {
    if (*p >= 'A' && *p <= 'Z') *p = (char) (*p - 'A' + 'a');
  }

  /* An address rather than a name is somebody's own server. */
  if (strcmp(host, "localhost") == 0 || (host[0] >= '0' && host[0] <= '9')
      || strchr(host, ':')) {
    snprintf(out, n, "%s", "local");
    return;
  }

  /* Second-to-last label: api.deepseek.com and deepseek.com agree. */
  const char *last = NULL, *prev = NULL;
  for (char *p = host; ; ) {
    char *dot = strchr(p, '.');
    prev = last; last = p;
    if (!dot) break;
    *dot = '\0';
    p = dot + 1;
  }
  const char *label = prev ? prev : last;
  if (label && *label) snprintf(out, n, "%s", label);
}

static char *key_slot(const char *provider, int create) {
  for (int i = 0; i < AUTH_MAX_PROVIDERS; i++) {
    if (strcmp(g_keys[i].name, provider) == 0) return g_keys[i].value;
  }
  if (!create) return NULL;
  for (int i = 0; i < AUTH_MAX_PROVIDERS; i++) {
    if (g_keys[i].name[0] == '\0') {
      snprintf(g_keys[i].name, AUTH_NAME_MAX, "%s", provider);
      return g_keys[i].value;
    }
  }
  return NULL;
}

/* The provider currently configured, environment included. */
const char *boggart_auth_provider(void) {
  static BOG_TLS char p[AUTH_NAME_MAX];
  AUTH_LOCK();
  const char *base = getenv("ANTHROPIC_BASE_URL");
  if (!base || !*base) base = g_base_url;
  provider_of(base, p, sizeof(p));
  AUTH_UNLOCK();
  return p;
}
static char g_path[4096];
static int g_loaded = 0;
/* What the file looked like when we last read it. Several boggart processes
 * share one credential file (a TUI left open for days, the studio, a CLI run),
 * and each used to read it ONCE and then rewrite it whole from that copy on any
 * change -- so a /model switch in a days-old TUI silently erased a key added
 * in the studio since ("the studio is missing my keys again"). Now a read
 * reloads whenever the file changed, and a write re-reads first. */
static double g_file_mtime = -1;
static int64_t g_file_size = -1;

static void auth_reset(void) {
  memset(g_keys, 0, sizeof(g_keys));
  memset(g_secrets, 0, sizeof(g_secrets));
  memset(g_tsecrets, 0, sizeof(g_tsecrets));
  memset(g_skeys, 0, sizeof(g_skeys));
  g_base_url[0] = g_model[0] = g_wire[0] = '\0';
}

/* -> 1 and the file's mtime (with sub-second part) and size, or 0 if absent */
static int auth_stat(double *mtime, int64_t *size) {
  uv_fs_t req;
  int rc = uv_fs_stat(NULL, &req, g_path, NULL);
  if (rc < 0) { uv_fs_req_cleanup(&req); return 0; }
  *mtime = (double)req.statbuf.st_mtim.tv_sec + (double)req.statbuf.st_mtim.tv_nsec / 1e9;
  *size = (int64_t)req.statbuf.st_size;
  uv_fs_req_cleanup(&req);
  return 1;
}

/* The credential file sits in boggart's data directory, wherever the shared
 * policy in bogpaths.h puts it -- so BOGGART_HOME moves the key along with the
 * store instead of leaving it behind in the old location. With no home
 * directory at all there is nowhere to put it; "." keeps the old behaviour of
 * failing quietly at fopen() rather than crashing, and boot.lua refuses to
 * start in that case long before this matters. */
static void auth_path(void) {
  if (g_path[0]) return;
  char dir[4096];
  if (boggart_data_dir(dir, sizeof(dir), NULL) != 0) snprintf(dir, sizeof(dir), ".");
  snprintf(g_path, sizeof(g_path), "%s/auth", dir);
}

/* ---- the sealed store (BBONE-148) -----------------------------------------
 *
 * File layout, one record per line as before:
 *
 *   store=encrypted            how secret values are kept (see below)
 *   keystore=file              where the master key lives: file | keychain
 *   key.anthropic=enc1:<b64>   base64(nonce[12] || ciphertext || tag[16])
 *   secret.GH_TOKEN=enc1:<b64>
 *   base_url=...               configuration, never sealed
 *
 * `store` has three states. No line at all is a file written before sealing
 * existed (or by a build without it): its values are plaintext and the next
 * write, or auth.migrate() at start-up, seals them. `store=encrypted` is the
 * normal state. `store=plaintext` is the reverse migration, chosen explicitly
 * with auth.migrate("plaintext") -- kept on purpose so that going back to a
 * build that predates sealing, or inspecting the file by hand, stays possible
 * and is not undone behind the user's back on the next start.
 *
 * Plaintext values are always accepted on read, whatever the state: another
 * process appending a key the old way must not lose it. They are sealed by the
 * next write.
 *
 * Fail closed: if any value is sealed and the master key cannot be found, or a
 * value fails to authenticate (wrong key, edited ciphertext, a value moved to
 * another record), the store is LOCKED. No secret from the file is used, not
 * even the ones that did open -- a half-trusted file is not trusted -- and
 * every write except a full auth.clear() is refused, because writing would
 * replace sealed values this process cannot read with nothing. auth.storage()
 * says why. */

#define AUTH_ENC_PREFIX "enc1:"
#define AUTH_NONCE 12
#define AUTH_TAG 16
#define AUTH_MKEY 32
/* The longest value any record holds: a named secret (an OAuth token can be
 * several KiB); keys and settings stay within AUTH_MAX. */
#define AUTH_VALUE_MAX (BOGGART_SECRET_MAX > AUTH_MAX ? BOGGART_SECRET_MAX : AUTH_MAX)
/* Room for a sealed AUTH_VALUE_MAX-byte value: base64 of value + nonce + tag. */
#define AUTH_SEALED_MAX (8 + 4 * ((AUTH_VALUE_MAX + AUTH_NONCE + AUTH_TAG + 2) / 3) + 1)

enum { STORE_LEGACY = 0, STORE_ENCRYPTED = 1, STORE_PLAINTEXT = 2 };
static int g_store_mode = STORE_LEGACY;
static char g_keystore[16];          /* from the file: "file" | "keychain" | "" */
static int g_locked = 0;
static char g_lock_reason[512];
static int g_sealed_records = 0;     /* sealed values seen on the last load */
static int g_plain_records = 0;      /* plaintext secret values seen on the last load */
static char g_save_err[512];         /* why the last auth_save refused, for Lua */

static int is_secret_record(const char *k) {
  return strcmp(k, "api_key") == 0 || (strncmp(k, "key.", 4) == 0 && k[4])
      || strncmp(k, "secret.", 7) == 0 || strncmp(k, "tsecret.", 8) == 0 || strncmp(k, "skey.", 5) == 0;
}

static void set_field(const char *k, const char *v) {
  if (strcmp(k, "api_key") == 0) {
    char *slot = key_slot(boggart_auth_provider(), 1);
    if (slot) snprintf(slot, AUTH_MAX, "%s", v);
  } else if (strncmp(k, "key.", 4) == 0 && k[4]) {
    char *slot = key_slot(k + 4, 1);
    if (slot) snprintf(slot, AUTH_MAX, "%s", v);
  }
  else if (strncmp(k, "secret.", 7) == 0 && secret_name_ok(k + 7)) {
    char *slot = secret_slot(k + 7, 1);
    if (slot) snprintf(slot, BOGGART_SECRET_MAX, "%s", v);
  }
  else if (strncmp(k, "tsecret.", 8) == 0 && secret_name_ok(k + 8)) {
    /* "teams|value"; a record whose team list is not one is dropped rather
     * than handed to anyone */
    const char *bar = strchr(v, '|');
    size_t tn = bar ? (size_t)(bar - v) : 0;
    if (bar && tn > 0 && tn < AUTH_TEAMS_MAX && bar[1]) {
      char teams[AUTH_TEAMS_MAX];
      memcpy(teams, v, tn); teams[tn] = '\0';
      int i = teams_ok(teams) ? tsecret_index(k + 8, 1) : -1;
      if (i >= 0) {
        snprintf(g_tsecrets[i].teams, AUTH_TEAMS_MAX, "%s", teams);
        snprintf(g_tsecrets[i].value, AUTH_MAX, "%s", bar + 1);
      }
    }
  }
  else if (strncmp(k, "skey.", 5) == 0 && skey_name_ok(k + 5) && strlen(v) == AUTH_SKEY_HEX) {
    int i = skey_index(k + 5, 1);
    if (i >= 0) snprintf(g_skeys[i].value, sizeof(g_skeys[i].value), "%s", v);
  }
  else if (strcmp(k, "base_url") == 0) snprintf(g_base_url, AUTH_MAX, "%s", v);
  else if (strcmp(k, "model") == 0) snprintf(g_model, AUTH_MAX, "%s", v);
  else if (strcmp(k, "wire") == 0) snprintf(g_wire, AUTH_MAX, "%s", v);
  else if (strcmp(k, "store") == 0) {
    g_store_mode = strcmp(v, "encrypted") == 0 ? STORE_ENCRYPTED
                 : strcmp(v, "plaintext") == 0 ? STORE_PLAINTEXT : STORE_LEGACY;
  }
  else if (strcmp(k, "keystore") == 0) snprintf(g_keystore, sizeof(g_keystore), "%s", v);
}

/* A named secret's revision (l_approval_id): the first 16 characters of its
 * sealed text, which are the random nonce it was sealed with. A value stored
 * again gets a new one and an unchanged one keeps it (keep_sealed), so it says
 * that a value was replaced and nothing about the value itself. */
static void note_rev(const char *rec, const char *sealed) {
  char *rev = NULL;
  if (strncmp(rec, "secret.", 7) == 0) {
    for (int i = 0; i < AUTH_MAX_SECRETS; i++)
      if (g_secrets[i].name[0] && strcmp(g_secrets[i].name, rec + 7) == 0) rev = g_secrets[i].rev;
  } else if (strncmp(rec, "tsecret.", 8) == 0) {
    int i = tsecret_index(rec + 8, 0);
    if (i >= 0) rev = g_tsecrets[i].rev;
  }
  if (rev) snprintf(rev, AUTH_REV, "%.16s", sealed);
}

static void wipe_secrets(void) {
#if defined(AUTH_CRYPTO)
  mbedtls_platform_zeroize(g_keys, sizeof(g_keys));
  mbedtls_platform_zeroize(g_secrets, sizeof(g_secrets));
  mbedtls_platform_zeroize(g_tsecrets, sizeof(g_tsecrets));
  mbedtls_platform_zeroize(g_skeys, sizeof(g_skeys));
#else
  memset(g_keys, 0, sizeof(g_keys));
  memset(g_secrets, 0, sizeof(g_secrets));
  memset(g_tsecrets, 0, sizeof(g_tsecrets));
  memset(g_skeys, 0, sizeof(g_skeys));
#endif
}

static void lock_store(const char *why) {
  if (!g_locked) snprintf(g_lock_reason, sizeof(g_lock_reason), "%s", why);
  g_locked = 1;
}

/* The key store in force: what the file names, else what the environment
 * asks for (that only matters when a store is first sealed or re-sealed),
 * else the key file. The Keychain is not the default on macOS because its
 * access list is tied to the signature of the binary that created the item:
 * a locally built boggart is re-signed on every build, and each rebuild would
 * meet a Keychain prompt -- or, with no one at the screen, a locked store. */
static const char *keystore_name(void) {
  if (g_keystore[0]) return g_keystore;
  const char *e = getenv("BOGGART_AUTH_KEYSTORE");
  if (e && strcmp(e, "keychain") == 0) return "keychain";
  return "file";
}

static void key_file_path(char *out, size_t n) {
  const char *e = getenv("BOGGART_AUTH_KEYFILE");
  if (e && *e) snprintf(out, n, "%s", e);
  else snprintf(out, n, "%s.key", g_path);
}

#if defined(AUTH_CRYPTO)
static int hexval(int c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

/* -> 0 and the key, or -1 (absent or malformed) with why in err. */
static int key_file_read(const char *path, unsigned char key[AUTH_MKEY], char *err, size_t errn) {
  FILE *f = fopen(path, "rb");
  if (!f) { snprintf(err, errn, "the key file %s is missing", path); return -1; }
  char buf[2 * AUTH_MKEY + 8];
  size_t got = fread(buf, 1, sizeof(buf) - 1, f);
  fclose(f);
  buf[got] = '\0';
  int ok = got >= 2 * AUTH_MKEY;
  for (int i = 0; ok && i < AUTH_MKEY; i++) {
    int hi = hexval(buf[2 * i]), lo = hexval(buf[2 * i + 1]);
    if (hi < 0 || lo < 0) ok = 0;
    else key[i] = (unsigned char)(hi << 4 | lo);
  }
  mbedtls_platform_zeroize(buf, sizeof(buf));
  if (!ok) { snprintf(err, errn, "the key file %s is not a 256-bit hex key", path); return -1; }
  return 0;
}

/* Publish a new key file without ever exposing a partial one: write a 0600
 * temp file, then hard-link it into place. link() fails if the name exists, so
 * when two processes seal a legacy file at the same moment exactly one key
 * wins and the other reads it back. */
static int key_file_create(const char *path, unsigned char key[AUTH_MKEY], char *err, size_t errn) {
  char dir[4096];
  snprintf(dir, sizeof(dir), "%s", path);
  char *slash = strrchr(dir, '/');
  if (slash) { *slash = '\0'; boggart_mkdir_p(dir); }
  unsigned char fresh[AUTH_MKEY];
  if (uv_random(NULL, NULL, fresh, sizeof(fresh), 0, NULL) != 0) {
    snprintf(err, errn, "no system randomness for a new key");
    return -1;
  }
  char hex[2 * AUTH_MKEY + 2];
  for (int i = 0; i < AUTH_MKEY; i++) snprintf(hex + 2 * i, 3, "%02x", fresh[i]);
  hex[2 * AUTH_MKEY] = '\n'; hex[2 * AUTH_MKEY + 1] = '\0';
  mbedtls_platform_zeroize(fresh, sizeof(fresh));
  char tmp[4200];
  snprintf(tmp, sizeof(tmp), "%s.tmp.%d", path, (int)uv_os_getpid());
  uv_fs_t req;
  int fd = uv_fs_open(NULL, &req, tmp, UV_FS_O_WRONLY | UV_FS_O_CREAT | UV_FS_O_TRUNC, 0600, NULL);
  uv_fs_req_cleanup(&req);
  if (fd < 0) {
    mbedtls_platform_zeroize(hex, sizeof(hex));
    snprintf(err, errn, "cannot create the key file %s: %s", path, uv_strerror(fd));
    return -1;
  }
  uv_buf_t b = uv_buf_init(hex, (unsigned int)strlen(hex));
  int wr = uv_fs_write(NULL, &req, (uv_file)fd, &b, 1, 0, NULL);
  uv_fs_req_cleanup(&req);
  uv_fs_close(NULL, &req, (uv_file)fd, NULL);
  uv_fs_req_cleanup(&req);
  mbedtls_platform_zeroize(hex, sizeof(hex));
  if (wr != (int)(2 * AUTH_MKEY + 1)) {
    remove(tmp);
    snprintf(err, errn, "cannot write the key file %s", path);
    return -1;
  }
  uv_fs_link(NULL, &req, tmp, path, NULL);   /* loses to an existing key: fine */
  uv_fs_req_cleanup(&req);
  remove(tmp);
  return key_file_read(path, key, err, errn);
}

#if defined(AUTH_KEYCHAIN)
/* One generic-password item per credential file: the account is the file's
 * path, so two BOGGART_HOMEs do not share (or overwrite) a key. */
static CFMutableDictionaryRef kc_query(void) {
  CFMutableDictionaryRef q = CFDictionaryCreateMutable(NULL, 0,
    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFStringRef acct = CFStringCreateWithCString(NULL, g_path, kCFStringEncodingUTF8);
  CFDictionarySetValue(q, kSecClass, kSecClassGenericPassword);
  CFDictionarySetValue(q, kSecAttrService, CFSTR("boggart-auth"));
  CFDictionarySetValue(q, kSecAttrAccount, acct);
  CFRelease(acct);
  return q;
}

/* Never show a dialog. This runs on whatever thread asked for a header, often
 * with no one at the screen (a headless run, ssh, a pool thread), and a locked
 * login keychain otherwise blocks the call on an unlock prompt indefinitely.
 * The login keychain is a file keychain, which only honours this process-wide
 * switch -- deprecated, but still the one that works -- restored after each
 * call. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static Boolean kc_ui_off(void) {
  Boolean was = true;
  SecKeychainGetUserInteractionAllowed(&was);
  SecKeychainSetUserInteractionAllowed(false);
  return was;
}
static void kc_ui_restore(Boolean was) { SecKeychainSetUserInteractionAllowed(was); }
#pragma clang diagnostic pop

static const char *kc_why(OSStatus st) {
  if (st == errSecItemNotFound) return "no key for this store in the Keychain";
  if (st == errSecInteractionNotAllowed || st == errSecAuthFailed)
    return "the Keychain is locked or wants a prompt, and boggart never prompts";
  return "the Keychain refused";
}

static int kc_read(unsigned char key[AUTH_MKEY], char *err, size_t errn) {
  CFMutableDictionaryRef q = kc_query();
  CFDictionarySetValue(q, kSecReturnData, kCFBooleanTrue);
  CFDictionarySetValue(q, kSecMatchLimit, kSecMatchLimitOne);
  CFTypeRef out = NULL;
  Boolean ui = kc_ui_off();
  OSStatus st = SecItemCopyMatching(q, &out);
  kc_ui_restore(ui);
  CFRelease(q);
  if (st != errSecSuccess || !out) {
    snprintf(err, errn, "%s (status %d)", kc_why(st), (int)st);
    return -1;
  }
  int ok = CFGetTypeID(out) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)out) == AUTH_MKEY;
  if (ok) memcpy(key, CFDataGetBytePtr((CFDataRef)out), AUTH_MKEY);
  CFRelease(out);
  if (!ok) { snprintf(err, errn, "the Keychain item for this store is not a 256-bit key"); return -1; }
  return 0;
}

static int kc_create(unsigned char key[AUTH_MKEY], char *err, size_t errn) {
  unsigned char fresh[AUTH_MKEY];
  if (uv_random(NULL, NULL, fresh, sizeof(fresh), 0, NULL) != 0) {
    snprintf(err, errn, "no system randomness for a new key");
    return -1;
  }
  CFMutableDictionaryRef q = kc_query();
  CFDataRef data = CFDataCreate(NULL, fresh, AUTH_MKEY);
  mbedtls_platform_zeroize(fresh, sizeof(fresh));
  CFDictionarySetValue(q, kSecValueData, data);
  CFDictionarySetValue(q, kSecAttrLabel, CFSTR("boggart credential store key"));
  Boolean ui = kc_ui_off();
  OSStatus st = SecItemAdd(q, NULL);
  kc_ui_restore(ui);
  CFRelease(data);
  CFRelease(q);
  /* A duplicate is another process that sealed first: use its key. */
  if (st != errSecSuccess && st != errSecDuplicateItem) {
    snprintf(err, errn, "cannot add the key to the Keychain: %s (status %d)", kc_why(st), (int)st);
    return -1;
  }
  return kc_read(key, err, errn);
}
#endif

/* The master key for the key store in force. With create, a missing key is
 * made -- callers pass create only when nothing sealed under an older key
 * would be orphaned by it. */
static int master_key(unsigned char key[AUTH_MKEY], int create, char *err, size_t errn) {
  const char *ks = keystore_name();
  if (strcmp(ks, "keychain") == 0) {
#if defined(AUTH_KEYCHAIN)
    if (kc_read(key, err, errn) == 0) return 0;
    return create ? kc_create(key, err, errn) : -1;
#else
    snprintf(err, errn, "the store's key is in a Keychain, which this platform does not have");
    return -1;
#endif
  }
  if (strcmp(ks, "file") != 0) {
    snprintf(err, errn, "unknown key store '%s'", ks);
    return -1;
  }
  char kp[4200];
  key_file_path(kp, sizeof(kp));
  if (key_file_read(kp, key, err, errn) == 0) return 0;
  if (!create) return -1;
  /* Exists but unreadable is not "missing": never replace a key we could not
   * read, or the values sealed under it are gone for good. */
  FILE *f = fopen(kp, "rb");
  if (f) { fclose(f); return -1; }
  return key_file_create(kp, key, err, errn);
}

/* AAD: the record's name, so a sealed value only opens as the record it was
 * written for. Versioned with the prefix. */
static void record_aad(const char *rec, char *out, size_t n) {
  snprintf(out, n, "boggart-auth/1:%s", rec);
}

/* "enc1:<b64>" for value under record rec. -> 0, or -1. */
static int seal(const unsigned char key[AUTH_MKEY], const char *rec, const char *val,
                char *out, size_t outn) {
  size_t vlen = strlen(val);
  if (vlen >= AUTH_VALUE_MAX) return -1;
  unsigned char raw[AUTH_NONCE + AUTH_VALUE_MAX + AUTH_TAG];
  if (uv_random(NULL, NULL, raw, AUTH_NONCE, 0, NULL) != 0) return -1;
  char aad[128];
  record_aad(rec, aad, sizeof(aad));
  mbedtls_gcm_context g;
  mbedtls_gcm_init(&g);
  int rc = mbedtls_gcm_setkey(&g, MBEDTLS_CIPHER_ID_AES, key, AUTH_MKEY * 8);
  if (rc == 0) {
    rc = mbedtls_gcm_crypt_and_tag(&g, MBEDTLS_GCM_ENCRYPT, vlen, raw, AUTH_NONCE,
           (const unsigned char *)aad, strlen(aad), (const unsigned char *)val,
           raw + AUTH_NONCE, AUTH_TAG, raw + AUTH_NONCE + vlen);
  }
  mbedtls_gcm_free(&g);
  size_t plen = strlen(AUTH_ENC_PREFIX), olen = 0;
  if (rc == 0 && outn > plen) {
    memcpy(out, AUTH_ENC_PREFIX, plen);
    rc = mbedtls_base64_encode((unsigned char *)out + plen, outn - plen, &olen,
                               raw, AUTH_NONCE + vlen + AUTH_TAG);
  } else rc = -1;
  mbedtls_platform_zeroize(raw, sizeof(raw));
  return rc == 0 ? 0 : -1;
}

/* Open b64 (after the prefix) for record rec into out. -> 0, or -1 when it
 * does not authenticate. */
static int unseal(const unsigned char key[AUTH_MKEY], const char *rec, const char *b64,
                  char *out, size_t outn) {
  unsigned char raw[AUTH_NONCE + AUTH_VALUE_MAX + AUTH_TAG];
  size_t rlen = 0;
  if (mbedtls_base64_decode(raw, sizeof(raw), &rlen, (const unsigned char *)b64, strlen(b64)) != 0
      || rlen < AUTH_NONCE + AUTH_TAG) return -1;
  size_t clen = rlen - AUTH_NONCE - AUTH_TAG;
  if (clen >= outn) return -1;
  char aad[128];
  record_aad(rec, aad, sizeof(aad));
  mbedtls_gcm_context g;
  mbedtls_gcm_init(&g);
  int rc = mbedtls_gcm_setkey(&g, MBEDTLS_CIPHER_ID_AES, key, AUTH_MKEY * 8);
  if (rc == 0) {
    rc = mbedtls_gcm_auth_decrypt(&g, clen, raw, AUTH_NONCE,
           (const unsigned char *)aad, strlen(aad), raw + AUTH_NONCE + clen, AUTH_TAG,
           raw + AUTH_NONCE, (unsigned char *)out);
  }
  mbedtls_gcm_free(&g);
  mbedtls_platform_zeroize(raw, sizeof(raw));
  if (rc != 0) { mbedtls_platform_zeroize(out, outn); return -1; }
  out[clen] = '\0';
  /* A value is one line with no NUL; anything else did not come from seal(). */
  if (strlen(out) != clen || strpbrk(out, "\r\n")) { mbedtls_platform_zeroize(out, outn); return -1; }
  return 0;
}

/* What rec already has in the file, when that opens to this very value: the
 * old text is copied, never rebuilt from its nonce, so no nonce can ever meet
 * a second plaintext. -> 0, or -1 when the value has to be sealed afresh. */
static int keep_sealed(FILE *old, const unsigned char key[AUTH_MKEY], const char *rec,
                       const char *val, char *out, size_t outn) {
  if (!old) return -1;
  static char line[AUTH_SEALED_MAX + 256];
  static char clear[AUTH_VALUE_MAX];
  size_t rl = strlen(rec), pl = strlen(AUTH_ENC_PREFIX);
  int rc = -1;
  rewind(old);
  while (fgets(line, sizeof(line), old)) {
    char *nl = strpbrk(line, "\r\n");
    if (nl) *nl = '\0';
    if (strncmp(line, rec, rl) != 0 || line[rl] != '=') continue;
    rc = -1;                                   /* the last line of a name counts, as in auth_load */
    const char *v = line + rl + 1;
    if (strncmp(v, AUTH_ENC_PREFIX, pl) != 0 || unseal(key, rec, v + pl, clear, sizeof(clear)) != 0) continue;
    if (strcmp(clear, val) == 0 && strlen(v) < outn) { snprintf(out, outn, "%s", v); rc = 0; }
    mbedtls_platform_zeroize(clear, sizeof(clear));
  }
  mbedtls_platform_zeroize(line, sizeof(line));
  return rc;
}
#endif /* AUTH_CRYPTO */

static void auth_load(void) {
  auth_path();
  BOG_ASSERT(g_path[0] != '\0', "the credential path was never resolved");
  double mt = -1; int64_t sz = -1;
  int exists = auth_stat(&mt, &sz);
  /* Unchanged since we read it: the copy in memory is current. A locked store
   * is always re-read, so restoring the key file unlocks it without a restart. */
  if (g_loaded && !g_locked && mt == g_file_mtime && sz == g_file_size) return;
  g_loaded = 1;
  g_file_mtime = exists ? mt : -1;
  g_file_size = exists ? sz : -1;
  auth_reset();
  g_store_mode = STORE_LEGACY;
  g_keystore[0] = '\0';
  g_locked = 0; g_lock_reason[0] = '\0';
  g_sealed_records = g_plain_records = 0;
  if (!exists) return;
  FILE *f = fopen(g_path, "rb");
  if (!f) return;
  /* Static: a sealed line is longer than the old buffer, and this runs under
   * the lock, so one buffer is never shared by two loads. */
  static char line[AUTH_SEALED_MAX + 256];
  static char clear[AUTH_VALUE_MAX];
  /* Pass 1: the store's mode and key store, wherever their lines are. */
  while (fgets(line, sizeof(line), f)) {
    char *nl = strpbrk(line, "\r\n");
    if (nl) *nl = '\0';
    char *eq = strchr(line, '=');
    if (!eq) continue;
    *eq = '\0';
    if (strcmp(line, "store") == 0 || strcmp(line, "keystore") == 0) set_field(line, eq + 1);
    else if (strncmp(eq + 1, AUTH_ENC_PREFIX, strlen(AUTH_ENC_PREFIX)) == 0) g_sealed_records++;
  }
#if defined(AUTH_CRYPTO)
  unsigned char key[AUTH_MKEY];
  int have_key = 0;
  if (g_sealed_records > 0) {
    char err[400];
    if (master_key(key, 0, err, sizeof(err)) == 0) have_key = 1;
    else lock_store(err);
  }
#else
  if (g_sealed_records > 0)
    lock_store("the file holds sealed values and this build has no AES-GCM");
#endif
  /* Pass 2: the records. */
  rewind(f);
  while (fgets(line, sizeof(line), f)) {
    char *nl = strpbrk(line, "\r\n");
    if (nl) *nl = '\0';
    char *eq = strchr(line, '=');
    if (!eq) continue;
    *eq = '\0';
    const char *v = eq + 1;
    if (strcmp(line, "store") == 0 || strcmp(line, "keystore") == 0) continue;
    if (strncmp(v, AUTH_ENC_PREFIX, strlen(AUTH_ENC_PREFIX)) == 0) {
#if defined(AUTH_CRYPTO)
      if (!have_key) continue;
      if (unseal(key, line, v + strlen(AUTH_ENC_PREFIX), clear, sizeof(clear)) != 0) {
        char why[400];
        snprintf(why, sizeof(why), "the sealed value for %.64s does not open with this key"
                 " (wrong key, edited file, or a value moved between records)", line);
        lock_store(why);
        continue;
      }
      set_field(line, clear);
      note_rev(line, v + strlen(AUTH_ENC_PREFIX));
      mbedtls_platform_zeroize(clear, sizeof(clear));
#endif
      continue;
    }
    if (is_secret_record(line) && *v) g_plain_records++;
    set_field(line, v);
    note_rev(line, "");
  }
#if defined(AUTH_CRYPTO)
  if (have_key) mbedtls_platform_zeroize(key, sizeof(key));
  mbedtls_platform_zeroize(line, sizeof(line));
#endif
  fclose(f);
  if (g_locked) wipe_secrets();
}

/* -> 0, or -1 with the reason in g_save_err (nothing is written then). */
static int auth_save(void) {
  g_save_err[0] = '\0';
  auth_path();
  if (g_locked) {
    snprintf(g_save_err, sizeof(g_save_err), "the credential store is locked: %s", g_lock_reason);
    return -1;
  }
  /* Create the directory first; 0700 so the file below is not merely 0600 in a
   * directory anyone can list. */
  char dir[4096];
  snprintf(dir, sizeof(dir), "%s", g_path);
  char *slash = strrchr(dir, '/');
  if (slash) {
    *slash = '\0';
    /* mkdir -p, not a single mkdir: ~/.local/share/boggart has two components
     * that may both be missing on a new account. */
    boggart_mkdir_p(dir);
  }
#if defined(AUTH_CRYPTO)
  /* Sealing is the default for every file this build writes, legacy ones
   * included -- that is the migration. Only an explicit plaintext choice
   * stays plaintext. */
  int sealed = g_store_mode != STORE_PLAINTEXT;
  unsigned char key[AUTH_MKEY];
  if (sealed) {
    /* create: a missing key is safe to make here, because the store is not
     * locked -- every value it will write is in memory, in the clear. */
    char err[400];
    if (master_key(key, 1, err, sizeof(err)) != 0) {
      snprintf(g_save_err, sizeof(g_save_err), "cannot seal the credential store: %s", err);
      return -1;
    }
    g_store_mode = STORE_ENCRYPTED;
    if (!g_keystore[0]) snprintf(g_keystore, sizeof(g_keystore), "%s", keystore_name());
  }
  static char sbuf[AUTH_SEALED_MAX];
#endif
  /* Write a sibling temp file and rename it over the real one: a reader in
   * another process sees the old file or the new one, never half of either. */
  char tmp[4200];
  snprintf(tmp, sizeof(tmp), "%s.tmp.%d", g_path, (int)uv_os_getpid());
  FILE *f = fopen(tmp, "wb");
  if (!f) {
    snprintf(g_save_err, sizeof(g_save_err), "cannot write %s", tmp);
#if defined(AUTH_CRYPTO)
    if (sealed) mbedtls_platform_zeroize(key, sizeof(key));
#endif
    return -1;
  }
  int bad = 0;
#if defined(AUTH_CRYPTO)
  if (sealed) fprintf(f, "store=encrypted\nkeystore=%s\n", g_keystore);
  else fprintf(f, "store=plaintext\n");
  FILE *old = sealed ? fopen(g_path, "rb") : NULL;
#endif
  char rec[AUTH_SECRET_NAME_MAX + 16];
  for (int pass = 0; pass < 2; pass++) {
    int count = pass == 0 ? AUTH_MAX_PROVIDERS : AUTH_MAX_SECRETS;
    for (int i = 0; i < count; i++) {
      const char *name = pass == 0 ? g_keys[i].name : g_secrets[i].name;
      const char *value = pass == 0 ? g_keys[i].value : g_secrets[i].value;
      if (!name[0] || !value[0]) continue;
      snprintf(rec, sizeof(rec), "%s%s", pass == 0 ? "key." : "secret.", name);
#if defined(AUTH_CRYPTO)
      if (sealed) {
        if (keep_sealed(old, key, rec, value, sbuf, sizeof(sbuf)) != 0
            && seal(key, rec, value, sbuf, sizeof(sbuf)) != 0) { bad = 1; continue; }
        fprintf(f, "%s=%s\n", rec, sbuf);
        note_rev(rec, sbuf + strlen(AUTH_ENC_PREFIX));
        continue;
      }
#endif
      fprintf(f, "%s=%s\n", rec, value);
      note_rev(rec, "");
    }
  }
  /* Team secrets: the team list is sealed with the value, so it is
   * authenticated with it. */
  {
    static char joined[AUTH_MAX];
    for (int i = 0; i < AUTH_MAX_TSECRETS; i++) {
      if (!g_tsecrets[i].name[0] || !g_tsecrets[i].value[0]) continue;
      snprintf(rec, sizeof(rec), "tsecret.%s", g_tsecrets[i].name);
      snprintf(joined, sizeof(joined), "%s|%s", g_tsecrets[i].teams, g_tsecrets[i].value);
#if defined(AUTH_CRYPTO)
      if (sealed) {
        if (keep_sealed(old, key, rec, joined, sbuf, sizeof(sbuf)) != 0
            && seal(key, rec, joined, sbuf, sizeof(sbuf)) != 0) { bad = 1; continue; }
        fprintf(f, "%s=%s\n", rec, sbuf);
        note_rev(rec, sbuf + strlen(AUTH_ENC_PREFIX));
        continue;
      }
#endif
      fprintf(f, "%s=%s\n", rec, joined);
      note_rev(rec, "");
    }
#if defined(AUTH_CRYPTO)
    mbedtls_platform_zeroize(joined, sizeof(joined));
#else
    memset(joined, 0, sizeof(joined));
#endif
  }
  for (int i = 0; i < AUTH_MAX_SKEYS; i++) {
    if (!g_skeys[i].name[0] || !g_skeys[i].value[0]) continue;
    char srec[80];
    snprintf(srec, sizeof(srec), "skey.%s", g_skeys[i].name);
#if defined(AUTH_CRYPTO)
    if (sealed) {
      if (seal(key, srec, g_skeys[i].value, sbuf, sizeof(sbuf)) != 0) bad = 1;
      else fprintf(f, "%s=%s\n", srec, sbuf);
      continue;
    }
#endif
    fprintf(f, "%s=%s\n", srec, g_skeys[i].value);
  }
#if defined(AUTH_CRYPTO)
  if (old) fclose(old);
  if (sealed) mbedtls_platform_zeroize(key, sizeof(key));
  mbedtls_platform_zeroize(sbuf, sizeof(sbuf));
#endif
  if (g_base_url[0]) fprintf(f, "base_url=%s\n", g_base_url);
  if (g_model[0])    fprintf(f, "model=%s\n", g_model);
  if (g_wire[0])     fprintf(f, "wire=%s\n", g_wire);
  if (fclose(f) != 0) bad = 1;
  /* Owner-only, always -- before the rename, so the key is never readable by
   * others even for an instant (the process umask is commonly 0644). */
  uv_fs_t req;
  uv_fs_chmod(NULL, &req, tmp, 0600, NULL);
  uv_fs_req_cleanup(&req);
  /* A value that failed to seal would be lost by the rename: keep the old file. */
  if (bad) {
    remove(tmp);
    snprintf(g_save_err, sizeof(g_save_err), "could not seal every value; the file is unchanged");
    return -1;
  }
  if (uv_fs_rename(NULL, &req, tmp, g_path, NULL) < 0) {
    uv_fs_req_cleanup(&req); remove(tmp);
    snprintf(g_save_err, sizeof(g_save_err), "cannot replace %s", g_path);
    return -1;
  }
  uv_fs_req_cleanup(&req);
  /* Our own write is not "someone else changed it". */
  double mt; int64_t sz;
  if (auth_stat(&mt, &sz)) { g_file_mtime = mt; g_file_size = sz; }
  int n = 0;
  for (int i = 0; i < AUTH_MAX_PROVIDERS; i++) if (g_keys[i].name[0] && g_keys[i].value[0]) n++;
  for (int i = 0; i < AUTH_MAX_SECRETS; i++) if (g_secrets[i].name[0] && g_secrets[i].value[0]) n++;
  for (int i = 0; i < AUTH_MAX_TSECRETS; i++) if (g_tsecrets[i].name[0] && g_tsecrets[i].value[0]) n++;
  for (int i = 0; i < AUTH_MAX_SKEYS; i++) if (g_skeys[i].name[0] && g_skeys[i].value[0]) n++;
#if defined(AUTH_CRYPTO)
  g_sealed_records = sealed ? n : 0;
  g_plain_records = sealed ? 0 : n;
#else
  g_sealed_records = 0;
  g_plain_records = n;
#endif
  return 0;
}

/* ---- used by lhttp.c ------------------------------------------------------ */

/* Returns the credential header line for an outgoing request, or NULL when
 * there is no key. The buffer is static and overwritten on each call; libcurl
 * copies header strings, so that is safe here and keeps the value from being
 * duplicated around the heap. */
/* <PROVIDER>_API_KEY, e.g. ANTHROPIC_API_KEY or DEEPSEEK_API_KEY.
 *
 * Scoped to the provider it names, which it was not before: the Anthropic
 * variable used to override the key for EVERY request, so exporting it and
 * pointing the endpoint at another vendor sent an Anthropic credential to that
 * vendor -- by configuration alone, with nothing on screen to say so. A
 * variable named for one company is a statement about that company. */
static const char *env_key_for(const char *provider) {
  char var[AUTH_NAME_MAX + 16];
  snprintf(var, sizeof(var), "%s_API_KEY", provider);
  for (char *p = var; *p; p++) {
    if (*p >= 'a' && *p <= 'z') *p = (char) (*p - 'a' + 'A');
  }
  const char *v = getenv(var);
  return (v && *v) ? v : NULL;
}

/* ---- the credential-slot registry ----------------------------------------
 *
 * A request names a destination (url) and, when it is routed, the credential
 * SLOT to use. Those two must agree, and the agreement cannot be decided by the
 * caller: the Lua that assembles a request is rewritable, so "use the anthropic
 * key, and by the way send it to evil.example.com" has to be refusable
 * somewhere the caller cannot reach.
 *
 * That somewhere is the `providers` table -- the same rows lua/catalog.lua
 * imports and the user can inspect. A (host, slot) pair is honoured only if
 * some provider row registers that slot for that host. Otherwise the request
 * goes out with NO credential rather than the wrong one.
 *
 * The honest limit, because overclaiming here would be worse than not doing it:
 * this stops a routing MISTAKE and a single confused request from taking a key
 * somewhere it does not belong, and it makes the mapping auditable -- a durable
 * row you can read rather than an argument on one call. It is not a defence
 * against an agent determined to INSERT a provider row first; that path is
 * gated by tool permissions (lua/perm.lua), which is where a write to the store
 * should be gated. Defence in depth, not a wall.
 */
/* This thread's own store connection, borrowed from its Lua state and never
 * closed here. One per thread, because a connection must not be used by two
 * threads (SQLITE_THREADSAFE=2) and because its owner closes it: an agent's
 * turn runs on a worker with a store of its own, and one pointer for the whole
 * process was left on the connection of whichever worker opened last, in use
 * by the others and freed when that worker ended. */
static BOG_TLS sqlite3 *g_store;
/* Where the store is, for a thread that has none open: it reads the registry
 * through a connection of its own for that one question. Under g_mu; set by
 * the first thread to bind, and changed only by it. */
static char *g_store_path;
static uv_thread_t g_store_path_by;

/* The registry to ask: this thread's connection, or one opened for the
 * question, which the caller closes (*opened). NULL when no store was ever
 * bound, or it cannot be opened. */
static sqlite3 *registry(sqlite3 **opened) {
  *opened = NULL;
  if (g_store) return g_store;
  if (!g_store_path) return NULL;
  sqlite3 *h = NULL;
  if (sqlite3_open_v2(g_store_path, &h, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
    sqlite3_close(h);
    return NULL;
  }
  sqlite3_busy_timeout(h, 1000);
  *opened = h;
  return h;
}

/* A connection is about to be closed, on the thread that owns it (src/ldb.c). */
void boggart_auth_store_closing(sqlite3 *h) { if (g_store == h) g_store = NULL; }

/* The host part of a URL, lowercased, without scheme, port or path. */
static void host_of(const char *url, char *out, size_t n) {
  out[0] = '\0';
  if (!url || !*url) return;
  const char *h = strstr(url, "://");
  h = h ? h + 3 : url;
  size_t len = strcspn(h, ":/");
  if (len == 0) return;
  if (len >= n) len = n - 1;
  memcpy(out, h, len);
  out[len] = '\0';
  for (char *p = out; *p; p++) {
    if (*p >= 'A' && *p <= 'Z') *p = (char) (*p - 'A' + 'a');
  }
}

/* Is `slot` registered for `host` by some provider row? With no store bound
 * (early startup, a test with no DB) the answer is "yes" -- the registry is an
 * additional check, and its absence must not break a configuration that worked
 * before the catalog existed. */
static int slot_registered_for_host(const char *slot, const char *host) {
  if (!slot || !*slot || !host || !*host) return 1;
  sqlite3 *opened, *db = registry(&opened);
  if (!db) return 1;
  sqlite3_stmt *st = NULL;
  const char *sql = "SELECT url FROM providers WHERE key_slot = ?";
  if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) != SQLITE_OK) { sqlite3_close(opened); return 1; }
  sqlite3_bind_text(st, 1, slot, -1, SQLITE_TRANSIENT);
  int found = 0, any = 0;
  while (sqlite3_step(st) == SQLITE_ROW) {
    const char *u = (const char *)sqlite3_column_text(st, 0);
    any = 1;
    char h[256];
    host_of(u, h, sizeof(h));
    if (h[0] && strcmp(h, host) == 0) { found = 1; break; }
  }
  sqlite3_finalize(st);
  sqlite3_close(opened);
  /* A slot nothing registers is not yet catalogued -- treat it as the caller's
   * own arrangement rather than refusing a setup the catalog has no opinion on.
   * A slot that IS registered, for other hosts only, is a genuine mismatch. */
  return any ? found : 1;
}

/* ANTHROPIC_API_KEY for an endpoint named by hand, or NULL (BMUX-316).
 *
 * provider_of() names a provider after the host, so a server set with
 * ANTHROPIC_BASE_URL=http://host.docker.internal:8080 was the provider
 * "docker" and the ANTHROPIC_API_KEY exported beside it was ignored. Both
 * variables name the Anthropic wire, so the key applies there, and only there:
 *   - the request goes to that very endpoint (url NULL: the configured one),
 *     over the anthropic wire;
 *   - the endpoint comes from the environment, not from a stored base_url;
 *   - no provider in the registry has that host or that name. Without a
 *     registry to ask, or with an empty one, nobody can say it is not another
 *     vendor, so nothing is sent.
 * A loopback or numeric address stays "local" and keeps LOCAL_API_KEY. */
static const char *named_endpoint_key(const char *provider, const char *url, const char *wire) {
  const char *base = getenv("ANTHROPIC_BASE_URL");
  if (!base || !*base) return NULL;
  char p[AUTH_NAME_MAX];
  provider_of(base, p, sizeof(p));
  if (strcmp(p, provider) != 0 || strcmp(p, "local") == 0) return NULL;
  if (url && *url) {
    size_t n = strlen(base);
    while (n > 0 && base[n - 1] == '/') n--;
    if (strncmp(url, base, n) != 0) return NULL;
    if (url[n] != '\0' && url[n] != '/' && url[n] != '?') return NULL;
  }
  if (!wire || !*wire) wire = getenv("ANTHROPIC_WIRE");
  if (!wire || !*wire) wire = g_wire;
  if (wire && *wire && strcmp(wire, "anthropic") != 0) return NULL;

  char host[256];
  host_of(base, host, sizeof(host));
  sqlite3 *opened, *db = registry(&opened);
  if (!db) return NULL;
  sqlite3_stmt *st = NULL;
  if (sqlite3_prepare_v2(db, "SELECT name, key_slot, url FROM providers", -1, &st, NULL) != SQLITE_OK) {
    sqlite3_close(opened);
    return NULL;
  }
  int rows = 0, known = 0, rc;
  while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
    rows++;
    const char *name = (const char *)sqlite3_column_text(st, 0);
    const char *slot = (const char *)sqlite3_column_text(st, 1);
    const char *u = (const char *)sqlite3_column_text(st, 2);
    char h[256], rp[AUTH_NAME_MAX];
    host_of(u, h, sizeof(h));
    provider_of(u, rp, sizeof(rp));
    if ((name && strcmp(name, provider) == 0) || (slot && strcmp(slot, provider) == 0)
        || (h[0] && (strcmp(h, host) == 0 || strcmp(rp, provider) == 0))) { known = 1; break; }
  }
  sqlite3_finalize(st);
  sqlite3_close(opened);
  if (known || rows == 0 || rc != SQLITE_DONE) return NULL;
  return env_key_for("anthropic");
}

/* auth.slot_allowed(url, slot) -> bool
 *
 * The registry check on its own, with no credential involved: may this slot's
 * key be sent to this host? Exposed because a security property nothing can
 * observe is a security property nothing can test -- and because `doctor` and
 * the model picker want to say "that endpoint is not registered for that key"
 * before a request fails. It reveals nothing: the answer is a yes/no about
 * configuration, and the key is not read to produce it. */
static int l_slot_allowed(lua_State *L) {
  const char *url = luaL_optstring(L, 1, NULL);
  const char *slot = luaL_optstring(L, 2, NULL);
  char host[256];
  host_of(url, host, sizeof(host));
  AUTH_LOCK();
  int allowed = slot_registered_for_host(slot, host);
  AUTH_UNLOCK();
  lua_pushboolean(L, allowed);
  return 1;
}

/* auth.bind_store(db) -- hand C this thread's store so the registry can be
 * consulted. Called from lua/store.lua on open, in the main state and in every
 * worker that opens the store. */
static int l_bind_store(lua_State *L) {
  sqlite3 *h = lua_isnoneornil(L, 1) ? NULL : boggart_db_handle(L, 1);
  const char *file = h ? sqlite3_db_filename(h, "main") : NULL;
  uv_thread_t self = uv_thread_self();
  AUTH_LOCK();
  g_store = h;
  if (!g_store_path || uv_thread_equal(&self, &g_store_path_by)) {
    free(g_store_path);
    g_store_path = file && *file ? strdup(file) : NULL;   /* none for a store in memory */
    g_store_path_by = self;
  }
  AUTH_UNLOCK();
  lua_pushboolean(L, 1);
  return 1;
}

/* The header line that carries `key`, shaped for the wire/style. Shared by
 * the store/env lookup and by a credential a provider supplied for one
 * request, so both shape the header the same way. */
static const char *format_header(const char *key, const char *wire,
                                 const char *style) {
  if (!key || !*key) return NULL;
  /* A key with CR/LF in it would end the header line and start another:
   * refuse it rather than let a provider smuggle a header in. */
  if (strpbrk(key, "\r\n") || strlen(key) >= AUTH_VALUE_MAX) return NULL;
  /* Room for "authorization: Basic " and the base64 of a key with ':' added.
   * A sealed secret can be a provider's credential, so its limit applies. */
  static BOG_TLS char hdr[(AUTH_VALUE_MAX + 2) / 3 * 4 + 96];
  /* OpenAI-shaped wires (chat-completions and the Responses API) authenticate
   * with a Bearer token; Anthropic uses x-api-key. A wire named by the request
   * wins; otherwise the env override, then the stored value -- matching
   * auth.wire()'s precedence. */
  /* An explicit style wins. It has to be separate from the wire because the
   * two genuinely come apart: Z.ai speaks the Anthropic wire and authenticates
   * with a Bearer token, which no wire-derived rule can express. */
  if (style && *style) {
    if (strcmp(style, "bearer") == 0) {
      snprintf(hdr, sizeof(hdr), "authorization: Bearer %s", key);
    } else if (strcmp(style, "basic") == 0) {
      /* HTTP Basic (RFC 7617): the stored value is "user:password". A value
       * without a ':' is a bare API key used as the user name with an empty
       * password, the way several payment and email APIs take theirs. */
      static const char b64[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
      size_t kl = strlen(key);
      int colon = strchr(key, ':') != NULL;
      size_t n = kl + (colon ? 0 : 1);
      size_t o = (size_t)snprintf(hdr, sizeof(hdr), "authorization: Basic ");
      for (size_t i = 0; i < n; i += 3) {
        unsigned char c[3];
        for (size_t k = 0; k < 3; k++)
          c[k] = (i + k < kl) ? (unsigned char)key[i + k] : (i + k == kl && !colon) ? ':' : 0;
        size_t have = n - i < 3 ? n - i : 3;
        hdr[o++] = b64[c[0] >> 2];
        hdr[o++] = b64[((c[0] & 3) << 4) | (c[1] >> 4)];
        hdr[o++] = have > 1 ? b64[((c[1] & 15) << 2) | (c[2] >> 6)] : '=';
        hdr[o++] = have > 2 ? b64[c[2] & 63] : '=';
      }
      hdr[o] = 0;
    } else if (strcmp(style, "xi-api-key") == 0) {
      /* ElevenLabs (lua/speak.lua) names its key header after itself. */
      snprintf(hdr, sizeof(hdr), "xi-api-key: %s", key);
    } else if (strncmp(style, "header:", 7) == 0) {
      /* A service with its own header name (a search API's
       * X-Subscription-Token, lua/web.lua). The name comes from Lua, so it is
       * held to header-token characters: no ':' or CR/LF to smuggle a second
       * header in next to the key. */
      const char *name = style + 7;
      size_t n = strlen(name);
      if (n == 0 || n > 64) return NULL;
      for (size_t i = 0; i < n; i++) {
        char c = name[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
              || c == '-' || c == '_')) return NULL;
      }
      snprintf(hdr, sizeof(hdr), "%s: %s", name, key);
    } else {
      snprintf(hdr, sizeof(hdr), "x-api-key: %s", key);
    }
    return hdr;
  }
  if (!wire || !*wire) wire = getenv("ANTHROPIC_WIRE");
  if (!wire || !*wire) wire = g_wire;
  if (wire && (strcmp(wire, "openai") == 0 || strcmp(wire, "responses") == 0)) {
    snprintf(hdr, sizeof(hdr), "authorization: Bearer %s", key);
  } else {
    snprintf(hdr, sizeof(hdr), "x-api-key: %s", key);
  }
  return hdr;
}

/* The credential for the endpoint a request is ACTUALLY going to.
 *
 * The single-endpoint version of this derived the provider from the globally
 * configured base URL, which is fine while there is one endpoint and wrong the
 * moment there is more than one: a fleet with a local model on one port and a
 * cloud model on another would have sent one provider's key to the other's
 * host. This file already warned about exactly that -- "a stored provider can
 * disagree with the URL the request is actually going to, and that disagreement
 * is invisible at exactly the moment it matters" -- so routing per request is
 * the correctness fix and the per-agent-model feature at once.
 *
 * `url` and `wire` are the request's own; either may be NULL, in which case the
 * globally configured value stands in. The key itself never crosses into Lua:
 * Lua names a destination, C picks the credential for it. */
static const char *header_for_locked(const char *url, const char *wire,
                                     const char *slot, const char *style);
const char *boggart_auth_header_for(const char *url, const char *wire,
                                    const char *slot, const char *style) {
  AUTH_LOCK();
  const char *h = header_for_locked(url, wire, slot, style);
  AUTH_UNLOCK();
  return h;
}

static const char *header_for_locked(const char *url, const char *wire,
                                     const char *slot, const char *style) {
  auth_load();
  char pbuf[AUTH_NAME_MAX];
  const char *provider;
  if (slot && *slot) {
    /* A routed request names its slot. Honour it only if the registry agrees
     * this slot belongs with this host; otherwise send nothing. */
    char host[256];
    host_of(url, host, sizeof(host));
    if (!slot_registered_for_host(slot, host)) return NULL;
    provider = slot;
  } else if (url && *url) {
    provider_of(url, pbuf, sizeof(pbuf));
    provider = pbuf;
  } else {
    provider = boggart_auth_provider();
  }
  const char *env = env_key_for(provider);
  const char *stored = key_slot(provider, 0);
  const char *key = env ? env : ((stored && stored[0]) ? stored : NULL);
  if (!key && !(slot && *slot)) key = named_endpoint_key(provider, url, wire);
  if (!key) return NULL;
  return format_header(key, wire, style);
}

/* A credential a provider supplied for ONE request (lua/credentials.lua):
 * either the key itself, or the NAME of a sealed secret in this store, read
 * here so its value still never enters Lua. Neither the slot registry nor
 * <PROVIDER>_API_KEY nor the stored key is consulted: the provider has already
 * decided, and an exclusive provider must not be second-guessed by the
 * environment. NULL when the secret does not exist or the key is unusable.
 *
 * `account` is not NULL for a provider account's key: "" for a principal's own,
 * else the teams of the principal asking, which must meet the shared key's.
 * `slot` is then the provider, and as with a stored key its hosts are the
 * registry's: a route somebody wrote does not take the key anywhere else. */
static int account_goes_to(const char *secret, const char *slot, const char *url) {
  if (!slot || !*slot || !url || !*url) return 0;
  const char *p = secret + 17;
  for (const char *s = slot; *s; s++, p++) {
    int c = (unsigned char)*s;
    if (*p != (isalnum(c) ? toupper(c) : '_')) return 0;
  }
  char host[256];
  host_of(url, host, sizeof(host));
  return *p == '_' && slot_registered_for_host(slot, host);
}
const char *boggart_auth_header_with(const char *key, const char *secret, const char *account,
                                     const char *url, const char *slot,
                                     const char *wire, const char *style) {
  AUTH_LOCK();
  const char *h = NULL;
  if (secret && *secret) {
    if (secret_name_ok(secret) && account_name(secret) == (account != NULL)
        && (!account || account_goes_to(secret, slot, url))) {
      auth_load();
      const char *v = NULL;
      if (account && *account) {
        int i = tsecret_index(secret, 0);
        if (i >= 0 && teams_meet(g_tsecrets[i].teams, account)) v = g_tsecrets[i].value;
      } else v = secret_slot(secret, 0);
      if (v && v[0]) h = format_header(v, wire, style);
    }
  } else {
    h = format_header(key, wire, style);
  }
  AUTH_UNLOCK();
  return h;
}

/* The credential VALUE for one request, for a service that takes it in the
 * query string rather than a header (src/lhttp.c `auth_query`). Chosen the
 * way a header would be: the key the caller supplied, a sealed secret by
 * name, or a key slot -- the slot only when the registry binds it to the
 * request's host. Copied into out (the caller wipes it); -> 1, or 0 when
 * there is no usable credential. Lua never receives the value. */
int boggart_auth_value(const char *key, const char *secret, const char *url,
                       const char *slot, char *out, size_t n) {
  if (!out || n == 0) return 0;
  out[0] = '\0';
  const char *v = NULL;
  AUTH_LOCK();
  if (secret && *secret) {
    if (secret_name_ok(secret) && !account_name(secret)) { auth_load(); v = secret_slot(secret, 0); }
  } else if (key && *key) {
    v = key;
  } else if (slot && *slot) {
    char host[256];
    host_of(url, host, sizeof(host));
    auth_load();
    if (slot_registered_for_host(slot, host)) {
      const char *env = env_key_for(slot);
      const char *stored = key_slot(slot, 0);
      v = env ? env : ((stored && stored[0]) ? stored : NULL);
    }
  }
  int ok = v && v[0] && strlen(v) < n && !strpbrk(v, "\r\n");
  if (ok) snprintf(out, n, "%s", v);
  AUTH_UNLOCK();
  return ok;
}

/* The configured endpoint's credential -- the old behaviour, unchanged, for
 * every caller that is not routing a specific request. */
const char *boggart_auth_header(void) {
  return boggart_auth_header_for(NULL, NULL, NULL, NULL);
}

/* ---- Lua surface ---------------------------------------------------------- */

/* auth.set(kind, value) -> true | nil, err */
static int l_set(lua_State *L) {
  const char *k = luaL_checkstring(L, 1);
  const char *v = luaL_checkstring(L, 2);
  /* auth.set("api_key", v, provider): store a key for a provider you are not
   * currently pointed at, which a catalog of a dozen vendors makes routine.
   * Without the third argument this is exactly as it was: the current one. */
  const char *slot = luaL_optstring(L, 3, NULL);
  if (strcmp(k, "api_key") != 0 && strcmp(k, "base_url") != 0 && strcmp(k, "model") != 0
      && strcmp(k, "wire") != 0) {
    lua_pushnil(L);
    lua_pushfstring(L, "unknown setting: %s", k);
    return 2;
  }
  int full = 0;
  AUTH_LOCK();
  g_loaded = 0;   /* a write starts from the file as it is NOW, not as we last saw it */
  auth_load();
  if (slot && *slot && strcmp(k, "api_key") == 0) {
    char *dst = key_slot(slot, 1);
    if (!dst) full = 1;
    else snprintf(dst, AUTH_MAX, "%s", v);
  } else {
    set_field(k, v);
  }
  char err[sizeof(g_save_err)];
  err[0] = '\0';
  if (!full && auth_save() != 0) snprintf(err, sizeof(err), "%s", g_save_err);
  AUTH_UNLOCK();
  if (full) {
    lua_pushnil(L);
    lua_pushliteral(L, "no free credential slot");
    return 2;
  }
  if (err[0]) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  lua_pushboolean(L, 1);
  return 1;
}

/* auth.clear(kind?) -> true | nil, err. No argument clears everything --
 * including on a locked store, where it is the way out: nothing sealed
 * survives it, so a new key orphans nothing. Clearing one field of a locked
 * store is refused like any other write. */
static int l_clear(lua_State *L) {
  const char *k = luaL_optstring(L, 1, NULL);
  AUTH_LOCK();
  g_loaded = 0;   /* as l_set: never write back a stale copy */
  auth_load();
  if (!k) {
    /* Everything, every provider. */
    for (int i = 0; i < AUTH_MAX_PROVIDERS; i++) {
      g_keys[i].name[0] = g_keys[i].value[0] = '\0';
    }
    for (int i = 0; i < AUTH_MAX_SECRETS; i++) {
      g_secrets[i].name[0] = g_secrets[i].value[0] = '\0';
    }
    g_base_url[0] = g_model[0] = g_wire[0] = '\0';
    g_locked = 0;
    g_lock_reason[0] = '\0';
  }
  else set_field(k, "");
  char err[sizeof(g_save_err)];
  err[0] = '\0';
  if (auth_save() != 0) snprintf(err, sizeof(err), "%s", g_save_err);
  AUTH_UNLOCK();
  if (err[0]) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  lua_pushboolean(L, 1);
  return 1;
}

/* auth.has_key() -> bool. Whether a key exists, from either source. Lua needs
 * this to decide between "use the key" and "fall back to the CLI"; it does not
 * need the key itself. */
/* Load (or reload) under the lock, so a default derived from the configured
 * endpoint below reflects the file as it is now. */
static void ensure_loaded(void) { AUTH_LOCK(); auth_load(); AUTH_UNLOCK(); }

static int l_has_key(lua_State *L) {
  ensure_loaded();
  char prov[AUTH_NAME_MAX];
  snprintf(prov, sizeof(prov), "%s", luaL_optstring(L, 1, boggart_auth_provider()));
  AUTH_LOCK();
  auth_load();
  /* auth.has_key([provider]).
   *
   * For the provider the endpoint points at, not "any key anywhere": having an
   * Anthropic key configured says nothing about whether a request to DeepSeek
   * will be authenticated. The optional argument -- the same one l_masked has
   * always taken -- asks about a specific one instead, which is what a catalog
   * of a dozen providers needs in order to say which are actually usable.
   * Without it this silently answered for the CURRENT provider whatever was
   * asked, so "is the xai key set?" was really "is the anthropic key set?". */
  const char *stored = key_slot(prov, 0);
  int has = env_key_for(prov) != NULL || (stored && stored[0]) || named_endpoint_key(prov, NULL, NULL) != NULL;
  AUTH_UNLOCK();
  lua_pushboolean(L, has);
  return 1;
}

/* auth.masked() -> string. For display only; never the value. */
static int l_masked(lua_State *L) {
  /* auth.masked([provider]) -> mask, source, provider. Defaults to the
   * provider in force, so a settings screen showing "the key" shows the one
   * that would actually be sent. */
  ensure_loaded();
  char provider[AUTH_NAME_MAX];
  snprintf(provider, sizeof(provider), "%s", luaL_optstring(L, 1, boggart_auth_provider()));
  char out[64];
  AUTH_LOCK();
  auth_load();
  const char *env = env_key_for(provider);
  const char *stored = key_slot(provider, 0);
  const char *key = env ? env : (stored ? stored : "");
  int named = 0;
  if (!key[0]) {
    const char *nk = named_endpoint_key(provider, NULL, NULL);
    if (nk) { key = env = nk; named = 1; }
  }
  size_t n = strlen(key);
  if (n > 12) snprintf(out, sizeof(out), "%.6s******%s", key, key + n - 4);
  else if (n > 0) snprintf(out, sizeof(out), "************");
  AUTH_UNLOCK();
  if (n == 0) {
    lua_pushstring(L, "(unset)");
    lua_pushnil(L);
    lua_pushstring(L, provider);
    return 3;
  }
  lua_pushstring(L, out);
  /* Name the variable, not just "environment": knowing WHICH one is winning is
   * the whole value of the answer when it is the wrong one. */
  if (env) {
    char var[AUTH_NAME_MAX + 16];
    snprintf(var, sizeof(var), "%s_API_KEY", named ? "anthropic" : provider);
    for (char *p = var; *p; p++) {
      if (*p >= 'a' && *p <= 'z') *p = (char) (*p - 'a' + 'A');
    }
    lua_pushstring(L, var);
  } else {
    lua_pushstring(L, "stored");
  }
  lua_pushstring(L, provider);
  return 3;
}

/* auth.provider([url]) -> the provider that url belongs to; without one, the
 * configured endpoint's. */
static int l_provider(lua_State *L) {
  char p[AUTH_NAME_MAX];
  const char *url = luaL_optstring(L, 1, NULL);
  if (url) {
    provider_of(url, p, sizeof(p));
    lua_pushstring(L, p);
    return 1;
  }
  AUTH_LOCK();
  auth_load();
  snprintf(p, sizeof(p), "%s", boggart_auth_provider());
  AUTH_UNLOCK();
  lua_pushstring(L, p);
  return 1;
}

/* A configured value copied out under the lock (env override first). */
static int push_setting(lua_State *L, const char *envname, const char *field) {
  static BOG_TLS char v[AUTH_MAX];
  const char *env = envname ? getenv(envname) : NULL;
  if (env && *env) { lua_pushstring(L, env); return 1; }
  AUTH_LOCK();
  auth_load();
  snprintf(v, sizeof(v), "%s", field);
  AUTH_UNLOCK();
  if (v[0]) lua_pushstring(L, v); else lua_pushnil(L);
  return 1;
}

/* base_url and model are configuration, not secrets: readable. Environment
 * wins over the stored value, so a one-off override needs no undo. */
static int l_base_url(lua_State *L) { return push_setting(L, "ANTHROPIC_BASE_URL", g_base_url); }

static int l_model(lua_State *L) { return push_setting(L, NULL, g_model); }

/* auth.wire() -> "openai" | "anthropic" | nil. The wire protocol the endpoint
 * speaks; ANTHROPIC_WIRE overrides the stored value for a one-off. */
static int l_wire(lua_State *L) { return push_setting(L, "ANTHROPIC_WIRE", g_wire); }

static int l_path(lua_State *L) {
  char p[4096];
  AUTH_LOCK();
  auth_path();
  snprintf(p, sizeof(p), "%s", g_path);
  AUTH_UNLOCK();
  lua_pushstring(L, p);
  return 1;
}

/* ---- named secrets (BMUX-224) ------------------------------------------- */

/* For src/lmcp.c: copy the secret NAME into out. -> 1 when it exists and
 * fits, else 0 (out is then ""). */
int boggart_auth_secret(const char *name, char *out, size_t n) {
  if (n) out[0] = '\0';
  if (!secret_name_ok(name) || account_name(name) || n == 0) return 0;
  int found = 0;
  AUTH_LOCK();
  auth_load();
  const char *v = secret_slot(name, 0);
  if (v && v[0] && strlen(v) < n) { snprintf(out, n, "%s", v); found = 1; }
  AUTH_UNLOCK();
  return found;
}

/* Store (or, with vlen 0, clear) one named secret and save the file. -> 0, or
 * -1 with err filled. Shared by auth.set_secret and by src/lhttp.c, which
 * seals a token endpoint's answer here without the value entering Lua. */
int boggart_auth_put_secret(const char *name, const char *v, size_t vlen,
                            char *err, size_t errn) {
  if (errn) err[0] = '\0';
  if (!secret_name_ok(name)) {
    snprintf(err, errn, "a secret name is [A-Za-z_][A-Za-z0-9_]* (at most 63 characters)");
    return -1;
  }
  if (vlen >= BOGGART_SECRET_MAX || strlen(v) != vlen || strpbrk(v, "\r\n")) {
    snprintf(err, errn, "a secret value is one line of at most %d bytes", BOGGART_SECRET_MAX - 1);
    return -1;
  }
  int full = 0, rc = 0;
  AUTH_LOCK();
  g_loaded = 0;
  auth_load();
  if (vlen == 0) {
    for (int i = 0; i < AUTH_MAX_SECRETS; i++) {
      if (g_secrets[i].name[0] && strcmp(g_secrets[i].name, name) == 0)
        g_secrets[i].name[0] = g_secrets[i].value[0] = '\0';
    }
  } else {
    char *dst = secret_slot(name, 1);
    if (!dst) full = 1;
    else snprintf(dst, BOGGART_SECRET_MAX, "%s", v);
  }
  if (full) { snprintf(err, errn, "no free secret slot"); rc = -1; }
  /* not stored, so not used either: the next read takes the file's value */
  else if (auth_save() != 0) { snprintf(err, errn, "%s", g_save_err); rc = -1; g_loaded = 0; }
  AUTH_UNLOCK();
  return rc;
}

/* auth.set_secret(name, value) -> true | nil, err. An empty value clears. */
static int l_set_secret(lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  size_t vlen = 0;
  const char *v = luaL_checklstring(L, 2, &vlen);
  char err[sizeof(g_save_err) + 64];
  if (boggart_auth_put_secret(name, v, vlen, err, sizeof(err)) != 0) {
    lua_pushnil(L);
    lua_pushstring(L, err);
    return 2;
  }
  lua_pushboolean(L, 1);
  return 1;
}

/* auth.has_secret(name) -> bool */
static int l_has_secret(lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  int has = 0;
  if (secret_name_ok(name)) {
    AUTH_LOCK();
    auth_load();
    const char *v = secret_slot(name, 0);
    has = v && v[0];
    AUTH_UNLOCK();
  }
  lua_pushboolean(L, has);
  return 1;
}

/* auth.secret_names() -> { name, ... } sorted by slot; never a value. */
static int l_secret_names(lua_State *L) {
  char names[AUTH_MAX_SECRETS][AUTH_SECRET_NAME_MAX];
  int n = 0;
  AUTH_LOCK();
  auth_load();
  for (int i = 0; i < AUTH_MAX_SECRETS; i++) {
    if (g_secrets[i].name[0] && g_secrets[i].value[0]) {
      snprintf(names[n++], AUTH_SECRET_NAME_MAX, "%s", g_secrets[i].name);
    }
  }
  AUTH_UNLOCK();
  lua_createtable(L, n, 0);
  for (int i = 0; i < n; i++) { lua_pushstring(L, names[i]); lua_rawseti(L, -2, i + 1); }
  return 1;
}

/* ---- team secrets (BTEAM-75) ---------------------------------------------- */

/* For src/lmcp.c: the value of team secret `name` for a caller in
 * `member_teams` (comma-separated). -> 1 and the value in out when the teams
 * meet; 0 with out "" when they do not (a non-member gets nothing, not an
 * error that says what it missed); -1 when there is no such team secret. */
int boggart_auth_team_secret(const char *name, const char *member_teams, char *out, size_t n) {
  if (n) out[0] = '\0';
  if (!secret_name_ok(name) || account_name(name) || n == 0) return -1;
  int rc = -1;
  AUTH_LOCK();
  auth_load();
  int i = tsecret_index(name, 0);
  if (i >= 0 && g_tsecrets[i].value[0]) {
    rc = 0;
    if (teams_meet(g_tsecrets[i].teams, member_teams) && strlen(g_tsecrets[i].value) < n) {
      snprintf(out, n, "%s", g_tsecrets[i].value);
      rc = 1;
    }
  }
  AUTH_UNLOCK();
  return rc;
}

/* auth.set_team_secret(name, teams, value) -> true | nil, err. teams is a
 * comma-separated list of team names; an empty value clears the secret. */
static int l_set_team_secret(lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  const char *teams = luaL_checkstring(L, 2);
  size_t vlen = 0;
  const char *v = luaL_checklstring(L, 3, &vlen);
  const char *why = NULL;
  if (!secret_name_ok(name)) why = "a secret name is [A-Za-z_][A-Za-z0-9_]* (at most 63 characters)";
  else if (vlen > 0 && !teams_ok(teams)) why = "teams must be a comma-separated list of team names";
  else if (vlen + strlen(teams) + 2 >= AUTH_MAX || strlen(v) != vlen || strpbrk(v, "\r\n"))
    why = "a team secret value is one line that fits the store with its team list";
  if (why) { lua_pushnil(L); lua_pushstring(L, why); return 2; }
  char err[sizeof(g_save_err) + 64];
  err[0] = '\0';
  int full = 0, rc = 0;
  AUTH_LOCK();
  g_loaded = 0;
  auth_load();
  if (vlen == 0) {
    int i = tsecret_index(name, 0);
    if (i >= 0) memset(&g_tsecrets[i], 0, sizeof(g_tsecrets[i]));
  } else {
    int i = tsecret_index(name, 1);
    if (i < 0) full = 1;
    else {
      snprintf(g_tsecrets[i].teams, AUTH_TEAMS_MAX, "%s", teams);
      snprintf(g_tsecrets[i].value, AUTH_MAX, "%s", v);
    }
  }
  if (full) { snprintf(err, sizeof(err), "no free team secret slot"); rc = -1; }
  else if (auth_save() != 0) { snprintf(err, sizeof(err), "%s", g_save_err); rc = -1; g_loaded = 0; }
  AUTH_UNLOCK();
  if (rc != 0) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  lua_pushboolean(L, 1);
  return 1;
}

/* auth.team_secrets() -> { { name =, teams = "a,b" }, ... }; never a value. */
static int l_team_secrets(lua_State *L) {
  /* Copied out under the lock and pushed after it: a Lua allocation error
   * must not longjmp past the unlock. */
  char names[AUTH_MAX_TSECRETS][AUTH_SECRET_NAME_MAX];
  char teams[AUTH_MAX_TSECRETS][AUTH_TEAMS_MAX];
  int n = 0;
  AUTH_LOCK();
  auth_load();
  for (int i = 0; i < AUTH_MAX_TSECRETS; i++) {
    if (g_tsecrets[i].name[0] && g_tsecrets[i].value[0]) {
      snprintf(names[n], AUTH_SECRET_NAME_MAX, "%s", g_tsecrets[i].name);
      snprintf(teams[n], AUTH_TEAMS_MAX, "%s", g_tsecrets[i].teams);
      n++;
    }
  }
  AUTH_UNLOCK();
  lua_createtable(L, n, 0);
  for (int i = 0; i < n; i++) {
    lua_createtable(L, 0, 2);
    lua_pushstring(L, names[i]); lua_setfield(L, -2, "name");
    lua_pushstring(L, teams[i]); lua_setfield(L, -2, "teams");
    lua_rawseti(L, -2, i + 1);
  }
  return 1;
}

/* auth.has_team_secret(name) -> bool: does the store hold one, whoever may
 * use it. */
static int l_has_team_secret(lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  int has = 0;
  if (secret_name_ok(name)) {
    AUTH_LOCK();
    auth_load();
    int i = tsecret_index(name, 0);
    has = i >= 0 && g_tsecrets[i].value[0];
    AUTH_UNLOCK();
  }
  lua_pushboolean(L, has);
  return 1;
}

/* ---- the account behind an approval (BBONE-146) ----------------------------- */

/* The key approval ids are made with: the store's master key, so that an ask
 * parked over a restart still matches. While that key cannot be read it is one
 * this process makes up, and an ask then does not outlive the process. */
static int approval_key(unsigned char key[AUTH_MKEY]) {
#if defined(AUTH_CRYPTO)
  static unsigned char own[AUTH_MKEY];
  static int have = 0;
  char err[400];
  /* created here only where the first stored secret would create it anyway, and
   * never in a Keychain, which could put a prompt behind an ask */
  int create = !g_locked && g_sealed_records == 0 && strcmp(keystore_name(), "file") == 0;
  if (master_key(key, create, err, sizeof(err)) == 0) return 0;
  if (!have && uv_random(NULL, NULL, own, sizeof(own), 0, NULL) != 0) return -1;
  have = 1;
  memcpy(key, own, AUTH_MKEY);
#else
  memset(key, 0, AUTH_MKEY);   /* no key: this build keeps every value in the clear in the file */
#endif
  return 0;
}

/* auth.approval_id(text) -> 64 hex digits | nil, err. An id for the account
 * `text` describes (lua/mcphost.lua: a server's whole configuration, env and
 * headers included). It changes when the text does, and when a secret that a
 * ${NAME} in it stands for is replaced, which only this file can see: what goes
 * in for a secret is where it comes from and its revision (note_rev), not its
 * value. A plaintext value has no revision, so there the file's time and size
 * stand in, and any write to the file counts as a change.
 *
 * HMAC-SHA256 under a key no one can read from Lua: a plain digest of the text
 * would let whoever sees an id (it is kept with a waiting ask) try short or
 * common values against it. */
static void hash_str(bog_sha256 *h, const char *s) { bog_sha256_update(h, s, strlen(s) + 1); }
static int l_approval_id(lua_State *L) {
  size_t n = 0;
  const char *s = luaL_checklstring(L, 1, &n);
  unsigned char key[AUTH_MKEY], pad[64], d[32];
  char num[64], hex[65];
  bog_sha256 h;
  AUTH_LOCK();
  auth_load();
  int rc = approval_key(key);
  if (rc == 0) {
    memset(pad, 0x36, sizeof(pad));
    for (int i = 0; i < AUTH_MKEY; i++) pad[i] ^= key[i];
    bog_sha256_init(&h);
    bog_sha256_update(&h, pad, sizeof(pad));
    hash_str(&h, "boggart-approval/1");
    snprintf(num, sizeof(num), "%llu", (unsigned long long)n);
    hash_str(&h, num);
    bog_sha256_update(&h, s, n);
    /* the references expand_secrets (src/lmcp.c) would fill in, found the same
     * way: this user's own secret first, else a team's */
    for (size_t p = 0; p + 2 < n; p++) {
      if (s[p] != '$' || s[p + 1] != '{') continue;
      const char *end = memchr(s + p + 2, '}', n - p - 2);
      size_t nl = end ? (size_t)(end - (s + p + 2)) : 0;
      char name[AUTH_SECRET_NAME_MAX];
      if (nl == 0 || nl >= sizeof(name)) continue;
      memcpy(name, s + p + 2, nl); name[nl] = '\0';
      if (!secret_name_ok(name)) continue;
      const char *from = "absent", *rev = "-";
      int t = tsecret_index(name, 0);
      for (int i = 0; i < AUTH_MAX_SECRETS; i++) {
        if (g_secrets[i].value[0] && strcmp(g_secrets[i].name, name) == 0) { from = "own"; rev = g_secrets[i].rev; }
      }
      if (strcmp(from, "absent") == 0 && t >= 0 && g_tsecrets[t].value[0]) { from = "team"; rev = g_tsecrets[t].rev; }
      if (!rev[0]) {
        snprintf(num, sizeof(num), "%a/%lld", g_file_mtime, (long long)g_file_size);
        rev = num;
      }
      hash_str(&h, name); hash_str(&h, from); hash_str(&h, rev);
    }
    bog_sha256_final(&h, d);
    for (size_t i = 0; i < sizeof(pad); i++) pad[i] ^= 0x36 ^ 0x5c;
    bog_sha256_init(&h);
    bog_sha256_update(&h, pad, sizeof(pad));
    bog_sha256_update(&h, d, sizeof(d));
    bog_sha256_final(&h, d);
    for (int i = 0; i < 32; i++) snprintf(hex + 2 * i, 3, "%02x", d[i]);
  }
  AUTH_UNLOCK();
#if defined(AUTH_CRYPTO)
  mbedtls_platform_zeroize(key, sizeof(key));
  mbedtls_platform_zeroize(pad, sizeof(pad));
#endif
  if (rc != 0) { lua_pushnil(L); lua_pushliteral(L, "no system randomness"); return 2; }
  lua_pushlstring(L, hex, 64);
  return 1;
}

/* ---- signing keys (BTEAM-18) ----------------------------------------------- */

#if defined(AUTH_CRYPTO)
static int hex_decode(const char *h, unsigned char *out, size_t n) {
  if (!h || strlen(h) != 2 * n) return -1;
  for (size_t i = 0; i < n; i++) {
    int a = hexval(h[2 * i]), b = hexval(h[2 * i + 1]);
    if (a < 0 || b < 0) return -1;
    out[i] = (unsigned char)(a << 4 | b);
  }
  return 0;
}

static void hex_encode(const unsigned char *in, size_t n, char *out) {
  static const char *hx = "0123456789abcdef";
  for (size_t i = 0; i < n; i++) { out[2 * i] = hx[in[i] >> 4]; out[2 * i + 1] = hx[in[i] & 15]; }
  out[2 * n] = '\0';
}

static int sign_rng(void *ctx, unsigned char *buf, size_t n) {
  (void)ctx;
  return uv_random(NULL, NULL, buf, n, 0, NULL) == 0 ? 0 : -1;
}

/* The message a signature covers is hashed here, so Lua passes the bytes. */
static void sign_digest(const char *msg, size_t n, unsigned char d[32]) {
  mbedtls_sha256((const unsigned char *)msg, n, d, 0);
}

/* The private scalar of `name` -> d (and the public point -> pub, 65 bytes
 * uncompressed), creating and saving a key when create and there is none.
 * Called under the lock. -> 0, or -1 with err. */
static int skey_load(const char *name, int create, mbedtls_ecp_group *grp, mbedtls_mpi *d,
                     unsigned char pub[65], char *err, size_t errn) {
  auth_load();
  if (g_locked) { snprintf(err, errn, "the credential store is locked: %s", g_lock_reason); return -1; }
  int i = skey_index(name, 0);
  unsigned char raw[32];
  mbedtls_ecp_point Q;
  mbedtls_ecp_point_init(&Q);
  int rc = -1;
  if (i >= 0 && hex_decode(g_skeys[i].value, raw, sizeof(raw)) == 0) {
    if (mbedtls_mpi_read_binary(d, raw, sizeof(raw)) == 0
        && mbedtls_ecp_check_privkey(grp, d) == 0
        && mbedtls_ecp_mul(grp, &Q, d, &grp->G, sign_rng, NULL) == 0) rc = 0;
    else snprintf(err, errn, "the signing key for %s is damaged", name);
  } else if (!create) {
    snprintf(err, errn, "no signing key for %s", name);
  } else {
    i = skey_index(name, 1);
    if (i < 0) snprintf(err, errn, "no free signing key slot");
    else if (mbedtls_ecp_gen_keypair(grp, d, &Q, sign_rng, NULL) != 0
             || mbedtls_mpi_write_binary(d, raw, sizeof(raw)) != 0) {
      memset(&g_skeys[i], 0, sizeof(g_skeys[i]));
      snprintf(err, errn, "could not make a signing key");
    } else {
      hex_encode(raw, sizeof(raw), g_skeys[i].value);
      if (auth_save() != 0) {
        mbedtls_platform_zeroize(&g_skeys[i], sizeof(g_skeys[i]));
        snprintf(err, errn, "%s", g_save_err);
      } else rc = 0;
    }
  }
  mbedtls_platform_zeroize(raw, sizeof(raw));
  size_t olen = 0;
  if (rc == 0 && (mbedtls_ecp_point_write_binary(grp, &Q, MBEDTLS_ECP_PF_UNCOMPRESSED, &olen, pub, 65) != 0
                  || olen != 65)) {
    snprintf(err, errn, "could not write the public key");
    rc = -1;
  }
  mbedtls_ecp_point_free(&Q);
  return rc;
}
#endif

/* auth.signing_key(principal) -> public key hex (130 digits, uncompressed
 * P-256) | nil, err. Makes the principal's key on first use. */
static int l_signing_key(lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  if (!skey_name_ok(name)) { lua_pushnil(L); lua_pushstring(L, "not a principal id"); return 2; }
#if defined(AUTH_CRYPTO)
  char err[600] = "";
  char hex[131];
  unsigned char pub[65];
  mbedtls_ecp_group grp; mbedtls_mpi d;
  mbedtls_ecp_group_init(&grp); mbedtls_mpi_init(&d);
  int rc = mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1);
  AUTH_LOCK();
  if (rc == 0) rc = skey_load(name, 1, &grp, &d, pub, err, sizeof(err));
  else snprintf(err, sizeof(err), "P-256 is not in this build");
  AUTH_UNLOCK();
  mbedtls_mpi_free(&d); mbedtls_ecp_group_free(&grp);
  if (rc != 0) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  hex_encode(pub, sizeof(pub), hex);
  lua_pushstring(L, hex);
  return 1;
#else
  lua_pushnil(L);
  lua_pushstring(L, "this build has no ECDSA; packs cannot be signed here");
  return 2;
#endif
}

/* auth.sign(principal, message) -> signature hex (r||s, 128 digits) | nil,
 * err. Never makes a key: signing as someone who has none is a mistake. */
static int l_sign(lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  size_t mlen = 0;
  const char *msg = luaL_checklstring(L, 2, &mlen);
  if (!skey_name_ok(name)) { lua_pushnil(L); lua_pushstring(L, "not a principal id"); return 2; }
#if defined(AUTH_CRYPTO)
  char err[600] = "";
  unsigned char pub[65], digest[32], sig[64];
  sign_digest(msg, mlen, digest);
  mbedtls_ecp_group grp; mbedtls_mpi d, r, sv;
  mbedtls_ecp_group_init(&grp); mbedtls_mpi_init(&d); mbedtls_mpi_init(&r); mbedtls_mpi_init(&sv);
  int rc = mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1);
  AUTH_LOCK();
  if (rc == 0) rc = skey_load(name, 0, &grp, &d, pub, err, sizeof(err));
  AUTH_UNLOCK();
  if (rc == 0) {
    if (mbedtls_ecdsa_sign(&grp, &r, &sv, &d, digest, sizeof(digest), sign_rng, NULL) != 0
        || mbedtls_mpi_write_binary(&r, sig, 32) != 0 || mbedtls_mpi_write_binary(&sv, sig + 32, 32) != 0) {
      snprintf(err, sizeof(err), "signing failed");
      rc = -1;
    }
  } else if (!err[0]) snprintf(err, sizeof(err), "P-256 is not in this build");
  mbedtls_mpi_free(&d); mbedtls_mpi_free(&r); mbedtls_mpi_free(&sv); mbedtls_ecp_group_free(&grp);
  if (rc != 0) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  char hex[129];
  hex_encode(sig, sizeof(sig), hex);
  lua_pushstring(L, hex);
  return 1;
#else
  (void)msg;
  lua_pushnil(L);
  lua_pushstring(L, "this build has no ECDSA; packs cannot be signed here");
  return 2;
#endif
}

/* auth.verify(public_hex, message, signature_hex) -> bool [, why]. Needs no
 * store: anyone can check a signature. */
static int l_verify(lua_State *L) {
  const char *pubhex = luaL_checkstring(L, 1);
  size_t mlen = 0;
  const char *msg = luaL_checklstring(L, 2, &mlen);
  const char *sighex = luaL_checkstring(L, 3);
#if defined(AUTH_CRYPTO)
  unsigned char pub[65], sig[64], digest[32];
  if (hex_decode(pubhex, pub, sizeof(pub)) != 0) {
    lua_pushboolean(L, 0); lua_pushstring(L, "the public key is not 130 hex digits"); return 2;
  }
  if (hex_decode(sighex, sig, sizeof(sig)) != 0) {
    lua_pushboolean(L, 0); lua_pushstring(L, "the signature is not 128 hex digits"); return 2;
  }
  sign_digest(msg, mlen, digest);
  mbedtls_ecp_group grp; mbedtls_ecp_point Q; mbedtls_mpi r, sv;
  mbedtls_ecp_group_init(&grp); mbedtls_ecp_point_init(&Q); mbedtls_mpi_init(&r); mbedtls_mpi_init(&sv);
  int ok = mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1) == 0
    && mbedtls_ecp_point_read_binary(&grp, &Q, pub, sizeof(pub)) == 0
    && mbedtls_ecp_check_pubkey(&grp, &Q) == 0
    && mbedtls_mpi_read_binary(&r, sig, 32) == 0
    && mbedtls_mpi_read_binary(&sv, sig + 32, 32) == 0
    && mbedtls_ecdsa_verify(&grp, digest, sizeof(digest), &Q, &r, &sv) == 0;
  mbedtls_mpi_free(&r); mbedtls_mpi_free(&sv); mbedtls_ecp_point_free(&Q); mbedtls_ecp_group_free(&grp);
  lua_pushboolean(L, ok);
  if (!ok) { lua_pushstring(L, "the signature does not verify with this key"); return 2; }
  return 1;
#else
  (void)pubhex; (void)msg; (void)sighex; (void)mlen;
  lua_pushboolean(L, 0);
  lua_pushstring(L, "this build has no ECDSA; signatures cannot be checked here");
  return 2;
#endif
}

/* ---- team secrets between machines (BTEAM-75) ------------------------------
 *
 * A hub hands a member each team secret it may use, and the value must not
 * pass through Lua, the HTTP layer, or the member's disk in the clear. So the
 * hub seals it here, in C, to the member's box key, and the member opens it
 * here, straight into its own sealed store:
 *
 *   blob = eph_pub(65) || nonce(12) || AES-256-GCM(value) || tag(16), as hex
 *   key  = SHA-256("boggart-team-secret/1" || ECDH(eph, member) || eph_pub || member_pub)
 *   aad  = "boggart-team-secret/1:" name "|" teams
 *
 * ECDH P-256 with a fresh ephemeral key per blob, so two deliveries of one
 * value do not look alike and a blob opens only for the member it was made
 * for. The name and team list are bound as associated data: a hub (or a
 * man in the middle) cannot relabel a blob as another secret or widen its
 * teams. The box key is the principal's own P-256 key under the record
 * "box.<principal>", apart from its signing key: one key, one use. */
#define BOX_INFO "boggart-team-secret/1"
#define BOX_HEAD (65 + AUTH_NONCE)

#if defined(AUTH_CRYPTO)
static int box_name(const char *principal, char *out, size_t n) {
  int w = snprintf(out, n, "box.%s", principal ? principal : "");
  return (w > 0 && (size_t)w < n && skey_name_ok(principal) && skey_name_ok(out)) ? 0 : -1;
}

static void box_derive(const unsigned char z[32], const unsigned char eph[65], const unsigned char rcp[65],
                       unsigned char key[32]) {
  mbedtls_sha256_context c;
  mbedtls_sha256_init(&c);
  mbedtls_sha256_starts(&c, 0);
  mbedtls_sha256_update(&c, (const unsigned char *)BOX_INFO, strlen(BOX_INFO));
  mbedtls_sha256_update(&c, z, 32);
  mbedtls_sha256_update(&c, eph, 65);
  mbedtls_sha256_update(&c, rcp, 65);
  mbedtls_sha256_finish(&c, key);
  mbedtls_sha256_free(&c);
}

static void box_aad(const char *name, const char *teams, char *out, size_t n) {
  snprintf(out, n, "%s:%s|%s", BOX_INFO, name, teams);
}

/* z = x(d * Q) as 32 bytes. -> 0 | -1 */
static int box_shared(mbedtls_ecp_group *grp, const mbedtls_mpi *d, const mbedtls_ecp_point *Q,
                      unsigned char z[32]) {
  mbedtls_mpi zm;
  mbedtls_mpi_init(&zm);
  int rc = mbedtls_ecdh_compute_shared(grp, &zm, Q, d, sign_rng, NULL) == 0
        && mbedtls_mpi_write_binary(&zm, z, 32) == 0 ? 0 : -1;
  mbedtls_mpi_free(&zm);
  return rc;
}
#endif

/* auth.box_key(principal) -> public key hex (130 digits) | nil, err. The key
 * a hub seals team secrets to; made on first use. */
static int l_box_key(lua_State *L) {
  const char *principal = luaL_checkstring(L, 1);
#if defined(AUTH_CRYPTO)
  char name[64];
  if (box_name(principal, name, sizeof(name)) != 0) {
    lua_pushnil(L); lua_pushstring(L, "not a principal id"); return 2;
  }
  char err[600] = "";
  char hex[131];
  unsigned char pub[65];
  mbedtls_ecp_group grp; mbedtls_mpi d;
  mbedtls_ecp_group_init(&grp); mbedtls_mpi_init(&d);
  int rc = mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1);
  AUTH_LOCK();
  if (rc == 0) rc = skey_load(name, 1, &grp, &d, pub, err, sizeof(err));
  else snprintf(err, sizeof(err), "P-256 is not in this build");
  AUTH_UNLOCK();
  mbedtls_mpi_free(&d); mbedtls_ecp_group_free(&grp);
  if (rc != 0) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  hex_encode(pub, sizeof(pub), hex);
  lua_pushstring(L, hex);
  return 1;
#else
  (void)principal;
  lua_pushnil(L);
  lua_pushstring(L, "this build has no ECDH; team secrets cannot travel");
  return 2;
#endif
}

/* auth.seal_team_secret(name, recipient_pub_hex, recipient_teams) -> blob
 * hex, teams | nil, err. Only when the secret's teams meet the recipient's:
 * the check is here, beside the value, so no caller can get a blob for a
 * secret its principal may not use. */
static int l_seal_team_secret(lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  const char *pubhex = luaL_checkstring(L, 2);
  const char *rteams = luaL_checkstring(L, 3);
#if defined(AUTH_CRYPTO)
  unsigned char rpub[65];
  if (!secret_name_ok(name)) { lua_pushnil(L); lua_pushstring(L, "not a secret name"); return 2; }
  if (hex_decode(pubhex, rpub, sizeof(rpub)) != 0) {
    lua_pushnil(L); lua_pushstring(L, "the box key is not 130 hex digits"); return 2;
  }
  char *val = malloc(AUTH_MAX);
  unsigned char *raw = malloc(BOX_HEAD + AUTH_MAX + AUTH_TAG);
  char *hex = malloc(2 * (BOX_HEAD + AUTH_MAX + AUTH_TAG) + 1);
  char teams[AUTH_TEAMS_MAX];
  char err[160] = "";
  if (!val || !raw || !hex) snprintf(err, sizeof(err), "out of memory");
  if (!err[0]) {
    AUTH_LOCK();
    auth_load();
    int i = tsecret_index(name, 0);
    if (g_locked) snprintf(err, sizeof(err), "the credential store is locked");
    else if (i < 0 || !g_tsecrets[i].value[0]) snprintf(err, sizeof(err), "no team secret %s", name);
    else if (!teams_meet(g_tsecrets[i].teams, rteams)) snprintf(err, sizeof(err), "%s is not for those teams", name);
    else {
      snprintf(val, AUTH_MAX, "%s", g_tsecrets[i].value);
      snprintf(teams, sizeof(teams), "%s", g_tsecrets[i].teams);
    }
    AUTH_UNLOCK();
  }
  size_t vlen = err[0] ? 0 : strlen(val);
  if (!err[0]) {
    mbedtls_ecp_group grp; mbedtls_mpi e; mbedtls_ecp_point E, Q;
    mbedtls_ecp_group_init(&grp); mbedtls_mpi_init(&e); mbedtls_ecp_point_init(&E); mbedtls_ecp_point_init(&Q);
    unsigned char z[32], key[32];
    size_t olen = 0;
    char aad[AUTH_SECRET_NAME_MAX + AUTH_TEAMS_MAX + 32];
    box_aad(name, teams, aad, sizeof(aad));
    int ok = mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1) == 0
      && mbedtls_ecp_point_read_binary(&grp, &Q, rpub, sizeof(rpub)) == 0
      && mbedtls_ecp_check_pubkey(&grp, &Q) == 0;
    if (!ok) snprintf(err, sizeof(err), "the box key is not a P-256 point");
    else {
      ok = mbedtls_ecp_gen_keypair(&grp, &e, &E, sign_rng, NULL) == 0
        && mbedtls_ecp_point_write_binary(&grp, &E, MBEDTLS_ECP_PF_UNCOMPRESSED, &olen, raw, 65) == 0 && olen == 65
        && box_shared(&grp, &e, &Q, z) == 0
        && uv_random(NULL, NULL, raw + 65, AUTH_NONCE, 0, NULL) == 0;
      if (ok) {
        box_derive(z, raw, rpub, key);
        mbedtls_gcm_context g;
        mbedtls_gcm_init(&g);
        ok = mbedtls_gcm_setkey(&g, MBEDTLS_CIPHER_ID_AES, key, 256) == 0
          && mbedtls_gcm_crypt_and_tag(&g, MBEDTLS_GCM_ENCRYPT, vlen, raw + 65, AUTH_NONCE,
               (const unsigned char *)aad, strlen(aad), (const unsigned char *)val,
               raw + BOX_HEAD, AUTH_TAG, raw + BOX_HEAD + vlen) == 0;
        mbedtls_gcm_free(&g);
      }
      if (!ok) snprintf(err, sizeof(err), "sealing failed");
    }
    mbedtls_platform_zeroize(z, sizeof(z));
    mbedtls_platform_zeroize(key, sizeof(key));
    mbedtls_mpi_free(&e); mbedtls_ecp_point_free(&E); mbedtls_ecp_point_free(&Q); mbedtls_ecp_group_free(&grp);
  }
  if (!err[0]) hex_encode(raw, BOX_HEAD + vlen + AUTH_TAG, hex);
  if (val) { mbedtls_platform_zeroize(val, AUTH_MAX); free(val); }
  if (raw) { mbedtls_platform_zeroize(raw, BOX_HEAD + AUTH_MAX + AUTH_TAG); free(raw); }
  if (err[0]) { free(hex); lua_pushnil(L); lua_pushstring(L, err); return 2; }
  lua_pushstring(L, hex);
  free(hex);
  lua_pushstring(L, teams);
  return 2;
#else
  (void)name; (void)pubhex; (void)rteams;
  lua_pushnil(L);
  lua_pushstring(L, "this build has no ECDH; team secrets cannot travel");
  return 2;
#endif
}

/* auth.open_team_secret(principal, name, teams, blob_hex) -> true | nil, err.
 * Opens a blob sealed to the principal's box key and stores the value as the
 * team secret name for teams; the value goes from the blob to the sealed
 * store without coming back to Lua. */
static int l_open_team_secret(lua_State *L) {
  const char *principal = luaL_checkstring(L, 1);
  const char *name = luaL_checkstring(L, 2);
  const char *teams = luaL_checkstring(L, 3);
  size_t hlen = 0;
  const char *blobhex = luaL_checklstring(L, 4, &hlen);
#if defined(AUTH_CRYPTO)
  char bname[64];
  char err[600] = "";
  if (box_name(principal, bname, sizeof(bname)) != 0) snprintf(err, sizeof(err), "not a principal id");
  else if (!secret_name_ok(name)) snprintf(err, sizeof(err), "not a secret name");
  else if (!teams_ok(teams)) snprintf(err, sizeof(err), "teams must be a comma-separated list of team names");
  else if (hlen % 2 || hlen / 2 < BOX_HEAD + AUTH_TAG + 1 || hlen / 2 > BOX_HEAD + AUTH_MAX - 1 + AUTH_TAG)
    snprintf(err, sizeof(err), "not a team secret blob");
  if (err[0]) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  size_t rlen = hlen / 2, clen = rlen - BOX_HEAD - AUTH_TAG;
  unsigned char *raw = malloc(rlen);
  char *val = malloc(AUTH_MAX);
  if (!raw || !val || hex_decode(blobhex, raw, rlen) != 0) snprintf(err, sizeof(err), "not a team secret blob");
  unsigned char mypub[65], z[32], key[32];
  mbedtls_ecp_group grp; mbedtls_mpi d; mbedtls_ecp_point E;
  mbedtls_ecp_group_init(&grp); mbedtls_mpi_init(&d); mbedtls_ecp_point_init(&E);
  if (!err[0] && mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1) != 0)
    snprintf(err, sizeof(err), "P-256 is not in this build");
  if (!err[0]) {
    AUTH_LOCK();
    int rc = skey_load(bname, 0, &grp, &d, mypub, err, sizeof(err));
    AUTH_UNLOCK();
    if (rc != 0 && !err[0]) snprintf(err, sizeof(err), "no box key for %s", principal);
  }
  if (!err[0]) {
    char aad[AUTH_SECRET_NAME_MAX + AUTH_TEAMS_MAX + 32];
    box_aad(name, teams, aad, sizeof(aad));
    int ok = mbedtls_ecp_point_read_binary(&grp, &E, raw, 65) == 0
      && mbedtls_ecp_check_pubkey(&grp, &E) == 0
      && box_shared(&grp, &d, &E, z) == 0;
    if (ok) {
      box_derive(z, raw, mypub, key);
      mbedtls_gcm_context g;
      mbedtls_gcm_init(&g);
      ok = mbedtls_gcm_setkey(&g, MBEDTLS_CIPHER_ID_AES, key, 256) == 0
        && mbedtls_gcm_auth_decrypt(&g, clen, raw + 65, AUTH_NONCE, (const unsigned char *)aad, strlen(aad),
             raw + BOX_HEAD + clen, AUTH_TAG, raw + BOX_HEAD, (unsigned char *)val) == 0;
      mbedtls_gcm_free(&g);
    }
    if (ok) {
      val[clen] = '\0';
      ok = strlen(val) == clen && !strpbrk(val, "\r\n") && clen + strlen(teams) + 2 < AUTH_MAX;
    }
    if (!ok) snprintf(err, sizeof(err), "the blob does not open with %s's box key (made for someone else, "
                      "or changed on the way)", principal);
  }
  if (!err[0]) {
    AUTH_LOCK();
    g_loaded = 0;
    auth_load();
    int i = tsecret_index(name, 1);
    if (g_locked) snprintf(err, sizeof(err), "the credential store is locked");
    else if (i < 0) snprintf(err, sizeof(err), "no free team secret slot");
    else {
      snprintf(g_tsecrets[i].teams, AUTH_TEAMS_MAX, "%s", teams);
      snprintf(g_tsecrets[i].value, AUTH_MAX, "%s", val);
      if (auth_save() != 0) { snprintf(err, sizeof(err), "%s", g_save_err); g_loaded = 0; }
    }
    AUTH_UNLOCK();
  }
  mbedtls_platform_zeroize(z, sizeof(z));
  mbedtls_platform_zeroize(key, sizeof(key));
  mbedtls_mpi_free(&d); mbedtls_ecp_point_free(&E); mbedtls_ecp_group_free(&grp);
  if (val) { mbedtls_platform_zeroize(val, AUTH_MAX); free(val); }
  if (raw) { mbedtls_platform_zeroize(raw, rlen); free(raw); }
  if (err[0]) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  lua_pushboolean(L, 1);
  return 1;
#else
  (void)principal; (void)name; (void)teams; (void)blobhex; (void)hlen;
  lua_pushnil(L);
  lua_pushstring(L, "this build has no ECDH; team secrets cannot travel");
  return 2;
#endif
}

/* ---- the sealed store, from Lua (BBONE-148) -------------------------------- */

/* auth.storage() -> { format, crypto, keystore, key, locked, reason,
 * sealed_records, plaintext_records }. Describes the file; never a value.
 *   format: "none" (no file) | "legacy" (written before sealing) |
 *           "encrypted" | "plaintext" (chosen with auth.migrate) */
static int l_storage(lua_State *L) {
  char reason[sizeof(g_lock_reason)], ks[16], key[4200];
  const char *format;
  int locked, sealed, plain;
  AUTH_LOCK();
  auth_load();
  format = g_file_size < 0 ? "none"
         : g_store_mode == STORE_ENCRYPTED ? "encrypted"
         : g_store_mode == STORE_PLAINTEXT ? "plaintext" : "legacy";
  locked = g_locked;
  snprintf(reason, sizeof(reason), "%s", g_lock_reason);
  snprintf(ks, sizeof(ks), "%s", keystore_name());
  if (strcmp(ks, "keychain") == 0) snprintf(key, sizeof(key), "Keychain: boggart-auth / %s", g_path);
  else key_file_path(key, sizeof(key));
  sealed = g_sealed_records;
  plain = g_plain_records;
  AUTH_UNLOCK();
  lua_createtable(L, 0, 8);
  lua_pushstring(L, format); lua_setfield(L, -2, "format");
#if defined(AUTH_CRYPTO)
  lua_pushboolean(L, 1);
#else
  lua_pushboolean(L, 0);
#endif
  lua_setfield(L, -2, "crypto");
  lua_pushstring(L, ks); lua_setfield(L, -2, "keystore");
  lua_pushstring(L, key); lua_setfield(L, -2, "key");
  lua_pushboolean(L, locked); lua_setfield(L, -2, "locked");
  if (locked) { lua_pushstring(L, reason); lua_setfield(L, -2, "reason"); }
  lua_pushinteger(L, sealed); lua_setfield(L, -2, "sealed_records");
  lua_pushinteger(L, plain); lua_setfield(L, -2, "plaintext_records");
  return 1;
}

/* auth.migrate([to [, keystore]]) -> true, "migrated" | "unchanged" | nil, err
 *
 *   auth.migrate()                     seal a legacy file; anything else is left
 *                                      alone (start-up calls this)
 *   auth.migrate("encrypted")          seal, including a file chosen plaintext
 *   auth.migrate("encrypted", "keychain" | "file")
 *                                      re-seal under a new key in that store
 *   auth.migrate("plaintext")          the reverse: write every value in the
 *                                      clear and keep it that way
 *
 * Every direction needs the values open in memory, so a locked store refuses
 * them all: a migration must never be the write that loses a sealed key. */
static int l_migrate(lua_State *L) {
  const char *to = luaL_optstring(L, 1, NULL);
  const char *ks = luaL_optstring(L, 2, NULL);
  if (to && strcmp(to, "encrypted") != 0 && strcmp(to, "plaintext") != 0)
    return luaL_error(L, "auth.migrate: 'encrypted' or 'plaintext', not '%s'", to);
  if (ks && strcmp(ks, "file") != 0 && strcmp(ks, "keychain") != 0)
    return luaL_error(L, "auth.migrate: key store is 'file' or 'keychain', not '%s'", ks);
  char err[sizeof(g_save_err)];
  err[0] = '\0';
  int changed = 0;
  AUTH_LOCK();
  g_loaded = 0;
  auth_load();
#if !defined(AUTH_CRYPTO)
  if (to && strcmp(to, "encrypted") == 0)
    snprintf(err, sizeof(err), "this build has no AES-GCM; the store stays plaintext");
#endif
#if !defined(AUTH_KEYCHAIN)
  if (!err[0] && ks && strcmp(ks, "keychain") == 0)
    snprintf(err, sizeof(err), "this platform has no Keychain; use the key file");
#endif
  if (!err[0] && g_locked)
    snprintf(err, sizeof(err), "the credential store is locked: %s", g_lock_reason);
  if (!err[0]) {
    if (!to) {
#if defined(AUTH_CRYPTO)
      /* Only a legacy file with something worth sealing. */
      if (g_file_size >= 0 && g_store_mode == STORE_LEGACY && g_plain_records > 0) changed = 1;
#endif
    } else if (strcmp(to, "plaintext") == 0) {
      changed = g_store_mode != STORE_PLAINTEXT || g_sealed_records > 0;
      g_store_mode = STORE_PLAINTEXT;
    } else {
      changed = g_store_mode != STORE_ENCRYPTED || g_plain_records > 0
             || (ks && strcmp(ks, keystore_name()) != 0);
      g_store_mode = STORE_ENCRYPTED;
      if (ks) snprintf(g_keystore, sizeof(g_keystore), "%s", ks);
    }
    if (changed && auth_save() != 0) snprintf(err, sizeof(err), "%s", g_save_err);
  }
  AUTH_UNLOCK();
  if (err[0]) { lua_pushnil(L); lua_pushstring(L, err); return 2; }
  lua_pushboolean(L, 1);
  lua_pushstring(L, changed ? "migrated" : "unchanged");
  return 2;
}

static const luaL_Reg auth_lib[] = {
  {"storage", l_storage},
  {"migrate", l_migrate},
  {"set_secret", l_set_secret},
  {"has_secret", l_has_secret},
  {"secret_names", l_secret_names},
  {"set_team_secret", l_set_team_secret},
  {"team_secrets", l_team_secrets},
  {"has_team_secret", l_has_team_secret},
  {"approval_id", l_approval_id},
  {"signing_key", l_signing_key},
  {"sign", l_sign},
  {"verify", l_verify},
  {"box_key", l_box_key},
  {"seal_team_secret", l_seal_team_secret},
  {"open_team_secret", l_open_team_secret},
  {"set", l_set},
  {"clear", l_clear},
  {"has_key", l_has_key},
  {"masked", l_masked},
  {"base_url", l_base_url},
  {"model", l_model},
  {"wire", l_wire},
  {"path", l_path},
  {"bind_store", l_bind_store},
  {"slot_allowed", l_slot_allowed},
  {"provider", l_provider},
  {NULL, NULL},
};

int luaopen_boggart_auth(lua_State *L) {
  luaL_newlib(L, auth_lib);
  return 1;
}
