/* lmcp.c -- MCP (Model Context Protocol) client, in C, on libuv.
 *
 * The client lives here; a thin Lua layer (lua/mcphost.lua) drives it and
 * registers discovered tools into the normal tool registry. Two transports:
 *   - stdio: launch the server as a subprocess (uv_spawn) and exchange
 *     newline-delimited JSON-RPC over uv_pipe_t stdin/stdout, kept alive across
 *     calls. No fork/exec/poll/waitpid: libuv covers POSIX and Windows, and it
 *     does the Windows command-line quoting for us.
 *   - Streamable HTTP: JSON-RPC over HTTP POST via libcurl (response may be
 *     application/json or an SSE stream), with Mcp-Session-Id + protocol header.
 *   - legacy SSE (2024-11-05, transport="sse"): a GET event stream carries
 *     every response; requests are POSTed to the endpoint it names.
 * Uses vendored cJSON to build/parse messages. Responses are correlated by
 * JSON-RPC id, buffering out-of-order responses so concurrent in-flight calls
 * over one connection stay correct.
 *
 * Two protocol generations, negotiated per connection rather than configured:
 *   - legacy (2025-11-25 and earlier): an `initialize` + `notifications/
 *     initialized` handshake states the version once, and the connection (an
 *     Mcp-Session-Id on HTTP) carries that state afterwards;
 *   - modern (2026-07-28): no handshake at all. The protocol is stateless, so
 *     every request restates the version, the client's capabilities and its
 *     identity in params._meta, and on HTTP mirrors method and name into the
 *     required Mcp-Method / Mcp-Name headers. No session id exists.
 * connect() probes with `server/discover` -- which modern servers MUST
 * implement -- and falls back to the handshake on any answer that is neither a
 * modern result nor a modern error. See probe_discover() for why the fallback
 * cannot be keyed to a single error code.
 *
 * Reads are event-driven, never blocking: uv_read_start feeds a per-connection
 * buffer, complete lines are framed and parked on a pending-response list, and
 * a caller picks its response off that list by id. HTTP is no different: every
 * POST and the SSE stream run on the loop's curl_multi (src/lhttp.h). Nothing
 * in a libuv callback touches the Lua state, but for one that only says on the
 * bus that a server's request is waiting (sreq_arrived).
 *
 * Waiting is therefore a policy, not a mechanic, and there are two:
 *   - inside a coroutine (swarm mode) `conn:call` yields ("io", handle) to the
 *     cooperative scheduler exactly like an async HTTP request does, so an MCP
 *     call in flight no longer freezes every other agent's LLM stream;
 *   - on the main thread it pumps the loop in short slices until the response
 *     arrives (same observable behaviour as before, finer granularity).
 *
 * Lua surface (the sync half is unchanged):
 *   mcp.connect{transport=, command=, args=, env=, url=, headers=} -> conn | nil,err
 *   mcp.pump(ms)                       -> advance all MCP connections once
 *   conn:tools()               -> tools_json_string | nil,err   (tools/list)
 *   conn:call(name, args_json[, meta_json]) -> result_json_string | nil,err  (tools/call)
 *   conn:begin(name, args_json[, meta_json])-> handle                        (async tools/call)
 *     handle:status()          -> "running" | "done", result | "error", msg
 *     handle:take()            -> result_json_string ("" until done)
 *     handle:close()
 *   conn:request(method, params_json) -> result_json | nil,err
 *                              any other request (resources, prompts, ...)
 *   conn:info()                -> json: {era, protocol, transport, serverInfo?,
 *                                       capabilities?, instructions?}
 *   conn:alive()               -> false once the server is gone (reconnect)
 *   conn:notifications()       -> { method, ... } the server sent; drains
 *   conn:on_request(fn | nil)  -> answer server-to-client requests, and what
 *                                 an input_required result asks for, with
 *                                 fn(method, params_json) -> result_json |
 *                                 nil, message[, code]
 *   conn:waiting()             -> how many of those are queued; the bus topic
 *                                 "mcp.asked" says when one has waited
 *   conn:requests()            -> { {id=, method=, params=}, ... } queued and
 *                                 unanswered; drains (answer with respond)
 *   conn:respond(id, result_json | nil, message?, code?)
 *   conn:close()
 *
 * mcp.connect's spec.call_timeout_s (60 by default) is how long a call may take,
 * not counting the time we take to answer what the server asks during it.
 *
 * mcp.connect's spec.client_caps = {roots=, sampling=, elicitation=} says
 * which client capabilities to declare. The caller declares only what its
 * on_request handler answers: a server is entitled to rely on a declared one.
 */
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <curl/curl.h>
#include "uv.h"

#include "cJSON.h"
#include "lua.h"
#include "lauxlib.h"
#include "lauth.h"   /* BOGGART_SECRET_MAX */
#include "lhttp.h"
#include "lbus.h"

#define API_TYPE_MCP "boggart.mcp"
#define API_TYPE_CALL "boggart.mcpcall"
#define MCP_PROTO_LEGACY "2025-11-25" /* newest handshake-based revision */
#define MCP_PROTO_MODERN "2026-07-28" /* newest stateless revision */
#define MCP_TIMEOUT 60 /* seconds per request, unless spec.call_timeout_s says */
#define MCP_POST_MAX 3600 /* seconds: ends a POST whose caller is gone */
/* The version probe gets its own, much shorter deadline: a legacy server is
 * allowed to answer an unknown pre-initialize method with nothing at all, and
 * silence is one of the three outcomes the probe has to distinguish. 10s is
 * long enough for a server that is slow to start reading stdin (npx spawning
 * node, say) and short enough that a mute one does not stall connect for a
 * minute before the handshake it was always going to need. */
#define MCP_PROBE_TIMEOUT 10
#define MCP_SLICE_MS 50 /* blocking-wait slice (main thread) */
#define MCP_YIELD_MS 2  /* loop wait before yielding to the scheduler */
#define MCP_WAKE_MS 100 /* how often a yielded connect looks at its deadline */
#define MCP_ASKED_MS 20 /* how long a waiting call has to take a server's request itself */
#define MCP_ASKED_TOPIC "mcp.asked" /* bus topic: a server's request is waiting */
#define MCP_MAX_PENDING 128 /* cap on undelivered responses per connection */
#define MCP_MAX_NOTES 32    /* cap on undelivered server notifications */
#define MCP_MAX_SREQS 32    /* cap on unanswered server-to-client requests */
#define MCP_MAX_ASKS 32     /* cap on how much a server asks within one call */
#define MCP_MAX_MSG ((size_t)16 << 20) /* cap on one message, on every transport */
#define MCP_TOO_BIG "the server sent a message over 16 MB"

/* Client capabilities a connection may declare (spec.client_caps). */
#define CC_ROOTS 1
#define CC_SAMPLING 2
#define CC_ELICIT 4

/* JSON-RPC errors this client answers server requests with. */
#define RPC_E_NO_METHOD -32601
#define RPC_E_INTERNAL -32603
#define RPC_E_USER_REJECTED -1 /* the code the spec's sampling page uses */

/* The reserved _meta keys the modern revision carries on every message. */
#define META_PROTOCOL "io.modelcontextprotocol/protocolVersion"
#define META_CLIENT_INFO "io.modelcontextprotocol/clientInfo"
#define META_CLIENT_CAPS "io.modelcontextprotocol/clientCapabilities"
#define META_SERVER_INFO "io.modelcontextprotocol/serverInfo"

/* MCP error codes this client reasons about. -32020/-32021/-32022 come from
 * the range the spec reserves for itself, so receiving any of them is proof
 * the peer speaks a modern revision even when the request failed. */
#define MCP_E_HEADER_MISMATCH -32020
#define MCP_E_MISSING_CAP -32021
#define MCP_E_BAD_VERSION -32022

enum { T_STDIO, T_HTTP, T_SSE };
enum { ERA_LEGACY, ERA_MODERN };

/* Modern revisions this client speaks, newest first. Version strings are ISO
 * dates, so "newest" is just their descending order. */
static const char *MODERN_VERSIONS[] = { MCP_PROTO_MODERN };
#define N_MODERN_VERSIONS ((int)(sizeof(MODERN_VERSIONS) / sizeof(MODERN_VERSIONS[0])))

/* ---- the event loop -------------------------------------------------------
 * boggart has exactly one uv loop: the one luv creates for this lua_State.
 *
 * This module used to run a private loop, on the reasoning that running the
 * *default* loop here would advance handles owned by other modules at
 * arbitrary points. That was right about uv_default_loop() and wrong about the
 * conclusion. With separate loops, blocking in one starves every other -- an
 * MCP call would stop advancing subprocesses and timers, which is precisely
 * the class of stall this port removed from MCP itself. One shared loop means
 * a single uv.run("nowait") from lua/sched.lua drives everything.
 *
 * Advancing another module's handles is not a hazard here: no uv callback in
 * boggart re-enters Lua (they only mutate C state that Lua reads afterwards),
 * so there is no reentrancy to protect against.
 */

/* From luv.h. Declared rather than included so luv's headers stay off this
 * target's include path -- it is the only symbol we need. */
extern uv_loop_t *luv_loop(lua_State *L);

static uv_loop_t *g_loop = NULL;
static uv_timer_t g_wake;
static uv_timer_t g_asked; /* see sreq_arrived */
static uv_timer_t g_due;   /* see wake_by */
static uint64_t g_due_at;

static int loop_ensure(lua_State *L) {
  if (g_loop) return 0;
  /* luv is registered as package.preload["uv"] (see src/boggart.c) and the
   * loop is created inside luaopen_luv, so it must be instantiated before
   * luv_loop() has anything to hand back. */
  lua_getglobal(L, "require");
  lua_pushliteral(L, "uv");
  if (lua_pcall(L, 1, 1, 0) != LUA_OK) { lua_pop(L, 1); return -1; }
  lua_pop(L, 1);

  uv_loop_t *loop = luv_loop(L);
  if (!loop) return -1;
  if (uv_timer_init(loop, &g_wake) != 0 || uv_timer_init(loop, &g_asked) != 0 ||
      uv_timer_init(loop, &g_due) != 0) return -1;
  uv_unref((uv_handle_t *)&g_due); /* it bounds a wait and is no reason for one */
  g_loop = loop;
  return 0;
}

static uint64_t now_ms(void) { return uv_hrtime() / 1000000ull; }

static void wake_cb(uv_timer_t *t) { (void)t; } /* only there to bound the wait */

static void reap_dead(void); /* frees connections whose handles have all closed */

/* Advance every MCP connection once. wait_ms > 0 blocks at most that long,
 * returning as soon as anything happens; 0 is a pure non-blocking poll. */
static void mcp_pump(int wait_ms) {
  if (g_loop) {
    if (wait_ms > 0) {
      uv_timer_start(&g_wake, wake_cb, (uint64_t)wait_ms, 0);
      uv_run(g_loop, UV_RUN_ONCE);
      uv_timer_stop(&g_wake);
    } else {
      uv_run(g_loop, UV_RUN_NOWAIT);
    }
  }
  reap_dead();
}

/* A connect about to yield: the scheduler may then sleep in the loop with no
 * timeout of its own, and a server that says nothing would leave the connect's
 * deadline unread. The next pump disarms it. */
static void wake_soon(void) {
  if (g_loop) uv_timer_start(&g_wake, wake_cb, MCP_WAKE_MS, 0);
}

/* The same for a call's deadline, which may be a minute off: the soonest one
 * any waiting call has given wakes the loop. */
static void wake_by(uint64_t deadline) {
  if (!g_loop || (uv_is_active((uv_handle_t *)&g_due) && g_due_at <= deadline)) return;
  uint64_t now = now_ms();
  g_due_at = deadline;
  uv_timer_start(&g_due, wake_cb, deadline > now ? deadline - now : 0, 0);
}

/* ---- connection state ----------------------------------------------------- */
typedef struct pending {
  int id;
  cJSON *msg; /* owned */
  char *err;  /* owned; set instead of msg: the request failed in transit */
  struct pending *next;
} pending;

struct hxfer;

/* The half of a connection libuv can still reference after the Lua userdata is
 * gone: heap-allocated and refcounted (one ref per live handle / in-flight
 * write, plus one for the owning userdata), freed by the last release. */
typedef struct { char *buf; size_t len, cap; } growbuf;

/* An event stream being framed: the line so far, and the event so far. */
typedef struct { growbuf line; char *name; growbuf data; } evstream;

typedef struct mcpio {
  int refs;
  uv_process_t proc;
  uv_pipe_t cin;  /* child stdin  -- we write */
  uv_pipe_t cout; /* child stdout -- we read  */
  int have_proc;    /* the process handle is registered with the loop */
  int proc_spawned; /* ...and a child actually exists behind it */
  int have_in, have_out;
  int proc_exited;
  int64_t exit_status;
  int eof;    /* child stdout closed */
  int io_err; /* first fatal read/write error (uv errno) */
  int too_big; /* closed for a message over MCP_MAX_MSG */
  char *rbuf;
  size_t rlen, rcap;
  pending *pend;
  int npend;
  /* Notifications the server sent (method names, oldest first). Read by Lua
   * through conn:notifications(); tools/list_changed is the one that matters. */
  char *notes[MCP_MAX_NOTES];
  int nnotes;
  /* Requests the server sent us (sampling, elicitation, roots, ping), whole
   * messages, oldest first. The libuv callbacks only park them: answering
   * one may need Lua (a model call, a person), which a callback must not
   * touch. call_wait and conn:requests() take them off. */
  cJSON *sreqs[MCP_MAX_SREQS];
  int nsreqs;
  int stateless; /* 2026-07-28: the server may send no requests of its own */
  void *http;           /* the loop's curl context (src/lhttp.h) */
  struct hxfer *xfers;  /* POSTs not finished yet, oldest first */
  /* legacy SSE transport: the GET stream */
  boggart_xfer sse_x;
  CURL *sse;
  struct curl_slist *sse_hdrs;
  char *sse_url;   /* the stream's URL, the base the endpoint resolves against */
  char *endpoint;  /* where requests are POSTed, from the `endpoint` event */
  int sse_bad;     /* the server named an endpoint on another origin */
  long sse_result; /* CURLcode the stream ended with */
  evstream ev;
  struct mcpio *dead_next; /* graveyard link, see io_release */
} mcpio;

typedef struct {
  int transport;
  int next_id;
  int dead;
  mcpio *io; /* both transports: owns the pending-response list */
  /* protocol generation, decided once at connect and constant afterwards */
  int era;            /* ERA_LEGACY | ERA_MODERN */
  char *proto;        /* the negotiated protocol version */
  char *server_info;  /* JSON: from initialize, or a modern result's _meta */
  char *caps;         /* JSON: the server's capabilities, as it stated them */
  char *instructions; /* server usage notes, if it offered any */
  /* http */
  char *url;
  struct curl_slist *user_headers;
  char *session; /* Mcp-Session-Id -- legacy only: modern MCP has no session */
  int ccaps; /* CC_* bits: the client capabilities this connection declares */
  /* spec.timeout_s: one deadline for the whole connect (probe + handshake),
   * 0 = the per-request defaults. Cleared once connected. A down server in an
   * imported config is marked down within it instead of holding load() for
   * the probe's 10 s plus the handshake's 60 (BPROJ-11). */
  uint64_t connect_deadline;
  int up;             /* connected: from here each call keeps its own deadline */
  uint64_t call_ms;   /* how long a call waits for its answer */
  char *errtext; /* the last error's text, see seterr */
} mcpconn;

/* An in-flight (or finished) request. Mirrors the httpreq handle in lhttp.c so
 * the scheduler's coroutine.yield("io", req) protocol works unchanged. */
