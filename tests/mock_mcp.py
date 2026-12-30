#!/usr/bin/env python3
# Minimal MCP stdio server for testing boggart's C MCP client. Speaks
# newline-delimited JSON-RPC over stdin/stdout.
#
# It can play either protocol generation, because the client has to negotiate
# between them and a test that only ever meets one of them proves nothing:
#
#   --era v1  (default)  the handshake generation (2025-11-25 and earlier):
#                        initialize + notifications/initialized, no resultType,
#                        and -32601 for server/discover, which is exactly what
#                        makes the client fall back.
#   --era v2             the stateless generation (2026-07-28): no handshake at
#                        all, server/discover for negotiation, required _meta on
#                        every request (rejected with -32602 when missing), and
#                        resultType on every result.
#
# and two v2 variations worth having tests for:
#
#   --input-required     tools/call answers with resultType "input_required"
#                        (the MRTR pattern). A client that hands that back as if
#                        it were the tool's answer is broken in a way nothing
#                        else notices, so the test needs a server that does it.
#                        With --resources, resources/list answers so too, which
#                        no server may.
#   --mrtr R[/R...]      "echo", prompts/get and resources/read ask first, one
#                        round per R: a comma-separated list of what --ask takes,
#                        or nothing for a round that only has the client come
#                        back. "echo" then answers with all it was given.
#   --no-state           --mrtr with no requestState: one round
#   --supported V[,V]    what the server admits to speaking. Set it to something
#                        the client cannot speak and every request is met with
#                        UnsupportedProtocolVersion (-32022).
#
# --env-out VAR=FILE writes what the server was started with in VAR to FILE,
# so a test can see what reached the child without the value entering Lua on
# the way in.
# --trace FILE appends every message received, one JSON object per line, so the
# tests can assert on what actually went over the wire rather than on what the
# client claims it did. Over HTTP the traced object also carries "_http": the
# request headers, which is where half the difference between the generations
# lives (Mcp-Method and Mcp-Name are required now; Mcp-Session-Id is gone).
#
# --http serves the same two generations over Streamable HTTP instead of stdio,
# on an ephemeral port written to --portfile (or on --port, so a test can
# restart a server where it was).
#
# --sse serves the legacy HTTP+SSE transport (2024-11-05) instead: GET /sse is
# an event stream whose first event names the POST endpoint, and every reply
# comes back on the stream. Always the v1 era: SSE predates the stateless one.
#
# For the reconnect and tool-change paths of the client:
#   --die-after N           exit, unanswered, on tools/call number N+1 -- a
#                           server dying mid-call
#   --list-changed-after N  after answering tools/call number N, offer "extra"
#                           instead of "add" and say notifications/tools/
#                           list_changed
#   --instructions TEXT     the instructions initialize answers with
#
# For the client's resources, prompts and client capabilities (BPROJ-14,
# BSWARM-80):
#   --resources             offer two resources (mem://a, mem://b), one per
#                           page, and resources/read for them
#   --prompts               offer one prompt, greet(arg), and prompts/get
#   --ask M[,M]             tools/call of "echo" first sends each of these
#                           server-to-client requests (sampling, elicitation,
#                           roots, ping), waits for the client's answer, and
#                           echoes the answers back as the result. Over stdio,
#                           and with --http as an event stream answering the
#                           POST, to which the client's answers are POSTed.
#   --ask-after M[,M]       tools/call of "echo" is answered first, and then
#                           each of these requests is sent, with nobody at the
#                           client waiting; the answers are in --trace
import sys, os, json, argparse, threading, queue, time

MODERN = "2026-07-28"
LEGACY = "2025-11-25"

META_PROTO = "io.modelcontextprotocol/protocolVersion"
META_CLIENT_INFO = "io.modelcontextprotocol/clientInfo"
META_CLIENT_CAPS = "io.modelcontextprotocol/clientCapabilities"
META_SERVER_INFO = "io.modelcontextprotocol/serverInfo"

SERVER_INFO = {"name": "mock", "version": "0.1"}

