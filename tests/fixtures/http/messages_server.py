# A stand-in Messages API for the end-to-end tests (tests/runflags.lua,
# tests/headless.lua): binds an ephemeral port, prints it, appends every
# POSTed request body (one JSON object per line) to the file named by argv[1],
# and answers each with a short streamed reply.
#
# To drive the real binary against it by hand (no key, no model, nothing of
# yours read or written), start it, note the port it prints, and in another
# shell run, with a scratch directory for D:
#
#   HOME=$D BOGGART_HOME=$D/.boggart ANTHROPIC_API_KEY=anything \\
#     ANTHROPIC_BASE_URL=http://127.0.0.1:PORT \\
#     ./boggart -p "hello" --model stand-in
#
# Any model name does: one the catalog does not know is sent as it is. The
# request file then holds exactly what was asked.
#
# argv[3], optional, names a JSON file holding a script: a list of replies,
# used one per POST in order. Each entry is one of
#   {"text": "..."}                                   a text reply, end_turn
#   {"text": "...", "thinking": "..."}                the same after a thinking block
#   {"tool_use": {"id": "...", "name": "...", "input": {...}}}
#                                                     a tool call, stop tool_use
#   {"hang": true}                                    never answer (the client
#                                                     is expected to be killed)
#   {"status": 400, "message": "..."}                 an error reply: that HTTP
#                                                     status, an Anthropic-shaped
#                                                     error body; with
#                                                     "retry_after": "2" it also
#                                                     sends that Retry-After header
#   {"await_spawned": {"id": "...", "timeout_s": 2}}  a call to the `await` tool
#                                                     with ids = every agent id a
#                                                     spawn result in this request
#                                                     named ("spawned": N)
#   {"server_search": {"id": "srvtoolu_1", "query": "...",
#                      "results": [{"title": "...", "url": "..."}],
#                      "text": "...", "pause": false}}
#                                                     a server-side web search as
#                                                     the Messages API streams it:
#                                                     server_tool_use, then
#                                                     web_search_tool_result, then
#                                                     the text (if any); stop
#                                                     pause_turn with "pause", else
#                                                     end_turn
#   {"wait": 1.5, ...}                                any entry: sleep that many
#                                                     seconds before answering
#   {"wait_file": "/abs/path", ...}                   any entry: hold the answer
#                                                     until that file exists (a
#                                                     test releases a turn when
#                                                     it is done with it running,
#                                                     however slow the machine)
#   {"drip": {"parts": ["a", "b"], "gap": 0.5}}       a text reply streamed one
#                                                     delta per part, gap seconds
#                                                     apart (a cancel lands mid-reply)
# Once the script runs out (or with no script) every POST gets the text "done".
#
# A POST to .../chat/completions (the OpenAI wire) is answered in that wire's
# stream shape: a text entry as content deltas, a tool_use as one tool call.
# The path of every POST is appended to argv[1] + ".paths", one per line, so a
# test can tell which wire each captured request came over, and its credential
# headers to argv[1] + ".auth" as one JSON object per line.
#
# The script may instead be an object {"routes": [{"match": "...", "replies":
# [...]}, ...], "default": [...]}: a request goes to the first route whose
# match appears in its FIRST user message (a sub-agent's task, a turn's first
# prompt), and each route plays its own replies in order. Concurrent
# conversations (a parent and the children it spawned) then each get their
# own script whatever order their requests arrive in. A route with "repeat":
# true answers with its last reply once its list runs out, so a call the
# client retries, or makes again, still gets the route's answer and not "done".
#
# A GET /quit stops it; any other GET (a /props probe) is a 404. Exits on its
# own after argv[2] seconds in case the test died before asking.
import http.server, socketserver, sys, threading, json, time

OUT = sys.argv[1]
LIFE = float(sys.argv[2]) if len(sys.argv) > 2 else 30
SCRIPT = []
if len(sys.argv) > 3:
    with open(sys.argv[3]) as f:
        SCRIPT = json.load(f)
LOCK = threading.Lock()
STATE = {"n": 0}
STOP = threading.Event()

def sse(event, data):
    return ("event: %s\ndata: %s\n\n" % (event, json.dumps(data))).encode()

