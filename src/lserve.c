/* lserve.c -- the inbound control surface: a loopback HTTP/1.1 + SSE listener on
 * the libuv loop, exposed to Lua as the global `serve`.
 *
 * WHY THIS IS IN C, AND WHY ONLY THIS MUCH OF IT.
 *
 * Everything boggart could reach was OUTBOUND: libcurl to a model endpoint, a
 * subprocess, an MCP stdio pipe. There was no way for the world to reach IN --
 * no webhook, no remote control, no second client attaching to a running agent,
 * no "the agent is a service you can talk to". That is the missing half of the
 * control surface, and it is missing in C because Lua has no sockets: you
 * cannot open a listening TCP port from the harness, at any level of
 * self-modification, so no amount of rewriting the Lua overlay can add it.
 *
 * So this file holds exactly the two things Lua cannot do or must not be able
 * to undo, and NOTHING else:
 *
 *   1. TRANSPORT -- uv_tcp accept/read/write, HTTP/1.1 request framing, and the
 *      SSE keep-alive pump. Sockets and byte framing are the syscall layer.
 *
 *   2. ENFORCEMENT -- the two rules that must not be negotiable by the very Lua
 *      the agent rewrites:
 *        - it binds LOOPBACK unless someone explicitly asked otherwise, and a
 *          non-loopback bind without a token is REFUSED here, in C, not warned
 *          about in Lua;
 *        - the bearer token is compared in constant time, and request/header
 *          sizes are capped, so a hostile caller cannot exhaust memory.
 *      This is the same principle the rest of the core already follows -- the
 *      way sys.rmtree refuses "/" and proc.run bounds its output -- policy
 *      co-located with the capability, in the one place there is no second
 *      route around.
 *
 * Everything ELSE is Lua, deliberately: which routes exist, what they return,
 * what they are allowed to touch, who may call them, how events are shaped.
 * C hands the parsed request to ONE Lua callback and writes back whatever it
 * answers. Routing is the part that should change every week (lua/serve.lua),
 * so routing must not be in here. A control plane whose endpoints were compiled
 * in would be a different project's design.
 *
 *   serve.listen{ host=, port=, token=, handler=function(req) ... end,
 *                 verify=function(bearer) -> id, scope end } -> srv
 *     verify (optional) is asked only when a bearer is not the listener's own
 *     token: it answers the id and scope of a scoped, revocable token
 *     (lua/servetokens.lua, BMUX-217), which reach the handler as req.token_id
 *     and req.scope; anything else is a 401 here, before any route.
 *     signed_hook (optional, BTEAM-12): fn(req) -> true. Asked only for a
 *     POST /hooks/<name> that carries no valid bearer; a true answer lets it
 *     through as req.scope "hook" (a signed webhook, verified by its HMAC).
 *     owner_dir (optional, with socket=): the folder the owner's tokens are in.
 *     A peer in a sandbox this process is not in is then not let in as the
 *     owner: it needs a scoped token (src/ljail.c boggart_jail_peer).
 *     sandbox_dir (optional, with socket=): asks the same of a peer, but only
 *     says so: its requests have req.sandboxed, and the handler decides.
 *     req.headers holds the request's headers by lowercased name, minus
 *     Authorization, Proxy-Authorization and Cookie.
 *   srv:port()                  the bound port (0 asks the OS to choose)
 *   srv:broadcast(event, data[, channel[, id]])  push one SSE frame to every
 *                               stream on the channel ("" = global), with an
 *                               `id:` line when id is given
 *   srv:clients()               how many streams are attached
 *   srv:ws_send(id, data[, binary])  one WebSocket message -> true | false
 *   srv:ws_close(id[, code, reason]) start the closing handshake -> true | false
 *   srv:ws_revoke(token_id)     close every socket (1008) and stream a scoped
 *                               token opened
 *   srv:open_tokens()           the ids of the scoped tokens that have one open
 *   srv:ws_clients()            how many WebSockets are open
 *   srv:stop()                  open WebSockets are sent a 1001 close first
 *   srv:set_public{prefix,...}  GET/HEAD at or under these paths reach the
 *                               handler without a token, as
 *                               req.authenticated=false (static mounts,
 *                               lua/control.lua control.static); every other
 *                               request still needs the token
 *   serve.token(n)              n bytes of real entropy, hex (uv_random)
 *
 * The handler is called as handler(req) and returns either
 *   status:number, body:string, headers:table   -- an ordinary response
 *     (headers: content_type, and optionally location, cache_control,
 *     content_type_options, mcp_session_id; a value holding CR or LF is
 *     dropped)
 * or the string "stream"                        -- keep it open as SSE
 * or the string "defer"                         -- answer later (below)
 * or "websocket", fn                            -- RFC 6455 upgrade (below)
 *
 * Deferred replies (BMUX-237): req.reply is this request's reply handle. A
 * handler that cannot answer without waiting (git, gh) keeps the handle,
 * starts the work off the loop and returns "defer"; the connection stays open
 * until the work calls
 *   reply:send(status, body, headers) -> true | false (already answered or
 *                                        the client is gone)
 *   reply:pending()                   -> true while an answer can still go out
 * A handle that is dropped without an answer is answered 500 when it is
 * collected, so a client never waits on a reply nobody holds. The deadline
 * (a 504 when the work runs long) is the Lua caller's: lua/threadapi.lua.
 *
 * WebSocket routes (RFC 6455). req.upgrade is "websocket" on a well-formed
 * upgrade request; a route that wants it returns "websocket", fn and fn is
 * then called as fn(kind, id, data, binary):
 *   "open",    id                  -- after the 101 went out
 *   "message", id, data, binary    -- one whole (reassembled) message
 *   "close",   id, code            -- once, however it ended (1006 = dropped)
 * Lua decides which paths upgrade and what the messages mean. C owns the
 * handshake and the framing rules, because they are the part a peer can
 * malform: the token is checked before the handler is reached, exactly as for
 * any route, so a tokenless upgrade is a 401 and never a 101; client frames
 * must be masked (1002); a message over listen{ws_max_message=} (default
 * 1 MiB) is 1009; text must be UTF-8 (1007); ping is answered with pong. A
 * browser cannot set headers on a WebSocket, so an upgrade may carry the
 * bearer as ?token= instead; it is checked the same way.
 */
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include <lua.h>
#include <lauxlib.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <uv.h>
#include "ljail.h"
#ifndef _WIN32
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/file.h>
#include <sys/un.h>
#include <unistd.h>
#endif

extern uv_loop_t *luv_loop(lua_State *L);

/* Caps. A control plane is reachable by anything that can open a socket to it,
 * so the limits are the first line of defence and belong next to the parser. */
#define MAX_HEADER_BYTES (64 * 1024)
#define MAX_BODY_BYTES   (8 * 1024 * 1024)
#define MAX_CONNS        256
#define MAX_WRITE_QUEUE (8u * 1024u * 1024u)
#define MAX_PUBLIC_PREFIXES 16
#define MAX_PUBLIC_PREFIX_LEN 128
#define UDS_SOCKET_BUFFER (256 * 1024)
#define WS_MAX_MESSAGE   (1024 * 1024)        /* default; listen{ws_max_message=} */
#define WS_MAX_MESSAGE_CAP (16 * 1024 * 1024)

typedef struct Conn Conn;
typedef struct Server Server;
typedef struct Reply Reply;

struct Conn {
  union { uv_tcp_t tcp; uv_pipe_t pipe; } io;
  Server    *srv;
  char      *buf;        /* accumulated request bytes */
  size_t     len, cap;
  int        is_stream;  /* upgraded to SSE: kept open, fed by broadcast */
  char channel[129];     /* empty = global events; otherwise exact private tag */
  int        closing;
  int        outsider;   /* a peer in a sandbox: needs a token of its own */
  int        sandboxed;  /* the same, for a handler that decides itself */
  Conn      *next;       /* server's connection list */
  size_t queued_bytes;
  Reply     *reply;      /* this request's reply handle until it is answered */
  /* WebSocket state, once upgraded. ws_close_sent: 0 open, 1 close frame
   * queued, 2 close frame queued and the write side shut down. */
  int        is_ws, ws_ref, ws_close_sent, ws_close_code;
  uint64_t   ws_id;
  char       ws_token_id[65]; /* the scoped token that opened it, a stream too, for ws_revoke */
  char      *msg;             /* a fragmented message being reassembled */
  size_t     msg_len, msg_cap;
  int        msg_opcode;      /* 0 none in progress, 1 text, 2 binary */
};

/* A request's reply handle (req.reply). state: 0 inside the handler,
 * 1 deferred (the handler returned "defer"), 2 answered or abandoned. */
#define REPLY_MT "boggart.serve.reply"
struct Reply { Conn *c; int state; };
static void reply_detach(Reply *rp) {
  if (!rp) return;
  if (rp->c && rp->c->reply == rp) rp->c->reply = NULL;
  rp->c = NULL; rp->state = 2;
}

struct Server {
  union { uv_tcp_t tcp; uv_pipe_t pipe; } io;
  lua_State *L;
  int        handler_ref;
  int        verify_ref; /* Lua fn(bearer) -> id, scope for scoped tokens (BMUX-217) */
  int        signed_ref; /* Lua fn(req) -> true for a signed webhook (BTEAM-12) */
  char      *token;      /* NULL = no auth (loopback only) */
  size_t     token_len;
  char       host[128];
  int        nconns;
  Conn      *conns;
  int        stopped;
  int        unix_socket, initialized, released, handles;
  uv_loop_t *loop;
  Server *next;
  char socket_path[256];
  char lock_path[256];int lock_fd;uint64_t lock_dev,lock_ino;
  uint64_t socket_dev, socket_ino;
  char owner_dir[1024]; /* on a Unix socket: a sandboxed peer is not the owner */
  int  tell_sandbox;    /* the peer is let in all the same, as req.sandboxed */
  size_t body_limit;
  size_t ws_max;
  uint64_t ws_next;
  /* Public static prefixes (srv:set_public): a tokenless GET or HEAD under one
   * of these reaches the handler with req.authenticated=false. Fixed storage,
   * so there is nothing to free and nothing a caller can grow without bound. */
  char public_prefix[MAX_PUBLIC_PREFIXES][MAX_PUBLIC_PREFIX_LEN];
  int npublic;
};
typedef struct { Server *native; } ServerOwner;
/* The addresses only this machine can reach: what may be bound without a token,
 * and where a request's Host must be one of the listener's own names. */