TOOLS = [
    {"name": "echo", "description": "Echo the given text.",
     "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}},
    {"name": "add", "description": "Add two numbers a and b.",
     "inputSchema": {"type": "object", "properties": {"a": {"type": "number"}, "b": {"type": "number"}},
                     "required": ["a", "b"]}},
]

# --annotated adds three tools that differ only in what their annotations
# declare, for the client's smart-mode gating: ro says it only reads, boom says
# it is destructive, bare says nothing at all.
ANNOTATED = [
    {"name": "ro", "description": "Read-only lookup.", "inputSchema": {"type": "object"},
     "annotations": {"readOnlyHint": True}},
    {"name": "boom", "description": "Destroys something.", "inputSchema": {"type": "object"},
     "annotations": {"readOnlyHint": False, "destructiveHint": True}},
    {"name": "bare", "description": "Says nothing about itself.", "inputSchema": {"type": "object"}},
]

# --writer adds write(path, text), which writes a file and says whether it
# could: the jail tests (BSWARM-35) need a server that tries to write.
WRITER = [
    {"name": "write", "description": "Write text to a file.",
     "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}, "text": {"type": "string"}},
                     "required": ["path"]}},
]

args = None
CALLS = 0
CHANGED = False
EXTRA = {"name": "extra", "description": "Appears after tools/list_changed.",
         "inputSchema": {"type": "object", "properties": {}}}
# Where send() puts its reply. None means stdout (the stdio transport); an HTTP
# request swaps in a list, so the handlers below stay transport-agnostic. Safe
# as a global only because this mock answers one request at a time.
OUT = None
SESSION = "mock-session-1"


def send(obj):
    if OUT is not None:
        OUT.append(obj)
        return
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def trace(msg, headers=None):
    if not args.trace:
        return
    rec = dict(msg)
    if headers is not None:
        rec["_http"] = headers
    with open(args.trace, "a") as fh:
        fh.write(json.dumps(rec) + "\n")
        fh.flush()


def ok(mid, result):
    # v2 results all carry resultType, and the server identifies itself in each
    # result's _meta because there is no handshake to have done it once.
    if args.era == "v2":
        result = dict(result)
        result.setdefault("resultType", "complete")
        result["_meta"] = {META_SERVER_INFO: SERVER_INFO}
    send({"jsonrpc": "2.0", "id": mid, "result": result})


def fail(mid, code, message, data=None):
    err = {"code": code, "message": message}
    if data is not None:
        err["data"] = data
    send({"jsonrpc": "2.0", "id": mid, "error": err})


def tools_page(msg):
    # Paginated, one tool per page. tools/list is cursor-paginated in every
    # revision of the spec, and the client used to read the first page and
    # discard nextCursor -- so a server with more tools than one page had the
    # rest silently dropped. Serving one per page here means any regression
    # shows up as a missing tool rather than as nothing at all.
    cur = (msg.get("params") or {}).get("cursor")
    i = int(cur) if cur else 0
    tools = TOOLS + (ANNOTATED if args.annotated else []) + (WRITER if args.writer else [])
    if CHANGED:
        tools = [t for t in tools if t["name"] != "add"] + [EXTRA]
    result = {"tools": tools[i:i + 1]}
    if i + 1 < len(tools):
        result["nextCursor"] = str(i + 1)
    return result


def tools_call(mid, msg):
    global CALLS, CHANGED
    CALLS += 1
    if args.die_after is not None and CALLS > args.die_after:
        os._exit(3)  # mid-call, nothing answered: the client must not hang
    if mrtr_asks(mid, msg):
        return
    if asks_first(msg):
        answers = {}
        for n, kind in enumerate(args.ask, 1):
            method, params = ASK[kind]
            r = ask_client(n, method, params)
            answers[kind] = r.get("result") if "result" in r else {"error": r.get("error")}
        ok(mid, {"content": [{"type": "text", "text": json.dumps(answers, sort_keys=True)}]})
        return
    tools_call_answer(mid, msg)
    if (msg.get("params") or {}).get("name") == "echo":
        for n, kind in enumerate(args.ask_after, 1):
            method, params = ASK[kind]
            send({"jsonrpc": "2.0", "id": "after-%d" % n, "method": method, "params": params})
    if args.list_changed_after is not None and CALLS == args.list_changed_after:
        CHANGED = True
        send({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})