typedef struct {
  mcpconn *c;  /* borrowed; pinned by uservalue 1 */
  int id;
  int done;
  int want_tools; /* unwrap result.tools (tools/list) */
  int failed;     /* err says why the request never got an answer in transit */
  int want_raw;   /* keep the whole JSON-RPC response (connect probe) */
  uint64_t deadline; /* now_ms() value, 0 = none */
  uint64_t asked_at; /* when the server's request being answered was taken up */
  int asks;          /* how many of those this call has answered */
  /* What an input_required result has us do before asking again: set for the
   * requests that may be answered with one, by method and by params (owned). */
  const char *method;
  cJSON *params;
  int again;      /* the last result was one: answer `wanted`, then resend */
  cJSON *wanted;  /* its inputRequests, less those answered */
  cJSON *answers; /* the inputResponses so far */
  cJSON *state;   /* its requestState, sent back as it came */
  char *out; /* result JSON (owned) */
  char *err; /* error text (owned) */
} mcpcall;

/* Error text for `c`, kept on the connection until its next error or its
 * teardown. It used to live in a static pair of buffers shared by every
 * connection in the process, so a third error overwrote the first while a
 * caller still held it, and two states on two threads wrote the same bytes.
 * The new text is formatted before the old is freed, so wrapping the previous
 * message (seterr(c, "...: %s", c->errtext)) is safe. */
static const char *seterr(mcpconn *c, const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(NULL, 0, fmt, ap);
  va_end(ap);
  char *text = n >= 0 ? (char *)malloc((size_t)n + 1) : NULL;
  if (!text) return "out of memory formatting an MCP error";
  va_start(ap, fmt);
  vsnprintf(text, (size_t)n + 1, fmt, ap);
  va_end(ap);
  free(c->errtext);
  c->errtext = text;
  return text;
}

/* The uv handles live *inside* mcpio, and libuv keeps walking its closing /
 * endgame list after invoking a close callback -- so a struct whose last
 * reference drops inside one close callback must not be freed until the loop
 * has finished the iteration. Park it here; mcp_pump frees it once uv_run has
 * returned. */
static mcpio *g_dead = NULL;
static void ev_free(evstream *ev);

static void io_release(mcpio *io) {
  if (!io) return;
  if (--io->refs > 0) return;
  io->dead_next = g_dead;
  g_dead = io;
}

static void reap_dead(void) {
  while (g_dead) {
    mcpio *io = g_dead;
    g_dead = io->dead_next;
    while (io->pend) { pending *p = io->pend; io->pend = p->next; cJSON_Delete(p->msg); free(p->err); free(p); }
    for (int i = 0; i < io->nnotes; i++) free(io->notes[i]);
    for (int i = 0; i < io->nsreqs; i++) cJSON_Delete(io->sreqs[i]);
    free(io->rbuf);
    free(io->sse_url);
    free(io->endpoint);
    ev_free(&io->ev);
    free(io);
  }
}

static void ev_free(evstream *ev) {
  free(ev->line.buf);
  free(ev->name);
  free(ev->data.buf);
}

static void on_close(uv_handle_t *h) { io_release((mcpio *)h->data); }

/* ---- small helpers -------------------------------------------------------- */
static cJSON *build_request(const char *method, int id, cJSON *params /*owned*/) {
  cJSON *o = cJSON_CreateObject();
  cJSON_AddStringToObject(o, "jsonrpc", "2.0");
  if (id >= 0) cJSON_AddNumberToObject(o, "id", id);
  cJSON_AddStringToObject(o, "method", method);
  if (params) cJSON_AddItemToObject(o, "params", params);
  return o;
}

static int is_response(cJSON *m) {
  return cJSON_GetObjectItem(m, "result") != NULL || cJSON_GetObjectItem(m, "error") != NULL;
}

static cJSON *client_info(void) {
  cJSON *ci = cJSON_CreateObject();
  cJSON_AddStringToObject(ci, "name", "boggart");
  cJSON_AddStringToObject(ci, "version", "0.1.0");
  return ci;
}

/* Client capabilities, in both generations: exactly the ones the caller asked
 * for (spec.client_caps), and empty by default.
 *
 * Declaring one is a promise. A server MUST NOT ask for a capability the
 * client did not declare, so an undeclared one is what keeps a server from
 * sending a request nobody here will answer; a declared one it may rely on.
 * So the C client declares nothing by itself: only the Lua host, which
 * installs the on_request handler that answers them, knows what it can keep.
 *
 * The handshake generation is told once and asks by requests of its own;
 * 2026-07-28 is told on every request and asks through input_required results
 * (see input_required). The names are the same; it has no roots.listChanged. */
static cJSON *client_caps(mcpconn *c) {
  cJSON *o = cJSON_CreateObject();
  int f = c ? c->ccaps : 0;
  if (f & CC_ROOTS) {
    cJSON *r = cJSON_AddObjectToObject(o, "roots");
    /* the roots are the project's and do not change under a connection */
    if (c->era == ERA_LEGACY) cJSON_AddBoolToObject(r, "listChanged", 0);
  }
  if (f & CC_SAMPLING) cJSON_AddObjectToObject(o, "sampling");
  if (f & CC_ELICIT) cJSON_AddObjectToObject(o, "elicitation"); /* {} = form mode */
  return o;
}

/* Attach the per-request metadata a modern request must carry.
 *
 * There is no handshake to state the version, the capabilities or the client's
 * identity once, so every request restates them. This is called from the one
 * place every outgoing request passes through (start_call), because "every
 * request" is a property that a new call site would otherwise be free to
 * forget: a request missing _meta is malformed and the server MUST reject it. */
static cJSON *with_meta(mcpconn *c, cJSON *params) {
  if (!params) params = cJSON_CreateObject();
  /* A caller's own keys (an idempotency key) ride along; the reserved ones
   * are always ours. */
  cJSON *meta = cJSON_DetachItemFromObject(params, "_meta");
  if (!cJSON_IsObject(meta)) { cJSON_Delete(meta); meta = cJSON_CreateObject(); }
  cJSON_DeleteItemFromObject(meta, META_PROTOCOL);
  cJSON_DeleteItemFromObject(meta, META_CLIENT_INFO);
  cJSON_DeleteItemFromObject(meta, META_CLIENT_CAPS);
  cJSON_AddStringToObject(meta, META_PROTOCOL, c->proto ? c->proto : MCP_PROTO_MODERN);
  cJSON_AddItemToObject(meta, META_CLIENT_INFO, client_info());
  cJSON_AddItemToObject(meta, META_CLIENT_CAPS, client_caps(c));
  cJSON_AddItemToObject(params, "_meta", meta);
  return params;
}

static void set_str(char **slot, const char *v) {
  free(*slot);
  *slot = v ? strdup(v) : NULL;
}

/* Remember whatever a result told us about the server, in either generation.
 * Modern servers put serverInfo in the result's _meta rather than in a
 * handshake, so this runs on ordinary results too, not only at connect. */
static void capture_server_info(mcpconn *c, cJSON *result) {
  if (!result) return;
  cJSON *meta = cJSON_GetObjectItem(result, "_meta");
  cJSON *si = meta ? cJSON_GetObjectItem(meta, META_SERVER_INFO) : NULL;
  if (!si) si = cJSON_GetObjectItem(result, "serverInfo"); /* legacy handshake */
  if (si && !c->server_info) c->server_info = cJSON_PrintUnformatted(si);
  cJSON *caps = cJSON_GetObjectItem(result, "capabilities");
  if (caps && !c->caps) c->caps = cJSON_PrintUnformatted(caps);
  cJSON *ins = cJSON_GetObjectItem(result, "instructions");
  if (cJSON_IsString(ins) && !c->instructions) set_str(&c->instructions, ins->valuestring);
}

static void push_pending(mcpio *io, int id, cJSON *msg /*owned*/, char *err /*owned*/) {
  pending *p = malloc(sizeof(pending));
  if (!p) { cJSON_Delete(msg); free(err); return; }
  p->id = id; p->msg = msg; p->err = err; p->next = io->pend;
  io->pend = p; io->npend++;
  /* Responses whose waiter timed out would otherwise accumulate forever; drop
   * the oldest once the list is implausibly long. */
  while (io->npend > MCP_MAX_PENDING) {
    pending **pp = &io->pend;
    while ((*pp)->next) pp = &(*pp)->next;
    pending *old = *pp; *pp = NULL;
    cJSON_Delete(old->msg); free(old->err); free(old); io->npend--;
  }
}

/* The response to request `id` (caller owns), or NULL; NULL with *err set
 * (owned too) when the request failed in transit. */
static cJSON *take_pending(mcpio *io, int id, char **err) {
  *err = NULL;
  if (!io) return NULL;
  for (pending **pp = &io->pend; *pp; pp = &(*pp)->next) {
    if ((*pp)->id == id) {
      pending *p = *pp; *pp = p->next;
      cJSON *m = p->msg; *err = p->err; free(p); io->npend--;
      return m;
    }
  }
  return NULL;
}

static void push_note(mcpio *io, const char *method) {
  char *dup = strdup(method);
  if (!dup) return;
  if (io->nnotes == MCP_MAX_NOTES) {
    /* Only the newest matter: a list_changed is a "go and look", and one is
     * as good as thirty. */
    free(io->notes[0]);
    memmove(io->notes, io->notes + 1, (MCP_MAX_NOTES - 1) * sizeof(char *));
    io->nnotes--;
  }
  io->notes[io->nnotes++] = dup;
}

static void push_sreq(mcpio *io, cJSON *msg /*owned*/) {
  if (io->nsreqs == MCP_MAX_SREQS) {
    /* A server that floods requests without waiting for answers is broken;
     * the oldest goes unanswered rather than memory growing without bound. */
    cJSON_Delete(io->sreqs[0]);
    memmove(io->sreqs, io->sreqs + 1, (MCP_MAX_SREQS - 1) * sizeof(cJSON *));
    io->nsreqs--;
  }
  io->sreqs[io->nsreqs++] = msg;
}

/* A request from a server that nothing here is waiting on (it asks between
 * our calls) has no call_wait to take it off the queue, so the Lua host is told
 * on the bus and starts an actor to answer it. Only told: this is the one
 * place a loop callback of this module reaches Lua, and it is a callback of its
 * own rather than part of a read, so the connection being read is never in the
 * middle of a message when Lua runs. A call that is waiting is resumed as soon
 * as the loop returns and has taken the request long before the timer fires. */
static void asked_cb(uv_timer_t *t) {
  (void)t;
  bus_emit(MCP_ASKED_TOPIC, "", 0);
}

static void sreq_arrived(void) {
  if (g_loop && !uv_is_active((uv_handle_t *)&g_asked))
    uv_timer_start(&g_asked, asked_cb, MCP_ASKED_MS, 0);
}

static cJSON *take_sreq(mcpio *io) {
  if (!io || io->nsreqs == 0) return NULL;
  cJSON *m = io->sreqs[0];
  memmove(io->sreqs, io->sreqs + 1, (size_t)(io->nsreqs - 1) * sizeof(cJSON *));
  io->nsreqs--;
  return m;
}

/* One message from the server, whichever transport carried it. Responses go
 * to the pending list for their waiter; notifications are queued for Lua so a
 * server can say its tool list changed; requests (a method and an id) are
 * queued to be answered by whoever next waits on this connection. In the
 * stateless generation a server has none to make and the client may send no
 * response, so there one is dropped. */
static void io_incoming(mcpio *io, cJSON *msg /*owned*/) {
  cJSON *idf = cJSON_GetObjectItem(msg, "id");
  if (is_response(msg) && cJSON_IsNumber(idf)) { push_pending(io, idf->valueint, msg, NULL); return; }
  cJSON *m = cJSON_GetObjectItem(msg, "method");
  if (cJSON_IsString(m) && idf && (cJSON_IsNumber(idf) || cJSON_IsString(idf))) {
    if (io->stateless) { cJSON_Delete(msg); return; }
    push_sreq(io, msg);
    sreq_arrived();
    return;
  }
  if (cJSON_IsString(m) && !idf) push_note(io, m->valuestring);
  cJSON_Delete(msg);
}

/* ---- stdio transport: libuv callbacks (never touch Lua) ------------------- */
/* Frame complete newline-delimited messages out of the read buffer and park
 * every response on the pending list. Called from the read callback, so a
 * connection drains itself whenever the loop runs -- no Lua involvement. */
static void io_drain(mcpio *io) {
  for (;;) {
    char *nl = io->rbuf ? memchr(io->rbuf, '\n', io->rlen) : NULL;
    if (!nl) return;
    size_t linelen = (size_t)(nl - io->rbuf);
    cJSON *msg = cJSON_ParseWithLength(io->rbuf, linelen);
    size_t consumed = linelen + 1;
    memmove(io->rbuf, io->rbuf + consumed, io->rlen - consumed);
    io->rlen -= consumed;
    if (!msg) continue; /* skip an unparseable line */
    io_incoming(io, msg);
  }
}

static void io_alloc(uv_handle_t *h, size_t suggested, uv_buf_t *buf) {
  mcpio *io = (mcpio *)h->data;
  const size_t want = 65536;
  (void)suggested;
  if (io->rcap - io->rlen < want) {
    size_t ncap = io->rcap ? io->rcap * 2 : want;
    while (ncap - io->rlen < want) ncap *= 2;
    char *nb = realloc(io->rbuf, ncap);
    if (!nb) { *buf = uv_buf_init(NULL, 0); return; } /* -> UV_ENOBUFS */
    io->rbuf = nb; io->rcap = ncap;
  }
  *buf = uv_buf_init(io->rbuf + io->rlen, (unsigned int)(io->rcap - io->rlen));
}

static void io_read(uv_stream_t *s, ssize_t nread, const uv_buf_t *buf) {
  mcpio *io = (mcpio *)s->data;
  (void)buf;
  if (nread > 0) {
    io->rlen += (size_t)nread;
    io_drain(io);
    if (io->rlen <= MCP_MAX_MSG) return;
    io->too_big = io->eof = 1; /* no end in sight, and nothing to resync on */
    uv_read_stop(s);
    return;
  }
  if (nread == 0) return; /* nothing available yet */
  io->eof = 1; /* UV_EOF: the server exited */
  if (nread != UV_EOF && !io->io_err) io->io_err = (int)nread;
  uv_read_stop(s);
}

/* NOT on_exit(): glibc declares an on_exit() in <stdlib.h>, so a static
 * function of that name is a conflicting declaration and fails to compile on
 * Linux. macOS has no such function, which is why this only showed up in CI. */
static void on_proc_exit(uv_process_t *p, int64_t exit_status, int term_signal) {
  mcpio *io = (mcpio *)p->data;
  (void)term_signal;
  io->proc_exited = 1;
  io->exit_status = exit_status;
}

typedef struct { uv_write_t req; char *data; mcpio *io; } wreq;

static void on_write(uv_write_t *req, int status) {
  wreq *w = (wreq *)req; /* uv_write_t is the first member */
  mcpio *io = w->io;
  if (status < 0 && io && !io->io_err) io->io_err = status;
  free(w->data);
  free(w);
  io_release(io);
}

/* Queue one JSON-RPC frame on the child's stdin. Never blocks: libuv buffers
 * whatever the pipe cannot take right now. */
