#!/usr/bin/env python3
# tests/acp_sessions_e2e.py -- `boggart acp` session lifecycle and client
# features (BTEAM-79, BTEAM-80, BTEAM-81; docs/acp.md): the built binary on a
# pipe, an isolated HOME and BOGGART_HOME, a scratch repository, the stand-in
# Messages API (tests/fixtures/http/messages_server.py) and a stand-in MCP
# server (tests/fixtures/acp/mcp_echo.py).
#
# Checked:
#   initialize advertises resume, fork and delete, image and audio prompts,
#         and http/sse MCP servers
#   BTEAM-80 the MCP server session/new names is connected: its tool is in
#         the model's request and a call to it returns the server's answer;
#         an image block reaches the model as an image; an audio block is
#         stored and named to the model; a `read` in a session whose client
#         offers fs.readTextFile returns the client's text, not the disk's;
#         a `write` lands on the disk and, when the client offers
#         fs.writeTextFile, goes to it as fs/write_text_file too
#   BTEAM-81 a `choose` question goes to the client as a request with its
#         options, the client's pick is the tool's answer and the turn goes on
#   BTEAM-79 session/fork answers a new session holding the conversation (the
#         model sees the earlier turns), the source's transcript is not
#         changed; session/resume in a new process answers without replaying
#         and the next prompt carries the history; session/delete removes the
#         session from session/list and a prompt to it is refused
#
# Needs BOGGART_TEST_BIN, git and a POSIX system; skips (77) otherwise.
import base64, json, os, queue, shutil, subprocess, sys, tempfile, threading, time

BIN = os.environ.get("BOGGART_TEST_BIN")
HERE = os.path.dirname(os.path.abspath(__file__))
if not BIN or os.name != "posix" or not shutil.which("git"):
    print("acp_sessions_e2e: skipped (needs BOGGART_TEST_BIN, git and POSIX)")
    sys.exit(77)

FAILS, CHECKS = [], [0]
def ck(ok, msg):
    CHECKS[0] += 1
    if not ok:
        FAILS.append(msg)
        print("  FAIL: " + msg, flush=True)
    return ok

ROOT = tempfile.mkdtemp(prefix="acps-", dir=os.environ.get("BOGGART_TEST_SHORT_TMP"))
HOME, BH = ROOT + "/home", ROOT + "/bh"
for d in (ROOT, HOME, BH):
    os.makedirs(d, exist_ok=True)
    os.chmod(d, 0o700)

def sh(args, cwd=None):
    return subprocess.run(args, cwd=cwd, capture_output=True, text=True)

REPO = ROOT + "/repo"
os.makedirs(REPO)
sh(["git", "init", "-q", "-b", "main", REPO])
with open(REPO + "/README", "w") as f:
    f.write("scratch\n")
with open(REPO + "/f.txt", "w") as f:
    f.write("ON_DISK\n")
for args in (["add", "-A"], ["commit", "-q", "-m", "init"]):
    sh(["git", "-C", REPO, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
        "-c", "commit.gpgsign=false"] + args)

with open(HERE + "/fixtures/x.png", "rb") as f:
    PNG = f.read()
PNG_B64 = base64.b64encode(PNG).decode()
WAV_B64 = base64.b64encode(b"RIFF\x24\x00\x00\x00WAVEfmt " + b"\x00" * 24).decode()

SCRIPT = [
    {"tool_use": {"id": "toolu_m1", "name": "mcp__acpecho__echo", "input": {"text": "zz"}}},    # 1 mcp
    {"text": "mcp done"},
    {"text": "I see an image"},                                                                  # 2 image
    {"text": "heard it"},                                                                        # 3 audio
    {"tool_use": {"id": "toolu_f1", "name": "read", "input": {"path": "f.txt"}}},                # 4 client fs
    {"text": "read done"},
    {"tool_use": {"id": "toolu_w1", "name": "write", "input": {"path": "g.txt", "content": "WRITTEN\n"}}},  # 4b
    {"text": "write done"},
    {"tool_use": {"id": "toolu_q1", "name": "choose", "input": {"prompt": "Pick a colour",
        "input": False, "options": [{"label": "red"}, {"label": "blue"}]}}},                      # 5 choose
    {"text": "chose done"},
    {"text": "fork reply"},                                                                      # 6 fork
    {"text": "resumed ok"},                                                                      # 7 resume
]
with open(ROOT + "/script.json", "w") as f:
    json.dump(SCRIPT, f)
REQS = ROOT + "/requests.jsonl"
srv = subprocess.Popen([sys.executable, HERE + "/fixtures/http/messages_server.py", REQS,
                        "170", ROOT + "/script.json"], stdout=subprocess.PIPE, text=True)
MPORT = int(srv.stdout.readline())