static int loopback_host(const char *h) {
  return !strcmp(h,"127.0.0.1") || !strcmp(h,"::1") || !strcmp(h,"localhost");
}
static _Thread_local Server *servers;
static char server_started,server_shutdown;
static uv_stream_t *server_stream(Server *s){return s->unix_socket ? (uv_stream_t *)&s->io.pipe : (uv_stream_t *)&s->io.tcp;}
static uv_stream_t *conn_stream(Conn *c){return c->srv->unix_socket ? (uv_stream_t *)&c->io.pipe : (uv_stream_t *)&c->io.tcp;}
static void server_free(Server *s) {
  if(!s->released || s->handles)return;
  Server **entry=&servers;while(*entry && *entry!=s)entry=&(*entry)->next;
  if(*entry)*entry=s->next;free(s);
}
static void unlink_socket(Server *s) {
#ifndef _WIN32
  struct stat info;
  if(s->socket_ino && !lstat(s->socket_path,&info) && S_ISSOCK(info.st_mode)
    && (uint64_t)info.st_dev==s->socket_dev && (uint64_t)info.st_ino==s->socket_ino)unlink(s->socket_path);
#endif
  s->socket_ino=0;
}
static void unlock_socket(Server *s) {
#ifndef _WIN32
  if(s->lock_fd>=0) {
    struct stat info;
    if(!lstat(s->lock_path,&info) && S_ISREG(info.st_mode) && info.st_uid==geteuid()
      && (uint64_t)info.st_dev==s->lock_dev && (uint64_t)info.st_ino==s->lock_ino)unlink(s->lock_path);
    close(s->lock_fd);s->lock_fd=-1;
  }
#else
  (void)s;
#endif
}
#ifndef _WIN32
static int lock_socket(Server *s) {
  static const char magic[]="boggart-uds-lock-v1\n";
  snprintf(s->lock_path,sizeof s->lock_path,"%s.lock",s->socket_path);
  int fd=open(s->lock_path,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600),created=fd>=0,error=0;
  if(fd<0 && errno==EEXIST)fd=open(s->lock_path,O_RDWR|O_NOFOLLOW|O_CLOEXEC);
  if(fd<0)return uv_translate_sys_error(errno);
  struct stat info={0},current;char bytes[sizeof magic];
  if(fstat(fd,&info)<0){error=uv_translate_sys_error(errno);goto done;}
  if(!S_ISREG(info.st_mode) || info.st_uid!=geteuid() || (info.st_mode&077)){error=UV_EACCES;goto done;}
  if(created) {
    if(write(fd,magic,sizeof magic-1)!=(ssize_t)(sizeof magic-1)){error=UV_EIO;goto done;}
  } else if(info.st_size!=(off_t)(sizeof magic-1) || pread(fd,bytes,sizeof magic-1,0)!=(ssize_t)(sizeof magic-1)
    || memcmp(bytes,magic,sizeof magic-1)){error=UV_EEXIST;goto done;}
  if(flock(fd,LOCK_EX|LOCK_NB)<0){error=uv_translate_sys_error(errno);goto done;}
  if(lstat(s->lock_path,&current)<0 || current.st_dev!=info.st_dev || current.st_ino!=info.st_ino){error=UV_EEXIST;goto done;}
  s->lock_fd=fd;s->lock_dev=(uint64_t)info.st_dev;s->lock_ino=(uint64_t)info.st_ino;return 0;
done:
  if(created && !lstat(s->lock_path,&current) && current.st_dev==info.st_dev && current.st_ino==info.st_ino)unlink(s->lock_path);
  close(fd);return error;
}
#endif

#define SERVER_MT "boggart.serve.server"

/* ---- small helpers -------------------------------------------------------- */

static void *xrealloc(void *p, size_t n) {
  void *q = realloc(p, n);
  if (!q) { free(p); }
  return q;
}

/* Constant-time compare: a token check that leaks its answer through timing is
 * not a token check. */
static int ct_equal(const char *a, size_t alen, const char *b, size_t blen) {
  if (alen != blen) return 0;
  unsigned char d = 0;
  for (size_t i = 0; i < alen; i++) d |= (unsigned char)(a[i] ^ b[i]);
  return d == 0;
}

static int conn_append(Conn *c, const char *data, size_t n) {
  if (n>MAX_HEADER_BYTES+c->srv->body_limit-c->len) return -1;
  if (c->len + n + 1 > c->cap) {
    size_t want = c->cap ? c->cap : 4096;
    while (want < c->len + n + 1) want *= 2;
    c->buf = xrealloc(c->buf, want);
    if (!c->buf) { c->cap = c->len = 0; return -1; }
    c->cap = want;
  }
  memcpy(c->buf + c->len, data, n);
  c->len += n;
  c->buf[c->len] = 0;
  return 0;
}

static void unlink_conn(Server *s, Conn *c) {
  Conn **pp = &s->conns;
  while (*pp) {
    if (*pp == c) { *pp = c->next; s->nconns--; return; }
    pp = &(*pp)->next;
  }
}

static void ws_emit(Conn *c,const char *kind,const char *data,size_t len,int binary,int code);
static void on_conn_closed(uv_handle_t *h) {
  Conn *c = (Conn *)h->data;
  if (!c) return;
  Server *s=c->srv;
  if (s) unlink_conn(s,c);
  /* The close event fires here, once, whichever way the socket ended. After
   * stop the handler's reference is already gone and Lua is not re-entered. */
  if (c->is_ws && s && c->ws_ref!=LUA_NOREF && !s->stopped) {
    ws_emit(c,"close",NULL,0,0,c->ws_close_code ? c->ws_close_code : 1006);
    if (c->ws_ref!=LUA_NOREF && !s->stopped) luaL_unref(s->L,LUA_REGISTRYINDEX,c->ws_ref);
    c->ws_ref=LUA_NOREF;
  }
  free(c->buf);
  free(c->msg);
  free(c);
  if(s){s->handles--;server_free(s);}
}

static void conn_close(Conn *c) {
  if (c->closing) return;
  c->closing = 1;
  if (c->reply) reply_detach(c->reply);
  uv_read_stop(conn_stream(c));
  if (!uv_is_closing((uv_handle_t *)conn_stream(c))) {
    uv_close((uv_handle_t *)conn_stream(c), on_conn_closed);
  }
}

/* ---- writing -------------------------------------------------------------- */

typedef struct { uv_write_t req; char *data; size_t length; } WriteReq;

static void on_write(uv_write_t *req, int status) {
  WriteReq *w = (WriteReq *)req;
  Conn *c = (Conn *)req->data;
  if(c)c->queued_bytes-=w->length;
  free(w->data);
  free(w);
  if (status < 0 && c) conn_close(c);
}

static int conn_write(Conn *c, char *owned, size_t n) {
  if (c->closing) { free(owned); return -1; }
  if(n>MAX_WRITE_QUEUE-c->queued_bytes){free(owned);conn_close(c);return -1;}
  WriteReq *w = calloc(1, sizeof(*w));
  if (!w) { free(owned);conn_close(c);return -1; }
  w->data = owned;
  w->length=n;c->queued_bytes+=n;
  w->req.data = c;
  uv_buf_t b = uv_buf_init(owned, (unsigned int)n);
  int r = uv_write(&w->req,conn_stream(c),&b,1,on_write);
  if (r != 0) { c->queued_bytes-=n;free(owned);free(w);conn_close(c);return -1; }
  return 0;
}
static void on_shutdown(uv_shutdown_t *request,int status) {
  (void)status;Conn *c=request->data;free(request);conn_close(c);
}

static void respond(Conn *c, int status, const char *ctype,
                    const char *body, size_t blen, const char *extra) {
  uv_read_stop(conn_stream(c));
  const char *reason = status == 200 ? "OK"
                     : status == 201 ? "Created"
                     : status == 204 ? "No Content"
                     : status == 301 ? "Moved Permanently"
                     : status == 302 ? "Found"
                     : status == 400 ? "Bad Request"
                     : status == 401 ? "Unauthorized"
                     : status == 403 ? "Forbidden"
                     : status == 404 ? "Not Found"
                     : status == 405 ? "Method Not Allowed"
                     : status == 413 ? "Payload Too Large"
                     : status == 426 ? "Upgrade Required"
                     : status == 500 ? "Internal Server Error"
                     : status == 504 ? "Gateway Timeout"
                     : "OK";
  size_t cap = 512 + (extra ? strlen(extra) : 0) + blen;
  char *out = malloc(cap);
  if (!out) { conn_close(c); return; }
  int n = snprintf(out, cap,
    "HTTP/1.1 %d %s\r\n"
    "Content-Type: %s\r\n"
    "Content-Length: %zu\r\n"
    "Connection: close\r\n"
    "%s"
    "\r\n", status, reason, ctype ? ctype : "text/plain; charset=utf-8",
    blen, extra ? extra : "");
  if (n < 0 || (size_t)n >= cap) { free(out); conn_close(c); return; }
  if (blen) memcpy(out + n, body, blen);
  conn_write(c, out, (size_t)n + blen);
  /* Connection: close -- shut down once the write drains. The stream case
   * never reaches here; it goes through respond_stream. */
  if (!c->is_stream) {
    uv_shutdown_t *sd = calloc(1, sizeof(*sd));
    if (sd) {
      sd->data = c;
      if(uv_shutdown(sd,conn_stream(c),on_shutdown)){free(sd);conn_close(c);}
    } else {
      conn_close(c);
    }
  }
}

static void alloc_cb(uv_handle_t *h,size_t suggested,uv_buf_t *buf);
static void stream_read(uv_stream_t *stream,ssize_t nread,const uv_buf_t *buf) {
  Conn *c=stream->data;free(buf->base);
  if(nread!=0)conn_close(c); /* EOF or unexpected client input after upgrade. */
}
/* id (may be NULL) becomes the frame's `id:` line, which a reconnecting
 * EventSource sends back as Last-Event-ID (BTEAM-24). */
static int stream_write_id(Conn *c,const char *event,size_t event_length,const char *data,size_t length,const char *id) {
  if(length>MAX_WRITE_QUEUE-256){conn_close(c);return -1;}
  size_t idl=id ? strlen(id) : 0;
  size_t capacity=length+event_length+idl+40;char *frame=malloc(capacity);
  if(!frame){conn_close(c);return -1;}
  int prefix=id ? snprintf(frame,capacity,"id: %s\nevent: %s\ndata: ",id,event) : snprintf(frame,capacity,"event: %s\ndata: ",event);
  if(prefix<0 || (size_t)prefix+length+2>capacity){free(frame);conn_close(c);return -1;}
  memcpy(frame+prefix,data,length);frame[prefix+length]='\n';frame[prefix+length+1]='\n';
  return conn_write(c,frame,(size_t)prefix+length+2);
}
static int stream_write(Conn *c,const char *event,size_t event_length,const char *data,size_t length) {
  return stream_write_id(c,event,event_length,data,length,NULL);
}
/* Upgrade only after Lua has authorized the exact channel and initial frame. */
static void respond_stream(Conn *c,const char *initial,size_t initial_length) {
  static const char hdr[] =
    "HTTP/1.1 200 OK\r\n"
    "Content-Type: text/event-stream\r\n"
    "Cache-Control: no-store\r\n"
    "Connection: keep-alive\r\n"
    "\r\n"
    ": boggart control stream\n\n";
  size_t n = sizeof(hdr) - 1;
  char *copy = malloc(n);
  if (!copy) { conn_close(c); return; }
  memcpy(copy, hdr, n);
  c->is_stream = 1;
  if(conn_write(c,copy,n))return;
  if(initial && stream_write(c,"message",7,initial,initial_length))return;
  if(uv_read_start(conn_stream(c),alloc_cb,stream_read))conn_close(c);
}

/* ---- request parsing ------------------------------------------------------ */
/*
 * Deliberately a subset: request line, headers, Content-Length body. No
 * chunked request bodies, no pipelining, no keep-alive for ordinary responses.
 * A local control plane does not need them, and every feature parsed here is a
 * feature that can be malformed at us.
 */
typedef struct {
  char *method, *path, *query, *body;
  size_t body_len;
  char *host, *origin;
  char *auth;         /* the Authorization header value, or NULL */
  char *upgrade, *connection, *ws_key, *ws_version;  /* WebSocket handshake */
  char *raw_headers;  /* the header lines, already validated, for req.headers */
  int   headers_start;
} Req;

static char *dup_range(const char *a, const char *b) {
  size_t n = (size_t)(b - a);
  char *s = malloc(n + 1);
  if (!s) return NULL;
  memcpy(s, a, n);
  s[n] = 0;
  return s;
}

static void trim_lead(const char **p) { while (**p == ' ' || **p == '\t') (*p)++; }

/* Returns 1 when a whole request is present, 0 when more bytes are needed,
 * -1 on a malformed or oversized request. */