static int stdio_send(mcpconn *c, cJSON *req /*borrowed*/) {
  mcpio *io = c->io;
  char *s = cJSON_PrintUnformatted(req);
  if (!s) return -1;
  size_t sl = strlen(s);
  char *line = realloc(s, sl + 2);
  if (!line) { free(s); return -1; }
  line[sl] = '\n'; line[sl + 1] = 0;
  if (!io || !io->have_in || uv_is_closing((uv_handle_t *)&io->cin)) { free(line); return -1; }
  wreq *w = malloc(sizeof(wreq));
  if (!w) { free(line); return -1; }
  w->data = line; w->io = io;
  uv_buf_t b = uv_buf_init(line, (unsigned int)(sl + 1));
  io->refs++;
  if (uv_write(&w->req, (uv_stream_t *)&io->cin, &b, 1, on_write) != 0) {
    io->refs--; free(line); free(w);
    return -1;
  }
  return 0;
}

/* ---- event streams --------------------------------------------------------
 * The legacy SSE transport's one long stream, and the stream a Streamable HTTP
 * server may answer a POST with, framed by the EventSource rules: a blank line
 * dispatches, `event:` names the event, `data:` lines accumulate (joined by
 * newlines), a leading `:` is a comment (keep-alive pings). */
static int gb_append(growbuf *g, const char *p, size_t n) {
  if (g->len + n + 1 > g->cap) {
    size_t nc = g->cap ? g->cap * 2 : 1024;
    while (nc < g->len + n + 1) nc *= 2;
    char *nb = realloc(g->buf, nc);
    if (!nb) return -1;
    g->buf = nb; g->cap = nc;
  }
  memcpy(g->buf + g->len, p, n);
  g->len += n;
  g->buf[g->len] = 0;
  return 0;
}

typedef void (*ev_fn)(void *ud, const char *name /* or NULL */, const char *data);

static void ev_line(evstream *ev, const char *line, size_t len, ev_fn fn, void *ud) {
  if (len && line[len - 1] == '\r') len--;
  if (len == 0) {
    fn(ud, ev->name, ev->data.buf ? ev->data.buf : "");
    free(ev->name); ev->name = NULL;
    ev->data.len = 0;
    if (ev->data.buf) ev->data.buf[0] = 0;
    return;
  }
  if (line[0] == ':') return;
  const char *colon = memchr(line, ':', len);
  size_t flen = colon ? (size_t)(colon - line) : len;
  const char *val = colon ? colon + 1 : line + len;
  size_t vlen = colon ? len - flen - 1 : 0;
  if (vlen && *val == ' ') { val++; vlen--; }
  if (flen == 5 && strncmp(line, "event", 5) == 0) {
    free(ev->name);
    ev->name = malloc(vlen + 1);
    if (ev->name) { memcpy(ev->name, val, vlen); ev->name[vlen] = 0; }
  } else if (flen == 4 && strncmp(line, "data", 4) == 0) {
    if (ev->data.len) gb_append(&ev->data, "\n", 1);
    gb_append(&ev->data, val, vlen);
  }
}

/* The next n bytes of a stream. 0 when it cannot go on: a line or an event over
 * the limit, or no memory. */
static int ev_feed(evstream *ev, const char *p, size_t n, ev_fn fn, void *ud) {
  const char *nl;
  while (n && (nl = memchr(p, '\n', n)) != NULL) {
    size_t len = (size_t)(nl - p);
    if (ev->line.len == 0) {
      ev_line(ev, p, len, fn, ud);
    } else {
      if (gb_append(&ev->line, p, len) != 0) return 0;
      ev_line(ev, ev->line.buf, ev->line.len, fn, ud);
      ev->line.len = 0;
    }
    p += len + 1;
    n -= len + 1;
  }
  if (n && gb_append(&ev->line, p, n) != 0) return 0;
  return ev->line.len <= MCP_MAX_MSG && ev->data.len <= MCP_MAX_MSG;
}

/* ---- HTTP transport ------------------------------------------------------- */

static size_t gb_write(char *ptr, size_t sz, size_t nm, void *ud) {
  growbuf *g = ud; size_t n = sz * nm;
  if (g->len + n > MCP_MAX_MSG) return 0; /* CURLE_WRITE_ERROR, see http_answer */
  if (g->len + n + 1 > g->cap) {
    size_t nc = g->cap ? g->cap * 2 : 8192;
    while (nc < g->len + n + 1) nc *= 2;
    char *nb = realloc(g->buf, nc); if (!nb) return 0;
    g->buf = nb; g->cap = nc;
  }
  memcpy(g->buf + g->len, ptr, n); g->len += n; g->buf[g->len] = 0;
  return n;
}

static size_t hdr_cb(char *ptr, size_t sz, size_t nm, void *ud) {
  mcpconn *c = ud; size_t n = sz * nm;
  const char *key = "mcp-session-id:";
  /* Sessions were removed in 2026-07-28. A dual-era server may still emit the
   * header out of habit; storing it would only get it echoed back on requests
   * that are supposed to be stateless. */
  if (c->era == ERA_MODERN) return n;
  size_t klen = strlen(key);
  if (n >= klen) {
    /* case-insensitive prefix match */
    int match = 1;
    for (size_t i = 0; i < klen; i++) {
      char a = ptr[i]; if (a >= 'A' && a <= 'Z') a += 32;
      if (a != key[i]) { match = 0; break; }
    }
    if (match) {
      const char *v = ptr + klen; size_t vlen = n - klen;
      while (vlen && (*v == ' ' || *v == '\t')) { v++; vlen--; }
      while (vlen && (v[vlen - 1] == '\r' || v[vlen - 1] == '\n' || v[vlen - 1] == ' ')) vlen--;
      free(c->session);
      c->session = malloc(vlen + 1);
      memcpy(c->session, v, vlen); c->session[vlen] = 0;
    }
  }
  return n;
}

/* ---- modern HTTP request metadata -----------------------------------------
 * 2026-07-28 mirrors two body fields into headers so that load balancers and
 * gateways can route without parsing the body: Mcp-Method (the method) and
 * Mcp-Name (params.name, or params.uri for resources/read). Both are REQUIRED,
 * and the server MUST reject a request whose header and body disagree.
 *
 * Not implemented: the x-mcp-header extension, which lets a server nominate
 * tool *parameters* to be mirrored into Mcp-Param-<Name> headers. Clients MUST
 * support it, and boggart does not: the annotation lives in the tool's
 * inputSchema, which the Lua registration layer holds and never hands to this
 * C client, so the client cannot see which arguments to mirror. Servers that
 * use it will answer HeaderMismatch (-32020), which surfaces as a plain tool
 * error rather than as silent misrouting. */
static const char *B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/* HTTP field values are visible ASCII with no leading or trailing space.
 * Anything else -- and anything that would be mistaken for the sentinel below
 * -- has to travel Base64-encoded. */
static int header_safe(const char *s) {
  size_t n = strlen(s);
  if (n == 0) return 1;
  if (s[0] == ' ' || s[0] == '\t' || s[n - 1] == ' ' || s[n - 1] == '\t') return 0;
  if (n >= 11 && strncmp(s, "=?base64?", 9) == 0 && strcmp(s + n - 2, "?=") == 0) return 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char ch = (unsigned char)s[i];
    if (ch < 0x20 || ch > 0x7e) return 0;
  }
  return 1;
}

/* The header value for a name, encoded as =?base64?...?= when it cannot be
 * carried literally. Caller frees. */
static char *header_value(const char *s) {
  if (header_safe(s)) return strdup(s);
  size_t n = strlen(s);
  size_t enc = ((n + 2) / 3) * 4;
  char *out = malloc(9 + enc + 2 + 1);
  if (!out) return NULL;
  memcpy(out, "=?base64?", 9);
  char *p = out + 9;
  for (size_t i = 0; i < n; i += 3) {
    unsigned v = (unsigned char)s[i] << 16;
    if (i + 1 < n) v |= (unsigned char)s[i + 1] << 8;
    if (i + 2 < n) v |= (unsigned char)s[i + 2];
    *p++ = B64[(v >> 18) & 63];
    *p++ = B64[(v >> 12) & 63];
    *p++ = (i + 1 < n) ? B64[(v >> 6) & 63] : '=';
    *p++ = (i + 2 < n) ? B64[v & 63] : '=';
  }
  memcpy(p, "?=", 3);
  return out;
}

/* The value Mcp-Name must carry for this request, or NULL when the method has
 * no name to mirror. */
static const char *mcp_name_of(cJSON *params) {
  if (!params) return NULL;
  cJSON *n = cJSON_GetObjectItem(params, "name");
  if (cJSON_IsString(n)) return n->valuestring;
  cJSON *u = cJSON_GetObjectItem(params, "uri");
  if (cJSON_IsString(u)) return u->valuestring;
  return NULL;
}

static struct curl_slist *append_hdr(struct curl_slist *h, const char *key, const char *val) {
  size_t n = strlen(key) + strlen(val) + 4;
  char *s = malloc(n);
  if (!s) return h;
  snprintf(s, n, "%s: %s", key, val);
  h = curl_slist_append(h, s);
  free(s);
  return h;
}

/* The curl timeout for one POST: the per-request default, or what is left of
 * the connect deadline while connecting (at least 1 s). Once connected, a
 * request's deadline is its call's (call_poll), which can wait for a person the
 * server asked something in the middle of it. */
static long req_timeout_s(mcpconn *c) {
  if (!c->connect_deadline) return (long)MCP_TIMEOUT;
  uint64_t now = now_ms();
  if (now >= c->connect_deadline) return 1L;
  long left = (long)((c->connect_deadline - now + 999) / 1000);
  if (left < 1) left = 1;
  return left < (long)MCP_TIMEOUT ? left : (long)MCP_TIMEOUT;
}

/* Whether a curl failure means the server is gone (as opposed to slow): the
 * connection is then dead, and the Lua layer reconnects it rather than sending
 * every later call into the same refused socket. */
static int curl_gone(CURLcode rc) {
  return rc == CURLE_COULDNT_CONNECT || rc == CURLE_COULDNT_RESOLVE_HOST ||
         rc == CURLE_GOT_NOTHING || rc == CURLE_SEND_ERROR || rc == CURLE_RECV_ERROR;
}

/* One POST in flight. It is on its connection's list from the moment it is
 * queued until it finishes or the connection is torn down, so `c` outlives it. */
typedef struct hxfer {
  boggart_xfer x; /* first: what the completion is handed */
  mcpconn *c;
  int id;         /* the request's id; -1 for a message nobody awaits */
  int started;
  CURL *easy;
  struct curl_slist *hdrs;
  char *body;     /* curl reads it in place */
  int answer;     /* what is coming back: 0 not known yet, or A_JSON, A_STREAM */
  int answered;   /* the response was on the stream, and is with its waiter */
  growbuf g;      /* A_JSON: the message so far */
  evstream ev;    /* A_STREAM */
  struct hxfer *next;
} hxfer;

static void xfer_free(hxfer *t) {
  if (t->easy) curl_easy_cleanup(t->easy);
  curl_slist_free_all(t->hdrs);
  free(t->body);
  free(t->g.buf);
  ev_free(&t->ev);
  free(t);
}

/* One message on the stream a POST is answered with. The response goes to its
 * waiter at once; before it the server may send notifications, and requests it
 * needs answered first (each by a POST of ours, see post_json). */
static void xfer_event(void *ud, const char *name, const char *data) {
  hxfer *t = ud;
  (void)name;
  cJSON *msg = t->id >= 0 && !t->answered && data[0] ? cJSON_Parse(data) : NULL;
  if (!msg) return;
  if (!is_response(msg)) { io_incoming(t->c->io, msg); return; }
  cJSON *idf = cJSON_GetObjectItem(msg, "id");
  if (!cJSON_IsNumber(idf) || idf->valueint != t->id) { cJSON_Delete(msg); return; }
  t->answered = 1;
  push_pending(t->c->io, t->id, msg, NULL);
}

/* A POST's answer as it arrives: one JSON message, read when it is complete, or
 * an event stream, read event by event. The first byte tells which, because
 * not every server labels them right. */
enum { A_JSON = 1, A_STREAM };
static size_t xfer_write(char *ptr, size_t sz, size_t nm, void *ud) {
  hxfer *t = ud;
  size_t n = sz * nm, i = 0;
  if (!t->answer) {
    while (i < n && strchr(" \t\r\n", ptr[i])) i++;
    if (i < n) t->answer = (ptr[i] == '{' || ptr[i] == '[') ? A_JSON : A_STREAM;
  }
  if (t->answer != A_STREAM) return gb_write(ptr, sz, nm, &t->g);
  /* nothing follows the response: end the transfer rather than leave a socket
   * open for as long as the server likes */
  return ev_feed(&t->ev, ptr, n, xfer_event, t) && !t->answered ? n : 0;
}

/* What a finished POST was answered with: the JSON-RPC response (caller owns),
 * or NULL with *err saying what went wrong. On the legacy SSE transport the
 * POST is only accepted (202) and the response arrives on the event stream:
 * there, no response in the body is not an error, it is NULL with *err NULL. */
static cJSON *http_answer(hxfer *t, CURLcode rc, const char **err) {
  mcpconn *c = t->c;
  int may_defer = c->transport == T_SSE;
  *err = NULL;
  if (rc != CURLE_OK) {
    if (curl_gone(rc)) c->dead = 1;
    *err = rc == CURLE_WRITE_ERROR ? MCP_TOO_BIG : curl_easy_strerror(rc);
    return NULL;
  }
  long status = 0;
  curl_easy_getinfo(t->easy, CURLINFO_RESPONSE_CODE, &status);
  /* A legacy server forgets a session when it restarts and answers 404 for
   * it; the session is over, and only a new handshake gets another. */
  if (status == 404 && c->session) {
    c->dead = 1;
    *err = "the server no longer knows this session (HTTP 404)";
    return NULL;
  }
  /* 401/403 is the server asking for credentials, not a broken server: say
   * so in words lua/mcphost.lua can act on (refresh an OAuth token, or tell
   * the user to sign in) instead of "no JSON-RPC response". */
  if (status == 401 || status == 403) {
    *err = seterr(c, "the server requires authorization (HTTP %ld)", status);
    return NULL;
  }
  if (may_defer && status >= 400) {
    *err = seterr(c, "the server refused the message (HTTP %ld)", status);
    return NULL;
  }
  cJSON *resp = (status != 202 && t->g.len > 0) ? cJSON_Parse(t->g.buf) : NULL;
  if (resp && !is_response(resp)) { cJSON_Delete(resp); resp = NULL; }
  if (!resp && !may_defer) *err = "no JSON-RPC response in HTTP body";
  return resp;
}

static void xfer_done(boggart_xfer *x, CURLcode rc);

/* Start what may start. Requests run side by side, but nothing overtakes a
 * message sent before it that expects no answer: a server that got tools/list
 * ahead of notifications/initialized may refuse it. */
static void xfers_run(mcpio *io) {
  for (hxfer *t = io->xfers; t; t = t->next) {
    if (!t->started) {
      t->started = 1;
      if (boggart_http_start(io->http, t->easy, &t->x) != 0) {
        xfer_done(&t->x, CURLE_FAILED_INIT); /* which runs the rest */
        return;
      }
    }
    if (t->id < 0) return;
  }
}

/* On the loop: a POST is over. Park its answer for whoever waits for it, as
 * the stdio reader does. */
static void xfer_done(boggart_xfer *x, CURLcode rc) {
  hxfer *t = (hxfer *)x; /* x is the first member */
  mcpio *io = t->c->io;
  for (hxfer **pp = &io->xfers; *pp; pp = &(*pp)->next)
    if (*pp == t) { *pp = t->next; break; }
  /* a last event the server did not end with a blank line still counts */
  if (t->answer == A_STREAM && rc == CURLE_OK) ev_feed(&t->ev, "\n\n", 2, xfer_event, t);
  if (t->id >= 0 && !t->answered) {
    const char *err;
    cJSON *resp = http_answer(t, rc, &err);
    if (resp) push_pending(io, t->id, resp, NULL);
    else if (err) push_pending(io, t->id, NULL, strdup(err));
  }
  xfer_free(t);
  xfers_run(io);
}