ENV = {k: v for k, v in os.environ.items()
       if not k.startswith("BOGGART_") and not k.startswith("ANTHROPIC_") and not k.startswith("OPENAI_")}
ENV.update(HOME=HOME, BOGGART_HOME=BH, GIT_CONFIG_NOSYSTEM="1", ANTHROPIC_API_KEY="test-key",
           ANTHROPIC_BASE_URL="http://127.0.0.1:%d" % MPORT,
           GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid",
           GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.invalid")

class Agent:
    """One `boggart acp` child and the client side of the protocol."""
    def __init__(self, name):
        self.err = open(ROOT + "/" + name + ".err", "w")
        self.p = subprocess.Popen([BIN, "acp", "--model", "claude-test-local"], cwd=ROOT, env=ENV,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, bufsize=0)
        self.q = queue.Queue()
        self.next_id = 100
        self.handlers = {}       # method -> fn(params) -> result
        self.seen = []           # (method, params) of every request the agent made
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for raw in self.p.stdout:
            try:
                self.q.put(json.loads(raw.decode("utf-8", "replace")))
            except ValueError:
                pass
        self.q.put(None)

    def send(self, msg):
        self.p.stdin.write((json.dumps(dict(msg, jsonrpc="2.0")) + "\n").encode())
        self.p.stdin.flush()

    def next(self, timeout=60):
        while True:
            msg = self.q.get(timeout=timeout)
            if msg is None:
                raise EOFError("agent closed stdout")
            if "method" in msg and "id" in msg:
                self.seen.append((msg["method"], msg.get("params")))
                fn = self.handlers.get(msg["method"])
                if fn:
                    self.send({"id": msg["id"], "result": fn(msg.get("params") or {})})
                else:
                    self.send({"id": msg["id"], "error": {"code": -32601, "message": "not here"}})
                continue
            return msg

    def request(self, method, params, timeout=90):
        self.next_id += 1
        rid = self.next_id
        self.send({"id": rid, "method": method, "params": params})
        notes = []
        deadline = time.time() + timeout
        while True:
            msg = self.next(timeout=max(1, deadline - time.time()))
            if msg.get("id") == rid and "method" not in msg:
                return msg, notes
            notes.append(msg)

    def close(self):
        try:
            self.p.stdin.close()
        except Exception:
            pass
        try:
            self.p.wait(timeout=20)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
        self.err.close()
        return self.p.returncode

def requests():
    out = []
    if os.path.exists(REQS):
        with open(REQS) as f:
            for line in f:
                try:
                    out.append(json.loads(line))
                except ValueError:
                    pass
    return out

def blocks(req):
    """Every content block of every message of a model request, flattened."""
    out = []
    for m in req.get("messages", []):
        c = m.get("content")
        if isinstance(c, str):
            out.append({"type": "text", "text": c})
            continue
        for b in c or []:
            out.append(b)
            if b.get("type") == "tool_result" and isinstance(b.get("content"), list):
                out.extend(b["content"])
    return out

def all_text(req):
    parts = []
    for b in blocks(req):
        if b.get("type") == "text":
            parts.append(b.get("text", ""))
        elif b.get("type") == "tool_result" and isinstance(b.get("content"), str):
            parts.append(b["content"])
    return "\n".join(parts)

def updates(notes, kind):
    return [n["params"]["update"] for n in notes
            if n.get("method") == "session/update" and n["params"]["update"].get("sessionUpdate") == kind]

def prompt(agent, sid, content):
    if isinstance(content, str):
        content = [{"type": "text", "text": content}]
    return agent.request("session/prompt", {"sessionId": sid, "prompt": content})

def stop(r):
    return (r.get("result") or {}).get("stopReason")

def drain(agent, t=0.5):
    """Notifications already on their way (available_commands_update)."""
    out = []
    try:
        while True:
            out.append(agent.next(timeout=t))
    except queue.Empty:
        pass
    return out

MCP_LOG = ROOT + "/mcp.log"
MCP = [{"name": "acpecho", "command": sys.executable,
        "args": [HERE + "/fixtures/acp/mcp_echo.py", MCP_LOG], "env": [{"name": "ACP_ECHO", "value": "1"}]}]

agents = []
try:
    # ---- process 1 ------------------------------------------------------------------
    a = Agent("p1"); agents.append(a)
    r, _ = a.request("initialize", {"protocolVersion": 1, "clientInfo": {"name": "acp_sessions", "version": "1"},
                                    "clientCapabilities": {"fs": {"readTextFile": True, "writeTextFile": True}}})
    caps = (r.get("result") or {}).get("agentCapabilities") or {}
    sc = caps.get("sessionCapabilities") or {}
    ck(all(isinstance(sc.get(k), dict) for k in ("resume", "fork", "delete")),
       "resume, fork and delete are advertised: %s" % sc)
    pc = caps.get("promptCapabilities") or {}
    ck(pc.get("image") is True and pc.get("audio") is True, "image and audio prompts are advertised: %s" % pc)
    mc = caps.get("mcpCapabilities") or {}
    ck(mc.get("http") is True and mc.get("sse") is True, "http and sse MCP servers are advertised: %s" % mc)

    r, _ = a.request("session/new", {"cwd": REPO, "mcpServers": MCP})
    sid = (r.get("result") or {}).get("sessionId")
    ck(isinstance(sid, str) and sid.startswith("t_"), "session/new with an MCP server: %s" % r)
    drain(a)
    ck(os.path.exists(MCP_LOG) and "tools/list" in open(MCP_LOG).read(),
       "the session's MCP server was connected and listed")

    # BTEAM-80: the MCP tool is offered to the model and answers through the server
    a.handlers["session/request_permission"] = lambda p: {"outcome": {"outcome": "selected", "optionId": "allow_once"}}
    n0 = len(requests())
    r, notes = prompt(a, sid, "use the echo tool")
    ck(stop(r) == "end_turn", "the MCP turn ends end_turn: %s" % r)
    reqs = requests()[n0:]
    ck(reqs and any(t.get("name") == "mcp__acpecho__echo" for t in reqs[0].get("tools", [])),
       "the model's request offers the session's MCP tool")
    ck(len(reqs) >= 2 and "echo: zz" in all_text(reqs[1]), "the MCP tool's answer reaches the model")

    # BTEAM-80: an image prompt reaches the model as an image block
    n0 = len(requests())
    r, notes = prompt(a, sid, [{"type": "image", "mimeType": "image/png", "data": PNG_B64},
                               {"type": "text", "text": "what is this picture"}])
    ck(stop(r) == "end_turn", "the image prompt ends end_turn: %s" % r)
    reqs = requests()[n0:]
    imgs = [b for b in (blocks(reqs[0]) if reqs else []) if b.get("type") == "image"]
    ck(len(imgs) == 1 and (imgs[0].get("source") or {}).get("data") == PNG_B64
       and (imgs[0].get("source") or {}).get("media_type") == "image/png",
       "the image reaches the model as an image block (%d)" % len(imgs))

    # an audio clip is stored with the thread and named to the model
    n0 = len(requests())
    r, notes = prompt(a, sid, [{"type": "audio", "mimeType": "audio/wav", "data": WAV_B64}])
    ck(stop(r) == "end_turn", "an audio-only prompt ends end_turn: %s" % r)
    reqs = requests()[n0:]
    txt = all_text(reqs[0]) if reqs else ""
    ck("audio-1.wav" in txt and "/attachments/" in txt, "the audio clip is a stored file named to the model")
    bad, _ = prompt(a, sid, [{"type": "image", "mimeType": "image/png"}])
    ck("error" in bad and bad["error"]["code"] == -32602, "an image with no data is invalid params: %s" % bad)

    # BTEAM-80: `read` goes through the client's file system
    a.handlers["fs/read_text_file"] = lambda p: {"content": "IN_THE_EDITOR\n"}
    n0 = len(requests())
    r, notes = prompt(a, sid, "read f.txt")
    ck(stop(r) == "end_turn", "the read turn ends end_turn: %s" % r)
    fs_calls = [p for m, p in a.seen if m == "fs/read_text_file"]
    ck(len(fs_calls) == 1 and fs_calls[0].get("path") == os.path.realpath(REPO) + "/f.txt"
       and fs_calls[0].get("sessionId") == sid, "the read asked the client for the absolute path: %s" % fs_calls)
    reqs = requests()[n0:]
    t2 = all_text(reqs[1]) if len(reqs) >= 2 else ""
    ck("IN_THE_EDITOR" in t2 and "ON_DISK" not in t2, "the model sees the client's text, not the disk's")

    # BTEAM-80: a write lands on the disk and the same text goes to the client
    a.handlers["fs/write_text_file"] = lambda p: None
    r, notes = prompt(a, sid, "write g.txt")
    ck(stop(r) == "end_turn", "the write turn ends end_turn: %s" % r)
    w_calls = [p for m, p in a.seen if m == "fs/write_text_file"]
    ck(len(w_calls) == 1 and w_calls[0].get("path") == os.path.realpath(REPO) + "/g.txt"
       and w_calls[0].get("content") == "WRITTEN\n" and w_calls[0].get("sessionId") == sid,
       "the write was sent to the client with the absolute path and the text: %s" % w_calls)
    ck(os.path.exists(REPO + "/g.txt") and open(REPO + "/g.txt").read() == "WRITTEN\n",
       "and the disk has it (checkpoints and diffs read the disk)")

    # BTEAM-81: a choose question is put to the client and its pick answers it
    asked = []
    def on_perm(p):
        asked.append(p)
        opts = p.get("options") or []
        blue = [o for o in opts if o.get("name") == "blue"]
        return {"outcome": {"outcome": "selected", "optionId": blue[0]["optionId"] if blue else "nope"}}
    a.handlers["session/request_permission"] = on_perm
    n0 = len(requests())
    r, notes = prompt(a, sid, "ask me")
    ck(stop(r) == "end_turn", "the question turn ends end_turn: %s" % r)
    ck(len(asked) == 1, "the question went to the client once (%d)" % len(asked))
    if asked:
        tc = asked[0].get("toolCall") or {}
        names = [o.get("name") for o in asked[0].get("options") or []]
        ck("Pick a colour" in json.dumps(tc), "the request carries the question: %s" % tc)
        ck(names[:2] == ["red", "blue"] and len(names) == 3, "the options are the choices and a skip: %s" % names)
    reqs = requests()[n0:]
    t2 = all_text(reqs[1]) if len(reqs) >= 2 else ""
    ck("blue" in t2 and "cancel" not in t2.lower(), "the client's pick is the tool's answer: %r" % t2[-300:])

    # BTEAM-79: fork
    r, notes = a.request("session/fork", {"sessionId": sid, "cwd": REPO, "mcpServers": []})
    fid = (r.get("result") or {}).get("sessionId")
    ck(isinstance(fid, str) and fid.startswith("t_") and fid != sid, "session/fork answers a new session: %s" % r)
    ck(isinstance((r.get("result") or {}).get("modes"), dict), "the fork carries its modes")
    drain(a)
    n0 = len(requests())
    r, notes = prompt(a, fid, "in the fork")
    ck(stop(r) == "end_turn", "a prompt in the fork ends end_turn: %s" % r)
    reqs = requests()[n0:]
    t2 = all_text(reqs[0]) if reqs else ""
    ck("what is this picture" in t2 and "ask me" in t2, "the fork's model sees the source's conversation")
    lst, _ = a.request("session/list", {"cwd": REPO})
    ids = [x["sessionId"] for x in (lst.get("result") or {}).get("sessions", [])]
    ck(sid in ids and fid in ids, "both sessions are listed: %s" % ids)
    ck(a.close() == 0, "process 1 exits 0")

    # ---- process 2: resume, then delete -----------------------------------------------
    b = Agent("p2"); agents.append(b)
    b.request("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
    r, notes = b.request("session/resume", {"sessionId": sid, "cwd": REPO, "mcpServers": []})
    ck("result" in r and isinstance(r["result"].get("models"), dict), "session/resume answers: %s" % r)
    ck(not updates(notes, "user_message_chunk") and not updates(notes, "agent_message_chunk"),
       "resume replays nothing")
    drain(b)
    n0 = len(requests())
    r, notes = prompt(b, sid, "after resume")
    ck(stop(r) == "end_turn" and "resumed ok" in "".join(u["content"].get("text", "") for u in updates(notes, "agent_message_chunk")),
       "a resumed session takes a prompt: %s" % r)
    reqs = requests()[n0:]
    t2 = all_text(reqs[0]) if reqs else ""
    ck("ask me" in t2 and "in the fork" not in t2, "the resumed session has its own history, not the fork's")

    r, _ = b.request("session/resume", {"sessionId": sid, "cwd": ROOT, "mcpServers": []})
    ck("error" in r, "a resume naming another cwd is refused: %s" % r)

    r, _ = b.request("session/delete", {"sessionId": fid})
    ck(r.get("result") == {}, "session/delete answers {}: %s" % r)
    lst, _ = b.request("session/list", {"cwd": REPO})
    ids = [x["sessionId"] for x in (lst.get("result") or {}).get("sessions", [])]
    ck(fid not in ids and sid in ids, "the deleted session leaves session/list, the other stays: %s" % ids)
    r, _ = prompt(b, fid, "hello?")
    ck("error" in r, "a prompt to the deleted session is refused: %s" % r)
    r, _ = b.request("session/delete", {"sessionId": "t_nosuch"})
    ck("error" in r, "deleting an unknown session is an error: %s" % r)
    ck(b.close() == 0, "process 2 exits 0")
except Exception as e:
    import traceback
    traceback.print_exc()
    FAILS.append("exception: %s" % e)
finally:
    for ag in agents:
        if ag.p.poll() is None:
            ag.p.kill()
    try:
        srv.terminate()
    except Exception:
        pass

if FAILS:
    for name in ("p1", "p2"):
        p = ROOT + "/" + name + ".err"
        if os.path.exists(p):
            print("---- %s stderr (tail) ----" % name)
            print(open(p).read()[-3000:])
    print("acp_sessions_e2e: %d checks, %d failed" % (CHECKS[0], len(FAILS)))
    sys.exit(1)
shutil.rmtree(ROOT, ignore_errors=True)
print("acp_sessions_e2e: %d checks passed" % CHECKS[0])