def text_reply(text, thinking=None):
    # with thinking: a thinking block first (index 0), as extended thinking streams
    think = []
    if thinking is not None:
        think = [
            sse("content_block_start", {"type": "content_block_start", "index": 0,
                                        "content_block": {"type": "thinking", "thinking": ""}}),
            sse("content_block_delta", {"type": "content_block_delta", "index": 0,
                                        "delta": {"type": "thinking_delta", "thinking": thinking}}),
            sse("content_block_delta", {"type": "content_block_delta", "index": 0,
                                        "delta": {"type": "signature_delta", "signature": "sig"}}),
            sse("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
    at = 1 if think else 0
    return b"".join([
        sse("message_start", {"type": "message_start", "message": {
            "id": "msg_test", "type": "message", "role": "assistant", "content": [],
            "usage": {"input_tokens": 100, "output_tokens": 0}}}),
    ] + think + [
        sse("content_block_start", {"type": "content_block_start", "index": at,
                                    "content_block": {"type": "text", "text": ""}}),
        sse("content_block_delta", {"type": "content_block_delta", "index": at,
                                    "delta": {"type": "text_delta", "text": text}}),
        sse("content_block_stop", {"type": "content_block_stop", "index": at}),
        sse("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"},
                              "usage": {"output_tokens": 1}}),
        sse("message_stop", {"type": "message_stop"}),
    ])

def tool_reply(call):
    return b"".join([
        sse("message_start", {"type": "message_start", "message": {
            "id": "msg_test", "type": "message", "role": "assistant", "content": [],
            "usage": {"input_tokens": 100, "output_tokens": 0}}}),
        sse("content_block_start", {"type": "content_block_start", "index": 0,
                                    "content_block": {"type": "tool_use", "id": call["id"],
                                                      "name": call["name"], "input": {}}}),
        sse("content_block_delta", {"type": "content_block_delta", "index": 0,
                                    "delta": {"type": "input_json_delta",
                                              "partial_json": json.dumps(call.get("input", {}))}}),
        sse("content_block_stop", {"type": "content_block_stop", "index": 0}),
        sse("message_delta", {"type": "message_delta", "delta": {"stop_reason": "tool_use"},
                              "usage": {"output_tokens": 5}}),
        sse("message_stop", {"type": "message_stop"}),
    ])

def server_search_reply(spec):
    sid = spec.get("id", "srvtoolu_1")
    results = [{"type": "web_search_result", "title": r.get("title", ""), "url": r["url"],
                "encrypted_content": r.get("encrypted_content", "enc-" + r["url"]),
                "page_age": r.get("page_age")} for r in spec.get("results", [])]
    out = [
        sse("message_start", {"type": "message_start", "message": {
            "id": "msg_test", "type": "message", "role": "assistant", "content": [],
            "usage": {"input_tokens": 100, "output_tokens": 0}}}),
        sse("content_block_start", {"type": "content_block_start", "index": 0,
                                    "content_block": {"type": "server_tool_use", "id": sid,
                                                      "name": "web_search", "input": {}}}),
        sse("content_block_delta", {"type": "content_block_delta", "index": 0,
                                    "delta": {"type": "input_json_delta",
                                              "partial_json": json.dumps({"query": spec.get("query", "")})}}),
        sse("content_block_stop", {"type": "content_block_stop", "index": 0}),
        sse("content_block_start", {"type": "content_block_start", "index": 1,
                                    "content_block": {"type": "web_search_tool_result",
                                                      "tool_use_id": sid, "content": results}}),
        sse("content_block_stop", {"type": "content_block_stop", "index": 1}),
    ]
    if spec.get("text"):
        out += [
            sse("content_block_start", {"type": "content_block_start", "index": 2,
                                        "content_block": {"type": "text", "text": ""}}),
            sse("content_block_delta", {"type": "content_block_delta", "index": 2,
                                        "delta": {"type": "text_delta", "text": spec["text"]}}),
            sse("content_block_stop", {"type": "content_block_stop", "index": 2}),
        ]
    stop = "pause_turn" if spec.get("pause") else "end_turn"
    out += [
        sse("message_delta", {"type": "message_delta", "delta": {"stop_reason": stop},
                              "usage": {"output_tokens": 5,
                                        "server_tool_use": {"web_search_requests": 1}}}),
        sse("message_stop", {"type": "message_stop"}),
    ]
    return b"".join(out)

REPLY = text_reply("done")

def osse(data):
    return ("data: %s\n\n" % json.dumps(data)).encode()