static void xfer_drop(mcpio *io, hxfer **pp) {
  hxfer *t = *pp;
  *pp = t->next;
  if (t->started) boggart_http_stop(io->http, t->easy);
  xfer_free(t);
}

static void xfers_stop(mcpio *io) {
  while (io->xfers) xfer_drop(io, &io->xfers);
}

/* Give up on the POST of a call that ran out of time. */
static void xfer_cancel(mcpio *io, int id) {
  for (hxfer **pp = &io->xfers; *pp; pp = &(*pp)->next)
    if ((*pp)->id == id) { xfer_drop(io, pp); return; }
}

/* Queue one POST. Returns 0, or -1 with *err. */
static int http_send(mcpconn *c, int id, char *body /*owned*/, struct curl_slist *h /*owned*/,
                     const char **err) {
  hxfer *t = body ? calloc(1, sizeof(*t)) : NULL;
  if (!t) { free(body); curl_slist_free_all(h); *err = "out of memory"; return -1; }
  t->x.done = xfer_done;
  t->c = c; t->id = id; t->body = body; t->hdrs = h;
  CURL *e = t->easy = curl_easy_init();
  if (!e) { xfer_free(t); *err = "curl_easy_init failed"; return -1; }
  curl_easy_setopt(e, CURLOPT_URL, c->url);
  curl_easy_setopt(e, CURLOPT_POST, 1L);
  curl_easy_setopt(e, CURLOPT_POSTFIELDS, t->body);
  curl_easy_setopt(e, CURLOPT_HTTPHEADER, h);
  curl_easy_setopt(e, CURLOPT_WRITEFUNCTION, xfer_write);
  curl_easy_setopt(e, CURLOPT_WRITEDATA, t);
  curl_easy_setopt(e, CURLOPT_HEADERFUNCTION, hdr_cb);
  curl_easy_setopt(e, CURLOPT_HEADERDATA, c);
  curl_easy_setopt(e, CURLOPT_TIMEOUT, c->up && id >= 0 ? (long)MCP_POST_MAX : req_timeout_s(c));
  curl_easy_setopt(e, CURLOPT_NOSIGNAL, 1L);
  /* no idle keep-alive socket left on the loop, where it would hold a process
   * that has nothing more to do */
  curl_easy_setopt(e, CURLOPT_FORBID_REUSE, 1L);
  hxfer **pp = &c->io->xfers;
  while (*pp) pp = &(*pp)->next;
  *pp = t;
  xfers_run(c->io);
  return 0;
}

/* POST one JSON-RPC request; its answer lands on the pending list. */
static int http_request(mcpconn *c, const char *method, int id, cJSON *params /*owned*/,
                        const char **err) {
  /* Read the mirrored fields before build_request takes ownership of params. */
  char *name_hdr = NULL;
  if (c->era == ERA_MODERN) {
    const char *nm = mcp_name_of(params);
    if (nm) name_hdr = header_value(nm);
  }
  cJSON *req = build_request(method, id, params);
  char *body = cJSON_PrintUnformatted(req);
  cJSON_Delete(req);

  struct curl_slist *h = NULL;
  h = curl_slist_append(h, "content-type: application/json");
  h = curl_slist_append(h, "accept: application/json, text/event-stream");
  /* Must match the version in the body's _meta, or a modern server answers
   * HeaderMismatch; legacy servers want the negotiated version here too. */
  h = append_hdr(h, "mcp-protocol-version", c->proto ? c->proto : MCP_PROTO_LEGACY);
  if (c->era == ERA_MODERN) {
    h = append_hdr(h, "mcp-method", method);
    if (name_hdr) h = append_hdr(h, "mcp-name", name_hdr);
  } else if (c->session) {
    h = append_hdr(h, "mcp-session-id", c->session);
  }
  free(name_hdr);
  for (struct curl_slist *u = c->user_headers; u; u = u->next) h = curl_slist_append(h, u->data);
  return http_send(c, id, body, h, err);
}

/* ---- legacy SSE transport (2024-11-05) -------------------------------------
 * The transport Streamable HTTP replaced, and still what many hosted servers
 * and imported Claude configs use. The client opens a GET event stream; the
 * server's first event, `endpoint`, names the URL to POST JSON-RPC messages
 * to; each POST is only accepted (202), and every response and notification
 * comes back as a `message` event on the stream. It predates server/discover,
 * so a connection goes straight to the initialize handshake.
 *
 * The stream is a curl transfer on the loop. Its write callback frames events
 * and hands messages to io_incoming, so a response lands on the same pending
 * list a stdio response does and every waiter above this is unchanged. */

/* scheme://host[:port] of a URL, as a length into it (0 if it has none) */
static size_t url_origin_len(const char *u) {
  const char *se = strstr(u, "://");
  if (!se) return 0;
  const char *path = strpbrk(se + 3, "/?#");
  return path ? (size_t)(path - u) : strlen(u);
}

/* The endpoint the server named, resolved against the stream's URL. A server
 * may only name an endpoint on its own origin: the configured headers (bearer
 * tokens, usually) go with every POST, and a stream that could point them at
 * another host would hand those credentials to whoever it named. */
static char *resolve_endpoint(mcpio *io, const char *ref) {
  const char *base = io->sse_url;
  size_t olen = url_origin_len(base);
  if (!olen) return NULL;
  size_t rlen = strlen(ref);
  if (url_origin_len(ref)) {
    if (url_origin_len(ref) != olen || strncmp(ref, base, olen) != 0) { io->sse_bad = 1; return NULL; }
    return strdup(ref);
  }
  size_t keep = olen; /* an absolute path keeps only the origin */
  if (ref[0] != '/') {
    /* relative: the directory of the stream's path */
    size_t blen = strcspn(base + olen, "?#") + olen;
    keep = blen;
    while (keep > olen && base[keep - 1] != '/') keep--;
  }
  int slash = (ref[0] != '/' && (keep == olen || base[keep - 1] != '/'));
  char *out = malloc(keep + (size_t)slash + rlen + 1);
  if (!out) return NULL;
  memcpy(out, base, keep);
  if (slash) out[keep] = '/';
  memcpy(out + keep + slash, ref, rlen + 1);
  return out;
}

static void sse_event(void *ud, const char *name, const char *data) {
  mcpio *io = ud;
  if (name && strcmp(name, "endpoint") == 0) {
    if (!io->endpoint && data[0]) io->endpoint = resolve_endpoint(io, data);
  } else if (data[0] && (!name || strcmp(name, "message") == 0)) {
    cJSON *msg = cJSON_Parse(data);
    if (msg) io_incoming(io, msg);
  }
}

static size_t sse_write(char *ptr, size_t sz, size_t nm, void *ud) {
  mcpio *io = ud;
  size_t n = sz * nm;
  if (ev_feed(&io->ev, ptr, n, sse_event, io)) return n;
  io->too_big = 1; /* aborts the transfer: the stream is then over */
  return 0;
}

static void sse_done(boggart_xfer *x, CURLcode rc) {
  mcpio *io = (mcpio *)((char *)x - offsetof(mcpio, sse_x));
  io->eof = 1; /* the stream is the connection: over is over */
  io->sse_result = (long)rc;
}

static void sse_close(mcpio *io) {
  if (!io || !io->sse) return;
  boggart_http_stop(io->http, io->sse);
  curl_easy_cleanup(io->sse);
  io->sse = NULL;
  if (io->sse_hdrs) { curl_slist_free_all(io->sse_hdrs); io->sse_hdrs = NULL; }
}

/* ---- request start / completion ------------------------------------------ */
/* Send a request and return its id (or -1 with *err). Takes ownership of
 * params. Nothing blocks: the answer, or why a POST failed, reaches the pending
 * list from the loop on every transport. */
static int start_call(mcpconn *c, const char *method, cJSON *params, const char **err) {
  *err = NULL;
  if (c->dead || !c->io) {
    if (params) cJSON_Delete(params);
    *err = "connection is dead";
    return -1;
  }
  int id = c->next_id++;
  if (c->era == ERA_MODERN) params = with_meta(c, params);
  if (c->transport == T_STDIO) {
    cJSON *req = build_request(method, id, params);
    int rc = stdio_send(c, req);
    cJSON_Delete(req);
    if (rc != 0) { c->dead = 1; *err = "write to server failed"; return -1; }
    return id;
  }
  return http_request(c, method, id, params, err) == 0 ? id : -1;
}

/* Comma-joined array of strings, truncated to fit. For error text only. */
static void join_strings(cJSON *arr, char *buf, size_t n) {
  size_t used = 0;
  buf[0] = 0;
  cJSON *v;
  cJSON_ArrayForEach(v, arr) {
    if (!cJSON_IsString(v)) continue;
    int w = snprintf(buf + used, n - used, "%s%s", used ? ", " : "", v->valuestring);
    if (w < 0 || (size_t)w >= n - used) { used = n - 1; break; }
    used += (size_t)w;
  }
}

/* Human-readable text for a JSON-RPC error object. UnsupportedProtocolVersion
 * carries the versions the server does support, and that list is the whole
 * diagnosis, so it goes into the message rather than being dropped. */
static const char *rpc_error_text(mcpconn *c, cJSON *errobj) {
  cJSON *msg = cJSON_GetObjectItem(errobj, "message");
  cJSON *code = cJSON_GetObjectItem(errobj, "code");
  const char *m = cJSON_IsString(msg) ? msg->valuestring : "unknown";
  cJSON *data = cJSON_GetObjectItem(errobj, "data");
  cJSON *sup = data ? cJSON_GetObjectItem(data, "supported") : NULL;
  if (cJSON_IsNumber(code) && code->valueint == MCP_E_BAD_VERSION && cJSON_IsArray(sup)) {
    char list[256];
    join_strings(sup, list, sizeof(list));
    return seterr(c, "mcp error: %s (server supports: %s)", m, list);
  }
  return seterr(c, "mcp error: %s", m);
}

/* Whether a result may be handed to the caller as the answer, or the reason it
 * may not.
 *
 * 2026-07-28 made every result polymorphic: `resultType` says whether what came
 * back is the answer ("complete") or a request for more input from the client
 * ("input_required", the MRTR pattern -- the server wants an elicitation, a
 * sampling turn or the roots list before it can finish). An older server sends
 * no resultType at all, and clients MUST read that absence as "complete".
 *
 * The trap this exists to close: an input_required result still looks like a
 * plausible object, and passing it up as though it were the tool's output would
 * hand the model an interim protocol artefact and call it an answer.
 *
 * It is taken up only for a call that keeps what it takes to go round again
 * (input_required, below); anywhere else it is an error. */
static const char *bad_result_type(mcpconn *c, cJSON *result) {
  if (!result || c->era != ERA_MODERN) return NULL;
  cJSON *rt = cJSON_GetObjectItem(result, "resultType");
  if (!cJSON_IsString(rt)) return NULL; /* absent == complete */
  if (strcmp(rt->valuestring, "complete") == 0) return NULL;
  if (strcmp(rt->valuestring, "input_required") == 0)
    return "mcp: the server asked for more input where it may not, so nothing was completed";
  /* An unrecognized resultType MUST be treated as invalid, not guessed at. */
  return seterr(c, "mcp: unrecognized resultType '%s'", rt->valuestring);
}

/* ---- input_required: a call in several round trips -------------------------
 * How a 2026-07-28 server asks the client something. Its result is not the
 * answer but `inputRequests`, a map of requests like the ones older servers
 * send, and `requestState`, a string only the server understands; one of the
 * two may be missing. The client answers each request and sends the original
 * request again, under a new id, with `inputResponses` under the same keys and
 * the state exactly as it came. The server keeps nothing in between, and may
 * ask again. Only these three requests may be answered so. */
static const char *takes_input(const char *method) {
  static const char *const M[] = { "tools/call", "prompts/get", "resources/read" };
  for (size_t i = 0; i < sizeof(M) / sizeof(M[0]); i++)
    if (strcmp(method, M[i]) == 0) return M[i];
  return NULL;
}

/* The declared capability a request from the server comes under, or 0. */
static int ask_cap(const cJSON *method) {
  if (!cJSON_IsString(method)) return 0;
  const char *m = method->valuestring;
  return strcmp(m, "roots/list") == 0 ? CC_ROOTS
       : strcmp(m, "sampling/createMessage") == 0 ? CC_SAMPLING
       : strcmp(m, "elicitation/create") == 0 ? CC_ELICIT : 0;
}

/* Take an input_required result up: the caller of call_poll goes on from there
 * (call_wait). NULL, or why it cannot be. */
static const char *input_required(mcpcall *h, cJSON *result) {
  cJSON *reqs = cJSON_DetachItemFromObject(result, "inputRequests");
  cJSON *state = cJSON_DetachItemFromObject(result, "requestState");
  const char *bad = NULL;
  cJSON *r;
  if ((reqs && !cJSON_IsObject(reqs)) || (state && !cJSON_IsString(state)) || (!reqs && !state))
    bad = "mcp: the server asked for more input without saying what";
  /* a round that only has us come back counts as one, or it could go on for ever */
  h->asks += reqs && reqs->child ? cJSON_GetArraySize(reqs) : 1;
  if (!bad && h->asks > MCP_MAX_ASKS) bad = "mcp: the server asked too much within one call";
  cJSON_ArrayForEach(r, reqs) {
    if (!bad && !(ask_cap(cJSON_GetObjectItem(r, "method")) & h->c->ccaps))
      bad = "mcp: the server asked for input this client did not offer";
  }
  if (bad) { cJSON_Delete(reqs); cJSON_Delete(state); return bad; }
  h->wanted = reqs;
  h->answers = reqs ? cJSON_CreateObject() : NULL;
  h->state = state;
  h->again = 1;
  return NULL;
}

/* Everything asked for is answered: send the original request again. */
static void input_send(mcpcall *h) {
  cJSON *params = h->params ? cJSON_Duplicate(h->params, 1) : cJSON_CreateObject();
  if (h->answers) cJSON_AddItemToObject(params, "inputResponses", h->answers);
  if (h->state) cJSON_AddItemToObject(params, "requestState", h->state);
  cJSON_Delete(h->wanted);
  h->wanted = h->answers = h->state = NULL;
  h->again = 0;
  const char *err = NULL;
  h->id = start_call(h->c, h->method, params, &err);
  if (h->id < 0) { h->err = strdup(err ? err : "mcp request failed"); h->done = 1; }
  h->deadline = now_ms() + h->c->call_ms;
}

static void call_finish(mcpcall *h, cJSON *resp /*owned*/) {
  if (h->want_raw) {
    h->out = cJSON_PrintUnformatted(resp);
    if (!h->out) h->out = strdup("{}");
    cJSON_Delete(resp);
    h->done = 1;
    return;
  }
  cJSON *errobj = cJSON_GetObjectItem(resp, "error");
  if (errobj) {
    h->err = strdup(rpc_error_text(h->c, errobj));
  } else {
    cJSON *result = cJSON_GetObjectItem(resp, "result");
    capture_server_info(h->c, result);
    cJSON *rt = h->method ? cJSON_GetObjectItem(result, "resultType") : NULL;
    int more = cJSON_IsString(rt) && strcmp(rt->valuestring, "input_required") == 0;
    const char *bad = more ? input_required(h, result) : bad_result_type(h->c, result);
    if (more && !bad) { cJSON_Delete(resp); return; }
    if (bad) {
      h->err = strdup(bad);
      cJSON_Delete(resp);
      h->done = 1;
      return;
    }
    cJSON *pick = result;
    if (h->want_tools && result) {
      cJSON *t = cJSON_GetObjectItem(result, "tools");
      if (t) pick = t;
    }
    h->out = pick ? cJSON_PrintUnformatted(pick) : NULL;
    if (!h->out) h->out = strdup(h->want_tools ? "[]" : "{}");
  }
  cJSON_Delete(resp);
  h->done = 1;
}

