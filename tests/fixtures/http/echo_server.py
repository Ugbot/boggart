# An echo server for tests/api_import_http.lua: binds an ephemeral port on
# 127.0.0.1, prints it, and answers every request with a JSON description of
# what arrived (method, path with its query, headers, body) so a test can see
# exactly what boggart put on the wire. GET /quit stops it.
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _echo(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode("latin-1") if n else ""
        out = json.dumps({
            "method": self.command,
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body,
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
        if self.path == "/quit":
            raise SystemExit

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = _echo


srv = HTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
try:
    srv.serve_forever()
except SystemExit:
    pass
