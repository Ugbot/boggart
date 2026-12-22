# A stand-in GitHub API for tests/github_auth.lua: binds an ephemeral port on
# 127.0.0.1, prints it, and answers GET /user with {"login": "tester"} for the
# bearer token named by argv[1], 401 for any other. GET /quit stops it.
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

GOOD = sys.argv[1]


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/quit":
            self._send(200, {})
            raise SystemExit
        if self.path == "/user":
            auth = self.headers.get("Authorization", "")
            if auth in ("Bearer " + GOOD, "token " + GOOD):
                self._send(200, {"login": "tester", "id": 1})
            else:
                self._send(401, {"message": "Bad credentials"})
            return
        self._send(404, {"message": "Not Found"})


srv = HTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
try:
    srv.serve_forever()
except SystemExit:
    pass