/* Why a connection that is over never answered. */
static const char *gone_text(const mcpio *io) {
  return io && io->too_big ? "no response (" MCP_TOO_BIG ")" : "no response (server exited)";
}

/* One step towards completion: look for our response, otherwise let the loop
 * run (at most wait_ms) and look again. */
static void call_poll(mcpcall *h, int wait_ms) {
  if (h->done) return;
  mcpconn *c = h->c;
  char *failed;
  cJSON *resp = take_pending(c->io, h->id, &failed);
  if (!resp && !failed) {
    mcp_pump(wait_ms);
    resp = take_pending(c->io, h->id, &failed);
  }
  if (resp) { call_finish(h, resp); return; }
  if (failed) { h->err = failed; h->failed = 1; h->done = 1; return; }
  if (!c->io || c->io->eof || c->io->io_err) {
    c->dead = 1;
    h->err = strdup(gone_text(c->io));
    h->done = 1;
    return;
  }
  if (h->deadline && now_ms() >= h->deadline) {
    xfer_cancel(c->io, h->id);
    h->err = strdup("no response (timeout)");
    h->done = 1;
  }
}

/* Blocking round trip, for callers that cannot yield (the connect path).
 * Returns the whole JSON-RPC response -- error responses included, because the
 * version probe decides what kind of server it is talking to from the error
 * *code* -- or NULL with *err set when nothing came back at all. */
static cJSON *transact_raw(mcpconn *c, const char *method, cJSON *params,
                           int timeout_s, const char **err) {
  int id = start_call(c, method, params, err);
  if (id < 0) return NULL;
  uint64_t deadline = now_ms() + (uint64_t)timeout_s * 1000;
  for (;;) {
    char *failed;
    cJSON *resp = take_pending(c->io, id, &failed);
    if (!resp && !failed) mcp_pump(MCP_SLICE_MS);
    if (!resp && !failed) resp = take_pending(c->io, id, &failed);
    if (resp) return resp;
    if (failed) { *err = seterr(c, "%s", failed); free(failed); return NULL; }
    if (!c->io || c->io->eof || c->io->io_err) {
      c->dead = 1; *err = gone_text(c->io); return NULL;
    }
    if (now_ms() >= deadline) { *err = "no response (timeout)"; return NULL; }
  }
}

/* transact_raw, reduced to the success case: the detached "result" (caller
 * owns) or NULL with *err set. */
static cJSON *transact_sync(mcpconn *c, const char *method, cJSON *params, const char **err) {
  cJSON *resp = transact_raw(c, method, params, MCP_TIMEOUT, err);
  if (!resp) return NULL;
  cJSON *errobj = cJSON_GetObjectItem(resp, "error");
  if (errobj) {
    *err = rpc_error_text(c, errobj);
    cJSON_Delete(resp);
    return NULL;
  }
  cJSON *result = cJSON_DetachItemFromObject(resp, "result");
  cJSON_Delete(resp);
  return result ? result : cJSON_CreateObject();
}

/* Send one message that expects no answer: a notification, or our response
 * to a request the server made. Over HTTP it is a POST whose body (a 202, or
 * nothing) is ignored. */
static void post_json(mcpconn *c, cJSON *req /*owned*/) {
  if (c->dead || !c->io) { cJSON_Delete(req); return; }
  if (c->transport == T_STDIO) {
    stdio_send(c, req);
    cJSON_Delete(req);
    mcp_pump(0); /* let the write start immediately */
    return;
  }
  char *s = cJSON_PrintUnformatted(req);
  cJSON_Delete(req);
  struct curl_slist *hl = NULL;
  hl = curl_slist_append(hl, "content-type: application/json");
  hl = append_hdr(hl, "mcp-protocol-version", c->proto ? c->proto : MCP_PROTO_LEGACY);
  if (c->session) hl = append_hdr(hl, "mcp-session-id", c->session);
  for (struct curl_slist *u = c->user_headers; u; u = u->next) hl = curl_slist_append(hl, u->data);
  const char *err;
  http_send(c, -1, s, hl, &err); /* nobody waits for it: a failure shows on the next request */
}

/* Fire-and-forget notification (no id, no response awaited). Legacy only: the
 * modern revision defines no client-to-server notification we send. */
static void notify(mcpconn *c, const char *method) {
  post_json(c, build_request(method, -1, NULL));
}

/* Our answer to a request the server made: id echoed as the server sent it
 * (a number or a string), and either a result or an error. */
static void reply_result(mcpconn *c, cJSON *id /*borrowed*/, cJSON *result /*owned*/) {
  cJSON *o = cJSON_CreateObject();
  cJSON_AddStringToObject(o, "jsonrpc", "2.0");
  cJSON_AddItemToObject(o, "id", cJSON_Duplicate(id, 1));
  cJSON_AddItemToObject(o, "result", result ? result : cJSON_CreateObject());
  post_json(c, o);
}

static void reply_error(mcpconn *c, cJSON *id /*borrowed*/, int code, const char *msg) {
  cJSON *o = cJSON_CreateObject();
  cJSON_AddStringToObject(o, "jsonrpc", "2.0");
  cJSON_AddItemToObject(o, "id", cJSON_Duplicate(id, 1));
  cJSON *e = cJSON_AddObjectToObject(o, "error");
  cJSON_AddNumberToObject(e, "code", code);
  cJSON_AddStringToObject(e, "message", msg ? msg : "error");
  post_json(c, o);
}

/* Answer what needs no Lua: ping (every client MUST answer it, capability or
 * not). Returns 1 when the request was answered here. */
static int sreq_builtin(mcpconn *c, cJSON *rq) {
  cJSON *m = cJSON_GetObjectItem(rq, "method");
  if (cJSON_IsString(m) && strcmp(m->valuestring, "ping") == 0) {
    reply_result(c, cJSON_GetObjectItem(rq, "id"), NULL);
    return 1;
  }
  return 0;
}

/* ---- version negotiation --------------------------------------------------
 * Legacy: initialize, then notifications/initialized. The version the server
 * answers with is the one in force from then on -- it may be older than the one
 * we asked for -- so it is what later requests (and the HTTP protocol header)
 * must quote. */
static int do_initialize(mcpconn *c, const char **err) {
  c->era = ERA_LEGACY;
  set_str(&c->proto, MCP_PROTO_LEGACY);

  cJSON *params = cJSON_CreateObject();
  cJSON_AddStringToObject(params, "protocolVersion", MCP_PROTO_LEGACY);
  cJSON_AddItemToObject(params, "capabilities", client_caps(c));
  cJSON_AddItemToObject(params, "clientInfo", client_info());

  cJSON *result = transact_sync(c, "initialize", params, err);
  if (!result) return -1;
  cJSON *pv = cJSON_GetObjectItem(result, "protocolVersion");
  if (cJSON_IsString(pv)) set_str(&c->proto, pv->valuestring);
  capture_server_info(c, result);
  cJSON_Delete(result);
  notify(c, "notifications/initialized");
  return 0;
}

/* The newest revision we and the server both speak, or NULL. */
static const char *pick_modern_version(cJSON *list) {
  if (!cJSON_IsArray(list)) return NULL;
  for (int i = 0; i < N_MODERN_VERSIONS; i++) {
    cJSON *v;
    cJSON_ArrayForEach(v, list) {
      if (cJSON_IsString(v) && strcmp(v->valuestring, MODERN_VERSIONS[i]) == 0)
        return MODERN_VERSIONS[i];
    }
  }
  return NULL;
}

/* Whether the list offers a revision older than the oldest modern one, i.e.
 * one that would be reached through the initialize handshake. Version strings
 * are ISO dates, so the comparison is a strcmp. */
static int has_legacy_version(cJSON *list) {
  if (!cJSON_IsArray(list)) return 0;
  cJSON *v;
  cJSON_ArrayForEach(v, list) {
    if (cJSON_IsString(v) && strcmp(v->valuestring, MODERN_VERSIONS[N_MODERN_VERSIONS - 1]) < 0)
      return 1;
  }
  return 0;
}

enum { PROBE_MODERN, PROBE_LEGACY, PROBE_FAIL };

/* Decide which generation this server speaks, by asking it something only a
 * modern server understands.
 *
 * `server/discover` is the probe because modern servers MUST implement it, it
 * needs no state, and its answer doubles as the version list. Three outcomes,
 * per the spec's backward-compatibility rules:
 *   - a result            -> modern; select a version from supportedVersions;
 *   - an error from the
 *     spec's own -320xx
 *     range              -> still modern (a modern server would not otherwise
 *                            emit one), so do NOT fall back to initialize --
 *                            retry the version it named instead;
 *   - anything else, or
 *     no answer at all   -> legacy; run the handshake.
 * The fallback deliberately is not keyed to one error code: legacy servers
 * answer an unknown pre-initialize method with whatever they feel like
 * (-32601 and -32602 are both common) or with nothing.
 *
 * The probe request itself is sent as a modern one -- era is set to modern
 * first, so start_call attaches _meta -- and unwound if the answer says legacy.
 * The version we announce while probing is our newest; if the server dislikes
 * it, it says so in an UnsupportedProtocolVersionError and we take its list. */
static int probe_discover(mcpconn *c, const char **err) {
  c->era = ERA_MODERN;
  set_str(&c->proto, MODERN_VERSIONS[0]);

  const char *terr = NULL;
  cJSON *resp = transact_raw(c, "server/discover", NULL, MCP_PROBE_TIMEOUT, &terr);
  if (!resp) {
    if (c->io && (c->io->eof || c->io->io_err)) { *err = terr; return PROBE_FAIL; }
    return PROBE_LEGACY; /* silence, or a transport that never answered */
  }

  cJSON *errobj = cJSON_GetObjectItem(resp, "error");
  if (errobj) {
    cJSON *code = cJSON_GetObjectItem(errobj, "code");
    int n = cJSON_IsNumber(code) ? code->valueint : 0;
    if (n == MCP_E_BAD_VERSION) {
      cJSON *data = cJSON_GetObjectItem(errobj, "data");
      cJSON *sup = data ? cJSON_GetObjectItem(data, "supported") : NULL;
      const char *pick = pick_modern_version(sup);
      if (pick) { set_str(&c->proto, pick); cJSON_Delete(resp); return PROBE_MODERN; }
      if (has_legacy_version(sup)) { cJSON_Delete(resp); return PROBE_LEGACY; }
      char list[256];
      join_strings(sup, list, sizeof(list));
      *err = seterr(c, "server speaks no protocol version boggart supports "
                    "(it offers: %s; boggart speaks %s and %s or earlier)",
                    list[0] ? list : "nothing it would name",
                    MCP_PROTO_MODERN, MCP_PROTO_LEGACY);
      cJSON_Delete(resp);
      return PROBE_FAIL;
    }
    /* Other reserved codes still identify a modern server; whatever it is
     * unhappy about will resurface on the real requests, with its own message. */
    int modern = (n == MCP_E_HEADER_MISMATCH || n == MCP_E_MISSING_CAP);
    cJSON_Delete(resp);
    return modern ? PROBE_MODERN : PROBE_LEGACY;
  }

  cJSON *result = cJSON_GetObjectItem(resp, "result");
  cJSON *sup = result ? cJSON_GetObjectItem(result, "supportedVersions") : NULL;
  const char *pick = pick_modern_version(sup);
  if (!pick && cJSON_IsArray(sup)) {
    if (has_legacy_version(sup)) { cJSON_Delete(resp); return PROBE_LEGACY; }
    char list[256];
    join_strings(sup, list, sizeof(list));
    *err = seterr(c, "server speaks no protocol version boggart supports "
                  "(it offers: %s; boggart speaks %s and %s or earlier)",
                  list[0] ? list : "nothing it would name",
                  MCP_PROTO_MODERN, MCP_PROTO_LEGACY);
    cJSON_Delete(resp);
    return PROBE_FAIL;
  }
  /* A result with no supportedVersions is non-conforming; it answered a modern
   * method, so take it at its word and keep the version we announced. */
  if (pick) set_str(&c->proto, pick);
  capture_server_info(c, result);
  cJSON_Delete(resp);
  return PROBE_MODERN;
}

static int negotiate(mcpconn *c, const char **err)
  __attribute__((unused));
static int negotiate(mcpconn *c, const char **err) {
  switch (probe_discover(c, err)) {
    case PROBE_MODERN: return 0;
    case PROBE_FAIL: return -1;
    default: return do_initialize(c, err); /* PROBE_LEGACY */
  }
}

/* Yieldable connect: the same handshake as negotiate(), but each round-trip
 * uses call_wait so a studio core-thread can return to the frame loop. Off a
 * coroutine it still pumps in 50ms slices, matching the old blocking path. */
enum { PH_PROBE = 1, PH_INIT = 2 };
#define HANDLE_IDX 4
static int connect_cont(lua_State *L, int status, lua_KContext phase);
static mcpcall *new_call(lua_State *L, int conn_idx, mcpconn *c, int id, int want_tools);
static void conn_teardown(mcpconn *c);

static int connect_fail(lua_State *L, mcpconn *c, const char *err) {
  /* err may be c->errtext, which the teardown frees: copy it out first */
  lua_pushnil(L);
  lua_pushstring(L, err ? err : "MCP negotiation failed");
  c->dead = 1;
  conn_teardown(c);
  return 2;
}

static cJSON *call_raw_json(mcpcall *h) {
  if (!h->out) return NULL;
  return cJSON_Parse(h->out);
}

static int start_raw_call(lua_State *L, mcpconn *c, const char *method, cJSON *params,
                          int timeout_s, const char **err) {
  int id = start_call(c, method, params, err);
  if (id < 0) return -1;
  lua_settop(L, HANDLE_IDX - 1);
  mcpcall *h = new_call(L, 2, c, id, 0);
  h->want_raw = 1;
  /* while connecting over HTTP the POST's own timeout ends the call, and says
   * what happened */
  h->deadline = c->transport == T_HTTP ? 0 : now_ms() + (uint64_t)timeout_s * 1000;
  if (c->connect_deadline && h->deadline > c->connect_deadline) h->deadline = c->connect_deadline;
  return 0;
}

/* Send the legacy initialize; connect_cont(PH_INIT) collects the answer. */
static int start_initialize(lua_State *L, mcpconn *c, const char **err) {
  c->era = ERA_LEGACY;
  set_str(&c->proto, MCP_PROTO_LEGACY);
  cJSON *params = cJSON_CreateObject();
  cJSON_AddStringToObject(params, "protocolVersion", MCP_PROTO_LEGACY);
  cJSON_AddItemToObject(params, "capabilities", client_caps(c));
  cJSON_AddItemToObject(params, "clientInfo", client_info());
  return start_raw_call(L, c, "initialize", params, MCP_TIMEOUT, err);
}

