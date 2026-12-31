# A stand-in for Telegram's Bot API (tests/telegram.lua): binds an ephemeral port,
# prints it and its pid, and appends every call to the file named by argv[1], one JSON object
# {"path", "args", "at"} per line. The first sendMessage whose text holds "slowly"
# is refused with 429 and retry_after 1, as Telegram does when a chat is flooded.
import http.server
import json
import os
import sys
import time

LOG = sys.argv[1]
state = {"id": 100, "slowed": False}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        args = json.loads(self.rfile.read(int(self.headers.get("content-length") or 0)) or b"{}")
        with open(LOG, "a") as f:
            f.write(json.dumps({"path": self.path, "args": args, "at": time.time()}) + "\n")
        method = self.path.rsplit("/", 1)[-1]
        status, out = 200, {"ok": True, "result": True}
        if method == "getMe":
            out["result"] = {"id": 77, "is_bot": True, "username": "BogBot"}
        elif method == "sendMessage" and "slowly" in args["text"] and not state["slowed"]:
            state["slowed"] = True
            status, out = 429, {"ok": False, "error_code": 429, "description": "Too Many Requests: retry after 1",
                                "parameters": {"retry_after": 1}}
        elif method == "sendMessage":
            state["id"] += 1
            out["result"] = {"message_id": state["id"], "chat": {"id": args["chat_id"]}}
        body = json.dumps(out).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], os.getpid(), flush=True)
server.serve_forever()
