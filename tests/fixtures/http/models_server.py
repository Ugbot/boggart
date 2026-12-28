# Endpoints as `/model <preset>` finds them (tests/presets.lua): binds an
# ephemeral port, prints it, and answers GET <base>/v1/models by the base path:
#   /llm     a model list with one model, "served-model"
#   /bare    the same list as a top-level array
#   /dated   ids that carry a date, first page of more ("has_more")
#   /page    200 with HTML: some other program's port
#   /other   a plain 404: a server that has never heard of the path
# GET /quit stops it; it exits on its own after argv[1] seconds.
import http.server, json, sys, threading

LIFE = float(sys.argv[1]) if len(sys.argv) > 1 else 60

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        code, body = 404, b"404 page not found\n"
        if self.path == "/llm/v1/models":
            code, body = 200, json.dumps({"object": "list", "data": [{"id": "served-model"}]}).encode()
        elif self.path == "/bare/v1/models":
            code, body = 200, json.dumps([{"id": "served-model"}]).encode()
        elif self.path == "/dated/v1/models":
            code, body = 200, json.dumps({"data": [{"id": "served-model-20250101"}], "has_more": True}).encode()
        elif self.path == "/page/v1/models":
            code, body = 200, b"<html>hello</html>"
        elif self.path == "/quit":
            threading.Thread(target=self.server.shutdown).start()
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

with http.server.ThreadingHTTPServer(("127.0.0.1", 0), H) as s:
    print(s.server_address[1], flush=True)
    t = threading.Timer(LIFE, s.shutdown)
    t.daemon = True
    t.start()
    s.serve_forever()