static int connect_cont(lua_State *L, int status, lua_KContext phase) {
  (void)status;
  lua_settop(L, HANDLE_IDX);
  mcpcall *h = (mcpcall *)luaL_checkudata(L, HANDLE_IDX, API_TYPE_CALL);
  mcpconn *c = (mcpconn *)luaL_checkudata(L, 2, API_TYPE_MCP);

  if (!h->done) {
    if (lua_isyieldable(L)) {
      call_poll(h, MCP_YIELD_MS);
      if (!h->done) {
        wake_soon();
        lua_pushliteral(L, "io");
        lua_pushvalue(L, HANDLE_IDX);
        return lua_yieldk(L, 2, phase, connect_cont);
      }
    } else {
      while (!h->done) call_poll(h, MCP_SLICE_MS);
    }
  }

  if (h->failed) return connect_fail(L, c, h->err);
  const char *err = NULL;
  if (phase == PH_PROBE) {
    cJSON *resp = call_raw_json(h);
    int pr;
    if (!resp) {
      const char *terr = h->err;
      if (c->io && (c->io->eof || c->io->io_err)) {
        return connect_fail(L, c, terr ? terr : gone_text(c->io));
      }
      pr = PROBE_LEGACY;
    } else {
      pr = PROBE_LEGACY;
      cJSON *errobj = cJSON_GetObjectItem(resp, "error");
      if (errobj) {
        cJSON *code = cJSON_GetObjectItem(errobj, "code");
        int n = cJSON_IsNumber(code) ? code->valueint : 0;
        if (n == MCP_E_BAD_VERSION) {
          cJSON *data = cJSON_GetObjectItem(errobj, "data");
          cJSON *sup = data ? cJSON_GetObjectItem(data, "supported") : NULL;
          const char *pick = pick_modern_version(sup);
          if (pick) { set_str(&c->proto, pick); pr = PROBE_MODERN; }
          else if (has_legacy_version(sup)) pr = PROBE_LEGACY;
          else {
            char list[256];
            join_strings(sup, list, sizeof(list));
            err = seterr(c, "server speaks no protocol version boggart supports "
                          "(it offers: %s; boggart speaks %s and %s or earlier)",
                          list[0] ? list : "nothing it would name",
                          MCP_PROTO_MODERN, MCP_PROTO_LEGACY);
            pr = PROBE_FAIL;
          }
        } else {
          int modern = (n == MCP_E_HEADER_MISMATCH || n == MCP_E_MISSING_CAP);
          pr = modern ? PROBE_MODERN : PROBE_LEGACY;
        }
      } else {
        cJSON *result = cJSON_GetObjectItem(resp, "result");
        cJSON *sup = result ? cJSON_GetObjectItem(result, "supportedVersions") : NULL;
        const char *pick = pick_modern_version(sup);
        if (!pick && cJSON_IsArray(sup)) {
          if (has_legacy_version(sup)) pr = PROBE_LEGACY;
          else {
            char list[256];
            join_strings(sup, list, sizeof(list));
            err = seterr(c, "server speaks no protocol version boggart supports "
                          "(it offers: %s; boggart speaks %s and %s or earlier)",
                          list[0] ? list : "nothing it would name",
                          MCP_PROTO_MODERN, MCP_PROTO_LEGACY);
            pr = PROBE_FAIL;
          }
        } else {
          if (pick) set_str(&c->proto, pick);
          capture_server_info(c, result);
          pr = PROBE_MODERN;
        }
      }
      cJSON_Delete(resp);
    }
    if (pr == PROBE_FAIL) return connect_fail(L, c, err);
    if (pr == PROBE_MODERN) {
      c->connect_deadline = 0;
      c->up = c->io->stateless = 1;
      lua_settop(L, 2);
      return 1;
    }

    if (start_initialize(L, c, &err) != 0) return connect_fail(L, c, err);
    return connect_cont(L, 0, PH_INIT);
  }

  cJSON *resp = call_raw_json(h);
  if (!resp) return connect_fail(L, c, h->err ? h->err : "initialize failed");
  cJSON *errobj = cJSON_GetObjectItem(resp, "error");
  if (errobj) {
    err = rpc_error_text(c, errobj);
    cJSON_Delete(resp);
    return connect_fail(L, c, err);
  }
  cJSON *result = cJSON_GetObjectItem(resp, "result");
  cJSON *pv = result ? cJSON_GetObjectItem(result, "protocolVersion") : NULL;
  if (cJSON_IsString(pv)) set_str(&c->proto, pv->valuestring);
  capture_server_info(c, result);
  cJSON_Delete(resp);
  notify(c, "notifications/initialized");
  c->connect_deadline = 0;
  c->up = 1;
  lua_settop(L, 2);
  return 1;
}

/* ---- connection setup ----------------------------------------------------- */
static void free_strv(char **v) {
  if (!v) return;
  for (int i = 0; v[i]; i++) free(v[i]);
  free(v);
}

static char *join_env(const char *k, const char *v) {
  size_t kl = strlen(k), vl = strlen(v);
  char *s = malloc(kl + vl + 2);
  if (!s) return NULL;
  memcpy(s, k, kl); s[kl] = '=';
  memcpy(s + kl + 1, v, vl); s[kl + vl + 1] = 0;
  return s;
}

static int env_key_eq(const char *entry, const char *key, size_t klen) {
#ifdef _WIN32
  /* Windows environment names are case-insensitive. */
  for (size_t i = 0; i < klen; i++) {
    char a = entry[i], b = key[i];
    if (a >= 'a' && a <= 'z') a = (char)(a - 32);
    if (b >= 'a' && b <= 'z') b = (char)(b - 32);
    if (a != b || a == 0) return 0;
  }
#else
  if (strncmp(entry, key, klen) != 0) return 0;
#endif
  return entry[klen] == '=';
}

/* ${NAME} references to named secrets in the credential store (src/lauth.c,
 * BMUX-224), substituted here so the value never enters the Lua state. Only a
 * NAME the store holds is replaced; anything else is left as written (Lua has
 * already expanded environment variables, lua/mcpconfig.lua). Returns a
 * malloc'd string, or NULL on allocation failure. */
int boggart_auth_team_secret(const char *name, const char *member_teams, char *out, size_t n);
#define SECRET_MAX BOGGART_SECRET_MAX
/* `teams` is the comma-separated team list of the principal starting the
 * server (spec.principal_teams, set by lua/mcphost.lua). A name that is not
 * this user's own secret may be a team secret (BTEAM-75): it is filled in
 * when the teams meet, and with nothing when they do not, so a non-member's
 * server starts without the token rather than with a reference to it. */
static char *expand_secrets(const char *s, const char *teams) {
  size_t cap = strlen(s) + 1, len = 0;
  char *out = malloc(cap);
  if (!out) return NULL;
  const char *p = s;
  while (*p) {
    const char *val = NULL;
    size_t skip = 0;
    char name[64];
    char buf[SECRET_MAX];
    if (p[0] == '$' && p[1] == '{') {
      const char *end = strchr(p + 2, '}');
      size_t nl = end ? (size_t)(end - (p + 2)) : 0;
      if (end && nl > 0 && nl < sizeof(name)) {
        memcpy(name, p + 2, nl); name[nl] = 0;
        if (boggart_auth_secret(name, buf, sizeof(buf))) { val = buf; skip = nl + 3; }
        else if (boggart_auth_team_secret(name, teams, buf, sizeof(buf)) >= 0) {
          val = buf; skip = nl + 3;
        }
      }
    }
    const char *chunk = val ? val : p;
    size_t clen = val ? strlen(val) : 1;
    if (len + clen + 1 > cap) {
      size_t ncap = (len + clen + 1) * 2;
      char *g = realloc(out, ncap);
      if (!g) { if (val) memset(buf, 0, sizeof(buf)); free(out); return NULL; }
      out = g; cap = ncap;
    }
    memcpy(out + len, chunk, clen);
    len += clen;
    if (val) { memset(buf, 0, sizeof(buf)); p += skip; } else p++;
  }
  out[len] = 0;
  return out;
}

/* spec.env overrides on top of the inherited environment (uv_spawn replaces the
 * whole block, so the inherited part has to be materialised). NULL = inherit. */
/* spec.principal_teams, copied: the Lua string must not be held across the
 * stack changes below. "" when unset. */
static void spec_teams(lua_State *L, int spec_idx, char *out, size_t n) {
  out[0] = '\0';
  lua_getfield(L, spec_idx, "principal_teams");
  const char *t = lua_type(L, -1) == LUA_TSTRING ? lua_tostring(L, -1) : NULL;
  if (t && strlen(t) < n) snprintf(out, n, "%s", t);
  lua_pop(L, 1);
}

static char **build_env(lua_State *L, int spec_idx) {
  char teams[512];
  spec_teams(L, spec_idx, teams, sizeof(teams));
  lua_getfield(L, spec_idx, "env");
  if (!lua_istable(L, -1)) { lua_pop(L, 1); return NULL; }

  int n_over = 0;
  lua_pushnil(L);
  while (lua_next(L, -2)) {
    if (lua_type(L, -2) == LUA_TSTRING && lua_isstring(L, -1)) n_over++;
    lua_pop(L, 1);
  }
  if (n_over == 0) { lua_pop(L, 1); return NULL; }

  uv_env_item_t *items = NULL;
  int count = 0;
  if (uv_os_environ(&items, &count) != 0) { items = NULL; count = 0; }

  char **env = calloc((size_t)count + (size_t)n_over + 1, sizeof(char *));
  int len = 0;
  if (env) {
    for (int i = 0; i < count; i++) {
      /* Windows exposes per-drive cwd pseudo-variables named "=C:"; they are of
       * no use to a child MCP server and only confuse an env block we rebuild
       * by hand, so drop anything without a real name. */
      if (items[i].name[0] == '\0' || items[i].name[0] == '=') continue;
      char *e = join_env(items[i].name, items[i].value);
      if (e) env[len++] = e;
    }
  }
  if (items) uv_os_free_environ(items, count);
  if (!env) { lua_pop(L, 1); return NULL; }

  lua_pushnil(L);
  while (lua_next(L, -2)) {
    if (lua_type(L, -2) == LUA_TSTRING && lua_isstring(L, -1)) {
      const char *k = lua_tostring(L, -2);
      char *v = expand_secrets(lua_tostring(L, -1), teams);
      char *entry = v ? join_env(k, v) : NULL;
      if (v) { memset(v, 0, strlen(v)); free(v); }
      if (entry) {
        size_t klen = strlen(k);
        int slot = -1;
        for (int i = 0; i < len; i++) if (env_key_eq(env[i], k, klen)) { slot = i; break; }
        if (slot >= 0) { free(env[slot]); env[slot] = entry; }
        else env[len++] = entry;
      }
    }
    lua_pop(L, 1);
  }
  env[len] = NULL;
  lua_pop(L, 1); /* env table */
  return env;
}

typedef struct { uv_handle_t *want; int found; } walkfind;
static void walk_find(uv_handle_t *h, void *arg) {
  walkfind *w = (walkfind *)arg;
  if (h == w->want) w->found = 1;
}

static int connect_stdio(mcpconn *c, lua_State *L, int spec_idx, const char **err) {
  if (loop_ensure(L) != 0) { *err = "could not obtain the uv loop"; return -1; }

  lua_getfield(L, spec_idx, "command");
  const char *command = luaL_checkstring(L, -1);

  /* argv = command + args[] */
  int nargs = 0;
  lua_getfield(L, spec_idx, "args");
  if (lua_istable(L, -1)) nargs = (int)luaL_len(L, -1);
  char **argv = calloc((size_t)nargs + 2, sizeof(char *));
  if (!argv) { lua_pop(L, 2); *err = "out of memory"; return -1; }
  argv[0] = strdup(command);
  for (int i = 1; i <= nargs; i++) {
    lua_geti(L, -1, i);
    const char *a = lua_tostring(L, -1);
    argv[i] = strdup(a ? a : "");
    lua_pop(L, 1);
  }
  argv[nargs + 1] = NULL;
  lua_pop(L, 1); /* args */
  lua_pop(L, 1); /* command (argv[0] owns a copy) */

  char **envp = build_env(L, spec_idx);

  mcpio *io = c->io;
  if (uv_pipe_init(g_loop, &io->cin, 0) != 0) {
    free_strv(argv); free_strv(envp);
    *err = "uv_pipe_init failed";
    return -1;
  }
  io->cin.data = io; io->have_in = 1; io->refs++;
  if (uv_pipe_init(g_loop, &io->cout, 0) != 0) {
    free_strv(argv); free_strv(envp);
    *err = "uv_pipe_init failed";
    return -1;
  }
  io->cout.data = io; io->have_out = 1; io->refs++;

  uv_stdio_container_t stdio[3];
  stdio[0].flags = (uv_stdio_flags)(UV_CREATE_PIPE | UV_READABLE_PIPE);
  stdio[0].data.stream = (uv_stream_t *)&io->cin;
  stdio[1].flags = (uv_stdio_flags)(UV_CREATE_PIPE | UV_WRITABLE_PIPE);
  stdio[1].data.stream = (uv_stream_t *)&io->cout;
  /* stderr is not ours. A server that abort()s (llm-station does this on a
   * ZMQ bind race) used to dump its backtrace into the studio's terminal
   * and look like the window had crashed. UV_IGNORE: we do not care. */
  stdio[2].flags = UV_IGNORE;

  uv_process_options_t opts;
  memset(&opts, 0, sizeof(opts));
  opts.file = argv[0];
  opts.args = argv; /* libuv does the Windows quoting */
  opts.env = envp;  /* NULL = inherit */
  opts.stdio = stdio;
  opts.stdio_count = 3;
  opts.exit_cb = on_proc_exit;
  /* Detached so a child abort() cannot signal this process group. Hide the
   * console on Windows. The window must outlive any MCP server. */
  opts.flags = UV_PROCESS_WINDOWS_HIDE | UV_PROCESS_DETACHED;

  io->proc.data = io;
  int rc = uv_spawn(g_loop, &io->proc, &opts);
  free_strv(argv);
  free_strv(envp);
  if (rc != 0) {
    /* A failed uv_spawn may still leave the process handle registered with the
     * loop -- always so on Windows, and on unix whenever the failure was the
     * exec itself (libuv deliberately keeps the handle initialized there). The
     * memory is ours to free, so an orphan left in the loop's handle queue is a
     * use-after-free waiting to happen: ask the loop whether it knows the
     * handle, and adopt it for closing if it does. There is no child behind it,
     * so it must never be signalled -- its pid is still 0, and killing pid 0
     * would signal our own process group. */
    walkfind wf = { (uv_handle_t *)&io->proc, 0 };
    uv_walk(g_loop, walk_find, &wf);
    if (wf.found) { io->have_proc = 1; io->refs++; }
    *err = seterr(c, "spawn failed: %s", uv_strerror(rc));
    return -1;
  }
  io->have_proc = 1; io->proc_spawned = 1; io->refs++;

  rc = uv_read_start((uv_stream_t *)&io->cout, io_alloc, io_read);
  if (rc != 0) { *err = seterr(c, "uv_read_start failed: %s", uv_strerror(rc)); return -1; }
  return 0;
}

