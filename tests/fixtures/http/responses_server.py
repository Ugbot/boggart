# A local OpenAI Responses endpoint for tests/responses_reasoning.lua: binds an
# ephemeral port, prints it, answers N POSTs to /v1/responses, then exits.
# Each request body is appended, one JSON per line, to the log file.
#   reply 1: a reasoning item (encrypted_content "ENC-1") and a function call
#   reply 2+: a reasoning item (encrypted_content "ENC-<k>") and a text answer
# A reasoning item comes back only when the request asked for it with
# include=["reasoning.encrypted_content"], as the real endpoint does with
# store=false.
import http.server, socketserver, json, sys

LOG, N = sys.argv[1], int(sys.argv[2])
count = 0

def sse(events):
    return "".join("event: %s\ndata: %s\n\n" % (e["type"], json.dumps(e)) for e in events).encode()

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        global count
        count += 1
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        with open(LOG, "a") as f:
            f.write(body.decode() + "\n")
        req = json.loads(body)
        ev = []
        if "reasoning.encrypted_content" in (req.get("include") or []):
            item = {"type": "reasoning", "id": "rs_%d" % count, "encrypted_content": "ENC-%d" % count,
                    "summary": [{"type": "summary_text", "text": "plan %d" % count}]}
            ev.append({"type": "response.output_item.added", "item": dict(item, encrypted_content=None)})
            ev.append({"type": "response.reasoning_summary_text.delta", "delta": "plan %d" % count})
            ev.append({"type": "response.output_item.done", "item": item})
        if count == 1:
            fc = {"type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "ls", "arguments": ""}
            ev.append({"type": "response.output_item.added", "item": fc})
            ev.append({"type": "response.function_call_arguments.delta", "item_id": "fc_1", "delta": "{}"})
            ev.append({"type": "response.output_item.done", "item": dict(fc, arguments="{}")})
        else:
            ev.append({"type": "response.output_text.delta", "delta": "two files"})
        ev.append({"type": "response.completed", "response": {"usage": {"input_tokens": 100, "output_tokens": 10}}})
        out = sse(ev)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

with socketserver.TCPServer(("127.0.0.1", 0), H) as s:
    print(s.server_address[1], flush=True)
    for _ in range(N):
        s.handle_request()