def openai_reply(step):
    out = []
    if step and "tool_use" in step:
        call = step["tool_use"]
        out.append(osse({"choices": [{"index": 0, "delta": {"role": "assistant", "tool_calls": [{
            "index": 0, "id": call["id"], "type": "function", "function": {
                "name": call["name"], "arguments": json.dumps(call.get("input", {}))}}]}}]}))
        out.append(osse({"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]}))
    else:
        text = step["text"] if step and "text" in step else "done"
        out.append(osse({"choices": [{"index": 0, "delta": {"role": "assistant", "content": text}}]}))
        out.append(osse({"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                         "usage": {"prompt_tokens": 100, "completion_tokens": 1}}))
    out.append(b"data: [DONE]\n\n")
    return b"".join(out)

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == "/quit":
            STOP.set()
            threading.Thread(target=self.server.shutdown).start()
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n)
        with LOCK:
            with open(OUT, "ab") as f:
                f.write(body.replace(b"\n", b" ") + b"\n")
            with open(OUT + ".paths", "a") as f:
                f.write(self.path + "\n")
            # The credential each request carried, one line per POST, so a
            # test can tell which key went out (tests/model_hooks.lua).
            with open(OUT + ".auth", "a") as f:
                f.write(json.dumps({"x-api-key": self.headers.get("x-api-key"),
                                    "authorization": self.headers.get("authorization")}) + "\n")
            i = STATE["n"]
            STATE["n"] = i + 1
        step = None
        if isinstance(SCRIPT, dict):
            first = ""
            try:
                msgs = json.loads(body).get("messages") or []
                for m in msgs:
                    if m.get("role") == "user":
                        c = m.get("content")
                        if isinstance(c, list):
                            c = " ".join(b.get("text", "") for b in c if isinstance(b, dict))
                        first = str(c)
                        break
            except Exception:
                pass
            key, replies, repeat = "default", SCRIPT.get("default") or [], False
            for r in SCRIPT.get("routes") or []:
                if r.get("match") and r["match"] in first:
                    key, replies, repeat = r["match"], r.get("replies") or [], bool(r.get("repeat"))
                    break
            with LOCK:
                k = STATE.setdefault("route:" + key, 0)
                STATE["route:" + key] = k + 1
            if repeat and replies and k >= len(replies):
                k = len(replies) - 1
            step = replies[k] if k < len(replies) else None
        else:
            step = SCRIPT[i] if i < len(SCRIPT) else None
        if step and step.get("wait"):
            time.sleep(float(step["wait"]))
        if step and step.get("wait_file"):
            import os
            while not os.path.exists(step["wait_file"]) and not STOP.wait(0.02):
                pass
        if step and step.get("hang"):
            STOP.wait(LIFE)
            return
        if step and "status" in step:
            err = json.dumps({"type": "error", "error": {
                "type": "invalid_request_error",
                "message": step.get("message", "scripted error")}}).encode()
            self.send_response(int(step["status"]))
            self.send_header("Content-Type", "application/json")
            if step.get("retry_after") is not None:
                self.send_header("Retry-After", str(step["retry_after"]))
            self.send_header("Content-Length", str(len(err)))
            self.end_headers()
            self.wfile.write(err)
            self.wfile.flush()
            return
        if step and "await_spawned" in step:
            import re
            ids = []
            for m in re.findall(rb'spawned\\?"\s*:\s*(\d+)', body):
                if int(m) not in ids:
                    ids.append(int(m))
            a = dict(step["await_spawned"] or {})
            step = dict(step, tool_use={"id": a.pop("id", "toolu_await"), "name": "await",
                                        "input": dict(a, ids=ids)})
        if step and "drip" in step and not self.path.rstrip("/").endswith("chat/completions"):
            d = step["drip"] or {}
            parts, gap = d.get("parts") or ["drip"], float(d.get("gap", 0.5))
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                self.wfile.write(sse("message_start", {"type": "message_start", "message": {
                    "id": "msg_test", "type": "message", "role": "assistant", "content": [],
                    "usage": {"input_tokens": 100, "output_tokens": 0}}}))
                self.wfile.write(sse("content_block_start", {"type": "content_block_start", "index": 0,
                                                             "content_block": {"type": "text", "text": ""}}))
                self.wfile.flush()
                for part in parts:
                    if STOP.wait(gap):
                        return
                    self.wfile.write(sse("content_block_delta", {"type": "content_block_delta", "index": 0,
                                                                 "delta": {"type": "text_delta", "text": part}}))
                    self.wfile.flush()
                self.wfile.write(sse("content_block_stop", {"type": "content_block_stop", "index": 0}))
                self.wfile.write(sse("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"},
                                                       "usage": {"output_tokens": len(parts)}}))
                self.wfile.write(sse("message_stop", {"type": "message_stop"}))
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            self.close_connection = True
            return
        if self.path.rstrip("/").endswith("chat/completions"):
            reply = openai_reply(step)
        elif step and "server_search" in step:
            reply = server_search_reply(step["server_search"])
        elif step and "tool_use" in step:
            reply = tool_reply(step["tool_use"])
        elif step and "text" in step:
            reply = text_reply(step["text"], step.get("thinking"))
        else:
            reply = REPLY
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)
        self.wfile.flush()

class S(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True

with S(("127.0.0.1", 0), H) as s:
    print(s.server_address[1], flush=True)
    timer = threading.Timer(LIFE, s.shutdown)
    timer.daemon = True   # /quit must end the process now, not when this fires
    timer.start()
    s.serve_forever()