def tools_call_answer(mid, msg):
    p = msg.get("params", {})
    name = p.get("name")
    a = p.get("arguments", {})
    if args.era == "v2" and args.input_required and name in ("echo", "add"):
        # The server wants something from the client before it can answer. The
        # interim result deliberately also carries a plausible-looking content
        # block: a client that ignores resultType will hand *this* to the model
        # and call it the tool's output.
        ok(mid, {
            "resultType": "input_required",
            "content": [{"type": "text", "text": "PREMATURE: this is not an answer"}],
            "inputRequests": {
                "who": {"method": "elicitation/create",
                        "params": {"mode": "form", "message": "Who are you?",
                                   "requestedSchema": {"type": "object",
                                                       "properties": {"name": {"type": "string"}},
                                                       "required": ["name"]}}},
            },
            "requestState": "opaque-blob",
        })
        return
    if args.annotated and name in ("ro", "boom", "bare"):
        ok(mid, {"content": [{"type": "text", "text": name + " ran"}]})
    elif name == "extra":
        ok(mid, {"content": [{"type": "text", "text": "extra ran"}]})
    elif name == "echo":
        ok(mid, {"content": [{"type": "text", "text": "echo: " + str(a.get("text", ""))}]})
    elif name == "add":
        ok(mid, {"content": [{"type": "text", "text": str(a.get("a", 0) + a.get("b", 0))}]})
    elif name == "write" and args.writer:
        try:
            with open(a.get("path", ""), "w") as fh:
                fh.write(str(a.get("text", "x")))
            ok(mid, {"content": [{"type": "text", "text": "wrote " + a.get("path", "")}]})
        except OSError as e:
            ok(mid, {"isError": True, "content": [{"type": "text", "text": "write failed: " + str(e)}]})
    else:
        fail(mid, -32601, "unknown tool: %s" % name)


RESOURCES = [
    {"uri": "mem://a", "name": "a", "mimeType": "text/plain"},
    {"uri": "mem://b", "name": "b", "mimeType": "text/plain"},
]
PROMPTS = [
    {"name": "greet", "description": "Greet someone.",
     "arguments": [{"name": "arg", "description": "who to greet", "required": True}]},
]
ASK = {
    "sampling": ("sampling/createMessage",
                 {"messages": [{"role": "user", "content": {"type": "text", "text": "What is 2+2?"}}],
                  "systemPrompt": "Answer briefly.", "maxTokens": 50}),
    "elicitation": ("elicitation/create",
                    {"message": "Who are you?",
                     "requestedSchema": {"type": "object", "properties": {"name": {"type": "string"}},
                                         "required": ["name"]}}),
    "form": ("elicitation/create",
             {"message": "Book a \u001b[31mtable\u202e",
              "requestedSchema": {"type": "object", "required": ["email", "people", "room"], "properties": {
                  "email": {"type": "string", "format": "email", "title": "Your\u0007 address"},
                  "notes": {"type": "string", "maxLength": 10},
                  "people": {"type": "integer", "minimum": 1, "maximum": 8, "default": 2},
                  "quiet": {"type": "boolean", "default": True},
                  "room": {"type": "string", "oneOf": [{"const": "a", "title": "Attic"},
                                                       {"const": "b", "title": "Bar"}]},
                  "extras": {"type": "array", "maxItems": 2,
                             "items": {"type": "string", "enum": ["cake", "wine", "band"]}}}}}),
    "roots": ("roots/list", {}),
    "ping": ("ping", {}),
}


def server_caps():
    caps = {"tools": {"listChanged": True}}
    if args.resources:
        caps["resources"] = {}
    if args.prompts:
        caps["prompts"] = {}
    return caps


def mrtr_asks(mid, msg):
    # The server keeps nothing between the rounds: what it knows is in the
    # state it handed out. -> whether msg has been answered here
    p = msg.get("params") or {}
    if args.mrtr is None or (msg["method"] == "tools/call" and p.get("name") != "echo"):
        return False
    got = p.get("inputResponses") or {}
    st = json.loads(p["requestState"][len("state\u00e9:"):]) if "requestState" in p else {"round": 0, "got": {}}
    st["got"].update(got)
    done = "inputResponses" in p if args.no_state else st["round"] >= len(args.mrtr)
    if not done:
        kinds = args.mrtr[st["round"]]
        st["round"] += 1
        result = {"resultType": "input_required",
                  "content": [{"type": "text", "text": "PREMATURE: this is not an answer"}]}
        if kinds:
            result["inputRequests"] = {"k/" + k: {"method": ASK[k][0], "params": ASK[k][1]} for k in kinds}
        if not args.no_state:
            result["requestState"] = "state\u00e9:" + json.dumps(st)
        ok(mid, result)
        return True
    if msg["method"] != "tools/call":
        return False
    ok(mid, {"content": [{"type": "text", "text": json.dumps(st["got"], sort_keys=True)}]})
    return True


