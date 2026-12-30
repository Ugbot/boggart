# A stand-in embedding server for tests/embedsource.lua: POST /v1/embeddings in
# the OpenAI shape. A text's vector counts words of a few ideas, so two texts
# that say the same thing in other words are near and the rest are not.
#
# argv[1]: file to append each request to ({"path","auth","input"} per line)
# argv[2]: seconds to live (exits on its own if the test died)
# argv[3]: the port, or 0 for any
# An input holding REFUSED answers 400 for the whole request; one over 400 bytes
# holding TOOLONG answers 500. Prints the bound port. GET /quit stops it.
# Run as `embeddings_server.py -m MODEL -f FILE ...` it is a stand-in for the
# llama-embedding program instead: one text a line, the same JSON on stdout.
import http.server, socketserver, sys, threading, json, re, os

IDEAS = [["undo", "rollback", "revert", "redeploy", "previous"], ["photo", "screenshot", "picture", "image"],
         ["coffee", "tea", "kettle"], ["mail", "email", "inbox"]]

def vector(text):
    words = re.findall(r"[a-z]+", text.lower())
    return [float(sum(words.count(w) for w in idea)) for idea in IDEAS] + [0.05]

def reply(texts):
    return json.dumps({"object": "list", "model": "stand-in",
                       "data": [{"object": "embedding", "index": i, "embedding": vector(t)}
                                for i, t in reversed(list(enumerate(texts)))]})

if sys.argv[1] == "-m":
    args = dict(zip(sys.argv[1::2], sys.argv[2::2]))
    log = os.path.join(os.path.dirname(sys.argv[2]), "gguf.log")
    with open(sys.argv[sys.argv.index("-f") + 1]) as f:
        texts = f.read().split("\n")
    with open(log, "a") as f:
        f.write(json.dumps({"args": sys.argv[1:], "input": texts}) + "\n")
    sys.stderr.write("load: {a line of its own}\n")
    print(reply(texts))
    sys.exit(0)

OUT, LIFE, PORT = sys.argv[1], float(sys.argv[2]), int(sys.argv[3])
STOP, LOCK = threading.Event(), threading.Lock()

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def answer(self, code, body):
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body.encode())

    def do_GET(self):
        self.answer(200, "{}")
        if self.path == "/quit":
            STOP.set()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", "0"))))
        texts = body["input"]
        bad = any("REFUSED" in t for t in texts)
        long = any("TOOLONG" in t and len(t) > 400 for t in texts)
        with LOCK, open(OUT, "a") as f:
            f.write(json.dumps({"path": self.path, "auth": self.headers.get("authorization") or self.headers.get("x-api-key"),
                                "input": texts, "ok": not (bad or long)}) + "\n")
        self.answer(400 if bad else 500 if long else 200, reply(texts) if not (bad or long) else "{}")

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

srv = S(("127.0.0.1", PORT), H)
print(srv.server_address[1], flush=True)
threading.Thread(target=srv.serve_forever, daemon=True).start()
STOP.wait(LIFE)