static int connect_http(mcpconn *c, lua_State *L, int spec_idx, const char **err) {
  if (loop_ensure(L) != 0) { *err = "could not obtain the uv loop"; return -1; }
  c->io->http = boggart_http_ctx(L);
  lua_getfield(L, spec_idx, "url");
  const char *url = luaL_checkstring(L, -1);
  c->url = strdup(url);
  lua_pop(L, 1);

  char teams[512];
  spec_teams(L, spec_idx, teams, sizeof(teams));
  lua_getfield(L, spec_idx, "headers");
  if (lua_istable(L, -1)) {
    int n = (int)luaL_len(L, -1);
    for (int i = 1; i <= n; i++) {
      lua_geti(L, -1, i);
      const char *hs = lua_tostring(L, -1);
      char *ex = hs ? expand_secrets(hs, teams) : NULL;
      /* a header line never carries a line break: a secret holding one would
       * otherwise smuggle a second header */
      if (ex && !strpbrk(ex, "\r\n")) c->user_headers = curl_slist_append(c->user_headers, ex);
      if (ex) { memset(ex, 0, strlen(ex)); free(ex); }
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 1);
  return 0;
}

/* Open the event stream; sse_cont waits for its endpoint event. connect_http has
 * already read the URL and headers; the URL is the stream's, and c->url
 * becomes the endpoint the server names. */
static int connect_sse(mcpconn *c, lua_State *L, int spec_idx, const char **err) {
  if (connect_http(c, L, spec_idx, err) != 0) return -1;
  mcpio *io = c->io;
  io->sse_url = c->url;
  c->url = NULL;
  CURL *e = curl_easy_init();
  if (!e) { *err = "curl init failed"; return -1; }
  io->sse_hdrs = curl_slist_append(NULL, "accept: text/event-stream");
  for (struct curl_slist *u = c->user_headers; u; u = u->next)
    io->sse_hdrs = curl_slist_append(io->sse_hdrs, u->data);
  curl_easy_setopt(e, CURLOPT_URL, io->sse_url);
  curl_easy_setopt(e, CURLOPT_HTTPGET, 1L);
  curl_easy_setopt(e, CURLOPT_HTTPHEADER, io->sse_hdrs);
  curl_easy_setopt(e, CURLOPT_WRITEFUNCTION, sse_write);
  curl_easy_setopt(e, CURLOPT_WRITEDATA, io);
  curl_easy_setopt(e, CURLOPT_NOSIGNAL, 1L);
  curl_easy_setopt(e, CURLOPT_CONNECTTIMEOUT, (long)MCP_PROBE_TIMEOUT);
  curl_easy_setopt(e, CURLOPT_FAILONERROR, 1L); /* a 4xx/5xx is no stream */
  io->sse_x.done = sse_done;
  if (boggart_http_start(io->http, e, &io->sse_x) != 0) {
    curl_easy_cleanup(e);
    *err = "could not start the event stream";
    return -1;
  }
  io->sse = e;
  return 0;
}

/* connect, legacy SSE: wait for the endpoint event, then the handshake.
 * Yields like the rest of the connect when it can. */
static int sse_cont(lua_State *L, int status, lua_KContext deadline) {
  (void)status;
  lua_settop(L, 2);
  mcpconn *c = (mcpconn *)luaL_checkudata(L, 2, API_TYPE_MCP);
  mcpio *io = c->io;
  int yields = lua_isyieldable(L);
  while (io && !io->endpoint && !io->eof && !io->sse_bad && now_ms() < (uint64_t)deadline) {
    mcp_pump(yields ? MCP_YIELD_MS : MCP_SLICE_MS);
    if (!yields || io->endpoint) continue;
    wake_soon();
    lua_pushliteral(L, "io");
    return lua_yieldk(L, 1, deadline, sse_cont);
  }
  const char *err = NULL;
  if (!io) err = "the connection was closed";
  else if (io->sse_bad) err = "the SSE server named an endpoint on another origin";
  else if (!io->endpoint && io->eof && io->sse_result)
    err = seterr(c, "the SSE stream failed: %s", curl_easy_strerror((CURLcode)io->sse_result));
  else if (!io->endpoint)
    err = io->eof ? "the SSE stream ended before it named an endpoint"
                  : "the SSE stream named no endpoint in time";
  if (err) return connect_fail(L, c, seterr(c, "failed to start MCP transport: %s", err));
  c->url = strdup(io->endpoint);
  /* SSE servers predate server/discover: no probe, straight to the handshake */
  if (start_initialize(L, c, &err) != 0) return connect_fail(L, c, err);
  return connect_cont(L, 0, PH_INIT);
}

/* ---- teardown ------------------------------------------------------------- */
/* Close the child down, giving libuv a chance to reap it, then hand the io
 * struct over to the close callbacks (the last one frees it). */
static void io_shutdown(mcpio *io) {
  if (!io) return;
  xfers_stop(io);
  sse_close(io);
  if (io->have_out && !uv_is_closing((uv_handle_t *)&io->cout)) {
    uv_read_stop((uv_stream_t *)&io->cout);
    uv_close((uv_handle_t *)&io->cout, on_close);
  }
  if (io->have_in && !uv_is_closing((uv_handle_t *)&io->cin))
    uv_close((uv_handle_t *)&io->cin, on_close); /* EOF on stdin: most servers exit */
  if (io->have_proc) {
    if (io->proc_spawned && !io->proc_exited) {
      uv_process_kill(&io->proc, SIGTERM);
      uint64_t deadline = now_ms() + 200;
      while (!io->proc_exited && now_ms() < deadline) mcp_pump(20);
      if (!io->proc_exited) {
        uv_process_kill(&io->proc, SIGKILL);
        deadline = now_ms() + 200;
        while (!io->proc_exited && now_ms() < deadline) mcp_pump(20);
      }
    }
    if (!uv_is_closing((uv_handle_t *)&io->proc)) uv_close((uv_handle_t *)&io->proc, on_close);
  }
  io_release(io); /* drop the owner reference */
  mcp_pump(0);    /* run the close callbacks now rather than at the next call */
  mcp_pump(0);
}

static void conn_teardown(mcpconn *c) {
  io_shutdown(c->io);
  c->io = NULL;
  if (c->user_headers) { curl_slist_free_all(c->user_headers); c->user_headers = NULL; }
  free(c->url); c->url = NULL;
  free(c->session); c->session = NULL;
  free(c->server_info); c->server_info = NULL;
  free(c->proto); c->proto = NULL;
  free(c->caps); c->caps = NULL;
  free(c->instructions); c->instructions = NULL;
  free(c->errtext); c->errtext = NULL;
}

/* ---- Lua entry points ----------------------------------------------------- */
static int l_connect(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_getfield(L, 1, "transport");
  const char *t = luaL_optstring(L, -1, "stdio");
  int transport = (strcmp(t, "http") == 0) ? T_HTTP : (strcmp(t, "sse") == 0) ? T_SSE : T_STDIO;
  lua_pop(L, 1);

  lua_settop(L, 1);
  /* uservalue 1: the on_request handler */
  mcpconn *c = (mcpconn *)lua_newuserdatauv(L, sizeof(mcpconn), 1);
  memset(c, 0, sizeof(*c));
  c->transport = transport;
  c->next_id = 1;
  luaL_setmetatable(L, API_TYPE_MCP);
  lua_getfield(L, 1, "timeout_s");
  if (lua_isnumber(L, -1)) {
    lua_Number t = lua_tonumber(L, -1);
    if (t > 0 && t <= 3600) c->connect_deadline = now_ms() + (uint64_t)(t * 1000.0);
  }
  lua_pop(L, 1);
  c->call_ms = (uint64_t)MCP_TIMEOUT * 1000;
  lua_getfield(L, 1, "call_timeout_s");
  if (lua_isnumber(L, -1)) {
    lua_Number t = lua_tonumber(L, -1);
    if (t > 0 && t <= MCP_POST_MAX) c->call_ms = (uint64_t)(t * 1000.0);
  }
  lua_pop(L, 1);
  lua_getfield(L, 1, "client_caps");
  if (lua_istable(L, -1)) {
    static const struct { const char *k; int bit; } CC[] = {
      { "roots", CC_ROOTS }, { "sampling", CC_SAMPLING }, { "elicitation", CC_ELICIT } };
    for (size_t i = 0; i < sizeof(CC) / sizeof(CC[0]); i++) {
      lua_getfield(L, -1, CC[i].k);
      if (lua_toboolean(L, -1)) c->ccaps |= CC[i].bit;
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 1);

  c->io = calloc(1, sizeof(mcpio));
  if (!c->io) { lua_pushnil(L); lua_pushstring(L, "out of memory"); return 2; }
  c->io->refs = 1; /* the owner reference */

  const char *err = NULL;
  int rc = (transport == T_STDIO) ? connect_stdio(c, L, 1, &err)
         : (transport == T_SSE)   ? connect_sse(c, L, 1, &err)
                                  : connect_http(c, L, 1, &err);
  if (rc != 0) {
    const char *msg = seterr(c, "failed to start MCP transport: %s", err ? err : "unknown");
    lua_pushnil(L);
    lua_pushstring(L, msg); /* before the teardown frees it */
    c->dead = 1;
    conn_teardown(c);
    return 2;
  }

  err = NULL;
  if (transport == T_SSE) {
    uint64_t deadline = c->connect_deadline ? c->connect_deadline
                                            : now_ms() + (uint64_t)MCP_PROBE_TIMEOUT * 1000;
    return sse_cont(L, 0, (lua_KContext)deadline);
  }
  c->era = ERA_MODERN;
  set_str(&c->proto, MODERN_VERSIONS[0]);
  if (start_raw_call(L, c, "server/discover", NULL, MCP_PROBE_TIMEOUT, &err) != 0) {
    return connect_fail(L, c, err);
  }
  return connect_cont(L, 0, PH_PROBE);
}

static mcpconn *check_conn(lua_State *L) {
  return (mcpconn *)luaL_checkudata(L, 1, API_TYPE_MCP);
}

/* Create the call handle at the top of the stack, pinning the connection in its
 * uservalue so the userdata cannot be collected while the call is in flight. */
static mcpcall *new_call(lua_State *L, int conn_idx, mcpconn *c, int id, int want_tools) {
  mcpcall *h = (mcpcall *)lua_newuserdatauv(L, sizeof(mcpcall), 1);
  memset(h, 0, sizeof(*h));
  h->c = c;
  h->id = id;
  h->want_tools = want_tools;
  h->deadline = now_ms() + c->call_ms;
  luaL_setmetatable(L, API_TYPE_CALL);
  lua_pushvalue(L, conn_idx);
  lua_setiuservalue(L, -2, 1);
  return h;
}

static int call_push(lua_State *L, mcpcall *h) {
  if (h->err) { lua_pushnil(L); lua_pushstring(L, h->err); return 2; }
  lua_pushstring(L, h->out ? h->out : "{}");
  return 1;
}

static int call_wait(lua_State *L);

static int call_cont(lua_State *L, int status, lua_KContext ctx) {
  (void)status; (void)ctx;
  lua_settop(L, HANDLE_IDX);
  return call_wait(L);
}

/* ---- requests from the server ---------------------------------------------
 * A server may ask the client something in the middle of answering us -- a
 * tools/call that needs a model turn (sampling/createMessage), a person's
 * input (elicitation/create) or the roots it may work in (roots/list) -- and
 * it will not answer our request until we answer its. So whoever is waiting on
 * a connection answers its queued requests first; a waiter that only polled
 * would sit out the full timeout with the server sitting on the other side.
 *
 * The answer comes from the Lua handler installed by conn:on_request. It runs
 * under lua_pcallk with a continuation, so a handler that yields (a sampling
 * request is a model call, which yields "io" under the scheduler) suspends the
 * wait instead of failing with a yield across the C boundary. */

/* Push the connection's handler (uservalue 1 of the conn userdata at idx). */
static int push_handler(lua_State *L, int conn_idx) {
  lua_getiuservalue(L, conn_idx, 1);
  if (lua_isfunction(L, -1)) return 1;
  lua_pop(L, 1);
  return 0;
}

/* The next request that needs the handler, or NULL. ping is answered here,
 * and with no handler installed everything else is refused at once: an
 * unanswered request would hold the server until one of us times out. */
static cJSON *next_sreq(lua_State *L, mcpconn *c, int conn_idx) {
  for (;;) {
    cJSON *rq = take_sreq(c->io);
    if (!rq) return NULL;
    if (sreq_builtin(c, rq)) { cJSON_Delete(rq); continue; }
    if (!push_handler(L, conn_idx)) {
      cJSON *m = cJSON_GetObjectItem(rq, "method");
      reply_error(c, cJSON_GetObjectItem(rq, "id"), RPC_E_NO_METHOD,
                  seterr(c, "boggart does not handle %s", cJSON_IsString(m) ? m->valuestring : "that"));
      cJSON_Delete(rq);
      continue;
    }
    lua_pop(L, 1);
    return rq;
  }
}

/* Send the handler's answer. Stack: base = the request id (as JSON text),
 * then either the handler's three results or (status not OK) its error. */
static void sreq_answer(lua_State *L, mcpconn *c, int base, int status) {
  cJSON *id = cJSON_Parse(lua_tostring(L, base));
  if (!id) id = cJSON_CreateNull();
  if (status != LUA_OK && status != LUA_YIELD) {
    const char *e = lua_tostring(L, -1);
    reply_error(c, id, RPC_E_INTERNAL, e ? e : "the request handler failed");
  } else if (lua_type(L, base + 1) == LUA_TSTRING) {
    cJSON *res = cJSON_Parse(lua_tostring(L, base + 1));
    if (res && cJSON_IsObject(res)) reply_result(c, id, res);
    else {
      cJSON_Delete(res);
      reply_error(c, id, RPC_E_INTERNAL, "the request handler returned no JSON object");
    }
  } else {
    const char *e = lua_tostring(L, base + 2);
    int code = lua_isinteger(L, base + 3) ? (int)lua_tointeger(L, base + 3) : RPC_E_INTERNAL;
    reply_error(c, id, code, e ? e : "declined");
  }
  cJSON_Delete(id);
  lua_settop(L, base - 1);
}

/* Call the handler for one request: (method, params_json). The request id is
 * left at base so the continuation can answer it. */
static int sreq_call(lua_State *L, cJSON *rq /*owned*/, int conn_idx, lua_KFunction k) {
  char *ids = cJSON_PrintUnformatted(cJSON_GetObjectItem(rq, "id"));
  lua_pushstring(L, ids ? ids : "null");
  free(ids);
  push_handler(L, conn_idx);
  cJSON *m = cJSON_GetObjectItem(rq, "method");
  lua_pushstring(L, cJSON_IsString(m) ? m->valuestring : "");
  cJSON *p = cJSON_GetObjectItem(rq, "params");
  char *ps = p ? cJSON_PrintUnformatted(p) : NULL;
  lua_pushstring(L, ps ? ps : "{}");
  free(ps);
  cJSON_Delete(rq);
  int st = lua_pcallk(L, 2, 3, 0, 0, k);
  return k(L, st, 0);
}

/* call_wait's continuation once a handler has answered (or failed). */
static int call_sreq_cont(lua_State *L, int status, lua_KContext ctx) {
  (void)ctx;
  mcpcall *h = (mcpcall *)luaL_checkudata(L, HANDLE_IDX, API_TYPE_CALL);
  sreq_answer(L, h->c, HANDLE_IDX + 2, status);
  /* the server was waiting on us, for a person perhaps: that is not its time */
  h->deadline += now_ms() - h->asked_at;
  lua_settop(L, HANDLE_IDX);
  return call_wait(L);
}

/* One of an input_required result's requests has been answered, or refused.
 * What is refused outright (a sampling turn nobody approved) ends the call: the
 * server is not waiting, so there is nobody to tell but our own caller. A
 * person who declines a form is an answer like any other. */
static int call_input_cont(lua_State *L, int status, lua_KContext ctx) {
  (void)ctx;
  mcpcall *h = (mcpcall *)luaL_checkudata(L, HANDLE_IDX, API_TYPE_CALL);
  int base = HANDLE_IDX + 2, ran = status == LUA_OK || status == LUA_YIELD;
  cJSON *key = cJSON_Parse(lua_tostring(L, base));
  cJSON *res = ran && lua_type(L, base + 1) == LUA_TSTRING ? cJSON_Parse(lua_tostring(L, base + 1)) : NULL;
  if (cJSON_IsObject(res) && cJSON_IsString(key) && h->answers) {
    cJSON_AddItemToObject(h->answers, key->valuestring, res);
  } else {
    const char *why = lua_tostring(L, ran ? base + 2 : -1);
    cJSON_Delete(res);
    h->err = strdup(seterr(h->c, "mcp: the server asked for something before it could answer, and did not get it: %s",
                           why ? why : "no answer"));
    h->done = 1;
  }
  cJSON_Delete(key);
  lua_settop(L, HANDLE_IDX);
  return call_wait(L);
}

static int input_ask(lua_State *L, mcpcall *h, cJSON *rq /*owned*/) {
  lua_settop(L, HANDLE_IDX);
  lua_getiuservalue(L, HANDLE_IDX, 1); /* HANDLE_IDX+1: the conn the handle pins */
  if (!push_handler(L, HANDLE_IDX + 1)) {
    cJSON_Delete(rq);
    h->err = strdup("mcp: the server asked for input, and nothing here answers it");
    h->done = 1;
    return call_push(L, h);
  }
  lua_pop(L, 1);
  /* the key it is answered under takes the place of a request's id */
  char *key = rq->string ? strdup(rq->string) : NULL;
  cJSON_DeleteItemFromObject(rq, "id");
  cJSON_AddStringToObject(rq, "id", key ? key : "");
  free(key);
  return sreq_call(L, rq, HANDLE_IDX + 1, call_input_cont);
}

/* Wait for the response. Under the swarm scheduler this yields ("io", handle)
 * -- the same protocol lua/sched.lua already uses for async HTTP -- so other
 * agents keep running (and http.pump keeps their streams alive) while an MCP
 * call is outstanding. Off a coroutine it pumps the loop in short slices. */
static int call_wait(lua_State *L) {
  mcpcall *h = (mcpcall *)luaL_checkudata(L, HANDLE_IDX, API_TYPE_CALL);
  for (;;) {
    if (h->done) return call_push(L, h);
    if (h->again) {
      cJSON *rq = h->wanted ? cJSON_DetachItemViaPointer(h->wanted, h->wanted->child) : NULL;
      if (!rq) { input_send(h); continue; }
      return input_ask(L, h, rq);
    }
    if (h->c->io && h->c->io->nsreqs > 0) {
      lua_settop(L, HANDLE_IDX);
      lua_getiuservalue(L, HANDLE_IDX, 1); /* HANDLE_IDX+1: the conn the handle pins */
      cJSON *rq = next_sreq(L, h->c, HANDLE_IDX + 1);
      if (rq && ++h->asks > MCP_MAX_ASKS) {
        reply_error(h->c, cJSON_GetObjectItem(rq, "id"), RPC_E_USER_REJECTED,
                    "too many requests within one call");
        cJSON_Delete(rq);
        lua_settop(L, HANDLE_IDX);
        continue;
      }
      if (rq) {
        h->asked_at = now_ms();
        return sreq_call(L, rq, HANDLE_IDX + 1, call_sreq_cont);
      }
      lua_settop(L, HANDLE_IDX);
    }
    if (lua_isyieldable(L)) {
      call_poll(h, MCP_YIELD_MS);
      if (h->done) return call_push(L, h);
      if (h->again) continue;
      if (h->deadline) wake_by(h->deadline);
      lua_pushliteral(L, "io");
      lua_pushvalue(L, HANDLE_IDX);
      return lua_yieldk(L, 2, 0, call_cont);
    }
    call_poll(h, MCP_SLICE_MS);
  }
}

static int start_and_wait(lua_State *L, mcpconn *c, const char *method, cJSON *params, int want_tools) {
  const char *err = NULL;
  const char *again = c->era == ERA_MODERN ? takes_input(method) : NULL;
  cJSON *keep = again && params ? cJSON_Duplicate(params, 1) : NULL;
  int id = start_call(c, method, params, &err);
  if (id < 0) {
    cJSON_Delete(keep);
    lua_pushnil(L);
    lua_pushstring(L, err ? err : "mcp request failed");
    return 2;
  }
  lua_settop(L, HANDLE_IDX - 1);
  mcpcall *h = new_call(L, 1, c, id, want_tools);
  h->method = again;
  h->params = keep;
  return call_wait(L);
}

static int l_tools(lua_State *L) {
  mcpconn *c = check_conn(L);
  return start_and_wait(L, c, "tools/list", NULL, 1);
}

/* tools/list, returning the whole result object rather than just result.tools.
 *
 * conn:tools() unwraps the array, which is convenient and quietly lossy: it
 * discards nextCursor, so a server with more tools than fit in one page had
 * everything past the first page silently ignored. Nobody noticed because the
 * servers tried so far answer in one page -- Chrome DevTools MCP returns all
 * 29 at once -- and a truncated tool list looks exactly like a server that
 * offers fewer tools.
 *
 * The cursor loop belongs in Lua (mcphost.lua), where accumulating pages is a
 * table insert rather than a second pass over cJSON ownership. So this returns
 * the result verbatim and lets the caller drive. */
static int l_list_tools(lua_State *L) {
  mcpconn *c = check_conn(L);
  const char *cursor = luaL_optstring(L, 2, NULL);
  cJSON *params = NULL;
  if (cursor && *cursor) {
    params = cJSON_CreateObject();
    cJSON_AddStringToObject(params, "cursor", cursor);
  }
  return start_and_wait(L, c, "tools/list", params, 0);
}

static cJSON *call_params(lua_State *L) {
  const char *name = luaL_checkstring(L, 2);
  const char *args_json = luaL_optstring(L, 3, "{}");
  const char *meta_json = luaL_optstring(L, 4, NULL);
  cJSON *params = cJSON_CreateObject();
  cJSON_AddStringToObject(params, "name", name);
  cJSON *args = cJSON_Parse(args_json);
  cJSON_AddItemToObject(params, "arguments", args ? args : cJSON_CreateObject());
  /* Request metadata from the caller (an idempotency key): kept on both
   * protocol generations; a modern request adds its reserved keys to it. */
  cJSON *meta = meta_json ? cJSON_Parse(meta_json) : NULL;
  if (cJSON_IsObject(meta)) cJSON_AddItemToObject(params, "_meta", meta);
  else cJSON_Delete(meta);
  return params;
}

static int l_call(lua_State *L) {
  mcpconn *c = check_conn(L);
  return start_and_wait(L, c, "tools/call", call_params(L), 0);
}

/* Any request by method name, for what has no dedicated entry point:
 * resources/list, resources/read, resources/templates/list, prompts/list,
 * prompts/get. Returns the whole result; the Lua host pages and unwraps. */
static int l_request(lua_State *L) {
  mcpconn *c = check_conn(L);
  const char *method = luaL_checkstring(L, 2);
  const char *pj = luaL_optstring(L, 3, NULL);
  cJSON *params = NULL;
  if (pj && *pj) {
    params = cJSON_Parse(pj);
    if (!params || !cJSON_IsObject(params)) {
      cJSON_Delete(params);
      lua_pushnil(L);
      lua_pushstring(L, "mcp request params must be a JSON object");
      return 2;
    }
  }
  lua_settop(L, 3);
  return start_and_wait(L, c, method, params, 0);
}

/* Install (or with nil, remove) the handler for server-to-client requests. */
static int l_on_request(lua_State *L) {
  check_conn(L);
  if (!lua_isnoneornil(L, 2)) luaL_checktype(L, 2, LUA_TFUNCTION);
  lua_settop(L, 2);
  lua_setiuservalue(L, 1, 1);
  return 0;
}

/* How many requests from the server are queued. Looks, does not pump: the host
 * asks from a loop callback, where the loop must not be run again. */
static int l_waiting(lua_State *L) {
  mcpconn *c = check_conn(L);
  lua_pushinteger(L, c->io ? c->io->nsreqs : 0);
  return 1;
}

/* Drain the requests the server sent while nobody was waiting on this
 * connection: { {id = <id as JSON text>, method =, params = <JSON text>} }.
 * ping is answered here. The caller answers the rest with conn:respond. */
static int l_requests(lua_State *L) {
  mcpconn *c = check_conn(L);
  mcp_pump(0);
  lua_newtable(L);
  int n = 0;
  cJSON *rq;
  while (c->io && (rq = take_sreq(c->io)) != NULL) {
    if (sreq_builtin(c, rq)) { cJSON_Delete(rq); continue; }
    lua_createtable(L, 0, 3);
    char *ids = cJSON_PrintUnformatted(cJSON_GetObjectItem(rq, "id"));
    lua_pushstring(L, ids ? ids : "null");
    free(ids);
    lua_setfield(L, -2, "id");
    cJSON *m = cJSON_GetObjectItem(rq, "method");
    lua_pushstring(L, cJSON_IsString(m) ? m->valuestring : "");
    lua_setfield(L, -2, "method");
    cJSON *p = cJSON_GetObjectItem(rq, "params");
    char *ps = p ? cJSON_PrintUnformatted(p) : NULL;
    lua_pushstring(L, ps ? ps : "{}");
    free(ps);
    lua_setfield(L, -2, "params");
    lua_rawseti(L, -2, ++n);
    cJSON_Delete(rq);
  }
  return 1;
}

/* conn:respond(id_json, result_json | nil, message?, code?) */
static int l_respond(lua_State *L) {
  mcpconn *c = check_conn(L);
  const char *ids = luaL_checkstring(L, 2);
  cJSON *id = cJSON_Parse(ids);
  if (!id) return luaL_argerror(L, 2, "the request id, as conn:requests() gave it");
  if (lua_type(L, 3) == LUA_TSTRING) {
    cJSON *res = cJSON_Parse(lua_tostring(L, 3));
    if (!res || !cJSON_IsObject(res)) {
      cJSON_Delete(res);
      reply_error(c, id, RPC_E_INTERNAL, "the request handler returned no JSON object");
    } else {
      reply_result(c, id, res);
    }
  } else {
    int code = lua_isinteger(L, 5) ? (int)lua_tointeger(L, 5) : RPC_E_INTERNAL;
    reply_error(c, id, code, luaL_optstring(L, 4, "declined"));
  }
  cJSON_Delete(id);
  return 0;
}

/* Async tools/call: returns a handle to poll, in the shape of an http.begin
 * request (take/status/close). */
static int l_begin(lua_State *L) {
  mcpconn *c = check_conn(L);
  cJSON *params = call_params(L);
  const char *err = NULL;
  int id = start_call(c, "tools/call", params, &err);
  lua_settop(L, HANDLE_IDX - 1);
  mcpcall *h = new_call(L, 1, c, id < 0 ? -1 : id, 0);
  if (id < 0) { h->err = strdup(err ? err : "mcp request failed"); h->done = 1; }
  return 1;
}

static mcpcall *check_call(lua_State *L) {
  return (mcpcall *)luaL_checkudata(L, 1, API_TYPE_CALL);
}

static int l_pump(lua_State *L) {
  mcp_pump((int)luaL_optinteger(L, 1, 0));
  return 0;
}

static int l_call_status(lua_State *L) {
  mcpcall *h = check_call(L);
  if (!h->done) call_poll(h, (int)luaL_optinteger(L, 2, 0));
  if (!h->done) { lua_pushstring(L, "running"); return 1; }
  if (h->err) { lua_pushstring(L, "error"); lua_pushstring(L, h->err); return 2; }
  lua_pushstring(L, "done");
  lua_pushstring(L, h->out ? h->out : "{}");
  return 2;
}

static int l_call_take(lua_State *L) {
  mcpcall *h = check_call(L);
  if (!h->done) call_poll(h, 0);
  if (h->done && h->out) {
    lua_pushstring(L, h->out);
    free(h->out); h->out = NULL;
  } else {
    lua_pushliteral(L, "");
  }
  return 1;
}

static int l_call_close(lua_State *L) {
  mcpcall *h = check_call(L);
  /* Only our own memory: the connection may already be finalized. */
  free(h->out); h->out = NULL;
  free(h->err); h->err = NULL;
  cJSON_Delete(h->params);
  cJSON_Delete(h->wanted);
  cJSON_Delete(h->answers);
  cJSON_Delete(h->state);
  h->params = h->wanted = h->answers = h->state = NULL;
  h->done = 1;
  return 0;
}

/* What this connection turned out to be: which generation was negotiated, the
 * exact version in force, and whatever the server said about itself. `boggart
 * doctor` and the studio's server list show the era, because "which MCP is this
 * server speaking" is otherwise invisible until something misbehaves. */
static int l_info(lua_State *L) {
  mcpconn *c = check_conn(L);
  cJSON *o = cJSON_CreateObject();
  cJSON_AddStringToObject(o, "era", c->era == ERA_MODERN ? "modern" : "legacy");
  cJSON_AddStringToObject(o, "protocol", c->proto ? c->proto : "");
  cJSON_AddStringToObject(o, "transport", c->transport == T_HTTP ? "http"
                                         : c->transport == T_SSE ? "sse" : "stdio");
  if (c->server_info) {
    cJSON *si = cJSON_Parse(c->server_info);
    if (si) cJSON_AddItemToObject(o, "serverInfo", si);
  }
  if (c->caps) {
    cJSON *caps = cJSON_Parse(c->caps);
    if (caps) cJSON_AddItemToObject(o, "capabilities", caps);
  }
  if (c->instructions) cJSON_AddStringToObject(o, "instructions", c->instructions);
  char *s = cJSON_PrintUnformatted(o);
  cJSON_Delete(o);
  lua_pushstring(L, s ? s : "{}");
  free(s);
  return 1;
}

/* Whether the connection can still carry a request. False once the child has
 * exited, its stdout or the SSE stream has closed, or an HTTP request found
 * nobody listening. The Lua layer reads it to tell a dead server (reconnect)
 * from a tool that merely failed (report). */
static int l_alive(lua_State *L) {
  mcpconn *c = check_conn(L);
  mcpio *io = c->io;
  int alive = !c->dead && io && !io->eof && !io->io_err && !io->proc_exited && !io->sse_bad;
  lua_pushboolean(L, alive);
  return 1;
}

/* Drain the notifications the server sent: an array of method names, oldest
 * first. Pumps once without waiting, so a stdio line or SSE event that has
 * arrived but not been read yet is counted. */
static int l_notifications(lua_State *L) {
  mcpconn *c = check_conn(L);
  mcp_pump(0);
  lua_newtable(L);
  mcpio *io = c->io;
  if (!io) return 1;
  for (int i = 0; i < io->nnotes; i++) {
    lua_pushstring(L, io->notes[i]);
    lua_rawseti(L, -2, i + 1);
    free(io->notes[i]);
    io->notes[i] = NULL;
  }
  io->nnotes = 0;
  return 1;
}

static int l_close(lua_State *L) {
  mcpconn *c = check_conn(L);
  conn_teardown(c);
  c->dead = 1;
  return 0;
}

static const luaL_Reg conn_methods[] = {
  {"tools", l_tools},
  {"list_tools", l_list_tools},
  {"call", l_call},
  {"request", l_request},
  {"on_request", l_on_request},
  {"waiting", l_waiting},
  {"requests", l_requests},
  {"respond", l_respond},
  {"begin", l_begin},
  {"info", l_info},
  {"alive", l_alive},
  {"notifications", l_notifications},
  {"close", l_close},
  {"__gc", l_close},
  {NULL, NULL},
};

static const luaL_Reg call_methods[] = {
  {"take", l_call_take},
  {"status", l_call_status},
  {"close", l_call_close},
  {"__gc", l_call_close},
  {NULL, NULL},
};

static const luaL_Reg mcp_lib[] = {
  {"connect", l_connect},
  {"pump", l_pump},
  {NULL, NULL},
};

int luaopen_boggart_mcp(lua_State *L) {
  luaL_newmetatable(L, API_TYPE_MCP);
  luaL_setfuncs(L, conn_methods, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");
  lua_pop(L, 1);

  luaL_newmetatable(L, API_TYPE_CALL);
  luaL_setfuncs(L, call_methods, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");
  lua_pop(L, 1);

  luaL_newlib(L, mcp_lib);
  return 1;
}