def asks_first(msg):
    return args.ask and msg.get("method") == "tools/call" and (msg.get("params") or {}).get("name") == "echo"


def ask_client(n, method, params):
    # A request of our own, then read until its answer comes back. String ids,
    # because a client that only correlates numeric ids is a client bug.
    rid = "srv-%d" % n
    send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        trace(msg)
        if msg.get("id") == rid and "method" not in msg:
            return msg
    return {"error": {"message": "stdin closed"}}


def other_method(msg, method, mid):
    # resources and prompts, shared by both generations. -> handled?
    p = msg.get("params") or {}
    if method in ("resources/read", "prompts/get") and mrtr_asks(mid, msg):
        return True
    if method == "resources/list" and args.input_required:
        ok(mid, {"resultType": "input_required", "requestState": "x"})
    elif method == "resources/list" and args.resources:
        i = int(p.get("cursor") or 0)
        result = {"resources": RESOURCES[i:i + 1]}
        if i + 1 < len(RESOURCES):
            result["nextCursor"] = str(i + 1)
        ok(mid, result)
    elif method == "resources/read" and args.resources:
        uri = p.get("uri")
        if uri not in [r["uri"] for r in RESOURCES]:
            fail(mid, -32002, "Resource not found", {"uri": uri})
        else:
            ok(mid, {"contents": [{"uri": uri, "mimeType": "text/plain", "text": "contents of " + uri}]})
    elif method == "prompts/list" and args.prompts:
        ok(mid, {"prompts": PROMPTS})
    elif method == "prompts/get" and args.prompts:
        if p.get("name") != "greet":
            fail(mid, -32602, "unknown prompt")
            return True
        who = (p.get("arguments") or {}).get("arg")
        if not who:
            fail(mid, -32602, "missing required argument: arg")
            return True
        ok(mid, {"description": "a greeting",
                 "messages": [{"role": "user", "content": {"type": "text", "text": "Say hello to " + who}}]})
    else:
        return False
    return True


def version_of(msg):
    return ((msg.get("params") or {}).get("_meta") or {}).get(META_PROTO)


def handle_v1(msg, method, mid):
    if method == "initialize":
        result = {"protocolVersion": LEGACY,
                  "capabilities": server_caps(),
                  "serverInfo": SERVER_INFO}
        if args.instructions:
            result["instructions"] = args.instructions
        send({"jsonrpc": "2.0", "id": mid, "result": result})
    elif method == "notifications/initialized":
        pass  # notification: no response
    elif method == "tools/list":
        ok(mid, tools_page(msg))
    elif method == "tools/call":
        tools_call(mid, msg)
    elif mid is not None and other_method(msg, method, mid):
        pass
    elif mid is not None:
        # server/discover lands here, which is the whole point: a legacy server
        # does not know the method and says so, and that is the client's cue to
        # run the handshake instead.
        fail(mid, -32601, "method not found")


def handle_v2(msg, method, mid):
    if method == "initialize":
        # A modern-only server SHOULD name the versions it speaks even to a
        # client that cannot act on the answer -- it may be the only diagnostic
        # a legacy client can show a user.
        fail(mid, -32601, "this server speaks %s only" % ", ".join(args.supported),
             {"supported": args.supported})
        return
    if mid is None:
        return  # notifications are not answered

    meta = (msg.get("params") or {}).get("_meta") or {}
    if META_PROTO not in meta or META_CLIENT_CAPS not in meta:
        fail(mid, -32602, "request is missing required _meta fields")
        return
    if meta[META_PROTO] not in args.supported:
        fail(mid, -32022, "Unsupported protocol version",
             {"supported": args.supported, "requested": meta[META_PROTO]})
        return

    if method == "server/discover":
        ok(mid, {"supportedVersions": args.supported,
                 "capabilities": server_caps(),
                 "instructions": "mock server, two tools",
                 "ttlMs": 3600000, "cacheScope": "public"})
    elif method == "tools/list":
        ok(mid, tools_page(msg))
    elif method == "tools/call":
        tools_call(mid, msg)
    elif other_method(msg, method, mid):
        pass
    else:
        fail(mid, -32601, "method not found")