static int parse_request(Conn *c, Req *out, size_t *consumed) {
  memset(out, 0, sizeof(*out));
  const char *buf = c->buf;
  if (!buf) return 0;
  const char *hdr_end = strstr(buf, "\r\n\r\n");
  if (!hdr_end) {
    return c->len > MAX_HEADER_BYTES ? -1 : 0;
  }
  if ((size_t)(hdr_end-buf)>MAX_HEADER_BYTES) return -1;
  const char *line_end = strstr(buf, "\r\n");
  if (!line_end || line_end > hdr_end) return -1;

  /* request line: METHOD SP PATH SP HTTP/1.x */
  const char *sp1 = memchr(buf, ' ', (size_t)(line_end - buf));
  if (!sp1) return -1;
  const char *sp2 = memchr(sp1 + 1, ' ', (size_t)(line_end - sp1 - 1));
  if (!sp2) return -1;
  out->method = dup_range(buf, sp1);
  const char *q = memchr(sp1 + 1, '?', (size_t)(sp2 - sp1 - 1));
  if (q) {
    out->path = dup_range(sp1 + 1, q);
    out->query = dup_range(q + 1, sp2);
  } else {
    out->path = dup_range(sp1 + 1, sp2);
  }
  if (!out->method || !out->path) return -1;

  /* Security-sensitive headers are singletons. Reject ambiguous framing,
   * folded/malformed fields and embedded NULs rather than normalizing them. */
  if (memchr(buf, 0, (size_t)(hdr_end-buf))) return -1;
  size_t content_len = 0;
  int seen_length = 0;
  const char *p = line_end + 2;
  while (p < hdr_end) {
    const char *eol = strstr(p, "\r\n");
    if (!eol || eol > hdr_end) return -1;
    const char *colon = memchr(p, ':', (size_t)(eol - p));
    if (!colon || colon==p) return -1;
    for (const char *k=p;k<colon;k++) {
      if (!((*k>='a' && *k<='z') || (*k>='A' && *k<='Z') ||
            (*k>='0' && *k<='9') || strchr("!#$%&'*+-.^_`|~",*k))) return -1;
    }
    size_t nlen = (size_t)(colon - p);
    const char *v = colon + 1, *end=eol;
    trim_lead(&v);
    while (end>v && (end[-1]==' ' || end[-1]=='\t')) end--;
    for (const char *k=v;k<end;k++) if ((unsigned char)*k<32 || *k==127) return -1;
    if (nlen == 14 && strncasecmp(p, "content-length", 14) == 0) {
      if (seen_length++ || v==end) return -1;
      for (const char *k=v;k<end;k++) {
        if (*k<'0' || *k>'9') return -1;
        content_len=content_len*10+(size_t)(*k-'0');
        if (content_len>c->srv->body_limit) return -1;
      }
    } else if (nlen==17 && strncasecmp(p,"transfer-encoding",17)==0) return -1;
    else {
      char **field=NULL;
      if (nlen==13 && strncasecmp(p,"authorization",13)==0) field=&out->auth;
      if (nlen==4 && strncasecmp(p,"host",4)==0) field=&out->host;
      if (nlen==6 && strncasecmp(p,"origin",6)==0) field=&out->origin;
      if (nlen==7 && strncasecmp(p,"upgrade",7)==0) field=&out->upgrade;
      if (nlen==10 && strncasecmp(p,"connection",10)==0) field=&out->connection;
      if (nlen==17 && strncasecmp(p,"sec-websocket-key",17)==0) field=&out->ws_key;
      if (nlen==21 && strncasecmp(p,"sec-websocket-version",21)==0) field=&out->ws_version;
      if (field) {
        if (*field || v==end) return -1;
        *field=dup_range(v,end);
        if (!*field) return -1;
      }
    }
    p=eol+2;
  }
  if (!out->host) return -1;
  out->raw_headers=dup_range(line_end+2,hdr_end);
  if (!out->raw_headers) return -1;

  size_t head_bytes = (size_t)(hdr_end - buf) + 4;
  if (c->len < head_bytes + content_len) return 0;   /* body still arriving */
  if (content_len) {
    out->body = dup_range(buf + head_bytes, buf + head_bytes + content_len);
    out->body_len = content_len;
  }
  *consumed = head_bytes + content_len;
  return 1;
}

static void req_free(Req *r) {
  free(r->method); free(r->path); free(r->query); free(r->body); free(r->auth); free(r->host); free(r->origin);
  free(r->upgrade); free(r->connection); free(r->ws_key); free(r->ws_version); free(r->raw_headers);
  memset(r, 0, sizeof(*r));
}

/* ---- WebSocket (RFC 6455) ------------------------------------------------- */
/*
 * Framing rules enforced here, so no route has to remember them:
 *   - client frames MUST be masked (1002), server frames are not;
 *   - text and binary messages, fragmented or not, are reassembled up to
 *     s->ws_max bytes (1009 beyond); text is UTF-8 checked when complete (1007);
 *   - ping is answered with pong carrying the same payload, pong is ignored,
 *     a close is echoed and the connection shut down;
 *   - reserved bits, unknown opcodes, oversized or fragmented control frames
 *     and interleaved messages are protocol errors (1002).
 * Lua sees whole messages only.
 */

/* SHA-1 (FIPS 180-4). Only Sec-WebSocket-Accept uses it, where the protocol
 * fixes the hash; it protects nothing, so its weakness does not matter here. */
static void sha1(const unsigned char *data, size_t len, unsigned char out[20]) {
  uint32_t h[5] = { 0x67452301u, 0xEFCDAB89u, 0x98BADCFEu, 0x10325476u, 0xC3D2E1F0u };
  unsigned char block[64];
  uint64_t bits = (uint64_t)len * 8;
  size_t total = ((len + 8) / 64 + 1) * 64;
  for (size_t off = 0; off < total; off += 64) {
    for (size_t i = 0; i < 64; i++) {
      size_t k = off + i;
      block[i] = k < len ? data[k] : k == len ? 0x80 : 0;
    }
    if (off + 64 == total) for (int i = 0; i < 8; i++) block[56 + i] = (unsigned char)(bits >> (56 - 8 * i));
    uint32_t w[80];
    for (int i = 0; i < 16; i++)
      w[i] = (uint32_t)block[4*i] << 24 | (uint32_t)block[4*i+1] << 16 | (uint32_t)block[4*i+2] << 8 | block[4*i+3];
    for (int i = 16; i < 80; i++) { uint32_t x = w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16]; w[i] = x << 1 | x >> 31; }
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (int i = 0; i < 80; i++) {
      uint32_t f, k;
      if (i < 20) { f = (b & c) | (~b & d); k = 0x5A827999u; }
      else if (i < 40) { f = b ^ c ^ d; k = 0x6ED9EBA1u; }
      else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDCu; }
      else { f = b ^ c ^ d; k = 0xCA62C1D6u; }
      uint32_t t = (a << 5 | a >> 27) + f + e + k + w[i];
      e = d; d = c; c = b << 30 | b >> 2; b = a; a = t;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
  }
  for (int i = 0; i < 5; i++) for (int j = 0; j < 4; j++) out[4*i+j] = (unsigned char)(h[i] >> (24 - 8 * j));
}

