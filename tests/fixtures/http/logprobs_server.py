# A stand-in local judge for tests/judge_local.lua: an OpenAI-compatible
# /v1/chat/completions that answers every POST with one token and its
# top_logprobs, the way llama.cpp's server does with logprobs=true.
#
# argv[1]: file to append each POSTed body to (one JSON object per line)
# argv[2]: seconds to live (exits on its own if the test died)
# argv[3]: JSON script:
#   {"routes": [{"match": "...", "top": [["A", 0.9], ["B", 0.1]]}, ...],
#    "default": {"top": [...]} }
# A request goes to the first route whose match appears in its user message.
# A reply entry may instead be {"status": 500} (an HTTP error) or
# {"nologprobs": true} (a server that ignores logprobs) or
# {"refuse_logprobs": true} (one that answers 400 to a request asking for them).
# Prints the bound port on stdout. GET /quit stops it.
import http.server, socketserver, sys, threading, json, math

OUT = sys.argv[1]
LIFE = float(sys.argv[2]) if len(sys.argv) > 2 else 30
SCRIPT = {}
if len(sys.argv) > 3:
    with open(sys.argv[3]) as f:
        SCRIPT = json.load(f)
STOP = threading.Event()
LOCK = threading.Lock()

def pick(user):
    for r in SCRIPT.get("routes", []):
        if r["match"] in user:
            return r
    return SCRIPT.get("default", {"top": [["A", 1.0]]})

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path == "/quit":
            self.send_response(200); self.end_headers(); self.wfile.write(b"bye")
            STOP.set()
            return
        self.send_response(404); self.end_headers()

    def do_POST(self):
        n = int(self.headers.get("content-length", "0"))
        body = self.rfile.read(n).decode()
        with LOCK:
            with open(OUT, "a") as f:
                f.write(json.dumps({"path": self.path, "body": json.loads(body)}) + "\n")
        req = json.loads(body)
        user = "".join(m.get("content", "") for m in req.get("messages", []) if m.get("role") == "user")
        r = pick(user)
        if "status" in r:
            self.send_response(r["status"]); self.end_headers(); self.wfile.write(b'{"error":"scripted"}')
            return
        if r.get("refuse_logprobs") and req.get("logprobs"):
            self.send_response(400); self.end_headers()
            self.wfile.write(b'{"error":{"message":"logprobs is not supported"}}')
            return
        top = r.get("top", [["A", 1.0]])
        msg = {"role": "assistant", "content": top[0][0]}
        choice = {"index": 0, "message": msg, "finish_reason": "length"}
        if not r.get("nologprobs"):
            alts = [{"token": t, "logprob": math.log(p)} for t, p in top]
            choice["logprobs"] = {"content": [{"token": top[0][0], "logprob": math.log(top[0][1]),
                                               "top_logprobs": alts}]}
        out = json.dumps({"id": "x", "object": "chat.completion", "choices": [choice]}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

srv = S(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
threading.Thread(target=srv.serve_forever, daemon=True).start()
STOP.wait(LIFE)
srv.shutdown()