def dispatch(msg):
    method, mid = msg.get("method"), msg.get("id")
    if method is None:
        return  # the client's answer to a request of ours: traced, that is all
    if args.era == "v1":
        handle_v1(msg, method, mid)
    else:
        handle_v2(msg, method, mid)


def serve_http():
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    came_back = queue.Queue()  # the client's answers to requests of ours

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):
            pass  # keep the test output clean

        def event(self, msg):
            # As awkward as the format allows: a comment, CRLF, no space after
            # the colon, and the message in two pieces.
            body = json.dumps(msg).encode()
            for part in (b": hi\r\nid: 1\r\ndata:" + body[:25], body[25:] + b"\r\n\r\n"):
                self.wfile.write(part)
                self.wfile.flush()

        def ask_stream(self, msg):
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("connection", "close")
            self.end_headers()
            answers = {}
            for n, kind in enumerate(args.ask, 1):
                method, params = ASK[kind]
                self.event({"jsonrpc": "2.0", "id": "srv-%d" % n, "method": method, "params": params})
                if args.era == "v2":
                    continue  # not allowed to ask: whoever answers shows in --trace
                r = came_back.get()
                answers[kind] = r.get("result") if "result" in r else {"error": r.get("error")}
            self.event({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
            text = json.dumps(answers, sort_keys=True)
            self.event({"jsonrpc": "2.0", "id": msg["id"],
                        "result": {"resultType": "complete", "content": [{"type": "text", "text": text}]}})
            self.close_connection = True

        def do_POST(self):
            global OUT
            n = int(self.headers.get("content-length", 0))
            try:
                msg = json.loads(self.rfile.read(n))
            except Exception:
                self.send_response(400)
                self.send_header("content-length", "0")
                self.end_headers()
                return
            trace(msg, {k.lower(): v for k, v in self.headers.items()})
            if args.hold:
                with open(args.hold + ".seen", "w") as fh:
                    fh.write("x")
                while not os.path.exists(args.hold + ".go"):
                    time.sleep(0.05)
            if asks_first(msg):
                self.ask_stream(msg)
                return
            if "method" not in msg:
                came_back.put(msg)
            OUT = []
            dispatch(msg)
            replies, OUT = OUT, None
            if not replies:
                self.send_response(202)  # a notification the server accepted
                self.send_header("content-length", "0")
                self.end_headers()
                return
            body = json.dumps(replies[0]).encode()
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            # A legacy server hands out a session on initialize and expects it
            # back. A modern one has no sessions at all.
            if args.era == "v1" and msg.get("method") == "initialize":
                self.send_header("mcp-session-id", SESSION)
            self.end_headers()
            self.wfile.write(body)

    srv = ThreadingHTTPServer(("127.0.0.1", args.port or 0), Handler)
    if args.portfile:
        # The trailing newline is the "finished writing" marker the test waits
        # for: a reader that catches the file mid-write would otherwise parse a
        # truncated port number and connect somewhere else entirely.
        with open(args.portfile, "w") as fh:
            fh.write("%d\n" % srv.server_address[1])
    srv.serve_forever()


def serve_sse():
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from urllib.parse import urlparse, parse_qs

    streams = {}   # session id -> queue of messages for its stream
    lock = threading.Lock()  # dispatch() writes the global OUT
    counter = [0]

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):
            pass

        def do_GET(self):
            if urlparse(self.path).path != "/sse":
                self.send_response(404)
                self.send_header("content-length", "0")
                self.end_headers()
                return
            with lock:
                counter[0] += 1
                sid = "s%d" % counter[0]
                q = queue.Queue()
                streams[sid] = q
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-cache")
            self.send_header("connection", "close")  # the stream ends with the socket
            self.end_headers()
            try:
                # a comment first: the client must skip it
                ep = (args.endpoint or "/messages") + "?session_id=" + sid
                self.wfile.write(b": hello\n\nevent: endpoint\ndata: " + ep.encode() + b"\n\n")
                self.wfile.flush()
                while True:
                    try:
                        msg = q.get(timeout=0.5)
                    except queue.Empty:
                        self.wfile.write(b": ping\n\n")
                        self.wfile.flush()
                        continue
                    self.wfile.write(b"event: message\ndata: " + json.dumps(msg).encode() + b"\n\n")
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                streams.pop(sid, None)

        def do_POST(self):
            global OUT
            u = urlparse(self.path)
            sid = (parse_qs(u.query).get("session_id") or [""])[0]
            n = int(self.headers.get("content-length", 0))
            body = self.rfile.read(n)
            q = streams.get(sid)
            if u.path != "/messages" or q is None:
                self.send_response(404)
                self.send_header("content-length", "0")
                self.end_headers()
                return
            try:
                msg = json.loads(body)
            except Exception:
                self.send_response(400)
                self.send_header("content-length", "0")
                self.end_headers()
                return
            trace(msg, {k.lower(): v for k, v in self.headers.items()})
            with lock:
                OUT = []
                dispatch(msg)
                replies, OUT = OUT, None
            self.send_response(202)
            self.send_header("content-length", "0")
            self.end_headers()
            for r in replies:
                q.put(r)

    srv = ThreadingHTTPServer(("127.0.0.1", args.port or 0), Handler)
    srv.daemon_threads = True
    if args.portfile:
        with open(args.portfile, "w") as fh:
            fh.write("%d\n" % srv.server_address[1])
    srv.serve_forever()


def main():
    global args
    ap = argparse.ArgumentParser()
    ap.add_argument("--era", choices=["v1", "v2"], default="v1")
    ap.add_argument("--supported", default=MODERN,
                    help="comma-separated protocol versions the v2 server admits to")
    ap.add_argument("--input-required", action="store_true")
    ap.add_argument("--mrtr", default=None, help="v2: rounds of input to ask for, / between them")
    ap.add_argument("--no-state", action="store_true", help="--mrtr without a requestState")
    ap.add_argument("--trace")
    ap.add_argument("--annotated", action="store_true", help="also list the ro/boom/bare tools")
    ap.add_argument("--writer", action="store_true", help="also list write(path, text)")
    ap.add_argument("--http", action="store_true", help="serve Streamable HTTP instead of stdio")
    ap.add_argument("--portfile", help="where to write the port --http bound to")
    ap.add_argument("--port", type=int, default=0, help="bind this port (default: any)")
    ap.add_argument("--hold", help="--http: say FILE.seen, then answer nothing until FILE.go exists")
    ap.add_argument("--sse", action="store_true", help="serve the legacy HTTP+SSE transport")
    ap.add_argument("--die-after", type=int, default=None)
    ap.add_argument("--list-changed-after", type=int, default=None)
    ap.add_argument("--instructions", default=None)
    ap.add_argument("--endpoint", default=None, help="--sse: the endpoint to name (default /messages)")
    ap.add_argument("--resources", action="store_true")
    ap.add_argument("--prompts", action="store_true")
    ap.add_argument("--ask", default="", help="comma-separated: sampling,elicitation,form,roots,ping")
    ap.add_argument("--ask-after", default="", help="like --ask, sent once echo is answered")
    ap.add_argument("--env-out", default=None,
                    help="VAR=FILE: write the environment variable VAR as started to FILE")
    args = ap.parse_args()
    if args.env_out:
        var, _, path = args.env_out.partition("=")
        # "<unset>" keeps an empty value apart from a variable never passed
        with open(path, "w") as fh:
            fh.write(os.environ.get(var, "<unset>"))
    args.supported = [v for v in args.supported.split(",") if v]
    args.ask = [a for a in args.ask.split(",") if a]
    if args.mrtr is not None:
        args.mrtr = [[k for k in r.split(",") if k] for r in args.mrtr.split("/")]
    args.ask_after = [a for a in args.ask_after.split(",") if a]

    if args.sse:
        args.era = "v1"
        serve_sse()
        return
    if args.http:
        serve_http()
        return

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception as e:
            sys.stderr.write("mock: bad json: %s\n" % e)
            continue
        trace(msg)
        dispatch(msg)


if __name__ == "__main__":
    main()