static const char B64_ALPHABET[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
static void base64_encode(const unsigned char *in, size_t n, char *out) {
  size_t o = 0;
  for (size_t i = 0; i < n; i += 3) {
    uint32_t v = (uint32_t)in[i] << 16 | (i + 1 < n ? (uint32_t)in[i+1] << 8 : 0) | (i + 2 < n ? in[i+2] : 0);
    out[o++] = B64_ALPHABET[v >> 18 & 63]; out[o++] = B64_ALPHABET[v >> 12 & 63];
    out[o++] = i + 1 < n ? B64_ALPHABET[v >> 6 & 63] : '=';
    out[o++] = i + 2 < n ? B64_ALPHABET[v & 63] : '=';
  }
  out[o] = 0;
}

/* Does the comma-separated header value carry `token` (case-insensitive)?
 * Browsers send "Connection: keep-alive, Upgrade". */
static int header_has_token(const char *list, const char *token) {
  size_t tn = strlen(token);
  for (const char *p = list; p && *p; ) {
    while (*p == ' ' || *p == '\t' || *p == ',') p++;
    const char *end = p; while (*end && *end != ',') end++;
    const char *e = end; while (e > p && (e[-1] == ' ' || e[-1] == '\t')) e--;
    if ((size_t)(e - p) == tn && strncasecmp(p, token, tn) == 0) return 1;
    p = end;
  }
  return 0;
}

static int ws_is_upgrade(const Req *r) {
  return r->method && strcmp(r->method, "GET") == 0 && r->upgrade && strcasecmp(r->upgrade, "websocket") == 0;
}

/* A handshake we can answer: version 13 and a key that is 16 bytes of base64. */
static int ws_handshake_valid(const Req *r) {
  if (!r->connection || !header_has_token(r->connection, "upgrade")) return 0;
  if (!r->ws_version || strcmp(r->ws_version, "13") != 0) return 0;
  if (!r->ws_key || strlen(r->ws_key) != 24 || strcmp(r->ws_key + 22, "==") != 0) return 0;
  for (int i = 0; i < 22; i++) if (!strchr(B64_ALPHABET, r->ws_key[i])) return 0;
  return 1;
}

/* Sec-WebSocket-Accept = base64(SHA-1(key + the RFC's fixed GUID)). */
static void ws_accept_key(const char *key, char out[32]) {
  static const char guid[] = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
  unsigned char cat[24 + sizeof guid], digest[20];
  memcpy(cat, key, 24); memcpy(cat + 24, guid, sizeof guid - 1);
  sha1(cat, 24 + sizeof guid - 1, digest);
  base64_encode(digest, 20, out);
}

/* Strict UTF-8: no overlongs, no surrogates, nothing past U+10FFFF. */
static int utf8_valid(const unsigned char *s, size_t n) {
  size_t i = 0;
  while (i < n) {
    unsigned char c = s[i];
    if (c < 0x80) { i++; continue; }
    size_t need; uint32_t cp, min;
    if ((c & 0xE0) == 0xC0) { need = 1; cp = c & 0x1F; min = 0x80; }
    else if ((c & 0xF0) == 0xE0) { need = 2; cp = c & 0x0F; min = 0x800; }
    else if ((c & 0xF8) == 0xF0) { need = 3; cp = c & 0x07; min = 0x10000; }
    else return 0;
    for (size_t k = 1; k <= need; k++) {
      if (i + k >= n || (s[i+k] & 0xC0) != 0x80) return 0;
      cp = cp << 6 | (s[i+k] & 0x3F);
    }
    if (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return 0;
    i += need + 1;
  }
  return 1;
}

static int ws_send_frame(Conn *c, int opcode, const char *data, size_t len) {
  if (c->closing) return -1;
  if (len > MAX_WRITE_QUEUE - 16) return -1;
  size_t hdr = len < 126 ? 2 : len <= 0xFFFF ? 4 : 10;
  char *frame = malloc(hdr + len + 1);
  if (!frame) { conn_close(c); return -1; }
  frame[0] = (char)(0x80 | (opcode & 0x0F));
  if (hdr == 2) frame[1] = (char)len;
  else if (hdr == 4) { frame[1] = 126; frame[2] = (char)(len >> 8); frame[3] = (char)len; }
  else { frame[1] = 127; for (int i = 0; i < 8; i++) frame[2 + i] = (char)((uint64_t)len >> (56 - 8 * i)); }
  if (len) memcpy(frame + hdr, data, len);
  return conn_write(c, frame, hdr + len);
}

/* Queue a close frame (once), then shut the write side down after it drains
 * so the peer sees the code before the FIN. uv_close would drop the frame. */
static void ws_close_with(Conn *c, int code, const char *reason) {
  if (c->closing || c->ws_close_sent == 2) return;
  uv_read_stop(conn_stream(c));
  if (!c->ws_close_sent) {
    char payload[125];
    size_t rn = reason ? strlen(reason) : 0;
    if (rn > 123) rn = 123;
    payload[0] = (char)(code >> 8); payload[1] = (char)code;
    if (rn) memcpy(payload + 2, reason, rn);
    c->ws_close_sent = 1;
    if (!c->ws_close_code) c->ws_close_code = code;
    if (ws_send_frame(c, 8, payload, 2 + rn)) { conn_close(c); return; }
  }
  c->ws_close_sent = 2;
  uv_shutdown_t *sd = calloc(1, sizeof(*sd));
  if (!sd) { conn_close(c); return; }
  sd->data = c;
  if (uv_shutdown(sd, conn_stream(c), on_shutdown)) { free(sd); conn_close(c); }
}

static void ws_emit(Conn *c, const char *kind, const char *data, size_t len, int binary, int code) {
  Server *s = c->srv;
  if (!s || s->stopped || c->ws_ref == LUA_NOREF) return;
  lua_State *L = s->L;
  int top = lua_gettop(L);
  lua_rawgeti(L, LUA_REGISTRYINDEX, c->ws_ref);
  lua_pushstring(L, kind);
  lua_pushinteger(L, (lua_Integer)c->ws_id);
  if (data) lua_pushlstring(L, data, len);
  else if (code) lua_pushinteger(L, code);
  else lua_pushnil(L);
  lua_pushboolean(L, binary);
  if (lua_pcall(L, 4, 0, 0) != LUA_OK) {
    /* A handler that throws must not leave a socket half-alive: 1011 says the
     * server failed, and the error stays on the server side. */
    const char *err = lua_tostring(L, -1);
    fprintf(stderr, "boggart serve: websocket handler error: %s\n", err ? err : "?");
    lua_settop(L, top);
    if (strcmp(kind, "close") != 0 && !c->closing) ws_close_with(c, 1011, "handler error");
    return;
  }
  lua_settop(L, top);
}

static int ws_msg_append(Conn *c, const char *data, size_t n) {
  if (c->msg_len + n + 1 > c->msg_cap) {
    size_t want = c->msg_cap ? c->msg_cap : 4096;
    while (want < c->msg_len + n + 1) want *= 2;
    char *grown = realloc(c->msg, want);
    if (!grown) return -1;
    c->msg = grown; c->msg_cap = want;
  }
  memcpy(c->msg + c->msg_len, data, n);
  c->msg_len += n;
  return 0;
}

static void ws_deliver(Conn *c, int opcode, const char *data, size_t len) {
  if (opcode == 1 && !utf8_valid((const unsigned char *)data, len)) { ws_close_with(c, 1007, "invalid UTF-8"); return; }
  ws_emit(c, "message", data, len, opcode == 2, 0);
}

/* Consume every complete frame in c->buf. */
static void ws_process(Conn *c) {
  Server *s = c->srv;
  while (!c->closing && !c->ws_close_sent) {
    unsigned char *p = (unsigned char *)c->buf;
    size_t avail = c->len;
    if (!p || avail < 2) return;
    int fin = p[0] & 0x80, op = p[0] & 0x0F;
    if (p[0] & 0x70) { ws_close_with(c, 1002, "reserved bits set"); return; }
    /* Masking exists so a hostile page cannot make a browser emit bytes that
     * a cache in the path reads as HTTP; an unmasked client frame is refused. */
    if (!(p[1] & 0x80)) { ws_close_with(c, 1002, "client frames must be masked"); return; }
    uint64_t plen = p[1] & 0x7F; size_t hdr = 2;
    if (plen == 126) { if (avail < 4) return; plen = (uint64_t)p[2] << 8 | p[3]; hdr = 4; }
    else if (plen == 127) {
      if (avail < 10) return;
      plen = 0; for (int i = 0; i < 8; i++) plen = plen << 8 | p[2 + i];
      if (plen >> 63) { ws_close_with(c, 1002, "invalid length"); return; }
      hdr = 10;
    }
    if (op & 0x8) {
      if (!fin || plen > 125) { ws_close_with(c, 1002, "invalid control frame"); return; }
      if (op != 8 && op != 9 && op != 10) { ws_close_with(c, 1002, "unknown opcode"); return; }
    } else if (op > 2) { ws_close_with(c, 1002, "unknown opcode"); return; }
    /* Checked on the declared length, before the payload arrives, so an
     * oversized message is refused without buffering it. */
    else if (plen > s->ws_max || c->msg_len + plen > s->ws_max) { ws_close_with(c, 1009, "message too large"); return; }
    if (avail < hdr + 4 + plen) return;   /* frame still arriving */
    unsigned char *mask = p + hdr, *data = p + hdr + 4;
    for (uint64_t i = 0; i < plen; i++) data[i] ^= mask[i & 3];
    size_t frame = hdr + 4 + (size_t)plen;
    if (op == 9) ws_send_frame(c, 10, (const char *)data, (size_t)plen);
    else if (op == 8) {
      int code = 1005;
      if (plen == 1) { ws_close_with(c, 1002, "invalid close payload"); return; }
      if (plen >= 2) {
        code = data[0] << 8 | data[1];
        if (code < 1000 || (code >= 1004 && code <= 1006) || (code >= 1015 && code < 3000) || code >= 5000
            || !utf8_valid(data + 2, (size_t)plen - 2)) { ws_close_with(c, 1002, "invalid close code"); return; }
      }
      c->ws_close_code = code;
      ws_close_with(c, code == 1005 ? 1000 : code, NULL);
      return;
    } else if (op == 0) {
      if (!c->msg_opcode) { ws_close_with(c, 1002, "unexpected continuation"); return; }
      if (ws_msg_append(c, (const char *)data, (size_t)plen)) { ws_close_with(c, 1011, "out of memory"); return; }
      if (fin) {
        int mop = c->msg_opcode; c->msg_opcode = 0;
        size_t mlen = c->msg_len; c->msg_len = 0;
        ws_deliver(c, mop, c->msg, mlen);
      }
    } else if (op == 1 || op == 2) {
      if (c->msg_opcode) { ws_close_with(c, 1002, "interleaved message"); return; }
      if (fin) ws_deliver(c, op, (const char *)data, (size_t)plen);
      else {
        c->msg_opcode = op; c->msg_len = 0;
        if (ws_msg_append(c, (const char *)data, (size_t)plen)) { ws_close_with(c, 1011, "out of memory"); return; }
      }
    }
    /* the Lua callback may have closed this socket or the whole server */
    if (c->closing || !c->buf) return;
    size_t rest = c->len - frame;
    if (rest) memmove(c->buf, c->buf + frame, rest);
    c->len = rest;
  }
}

static void alloc_cb(uv_handle_t *h, size_t suggested, uv_buf_t *buf);
static void ws_on_read(uv_stream_t *stream, ssize_t nread, const uv_buf_t *buf) {
  Conn *c = (Conn *)stream->data;
  if (nread < 0) { free(buf->base); conn_close(c); return; }
  if (nread > 0) {
    size_t n = (size_t)nread, limit = c->srv->ws_max + 64 * 1024;
    if (c->len + n > limit) { free(buf->base); ws_close_with(c, 1009, "message too large"); return; }
    if (c->len + n + 1 > c->cap) {
      size_t want = c->cap ? c->cap : 4096;
      while (want < c->len + n + 1) want *= 2;
      char *grown = realloc(c->buf, want);
      if (!grown) { free(buf->base); conn_close(c); return; }
      c->buf = grown; c->cap = want;
    }
    memcpy(c->buf + c->len, buf->base, n);
    c->len += n;
  }
  free(buf->base);
  ws_process(c);
}

/* The 101, then "open", then frames. `ref` is the route's fn, now owned here. */
static void ws_upgrade(Conn *c, const char *accept, int ref, const char *token_id) {
  char head[256];
  int n = snprintf(head, sizeof head,
    "HTTP/1.1 101 Switching Protocols\r\n"
    "Upgrade: websocket\r\n"
    "Connection: Upgrade\r\n"
    "Sec-WebSocket-Accept: %s\r\n"
    "\r\n", accept);
  char *copy = malloc((size_t)n);
  if (!copy) { luaL_unref(c->srv->L, LUA_REGISTRYINDEX, ref); conn_close(c); return; }
  memcpy(copy, head, (size_t)n);
  c->is_ws = 1;
  c->ws_ref = ref;
  c->ws_id = ++c->srv->ws_next;
  snprintf(c->ws_token_id, sizeof c->ws_token_id, "%s", token_id ? token_id : "");
  if (conn_write(c, copy, (size_t)n)) return;
  ws_emit(c, "open", NULL, 0, 0, 0);
  if (c->closing || c->ws_close_sent) return;
  if (uv_read_start(conn_stream(c), alloc_cb, ws_on_read)) conn_close(c);
}

/* ---- dispatch into Lua ---------------------------------------------------- */

/* req.headers: lowercased name -> value, so a route can read what a sender
 * puts in its own headers (a webhook signature, Last-Event-ID). Credentials
 * are left out: a request table is copied into invocation records and events,
 * and the bearer is checked here, never by Lua. A repeated header is joined
 * with ", " (RFC 9110), so a doubled signature fails to verify rather than
 * one copy being picked. The cap bounds the table a peer can make us build. */
#define MAX_REQ_HEADERS 100
static void push_headers(lua_State *L, Req *r) {
  lua_newtable(L);
  int n=0;
  for (const char *p=r->raw_headers; p && *p && n<MAX_REQ_HEADERS; n++) {
    const char *eol=strstr(p,"\r\n"); if(!eol) eol=p+strlen(p);
    const char *colon=memchr(p,':',(size_t)(eol-p));
    if (colon) {
      char name[64]; size_t nl=(size_t)(colon-p);
      if (nl>0 && nl<sizeof name) {
        for (size_t i=0;i<nl;i++) name[i]=(p[i]>='A'&&p[i]<='Z') ? (char)(p[i]+32) : p[i];
        name[nl]=0;
        const char *v=colon+1,*end=eol;
        trim_lead(&v);
        while (end>v && (end[-1]==' ' || end[-1]=='\t')) end--;
        if (strcmp(name,"authorization") && strcmp(name,"proxy-authorization") && strcmp(name,"cookie")) {
          lua_getfield(L,-1,name);
          if (lua_isstring(L,-1)) {
            lua_pushliteral(L,", "); lua_pushlstring(L,v,(size_t)(end-v)); lua_concat(L,3);
          } else { lua_pop(L,1); lua_pushlstring(L,v,(size_t)(end-v)); }
          lua_setfield(L,-2,name);
        }
      }
    }
    p=*eol ? eol+2 : eol;
  }
  lua_setfield(L,-2,"headers");
}

static void push_request(lua_State *L, Conn *c, Req *r, int authenticated) {
  lua_newtable(L);
  lua_pushboolean(L, authenticated); lua_setfield(L, -2, "authenticated");
  if (c->sandboxed) { lua_pushboolean(L, 1); lua_setfield(L, -2, "sandboxed"); }
  if (ws_is_upgrade(r)) { lua_pushliteral(L, "websocket"); lua_setfield(L, -2, "upgrade"); }
  lua_pushstring(L, r->host); lua_setfield(L, -2, "host");
  if (r->origin) { lua_pushstring(L, r->origin); lua_setfield(L, -2, "origin"); }
  lua_pushstring(L, r->method ? r->method : "GET"); lua_setfield(L, -2, "method");
  lua_pushstring(L, r->path ? r->path : "/");       lua_setfield(L, -2, "path");
  if (r->query) { lua_pushstring(L, r->query); lua_setfield(L, -2, "query"); }
  if (r->body)  { lua_pushlstring(L, r->body, r->body_len); lua_setfield(L, -2, "body"); }
  push_headers(L, r);

  /* the peer, so a Lua policy can tell a loopback caller from any other */
  struct sockaddr_storage ss;
  int nlen = (int)sizeof(ss);
  char ip[INET6_ADDRSTRLEN] = {0};
  if(c->srv->unix_socket){lua_pushliteral(L,"unix");lua_setfield(L,-2,"remote");}
  else if (uv_tcp_getpeername(&c->io.tcp, (struct sockaddr *)&ss, &nlen) == 0) {
    if (ss.ss_family == AF_INET) {
      uv_ip4_name((struct sockaddr_in *)&ss, ip, sizeof(ip));
    } else if (ss.ss_family == AF_INET6) {
      uv_ip6_name((struct sockaddr_in6 *)&ss, ip, sizeof(ip));
    }
    lua_pushstring(L, ip);
    lua_setfield(L, -2, "remote");
  }
}

/* Is this a GET or HEAD for a path at or under a public prefix? "/ui" covers
 * "/ui" and "/ui/...", never "/uix". No upgrade: a WebSocket is never public. */
static int public_read(const Server *s, const Req *r) {
  if (!r->method || !r->path || ws_is_upgrade(r)) return 0;
  if (strcmp(r->method,"GET")!=0 && strcmp(r->method,"HEAD")!=0) return 0;
  for (int i=0;i<s->npublic;i++) {
    const char *p=s->public_prefix[i]; size_t n=strlen(p);
    if (strncmp(r->path,p,n)==0 && (r->path[n]==0 || r->path[n]=='/')) return 1;
  }
  return 0;
}

static void handle_request(Conn *c, Req *r) {
  Server *s = c->srv;
  lua_State *L = s->L;
  char scoped_id[65]={0}, scoped_scope[17]={0};
  int authenticated=1;

  /* Compare the actual authority against this listener's bound host/port.
   * A browser Origin, when supplied, must be exactly this HTTP origin. */
  struct sockaddr_storage addr;
  int addrlen=sizeof(addr), port=0;
  if (!s->unix_socket && uv_tcp_getsockname(&s->io.tcp,(struct sockaddr *)&addr,&addrlen)==0)
    port=addr.ss_family==AF_INET ? ntohs(((struct sockaddr_in *)&addr)->sin_port)
      : ntohs(((struct sockaddr_in6 *)&addr)->sin6_port);
  char expected[160], origin[176];
  snprintf(expected,sizeof(expected),strchr(s->host,':') ? "[%s]:%d" : "%s:%d",s->host,port);
  int valid_host=r->host && strcmp(r->host,expected)==0;
  if(s->unix_socket)valid_host=r->host && (!strcmp(r->host,"localhost") || !strcmp(r->host,"localhost:80"));
  if (!s->unix_socket && !valid_host && (!strcmp(s->host,"127.0.0.1") || !strcmp(s->host,"localhost"))) {
    snprintf(expected,sizeof(expected),"localhost:%d",port);
    valid_host=r->host && strcmp(r->host,expected)==0;
    if (!valid_host) {
      snprintf(expected,sizeof(expected),"127.0.0.1:%d",port);
      valid_host=r->host && strcmp(r->host,expected)==0;
    }
  }
  /* A network bind (0.0.0.0, ::, or one address of this machine) is reached
   * from other machines, by names this one need not know: any well-formed host
   * with this listener's port is accepted. Such a listener always has a token
   * (a network bind without one is refused at listen), and a browser Origin
   * must still equal http://<Host> below. */
  if (!s->unix_socket && !valid_host && r->host && !loopback_host(s->host)) {
    const char *h=r->host, *colon=strrchr(h,':');
    size_t hl=strlen(h);
    int ok_chars=hl>0 && hl<128;
    for (size_t i=0;ok_chars && i<hl;i++) {
      char ch=h[i];
      if (!((ch>='a'&&ch<='z')||(ch>='A'&&ch<='Z')||(ch>='0'&&ch<='9')||ch=='.'||ch=='-'||ch==':'||ch=='['||ch==']')) ok_chars=0;
    }
    char want[16];
    snprintf(want,sizeof(want),":%d",port);
    valid_host=ok_chars && colon && colon>h && strcmp(colon,want)==0;
  }
  snprintf(origin,sizeof(origin),"http://%s",r->host ? r->host : "");
  if (!valid_host || (r->origin && (s->unix_socket || strcmp(r->origin,origin)!=0))) {
    respond(c,403,"text/plain; charset=utf-8","forbidden origin or host\n",25,NULL);
    return;
  }

  /* AUTH, in C. When a token is configured every request must carry it; this
   * is checked before the handler is reached, so no Lua route can forget to.
   *
   * A unix socket has no token: whoever can open it is its owner. One shown
   * there anyway is a scoped token, and is held to its scope: a revoked one
   * is refused, not taken for the owner. A command in the sandbox can open it
   * too, being the same user, and is not its owner (boggart_jail_peer). */
  if (s->token || c->outsider || (r->auth && strncasecmp(r->auth, "bearer ", 7) == 0 && s->verify_ref != LUA_NOREF)) {
    const char *got = r->auth;
    const char *bearer = NULL;
    if (got) {
      if (strncasecmp(got, "bearer ", 7) == 0) bearer = got + 7;

    }
    /* A browser cannot set Authorization on a WebSocket, so an upgrade (and
     * only an upgrade) may carry the bearer as ?token=. It is the same check. */
    char *query_token=NULL;
    if (!bearer && ws_is_upgrade(r) && r->query) {
      for (const char *q=r->query; *q; ) {
        const char *amp=strchr(q,'&'); size_t n=amp ? (size_t)(amp-q) : strlen(q);
        if (n>6 && strncmp(q,"token=",6)==0) { query_token=dup_range(q+6,q+n); break; }
        if (!amp) break;
        q=amp+1;
      }
      bearer=query_token;
    }
    if (!bearer || !s->token || !ct_equal(bearer, strlen(bearer), s->token, s->token_len)) {
      /* Not the listener's own token: a scoped, revocable token (BMUX-217)
       * is checked by the Lua verifier, which holds only their hashes and
       * compares those in constant time. The bearer goes to that one function
       * and nowhere else; a verifier error is a plain 401, never echoed. */
      int scoped_ok=0;
      size_t blen=bearer ? strlen(bearer) : 0;
      if (bearer && s->verify_ref!=LUA_NOREF && blen>0 && blen<=256) {
        int vtop=lua_gettop(L);
        lua_rawgeti(L,LUA_REGISTRYINDEX,s->verify_ref);
        lua_pushlstring(L,bearer,blen);
        if (lua_pcall(L,1,2,0)==LUA_OK && lua_type(L,-2)==LUA_TSTRING && lua_type(L,-1)==LUA_TSTRING) {
          size_t il=0,sl=0;const char *id=lua_tolstring(L,-2,&il),*sc=lua_tolstring(L,-1,&sl);
          if (il>0 && il<sizeof scoped_id && sl>0 && sl<sizeof scoped_scope) {
            memcpy(scoped_id,id,il+1);memcpy(scoped_scope,sc,sl+1);scoped_ok=1;
          }
        }
        lua_settop(L,vtop);
      }
      /* A webhook sender (GitHub, a CI service) cannot hold a bearer; it
       * signs the body instead. Only POST /hooks/<name> may try this, and
       * only when Lua installed a verifier: it answers true for a request
       * whose signature matches that hook's configured secret. Such a
       * request reaches Lua as scope "hook", which dispatch confines to the
       * one hook route. */
      if (!scoped_ok && s->signed_ref!=LUA_NOREF && r->method && r->path && !strcmp(r->method,"POST")
          && !strncmp(r->path,"/hooks/",7) && r->path[7]) {
        int vtop=lua_gettop(L);
        lua_rawgeti(L,LUA_REGISTRYINDEX,s->signed_ref);
        push_request(L,c,r,0);
        if (lua_pcall(L,1,1,0)==LUA_OK && lua_toboolean(L,-1)==1 && lua_type(L,-1)==LUA_TBOOLEAN) {
          memcpy(scoped_id,"hook",5);memcpy(scoped_scope,"hook",5);scoped_ok=1;
        }
        lua_settop(L,vtop);
      }
      /* A public static mount is the one exception, and only for a read:
       * the request goes on marked unauthenticated, and Lua serves files
       * under that mount and nothing else (every route still answers 401). */
      if (!scoped_ok && public_read(s, r)) authenticated=0;
      else if (!scoped_ok) {
        static const char SANDBOXED[] = "unauthorized: a sandboxed command is not this server's owner\n";
        free(query_token);
        if (c->outsider) respond(c, 401, "text/plain; charset=utf-8", SANDBOXED, sizeof SANDBOXED - 1, NULL);
        else respond(c, 401, "text/plain; charset=utf-8", "unauthorized\n", 13, NULL);
        return;
      }
    }
    free(query_token);
  }

  int top = lua_gettop(L);
  /* the reply handle, anchored on the stack below the call until it returns */
  Reply *rp = (Reply *)lua_newuserdatauv(L, sizeof(Reply), 0);
  rp->c = c; rp->state = 0;
  luaL_setmetatable(L, REPLY_MT);
  c->reply = rp;
  lua_rawgeti(L, LUA_REGISTRYINDEX, s->handler_ref);
  if (!lua_isfunction(L, -1)) {
    reply_detach(rp);
    lua_settop(L, top);
    respond(c, 500, "text/plain; charset=utf-8", "no handler\n", 11, NULL);
    return;
  }
  push_request(L, c, r, authenticated);
  lua_pushvalue(L, top + 1); lua_setfield(L, -2, "reply");
  if (scoped_id[0]) {
    lua_pushstring(L, scoped_id);    lua_setfield(L, -2, "token_id");
    lua_pushstring(L, scoped_scope); lua_setfield(L, -2, "scope");
  }
  if (lua_pcall(L, 1, 3, 0) != LUA_OK) {
    int answered = rp->state == 2;
    reply_detach(rp);
    if (answered) { lua_settop(L, top); return; }
    const char *err = lua_tostring(L, -1);
    char msg[512];
    int n = snprintf(msg, sizeof(msg), "handler error: %s\n", err ? err : "?");
    lua_settop(L, top);
    respond(c, 500, "text/plain; charset=utf-8", msg,
      n<0 ? 0 : (size_t)n<sizeof msg ? (size_t)n : sizeof msg-1, NULL);
    return;
  }

  /* answered already (reply:send inside the handler): nothing more to write */
  if (rp->state == 2) { reply_detach(rp); lua_settop(L, top); return; }
  /* handler -> "defer": the reply handle answers later */
  if (lua_type(L, -3) == LUA_TSTRING && strcmp(lua_tostring(L, -3), "defer") == 0) {
    rp->state = 1;
    lua_settop(L, top);
    return;
  }
  reply_detach(rp);
  /* handler -> "websocket", fn: the upgrade is checked here, not trusted to
   * the route, and a request that was not a valid upgrade gets a 426. */
  if (lua_type(L, -3) == LUA_TSTRING && strcmp(lua_tostring(L, -3), "websocket") == 0) {
    if (!lua_isfunction(L, -2)) {
      lua_settop(L, top); respond(c,500,"text/plain; charset=utf-8","invalid websocket handler\n",26,NULL); return;
    }
    if (!ws_is_upgrade(r) || !ws_handshake_valid(r)) {
      lua_settop(L, top);
      respond(c,426,"text/plain; charset=utf-8","websocket upgrade required\n",27,
        "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\n");
      return;
    }
    char accept[32];
    ws_accept_key(r->ws_key, accept);
    lua_pushvalue(L, -2);
    int ref = luaL_ref(L, LUA_REGISTRYINDEX);
    lua_settop(L, top);
    ws_upgrade(c, accept, ref, scoped_id);
    return;
  }
  /* handler -> "stream", or (status, body, headers) */
  if (lua_type(L, -3) == LUA_TSTRING && strcmp(lua_tostring(L, -3), "stream") == 0) {
    size_t channel_length=0,initial_length=0;
    const char *channel=lua_isnil(L,-2) ? "" : lua_type(L,-2)==LUA_TSTRING ? lua_tolstring(L,-2,&channel_length) : NULL;
    const char *initial=lua_isnil(L,-1) ? NULL : lua_type(L,-1)==LUA_TSTRING ? lua_tolstring(L,-1,&initial_length) : NULL;
    if(!channel || channel_length>128 || memchr(channel,0,channel_length) || memchr(channel,'\r',channel_length) || memchr(channel,'\n',channel_length)
      || (!lua_isnil(L,-1) && !initial) || initial_length>MAX_WRITE_QUEUE-256) {
      lua_settop(L,top);respond(c,500,"text/plain; charset=utf-8","invalid stream\n",15,NULL);return;
    }
    memcpy(c->channel,channel,channel_length);c->channel[channel_length]=0;
    snprintf(c->ws_token_id,sizeof c->ws_token_id,"%s",scoped_id);
    respond_stream(c,initial,initial_length);
    lua_settop(L, top);
    return;
  }
  int status = (int)luaL_optinteger(L, -3, 200);
  size_t blen = 0;
  const char *body = lua_isstring(L, -2) ? lua_tolstring(L, -2, &blen) : "";
  const char *ctype = "application/json";
  char extra[512] = {0};
  if (lua_istable(L, -1)) {
    lua_getfield(L, -1, "content_type");
    if (lua_isstring(L, -1)) ctype = lua_tostring(L, -1);
    lua_pop(L, 1);
    /* The few response headers a route may set, each by name: a value with a
     * CR or LF would split the response, so it is dropped, not sanitised. */
    static const struct { const char *field, *name; } allowed[] = {
      { "location", "Location" }, { "cache_control", "Cache-Control" },
      { "content_type_options", "X-Content-Type-Options" },
      { "mcp_session_id", "Mcp-Session-Id" } };
    size_t used = 0;
    for (size_t i = 0; i < sizeof allowed / sizeof allowed[0]; i++) {
      lua_getfield(L, -1, allowed[i].field);
      size_t vl = 0;
      const char *v = lua_type(L, -1) == LUA_TSTRING ? lua_tolstring(L, -1, &vl) : NULL;
      if (v && vl > 0 && vl < 256 && !memchr(v, '\r', vl) && !memchr(v, '\n', vl) && !memchr(v, 0, vl)) {
        int n = snprintf(extra + used, sizeof extra - used, "%s: %s\r\n", allowed[i].name, v);
        if (n > 0 && (size_t)n < sizeof extra - used) used += (size_t)n;
        else extra[used] = 0;
      }
      lua_pop(L, 1);
    }
  }
  /* copy the body out before settop lets Lua collect it */
  char *bcopy = malloc(blen ? blen : 1);
  if(!bcopy){lua_settop(L,top);conn_close(c);return;}
  if (bcopy && blen) memcpy(bcopy, body, blen);
  char ctbuf[128];
  snprintf(ctbuf, sizeof(ctbuf), "%s", ctype);
  lua_settop(L, top);
  respond(c, status, ctbuf, bcopy ? bcopy : "", blen, extra[0] ? extra : NULL);
  free(bcopy);
}

/* ---- reading -------------------------------------------------------------- */

static void alloc_cb(uv_handle_t *h, size_t suggested, uv_buf_t *buf) {
  (void)h;
  buf->base = malloc(suggested);
  buf->len = buf->base ? suggested : 0;
}

static void on_read(uv_stream_t *stream, ssize_t nread, const uv_buf_t *buf) {
  Conn *c = (Conn *)stream->data;
  if (nread < 0) {
    free(buf->base);
    conn_close(c);
    return;
  }
  if (nread > 0) {
    if (conn_append(c, buf->base, (size_t)nread) != 0) {
      free(buf->base);
      respond(c, 413, "text/plain; charset=utf-8", "too large\n", 10, NULL);
      return;
    }
  }
  free(buf->base);

  Req r;
  size_t consumed = 0;
  int st = parse_request(c, &r, &consumed);
  if (st < 0) {
    req_free(&r);
    respond(c, 400, "text/plain; charset=utf-8", "bad request\n", 12, NULL);
    return;
  }
  if (st == 0) { req_free(&r); return; }              /* need more bytes */
  /* one request per connection: drop what was consumed and stop reading.
   * Reading stays stopped while a deferred reply is pending, so a client
   * that hangs up then is not noticed: reply:pending() stays true until the
   * work answers or the route's deadline (BOGGART_ROUTE_TIMEOUT_S) passes,
   * and the write to the closed socket then fails and closes the conn.
   * Bytes past the request are kept: after a WebSocket upgrade they are the
   * first frames. Every other path ignores them and closes. */
  uv_read_stop(stream);
  size_t rest = c->len > consumed ? c->len - consumed : 0;
  if (rest) memmove(c->buf, c->buf + consumed, rest);
  c->len = rest;
  if (c->buf) c->buf[c->len] = 0;
  handle_request(c, &r);
  req_free(&r);
  if(c->is_stream){free(c->buf);c->buf=NULL;c->cap=c->len=0;}
  else if(c->is_ws && !c->closing) ws_process(c);
}

static void on_connection(uv_stream_t *server, int status) {
  Server *s = (Server *)server->data;
  if (status != 0 || s->stopped) return;
  Conn *c = calloc(1, sizeof(*c));
  if (!c) return;
  c->srv = s;
  c->ws_ref = LUA_NOREF;
  int initialized=s->unix_socket ? uv_pipe_init(server->loop,&c->io.pipe,0) : uv_tcp_init(server->loop,&c->io.tcp);
  if(initialized){free(c);return;}
  s->handles++;conn_stream(c)->data=c;
  if (uv_accept(server,conn_stream(c)) != 0 || s->nconns>=MAX_CONNS) {
    conn_close(c);
    return;
  }
#ifndef _WIN32
  if(s->unix_socket) {
    uv_os_fd_t fd;uid_t uid=(uid_t)-1;
    if(uv_fileno((uv_handle_t *)conn_stream(c),&fd)){conn_close(c);return;}
#if defined(__linux__)
    struct ucred credentials;socklen_t length=sizeof credentials;
    if(!getsockopt(fd,SOL_SOCKET,SO_PEERCRED,&credentials,&length))uid=credentials.uid;
#else
    gid_t gid;if(getpeereid(fd,&uid,&gid))uid=(uid_t)-1;
#endif
    if(uid!=geteuid()){conn_close(c);return;}
    if(s->owner_dir[0]) {
      int sandboxed=boggart_jail_peer(fd,s->owner_dir);
      if(s->tell_sandbox)c->sandboxed=sandboxed;else c->outsider=sandboxed;
    }
    /* Small UDS defaults (8KiB on macOS) turn snapshots into one short read
     * per client loop turn. Grow both directions, never shrink an existing
     * larger buffer. This is a best-effort hint, independent of queue caps. */
    int size=0;
    if(!uv_send_buffer_size((uv_handle_t *)conn_stream(c),&size) && size<UDS_SOCKET_BUFFER) {
      size=UDS_SOCKET_BUFFER;(void)uv_send_buffer_size((uv_handle_t *)conn_stream(c),&size);
    }
    size=0;
    if(!uv_recv_buffer_size((uv_handle_t *)conn_stream(c),&size) && size<UDS_SOCKET_BUFFER) {
      size=UDS_SOCKET_BUFFER;(void)uv_recv_buffer_size((uv_handle_t *)conn_stream(c),&size);
    }
  }
#endif
  c->next = s->conns;
  s->conns = c;
  s->nconns++;
  if(uv_read_start(conn_stream(c),alloc_cb,on_read))conn_close(c);
}

/* ---- Lua surface ---------------------------------------------------------- */

static Server *check_server(lua_State *L, int idx) {
  ServerOwner *owner=luaL_checkudata(L,idx,SERVER_MT);
  luaL_argcheck(L,owner->native!=NULL,idx,"closed server");return owner->native;
}
static void stop_server(Server *s,lua_State *L);
static int bind_socket(Server *s) {
#ifdef _WIN32
  (void)s;return UV_ENOSYS;
#else
  struct sockaddr_un address={0};size_t length=strlen(s->socket_path);
  /* +1: the socket is first bound at "<path>~" (see below), which must fit too. */
  if(!length || length+1>=sizeof address.sun_path || s->socket_path[0]!='/')return UV_EINVAL;
  char parent[sizeof s->socket_path];memcpy(parent,s->socket_path,length+1);
  char *slash=strrchr(parent,'/');if(!slash || slash==parent)return UV_EACCES;*slash=0;
  struct stat info;
  if(lstat(parent,&info)<0)return uv_translate_sys_error(errno);
  if(!S_ISDIR(info.st_mode) || info.st_uid!=geteuid() || (info.st_mode&077))return UV_EACCES;
  int locked=lock_socket(s);if(locked)return locked;
  address.sun_family=AF_UNIX;memcpy(address.sun_path,s->socket_path,length+1);
  if(!lstat(s->socket_path,&info)) {
    /* Recover only an owned private socket whose listener is definitively
     * gone. Never remove files, links, live/busy listeners or replacements. */
    if(!S_ISSOCK(info.st_mode) || info.st_uid!=geteuid() || (info.st_mode&077))return UV_EEXIST;
    int probe=socket(AF_UNIX,SOCK_STREAM,0);if(probe<0)return uv_translate_sys_error(errno);
    if(fcntl(probe,F_SETFD,FD_CLOEXEC)<0 || fcntl(probe,F_SETFL,O_NONBLOCK)<0){int error=errno;close(probe);return uv_translate_sys_error(error);}
    int result=connect(probe,(struct sockaddr *)&address,sizeof address),error=errno;close(probe);
    if(result==0 || error!=ECONNREFUSED)return UV_EEXIST;
    struct stat current;
    if(lstat(s->socket_path,&current)<0 || !S_ISSOCK(current.st_mode) || current.st_uid!=geteuid()
      || current.st_dev!=info.st_dev || current.st_ino!=info.st_ino)return UV_EEXIST;
    if(unlink(s->socket_path)<0)return uv_translate_sys_error(errno);
  } else if(errno!=ENOENT)return uv_translate_sys_error(errno);
  /* bind() creates the inode with the umask's mode, and chmod can only follow
   * it. A process killed between the two left a 0755 socket at the real path,
   * which the recovery above (rightly) refuses forever. So bind at a side name,
   * make it 0600 there, and only then link it into place: the real path never
   * holds anything but a private socket, and link() fails rather than replace
   * whatever appeared meanwhile. The side name is ours under the lock; one left
   * by such a crash is a stale socket of our own, never a file or link. */
  char side[sizeof address.sun_path];memcpy(side,s->socket_path,length);side[length]='~';side[length+1]=0;
  if(!lstat(side,&info)) {
    if(!S_ISSOCK(info.st_mode) || info.st_uid!=geteuid())return UV_EEXIST;
    if(unlink(side)<0)return uv_translate_sys_error(errno);
  } else if(errno!=ENOENT)return uv_translate_sys_error(errno);
  struct sockaddr_un side_address={0};side_address.sun_family=AF_UNIX;memcpy(side_address.sun_path,side,length+2);
  int fd=socket(AF_UNIX,SOCK_STREAM,0);if(fd<0)return uv_translate_sys_error(errno);
  int error=0,bound=0;
  if(fcntl(fd,F_SETFD,FD_CLOEXEC)<0 || bind(fd,(struct sockaddr *)&side_address,sizeof side_address)<0)error=uv_translate_sys_error(errno);
  else if((bound=1),chmod(side,0600)<0)error=uv_translate_sys_error(errno);
  /* Listen before the link: a client that waits for the path to appear and
   * then connects must find a listener, not ECONNREFUSED in the gap before
   * uv_listen (seen under load, BTEST-33). uv_listen's own listen() on this
   * fd later only restates the backlog. */
  else if(listen(fd,MAX_CONNS)<0)error=uv_translate_sys_error(errno);
  else if(link(side,s->socket_path)<0)error=uv_translate_sys_error(errno);
  else if(lstat(s->socket_path,&info)<0)error=uv_translate_sys_error(errno);
  else if(!S_ISSOCK(info.st_mode) || info.st_uid!=geteuid())error=UV_EACCES;
  else {
    s->socket_dev=(uint64_t)info.st_dev;s->socket_ino=(uint64_t)info.st_ino;
    error=uv_pipe_open(&s->io.pipe,fd);
  }
  if(bound)unlink(side);
  if(error)close(fd);
  /* Opening an already-bound fd leaves libuv's pipe_fname unset. Boggart owns
   * inode-checked unlink; uv_pipe_bind would unlink replacement paths on close. */
  return error;
#endif
}

static int l_listen(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_rawgetp(L,LUA_REGISTRYINDEX,&server_shutdown);int shutting_down=lua_toboolean(L,-1);lua_pop(L,1);
  if(shutting_down)return luaL_error(L,"control server loop is shutting down");

  lua_getfield(L,1,"socket");size_t path_len=0;const char *path=luaL_optlstring(L,-1,"",&path_len);
  char pathbuf[256];
  if(path_len>=sizeof pathbuf || strlen(path)!=path_len)return luaL_error(L,"invalid socket path");
  memcpy(pathbuf,path,path_len+1);lua_pop(L,1);

  lua_getfield(L,1,"owner_dir");int tell_sandbox=lua_isnil(L,-1);
  if(tell_sandbox){lua_pop(L,1);lua_getfield(L,1,"sandbox_dir");}
  size_t dir_len=0;const char *dir=luaL_optlstring(L,-1,"",&dir_len);
  char dirbuf[1024];
  if(dir_len>=sizeof dirbuf || strlen(dir)!=dir_len)return luaL_error(L,"invalid owner directory");
  memcpy(dirbuf,dir,dir_len+1);lua_pop(L,1);

  lua_getfield(L, 1, "host");
  const char *host = luaL_optstring(L, -1, "127.0.0.1");
  char hostbuf[128];
  snprintf(hostbuf, sizeof(hostbuf), "%s", host);
  lua_pop(L, 1);

  lua_getfield(L, 1, "port");
  lua_Integer requested_port=luaL_optinteger(L,-1,0);
  if(requested_port<0 || requested_port>65535)return luaL_error(L,"invalid server port");
  int port=(int)requested_port;
  lua_pop(L, 1);
  lua_getfield(L,1,"body_limit");lua_Integer body_limit=luaL_optinteger(L,-1,MAX_BODY_BYTES);lua_pop(L,1);
  if(body_limit<1 || body_limit>MAX_BODY_BYTES)return luaL_error(L,"invalid body limit");
  lua_getfield(L,1,"ws_max_message");lua_Integer ws_max=luaL_optinteger(L,-1,WS_MAX_MESSAGE);lua_pop(L,1);
  if(ws_max<1 || ws_max>WS_MAX_MESSAGE_CAP)return luaL_error(L,"invalid websocket message limit");

  lua_getfield(L, 1, "token");
  const char *token = lua_isstring(L, -1) ? lua_tostring(L, -1) : NULL;
  char tokbuf[256] = {0};
  if (token) {
    size_t n=lua_rawlen(L,-1);
    if (n==0 || n>=sizeof(tokbuf) || strlen(token)!=n) return luaL_error(L,"invalid token length");
    memcpy(tokbuf,token,n+1);
  }
  lua_pop(L, 1);

  /* THE ENFORCEMENT. Binding somewhere the network can reach is a different
   * act from binding loopback, and it is refused outright without a token --
   * in C, where the Lua the agent rewrites cannot decide otherwise. */
  int loopback = loopback_host(hostbuf);
  lua_getfield(L, 1, "profile");
  const char *profile=lua_tostring(L,-1);
  int trusted=profile && strcmp(profile,"trusted_local")==0;
  if (profile && !trusted && strcmp(profile,"authenticated")!=0) return luaL_error(L,"unknown control profile");
  lua_pop(L,1);
  if (!pathbuf[0] && (!loopback || !trusted) && tokbuf[0] == 0) {
    lua_pushnil(L);
    lua_pushfstring(L, "refusing to bind %s without a token: a control plane "
                       "reachable off this machine must be authenticated", hostbuf);
    return 2;
  }

  lua_getfield(L, 1, "handler");
  if (!lua_isfunction(L, -1)) {
    lua_pop(L, 1);
    return luaL_error(L, "serve.listen: handler must be a function");
  }
  int handler_index=lua_gettop(L);
  lua_getfield(L, 1, "verify");
  if (!lua_isnil(L,-1) && !lua_isfunction(L,-1)) return luaL_error(L,"serve.listen: verify must be a function");
  int verify_index=lua_isfunction(L,-1) ? lua_gettop(L) : 0;
  lua_getfield(L, 1, "signed_hook");
  if (!lua_isnil(L,-1) && !lua_isfunction(L,-1)) return luaL_error(L,"serve.listen: signed_hook must be a function");
  int signed_index=lua_isfunction(L,-1) ? lua_gettop(L) : 0;

  /* the loop, materialised the same way every other module does it */
  lua_getglobal(L, "require");
  lua_pushliteral(L, "uv");
  if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
    lua_pop(L, 1);
    return luaL_error(L, "serve.listen: no uv loop");
  }
  lua_pop(L, 1);
  uv_loop_t *loop = luv_loop(L);
  if (!loop) {
    return luaL_error(L, "serve.listen: no uv loop");
  }

  ServerOwner *owner=lua_newuserdatauv(L,sizeof *owner,0);owner->native=NULL;
  luaL_setmetatable(L,SERVER_MT);
  Server *s=calloc(1,sizeof *s);if(!s)return luaL_error(L,"server allocation failed");
  owner->native=s;s->lock_fd=-1;lua_rawgeti(L,LUA_REGISTRYINDEX,LUA_RIDX_MAINTHREAD);s->L=lua_tothread(L,-1);lua_pop(L,1);
  s->handler_ref=LUA_NOREF;s->verify_ref=LUA_NOREF;s->signed_ref=LUA_NOREF;s->loop=loop;s->body_limit=(size_t)body_limit;s->ws_max=(size_t)ws_max;
  s->unix_socket=pathbuf[0]!=0;memcpy(s->socket_path,pathbuf,strlen(pathbuf)+1);
  memcpy(s->owner_dir,dirbuf,dir_len+1);s->tell_sandbox=tell_sandbox;
  s->next=servers;servers=s;
  lua_pushvalue(L,handler_index);s->handler_ref=luaL_ref(L,LUA_REGISTRYINDEX);
  s->verify_ref=LUA_NOREF;
  if(verify_index){lua_pushvalue(L,verify_index);s->verify_ref=luaL_ref(L,LUA_REGISTRYINDEX);}
  if(signed_index){lua_pushvalue(L,signed_index);s->signed_ref=luaL_ref(L,LUA_REGISTRYINDEX);}
  lua_pushboolean(L,1);lua_rawsetp(L,LUA_REGISTRYINDEX,&server_started);
  snprintf(s->host,sizeof(s->host),"%s",hostbuf);
  if (tokbuf[0]) {
    s->token_len = strlen(tokbuf);
    s->token = malloc(s->token_len + 1);
    if (!s->token) {stop_server(s,L);return luaL_error(L,"token allocation failed");}
    memcpy(s->token, tokbuf, s->token_len + 1);
  }
  int rc=s->unix_socket ? uv_pipe_init(loop,&s->io.pipe,0) : uv_tcp_init(loop,&s->io.tcp);
  if(!rc){s->initialized=1;s->handles++;server_stream(s)->data=s;}
  if(!rc && s->unix_socket)rc=bind_socket(s);
  else if(!rc) {
    struct sockaddr_storage addr;
    const char *bind_host=strcmp(hostbuf,"localhost")==0 ? "127.0.0.1" : hostbuf;
    rc=uv_ip4_addr(bind_host,port,(struct sockaddr_in *)&addr);
    if(rc)rc=uv_ip6_addr(bind_host,port,(struct sockaddr_in6 *)&addr);
    if(!rc)rc=uv_tcp_bind(&s->io.tcp,(const struct sockaddr *)&addr,0);
  }
  /* A joined layout can open 100 attachment sockets in one frame. Keep the
   * kernel accept queue aligned with our existing bounded live-connection
   * budget; a backlog of 64 refused otherwise-valid pane joins in a burst. */
  if(!rc)rc=uv_listen(server_stream(s),MAX_CONNS,on_connection);
  if(rc){stop_server(s,L);lua_pushnil(L);lua_pushfstring(L,"listen failed: %s",uv_strerror(rc));return 2;}
  /* The listener must not by itself keep the process alive: a REPL that has
   * finished should still exit. Whatever wants the server up (serve mode)
   * holds the loop open on its own terms. */
  uv_unref((uv_handle_t *)server_stream(s));
  return 1;
}

static int l_port(lua_State *L) {
  Server *s = check_server(L, 1);
  if(s->unix_socket || s->stopped || !s->initialized){lua_pushnil(L);return 1;}
  struct sockaddr_storage ss;
  int nlen = (int)sizeof(ss);
  if (uv_tcp_getsockname(&s->io.tcp, (struct sockaddr *)&ss, &nlen) != 0) {
    lua_pushnil(L); return 1;
  }
  int port = 0;
  if (ss.ss_family == AF_INET) port = ntohs(((struct sockaddr_in *)&ss)->sin_port);
  else if (ss.ss_family == AF_INET6) port = ntohs(((struct sockaddr_in6 *)&ss)->sin6_port);
  lua_pushinteger(L, port);
  return 1;
}

static const char *channel_argument(lua_State *L,int index) {
  size_t length=0;const char *channel=luaL_checklstring(L,index,&length);
  luaL_argcheck(L,length<=128 && !memchr(channel,0,length) && !memchr(channel,'\r',length) && !memchr(channel,'\n',length),index,"invalid stream channel");
  return channel;
}
/* One SSE frame to the exact channel (empty = global). */
static int l_broadcast(lua_State *L) {
  Server *s = check_server(L, 1);
  size_t event_length=0;const char *event=luaL_checklstring(L,2,&event_length);
  luaL_argcheck(L,event_length>0 && event_length<=128 && !memchr(event,0,event_length) && !memchr(event,'\r',event_length) && !memchr(event,'\n',event_length),2,"invalid SSE event name");
  size_t dlen = 0;
  const char *data = luaL_optlstring(L, 3, "", &dlen);
  const char *channel=lua_isnoneornil(L,4) ? "" : channel_argument(L,4);
  size_t id_length=0;const char *id=lua_isnoneornil(L,5) ? NULL : luaL_checklstring(L,5,&id_length);
  luaL_argcheck(L,!id || (id_length<=128 && strlen(id)==id_length && !strchr(id,'\r') && !strchr(id,'\n')),5,"invalid SSE id");
  int sent = 0;
  for (Conn *c = s->conns; c; c = c->next) {
    if (!c->is_stream || c->closing || strcmp(c->channel,channel)) continue;
    if(stream_write_id(c,event,event_length,data,dlen,id)==0)sent++;
  }
  lua_pushinteger(L, sent);
  return 1;
}

static int l_clients(lua_State *L) {
  Server *s = check_server(L, 1);
  const char *channel=lua_isnoneornil(L,2) ? NULL : channel_argument(L,2);
  int n = 0;
  for (Conn *c = s->conns; c; c = c->next) if (c->is_stream && !c->closing && (!channel || !strcmp(channel,c->channel))) n++;
  lua_pushinteger(L, n);
  return 1;
}
/* Bytes a channel's slowest stream has not yet handed to the kernel. A sender
 * that keeps producing while this is non-zero only grows the queue until the
 * MAX_WRITE_QUEUE cap closes the stream (BMUX-313), so terminal push waits
 * for it to drain and sends one newer frame instead. */
static int l_backlog(lua_State *L) {
  Server *s=check_server(L,1);const char *channel=channel_argument(L,2);size_t most=0;
  for(Conn *c=s->conns;c;c=c->next){
    if(!c->is_stream || c->closing || strcmp(channel,c->channel))continue;
    size_t pending=uv_stream_get_write_queue_size(conn_stream(c));
    if(pending>most)most=pending;
  }
  lua_pushinteger(L,(lua_Integer)most);return 1;
}
static int l_close_streams(lua_State *L) {
  Server *s=check_server(L,1);const char *channel=lua_isnoneornil(L,2) ? NULL : channel_argument(L,2);int count=0;
  for(Conn *c=s->conns;c;c=c->next)if(c->is_stream && !c->closing && (!channel || !strcmp(channel,c->channel))){conn_close(c);count++;}
  lua_pushinteger(L,count);return 1;
}

static void on_server_closed(uv_handle_t *h) {
  Server *s=h->data;s->initialized=0;s->handles--;server_free(s);
}
static void stop_server(Server *s,lua_State *L) {
  if(s->stopped)return;
  s->stopped=1;
  for(Conn *c=s->conns;c;){
    Conn *next=c->next;
    if(c->ws_ref!=LUA_NOREF){luaL_unref(L,LUA_REGISTRYINDEX,c->ws_ref);c->ws_ref=LUA_NOREF;}
    /* A WebSocket peer is told 1001 (going away) rather than seeing a bare
     * reset. Only when nothing is queued: a stalled peer must not hold the
     * shutdown open behind its own backlog. */
    if(c->is_ws && !c->closing && !c->queued_bytes)ws_close_with(c,1001,"server stopping");
    else conn_close(c);
    c=next;
  }
  unlink_socket(s);
  unlock_socket(s);
  if(s->initialized && !uv_is_closing((uv_handle_t *)server_stream(s)))uv_close((uv_handle_t *)server_stream(s),on_server_closed);
  if(s->handler_ref!=LUA_NOREF){luaL_unref(L,LUA_REGISTRYINDEX,s->handler_ref);s->handler_ref=LUA_NOREF;}
  if(s->verify_ref!=LUA_NOREF){luaL_unref(L,LUA_REGISTRYINDEX,s->verify_ref);s->verify_ref=LUA_NOREF;}
  if(s->signed_ref!=LUA_NOREF){luaL_unref(L,LUA_REGISTRYINDEX,s->signed_ref);s->signed_ref=LUA_NOREF;}
  free(s->token);s->token=NULL;
}

static int l_stop(lua_State *L) {
  Server *s = check_server(L, 1);
  int changed=!s->stopped;stop_server(s,L);lua_pushboolean(L,changed);
  return 1;
}

static int l_gc(lua_State *L) {
  ServerOwner *owner=luaL_testudata(L,1,SERVER_MT);
  if(owner && owner->native){Server *s=owner->native;owner->native=NULL;stop_server(s,L);s->released=1;server_free(s);}
  return 0;
}
void boggart_serve_shutdown(lua_State *L) {
  lua_rawgetp(L,LUA_REGISTRYINDEX,&server_started);int active=lua_toboolean(L,-1);lua_pop(L,1);if(!active)return;
  lua_pushboolean(L,1);lua_rawsetp(L,LUA_REGISTRYINDEX,&server_shutdown);
  uv_loop_t *loop=luv_loop(L);
  for(Server *s=servers;s;s=s->next)if(s->loop==loop)stop_server(s,L);
  for(;;) {
    int pending=0;for(Server *s=servers;s;s=s->next)if(s->loop==loop && s->handles){pending=1;break;}
    if(!pending)break;uv_run(loop,UV_RUN_NOWAIT);
  }
}
static int l_socket(lua_State *L) {
  Server *s=check_server(L,1);char path[sizeof s->socket_path];memcpy(path,s->socket_path,sizeof path);
  if(!path[0])lua_pushnil(L);else lua_pushstring(L,path);return 1;
}
static int l_verify_token(lua_State *L) {
  size_t a,b;const char *expected=luaL_checklstring(L,1,&a),*actual=luaL_checklstring(L,2,&b);
  lua_pushboolean(L,ct_equal(expected,a,actual,b));return 1;
}

/* Real entropy, hex-encoded. In C because a CSPRNG is a syscall (uv_random),
 * and a control-plane token generated from Lua's math.random would be
 * guessable -- the one property it exists to have. */
static int l_token(lua_State *L) {
  int n = (int)luaL_optinteger(L, 1, 24);
  if (n < 8) n = 8;
  if (n > 64) n = 64;
  unsigned char raw[64];
  if (uv_random(NULL, NULL, raw, (size_t)n, 0, NULL) != 0) {
    lua_pushnil(L);
    lua_pushliteral(L, "no entropy source");
    return 2;
  }
  char hex[129];
  static const char *H = "0123456789abcdef";
  for (int i = 0; i < n; i++) {
    hex[i * 2]     = H[raw[i] >> 4];
    hex[i * 2 + 1] = H[raw[i] & 0xf];
  }
  lua_pushlstring(L, hex, (size_t)n * 2);
  return 1;
}

/* reply:send(status, body, headers) -> true | false */
static int l_reply_send(lua_State *L) {
  Reply *rp = (Reply *)luaL_checkudata(L, 1, REPLY_MT);
  int status = (int)luaL_checkinteger(L, 2);
  size_t blen = 0;
  const char *body = luaL_optlstring(L, 3, "", &blen);
  char ctype[128] = "application/json";
  if (lua_istable(L, 4)) {
    lua_getfield(L, 4, "content_type");
    if (lua_type(L, -1) == LUA_TSTRING) snprintf(ctype, sizeof ctype, "%s", lua_tostring(L, -1));
    lua_pop(L, 1);
  }
  Conn *c = rp->c;
  if (rp->state == 2 || !c || c->closing) { reply_detach(rp); lua_pushboolean(L, 0); return 1; }
  reply_detach(rp);
  if (status < 100 || status > 599) status = 500;
  respond(c, status, ctype, body, blen, NULL);
  lua_pushboolean(L, 1);
  return 1;
}
static int l_reply_pending(lua_State *L) {
  Reply *rp = (Reply *)luaL_checkudata(L, 1, REPLY_MT);
  lua_pushboolean(L, rp->state != 2 && rp->c && !rp->c->closing);
  return 1;
}
/* a handle dropped unanswered: answer 500 rather than leave the client hanging */
static int l_reply_gc(lua_State *L) {
  Reply *rp = (Reply *)luaL_testudata(L, 1, REPLY_MT);
  if (!rp) return 0;
  Conn *c = rp->c;
  int open = rp->state != 2 && c && !c->closing;
  reply_detach(rp);
  if (open) respond(c, 500, "application/json", "{\"error\":\"no reply\"}", 20, NULL);
  return 0;
}
static const luaL_Reg reply_methods[] = {
  { "send",    l_reply_send },
  { "pending", l_reply_pending },
  { NULL, NULL }
};

static Conn *ws_find(Server *s, lua_Integer id) {
  for (Conn *c = s->conns; c; c = c->next)
    if (c->is_ws && !c->closing && (lua_Integer)c->ws_id == id) return c;
  return NULL;
}
/* srv:ws_send(id, data[, binary]) -> true | false (gone, closing, not UTF-8
 * text, or over the send queue) */
static int l_ws_send(lua_State *L) {
  Server *s = check_server(L, 1);
  lua_Integer id = luaL_checkinteger(L, 2);
  size_t n = 0; const char *data = luaL_checklstring(L, 3, &n);
  int binary = lua_toboolean(L, 4);
  Conn *c = ws_find(s, id);
  if (!c || c->ws_close_sent || (!binary && !utf8_valid((const unsigned char *)data, n))) { lua_pushboolean(L, 0); return 1; }
  lua_pushboolean(L, ws_send_frame(c, binary ? 2 : 1, data, n) == 0);
  return 1;
}
static int check_close_code(lua_State *L, int index, lua_Integer fallback) {
  lua_Integer code = luaL_optinteger(L, index, fallback);
  /* the codes an endpoint may put on the wire (RFC 6455 7.4) */
  luaL_argcheck(L, (code >= 1000 && code <= 1003) || (code >= 1007 && code <= 1014) || (code >= 3000 && code < 5000),
    index, "invalid close code");
  return (int)code;
}
static const char *close_reason(lua_State *L, int index) {
  size_t n = 0; const char *reason = luaL_optlstring(L, index, NULL, &n);
  luaL_argcheck(L, !reason || (n <= 123 && utf8_valid((const unsigned char *)reason, n) && !memchr(reason, 0, n)),
    index, "close reason must be UTF-8, at most 123 bytes");
  return reason;
}
/* srv:ws_close(id[, code[, reason]]) -> true | false */
static int l_ws_close(lua_State *L) {
  Server *s = check_server(L, 1);
  lua_Integer id = luaL_checkinteger(L, 2);
  int code = check_close_code(L, 3, 1000);
  const char *reason = close_reason(L, 4);
  Conn *c = ws_find(s, id);
  if (!c || c->ws_close_sent) { lua_pushboolean(L, 0); return 1; }
  ws_close_with(c, code, reason);
  lua_pushboolean(L, 1);
  return 1;
}
/* srv:ws_revoke(token_id) -> count. A revoked scoped token must stop working
 * on what it already opened, not only on the next request: 1008 (policy) on a
 * socket, and an event stream just ends. */
static int l_ws_revoke(lua_State *L) {
  Server *s = check_server(L, 1);
  size_t n = 0; const char *id = luaL_checklstring(L, 2, &n);
  luaL_argcheck(L, n > 0 && n < 65, 2, "invalid token id");
  int count = 0;
  for (Conn *c = s->conns; c; c = c->next)
    if (c->is_ws && !c->closing && !c->ws_close_sent && strcmp(c->ws_token_id, id) == 0) {
      ws_close_with(c, 1008, "token revoked"); count++;
    } else if (c->is_stream && !c->closing && strcmp(c->ws_token_id, id) == 0) {
      conn_close(c); count++;
    }
  lua_pushinteger(L, count);
  return 1;
}
/* srv:open_tokens() -> { id, ... }, each once */
static int l_open_tokens(lua_State *L) {
  Server *s = check_server(L, 1);
  lua_newtable(L);
  lua_newtable(L);
  for (Conn *c = s->conns; c; c = c->next) {
    if (c->closing || !c->ws_token_id[0] || !(c->is_stream || (c->is_ws && !c->ws_close_sent))) continue;
    if (lua_getfield(L, -1, c->ws_token_id) == LUA_TNIL) {
      lua_pushstring(L, c->ws_token_id);
      lua_rawseti(L, -4, (lua_Integer)lua_rawlen(L, -4) + 1);
      lua_pushboolean(L, 1);
      lua_setfield(L, -3, c->ws_token_id);
    }
    lua_pop(L, 1);
  }
  lua_pop(L, 1);
  return 1;
}
/* srv:set_public{ "/prefix", ... } replaces the public static prefixes. Each
 * starts with "/", is not "/" itself, has no trailing slash and no "..". */
static int l_set_public(lua_State *L) {
  Server *s = check_server(L, 1);
  luaL_checktype(L, 2, LUA_TTABLE);
  lua_Integer n = luaL_len(L, 2);
  luaL_argcheck(L, n >= 0 && n <= MAX_PUBLIC_PREFIXES, 2, "too many public prefixes");
  char tmp[MAX_PUBLIC_PREFIXES][MAX_PUBLIC_PREFIX_LEN];
  for (lua_Integer i = 1; i <= n; i++) {
    lua_rawgeti(L, 2, i);
    size_t l = 0; const char *p = lua_type(L, -1) == LUA_TSTRING ? lua_tolstring(L, -1, &l) : NULL;
    if (!p || l < 2 || l >= MAX_PUBLIC_PREFIX_LEN || p[0] != '/' || p[l-1] == '/' || memchr(p, 0, l)
        || strstr(p, "..") || strpbrk(p, "?#\r\n "))
      return luaL_error(L, "invalid public prefix #%d", (int)i);
    memcpy(tmp[i-1], p, l + 1);
    lua_pop(L, 1);
  }
  memcpy(s->public_prefix, tmp, sizeof tmp);
  s->npublic = (int)n;
  return 0;
}

static int l_ws_clients(lua_State *L) {
  Server *s = check_server(L, 1);
  int n = 0;
  for (Conn *c = s->conns; c; c = c->next) if (c->is_ws && !c->closing && !c->ws_close_sent) n++;
  lua_pushinteger(L, n);
  return 1;
}

static const luaL_Reg server_methods[] = {
  { "port",      l_port },
  { "ws_send",   l_ws_send },
  { "ws_close",  l_ws_close },
  { "ws_revoke", l_ws_revoke },
  { "open_tokens", l_open_tokens },
  { "ws_clients", l_ws_clients },
  { "socket",    l_socket },
  { "broadcast", l_broadcast },
  { "clients",   l_clients },
  { "backlog",   l_backlog },
  { "close_streams",l_close_streams },
  { "set_public", l_set_public },
  { "stop",      l_stop },
  { NULL, NULL }
};

static const luaL_Reg serve_lib[] = {
  { "listen", l_listen },
  { "token",  l_token },
  { "verify_token", l_verify_token },
  { NULL, NULL }
};

int luaopen_boggart_serve(lua_State *L);
int luaopen_boggart_serve(lua_State *L) {
  luaL_newmetatable(L, SERVER_MT);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");
  luaL_setfuncs(L, server_methods, 0);
  lua_pushcfunction(L, l_gc);
  lua_setfield(L, -2, "__gc");
  lua_pop(L, 1);

  luaL_newmetatable(L, REPLY_MT);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");
  luaL_setfuncs(L, reply_methods, 0);
  lua_pushcfunction(L, l_reply_gc);
  lua_setfield(L, -2, "__gc");
  lua_pop(L, 1);

  luaL_newlib(L, serve_lib);
  return 1;
}
