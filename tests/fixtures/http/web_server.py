# A local HTTP server for tests/web.lua and tests/voice_download.lua: binds an ephemeral port on 127.0.0.1,
# prints it, and serves until GET /quit (or 60 s, so a failed test never
# leaves it behind).
#   /page        an HTML page with script, style, entities, lists and links
#   /big         a 3 MiB HTML page
#   /redir/<k>   302 to /redir/<k-1>; /redir/0 is a text page
#   /bin         application/octet-stream
#   /brave       Brave-shaped search JSON; echoes the X-Subscription-Token seen
#   /searx/search  SearXNG-shaped search JSON
#   /echo        the request's headers, as text (tests/egress.lua)
#   /model       a 3 MiB file that starts with ggml's magic, like a whisper model
#   /model-moved 302 to /model
#   /model-short announces 3 MiB, sends 1 KiB and hangs up
import http.server, json, os, socketserver, sys, threading, urllib.parse

PAGE = b"""<!DOCTYPE html>
<html><head><title>Fixture &amp; Page</title>
<style>body { color: red; }</style>
<script>var secret = "SCRIPT-SHOULD-VANISH";</script>
</head><body>
<!-- COMMENT-SHOULD-VANISH -->
<h1>Main   heading</h1>
<p>Fish &amp; chips &lt;tasty&gt; &#8212; caf&eacute;&#x21;</p>
<ul><li>first</li><li>second</li></ul>
<p>See <a href="/docs/intro.html">the intro</a> and <a href="https://example.org/x">elsewhere</a>.</p>
<noscript>NOSCRIPT-SHOULD-VANISH</noscript>
<script type="text/javascript">document.write("ALSO-GONE")</script>
</body></html>"""

MODEL = b"lmgg" + bytes(range(256)) * (3 * 1024 * 1024 // 256)

BIG = b"<html><body>" + b"".join(b"<p>line %07d of a long page</p>\n" % i for i in range(3 * 1024 * 1024 // 32)) + b"</body></html>"


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def send(self, code, ctype, body, extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client stopped at its byte cap

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        if u.path == "/quit":
            self.send(200, "text/plain", b"bye")
            threading.Thread(target=self.server.shutdown).start()
        elif u.path == "/page":
            self.send(200, "text/html; charset=utf-8", PAGE)
        elif u.path == "/big":
            self.send(200, "text/html", BIG)
        elif u.path.startswith("/redir/"):
            k = int(u.path.rsplit("/", 1)[1])
            if k == 0:
                self.send(200, "text/plain", b"arrived after redirects")
            else:
                self.send(302, "text/plain", b"", {"Location": "/redir/%d" % (k - 1)})
        elif u.path == "/model":
            self.send(200, "application/octet-stream", MODEL)
        elif u.path == "/model-moved":
            self.send(302, "text/plain", b"", {"Location": "/model"})
        elif u.path == "/model-short":
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(MODEL)))
            self.end_headers()
            self.wfile.write(MODEL[:1024])
            self.wfile.flush()
            self.close_connection = True
        elif u.path == "/bin":
            self.send(200, "application/octet-stream", bytes(range(256)) * 4)
        elif u.path == "/brave":
            n = int(q.get("count", ["5"])[0])
            tok = self.headers.get("X-Subscription-Token", "")
            res = [{"title": "Result <strong>%d</strong>" % i, "url": "https://r%d.example/" % i,
                    "description": "about %s token=%s" % (q.get("q", [""])[0], tok)} for i in range(1, 11)]
            self.send(200, "application/json", json.dumps({"web": {"results": res[:n]}}).encode())
        elif u.path == "/echo":
            self.send(200, "text/plain", "".join("%s: %s\n" % kv for kv in self.headers.items()).encode())
        elif u.path == "/searx/search":
            res = [{"title": "Searx %d" % i, "url": "https://s%d.example/" % i, "content": "hit %d" % i}
                   for i in range(1, 8)]
            self.send(200, "application/json", json.dumps({"results": res}).encode())
        else:
            self.send(404, "text/plain", b"not found")


class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


s = S(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
threading.Timer(60, lambda: os._exit(0)).start()
s.serve_forever()
os._exit(0)
