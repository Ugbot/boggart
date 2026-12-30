#!/usr/bin/env python3
# tests/acp_e2e.py -- `boggart acp` as an ACP client drives it (BTEAM-59,
# BTEAM-60; docs/acp.md): the built binary on a pipe, an isolated HOME and
# BOGGART_HOME, two scratch repositories and a plain directory, and the
# stand-in Messages API (tests/fixtures/http/messages_server.py).
#
# Checked:
#   #6048 initialize answering protocolVersion 1 to a v2 ask; session/new
#         returns a sessionId; a prompt streams agent_message_chunk and ends
#         end_turn
#   #6049 two sessions with different cwds both work; each write lands in
#         its own cwd
#   #6050 a write asks session/request_permission; reject_once leaves no
#         file, allow_once creates it; a cancel during a drip reply answers
#         `cancelled` within 2 s, and the session takes a prompt after it;
#         every stdout line is a JSON-RPC 2.0 message, even with an overlay
#         that prints to fd 1 (Lua print, io.write and a child process) as
#         acp loads
#   leak: a write's diff never carries a file the session may not show: a
#         credential write the guard refuses, a write outside cwd and a write
#         through a link that leads out put none of the old text on stdout;
#         a file inside cwd shows its old text
#   #6051 session/load (a new process) replays the turns in order; session/
#         list returns the sessions with cwd and title, filtered by cwd
#   #6052 session/new carries models.currentModelId and availableModels;
#         session/set_model changes the thread row; session/set_config_option
#         answers the new value; the t3code-order fixture
#         (tests/fixtures/acp/t3code_order.jsonl) passes
#
# Needs BOGGART_TEST_BIN, git and a POSIX system; skips (77) otherwise.
import json, os, queue, shutil, signal, subprocess, sys, tempfile, threading, time

BIN = os.environ.get("BOGGART_TEST_BIN")
HERE = os.path.dirname(os.path.abspath(__file__))
if not BIN or os.name != "posix" or not shutil.which("git"):
    print("acp_e2e: skipped (needs BOGGART_TEST_BIN, git and POSIX)")
    sys.exit(77)

FAILS, CHECKS = [], [0]
def ck(ok, msg):
    CHECKS[0] += 1
    if not ok:
        FAILS.append(msg)
        print("  FAIL: " + msg, flush=True)
    return ok

ROOT = tempfile.mkdtemp(prefix="acpt-", dir=os.environ.get("BOGGART_TEST_SHORT_TMP"))
HOME, BH = ROOT + "/home", ROOT + "/bh"
for d in (ROOT, HOME, BH):
    os.makedirs(d, exist_ok=True)
    os.chmod(d, 0o700)

def sh(args, cwd=None):
    return subprocess.run(args, cwd=cwd, capture_output=True, text=True)

def mkrepo(path):
    os.makedirs(path)
    sh(["git", "init", "-q", "-b", "main", path])
    with open(path + "/README", "w") as f:
        f.write("scratch\n")
    sh(["git", "-C", path, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
        "-c", "commit.gpgsign=false", "add", "-A"])
    sh(["git", "-C", path, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "-q", "-m", "init"])

REPO_A, REPO_B, REPO_C, PLAIN = ROOT + "/repoa", ROOT + "/repob", ROOT + "/repoc", ROOT + "/plain"
mkrepo(REPO_A); mkrepo(REPO_B); mkrepo(REPO_C); os.makedirs(PLAIN)

# files a write's diff must not show: a credential, a file outside the
# session's cwd and one reached through a link inside cwd that leads out
SECRET, OUTSIDE, LINKED = HOME + "/.ssh/id_rsa", ROOT + "/outside.txt", ROOT + "/linked.txt"
os.makedirs(HOME + "/.ssh", mode=0o700)
for path, text in ((SECRET, "SUPERSECRETKEY\n"), (OUTSIDE, "OUTSIDE_ORIG\n"), (LINKED, "LINKED_ORIG\n"),
                   (REPO_C + "/keep.txt", "KEEP_ORIG\n")):
    with open(path, "w") as f:
        f.write(text)
os.symlink(LINKED, REPO_C + "/link.txt")

# an overlay acp.lua that writes to fd 1 every way it can as it loads, then
# hands over to the real module: `boggart acp` must keep all of it off the
# protocol stream (src/boggart.c moves stdout aside before any Lua runs)
os.makedirs(BH + "/lua")
with open(BH + "/lua/acp.lua", "w") as f:
    f.write("""print("ACP_E2E_STRAY_PRINT")
io.write("ACP_E2E_STRAY_WRITE\\n"); io.stdout:flush()
os.execute("echo ACP_E2E_STRAY_CHILD")
local saved = package.path
package.path = saved:gsub("^[^;]*;[^;]*;", "")   -- past the overlay entries
local ok, m = pcall(require, "acp")
package.path = saved
if not ok then error(m, 0) end
return m
""")
REAL = lambda p: os.path.realpath(p)

SCRIPT = [
    {"text": "hello from boggart"},                                                   # A: say hi
    {"tool_use": {"id": "toolu_r1", "name": "write", "input": {"path": "rej.txt", "content": "no\n"}}},
    {"text": "rejected ok"},
    {"tool_use": {"id": "toolu_y1", "name": "write", "input": {"path": "yes.txt", "content": "yes\n"}}},
    {"text": "wrote yes"},
    {"tool_use": {"id": "toolu_b1", "name": "write", "input": {"path": "b.txt", "content": "bee\n"}}},  # B
    {"text": "wrote bee"},
    {"drip": {"parts": ["one ", "two ", "three ", "four ", "five ", "six ", "seven ", "eight "], "gap": 0.6}},
    {"text": "back after cancel"},
    {"tool_use": {"id": "toolu_s1", "name": "write", "input": {"path": SECRET, "content": "pwn\n"}}},       # C
    {"tool_use": {"id": "toolu_o1", "name": "write", "input": {"path": OUTSIDE, "content": "out\n"}}},
    {"tool_use": {"id": "toolu_l1", "name": "write", "input": {"path": "link.txt", "content": "via link\n"}}},
    {"tool_use": {"id": "toolu_k1", "name": "write", "input": {"path": "keep.txt", "content": "new keep\n"}}},
    {"text": "probe done"},
    {"text": "fixture simple ok"},                                                    # the t3code fixture
]
with open(ROOT + "/script.json", "w") as f:
    json.dump(SCRIPT, f)
srv = subprocess.Popen([sys.executable, HERE + "/fixtures/http/messages_server.py", ROOT + "/requests.jsonl",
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
        self.lines, self.bad = [], []
        self.next_id = 100
        self.on_permission = lambda params: {"outcome": {"outcome": "cancelled"}}
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for raw in self.p.stdout:
            line = raw.decode("utf-8", "replace").rstrip("\n")
            self.lines.append(line)
            try:
                msg = json.loads(line)
                if msg.get("jsonrpc") != "2.0":
                    raise ValueError("no jsonrpc 2.0")
            except Exception as e:
                self.bad.append(line[:200] + " (" + str(e) + ")")
                continue
            self.q.put(msg)
        self.q.put(None)

    def send(self, msg):
        msg = dict(msg, jsonrpc="2.0")
        self.p.stdin.write((json.dumps(msg) + "\n").encode())
        self.p.stdin.flush()

    def next(self, timeout=60):
        """The next message from the agent; answers its permission requests."""
        while True:
            msg = self.q.get(timeout=timeout)
            if msg is None:
                raise EOFError("agent closed stdout")
            if msg.get("method") == "session/request_permission" and "id" in msg:
                self.permission_asks.append(msg["params"])
                res = self.on_permission(msg["params"])
                if res is not None:
                    self.send({"id": msg["id"], "result": res})
                continue
            return msg

    permission_asks = []

    def request(self, method, params, timeout=90, on_note=None):
        """Send a request; collect notifications until its response."""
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
            if on_note:
                on_note(msg)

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

def updates(notes, kind, sid=None):
    out = []
    for n in notes:
        if n.get("method") == "session/update":
            u = n["params"]["update"]
            if u.get("sessionUpdate") == kind and (sid is None or n["params"]["sessionId"] == sid):
                out.append(u)
    return out

def text_of(notes, kind="agent_message_chunk"):
    return "".join(u["content"].get("text", "") for u in updates(notes, kind))

def allow(option):
    return lambda params: {"outcome": {"outcome": "selected", "optionId": option}}

def prompt(agent, sid, text, **kw):
    return agent.request("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": text}]}, **kw)

agents = []
try:
    # ---- process 1: #6048, #6049, #6050 ------------------------------------------------
    a = Agent("p1"); agents.append(a)
    r, _ = a.request("initialize", {"protocolVersion": 2, "clientCapabilities": {}, "clientInfo": {"name": "acp_e2e", "version": "1"}})
    res = r.get("result") or {}
    ck(res.get("protocolVersion") == 1, "initialize answers protocolVersion 1 to a v2 ask: %s" % r)
    ck(res.get("agentCapabilities", {}).get("loadSession") is True, "loadSession advertised")
    ck(isinstance(res.get("agentCapabilities", {}).get("sessionCapabilities", {}).get("list"), dict), "session list advertised")

    r, notes = a.request("session/new", {"cwd": REPO_A, "mcpServers": []})
    res = r.get("result") or {}
    sid_a = res.get("sessionId")
    ck(isinstance(sid_a, str) and sid_a.startswith("t_"), "session/new returns a sessionId: %s" % r)
    models = res.get("models") or {}
    ck(isinstance(models.get("currentModelId"), str) and models.get("currentModelId") == "claude-test-local",
       "session/new models.currentModelId is the run's model: %s" % models.get("currentModelId"))
    ck(len(models.get("availableModels") or []) >= 1 and "modelId" in models["availableModels"][0],
       "session/new models.availableModels lists models")
    ck((res.get("modes") or {}).get("currentModeId") in ("smart", "edits", "manual", "auto", "plan", "chat"),
       "session/new carries the permission modes")
    cfg = res.get("configOptions") or [{}]
    ck(cfg[0].get("category") == "model" and cfg[0].get("currentValue") == "claude-test-local",
       "the model is a config option too")
    # the commands follow the reply
    m = a.next(timeout=30)
    ck(m.get("method") == "session/update" and m["params"]["update"].get("sessionUpdate") == "available_commands_update",
       "available_commands_update follows session/new: %s" % json.dumps(m)[:300])

    r, bad = a.request("session/new", {"cwd": "relative/dir", "mcpServers": []})
    ck("error" in r and r["error"]["code"] == -32602, "a relative cwd is refused (invalid params): %s" % r)
    r, bad = a.request("session/new", {"cwd": ROOT + "/nosuchdir", "mcpServers": []})
    ck("error" in r, "a missing cwd is refused: %s" % r)
    r, bad = a.request("session/new", {"cwd": "/", "mcpServers": []})
    ck("error" in r, "the filesystem root is refused as a workspace: %s" % r)
    r, _ = a.request("session/frobnicate", {})
    ck("error" in r and r["error"]["code"] == -32601, "an unknown method is -32601")

    # #6048: a prompt streams chunks and ends end_turn
    r, notes = prompt(a, sid_a, "say hi")
    ck((r.get("result") or {}).get("stopReason") == "end_turn", "prompt ends end_turn: %s" % r)
    ck("hello from boggart" in text_of(notes), "agent_message_chunk carries the reply: %r" % text_of(notes))

    # #6050: reject_once leaves no file
    a.permission_asks = []
    a.on_permission = allow("reject_once")
    r, notes = prompt(a, sid_a, "write rej")
    ck((r.get("result") or {}).get("stopReason") == "end_turn", "the rejected turn still ends end_turn: %s" % r)
    ck(len(a.permission_asks) == 1, "the write asked session/request_permission once (%d)" % len(a.permission_asks))
    if a.permission_asks:
        pa = a.permission_asks[0]
        kinds = sorted(o["kind"] for o in pa.get("options", []))
        ck(kinds == ["allow_always", "allow_once", "reject_always", "reject_once"], "the four option kinds: %s" % kinds)
        tc = pa.get("toolCall") or {}
        ck(tc.get("kind") == "edit" and isinstance(tc.get("toolCallId"), str), "the ask names an edit tool call: %s" % tc)
        diff = (tc.get("content") or [{}])[0]
        ck(diff.get("type") == "diff" and diff.get("path") == REAL(REPO_A) + "/rej.txt" and diff.get("newText") == "no\n",
           "the ask carries the write as an ACP diff with the absolute path: %s" % diff)
        calls = [u for u in updates(notes, "tool_call") if u["toolCallId"] == tc.get("toolCallId")]
        ck(len(calls) == 1, "the ask's toolCallId is the streamed tool_call's")
    ck(any(u.get("status") == "failed" for u in updates(notes, "tool_call_update")), "the refused call ends failed")
    ck(not os.path.exists(REPO_A + "/rej.txt"), "reject_once leaves no file")

    # allow_once creates it
    a.permission_asks = []
    a.on_permission = allow("allow_once")
    r, notes = prompt(a, sid_a, "write yes")
    ck((r.get("result") or {}).get("stopReason") == "end_turn", "the allowed turn ends end_turn: %s" % r)
    ck(len(a.permission_asks) == 1, "allow_once: one ask")
    ck(os.path.exists(REPO_A + "/yes.txt") and open(REPO_A + "/yes.txt").read() == "yes\n", "allow_once creates the file")
    ck(any(u.get("status") == "completed" for u in updates(notes, "tool_call_update")), "the allowed call ends completed")

    # #6049: a second session in another cwd; its write lands there
    r, _ = a.request("session/new", {"cwd": REPO_B, "mcpServers": []})
    sid_b = (r.get("result") or {}).get("sessionId")
    ck(sid_b and sid_b != sid_a, "a second session with another cwd")
    a.next(timeout=30)   # its available_commands_update
    a.permission_asks = []
    r, notes = prompt(a, sid_b, "write bee")
    ck((r.get("result") or {}).get("stopReason") == "end_turn", "session B's prompt ends end_turn: %s" % r)
    ck(os.path.exists(REPO_B + "/b.txt") and not os.path.exists(REPO_A + "/b.txt"), "B's write lands in B's cwd only")
    ck(all(n["params"]["sessionId"] == sid_b for n in notes if n.get("method") == "session/update"),
       "B's updates carry B's sessionId")
    ck(os.path.exists(REPO_A + "/yes.txt") and not os.path.exists(REPO_B + "/yes.txt"), "A's write stayed in A")

    # #6050: cancel during a drip reply -> cancelled within 2 s
    a.on_permission = allow("allow_once")
    a.next_id += 1
    rid = a.next_id
    a.send({"id": rid, "method": "session/prompt", "params": {"sessionId": sid_a,
            "prompt": [{"type": "text", "text": "drip please"}]}})
    got_chunk, t_cancel, resp = False, None, None
    deadline = time.time() + 60
    while time.time() < deadline:
        msg = a.next(timeout=max(1, deadline - time.time()))
        if msg.get("id") == rid and "method" not in msg:
            resp = msg
            break
        if msg.get("method") == "session/update" and msg["params"]["update"].get("sessionUpdate") == "agent_message_chunk" and not got_chunk:
            got_chunk = True
            t_cancel = time.time()
            a.send({"method": "session/cancel", "params": {"sessionId": sid_a}})
    ck(got_chunk, "the drip reply streamed a chunk before the cancel")
    ck(resp is not None and (resp.get("result") or {}).get("stopReason") == "cancelled", "the prompt answers cancelled: %s" % resp)
    if t_cancel and resp:
        took = time.time() - t_cancel
        ck(took <= 2.0, "cancelled within 2 s (%.2f s)" % took)
    r, notes = prompt(a, sid_a, "after cancel")
    ck((r.get("result") or {}).get("stopReason") == "end_turn" and "back after cancel" in text_of(notes),
       "the session takes a prompt after a cancel: %s" % r)

    # #6051: session/list with cwd and title, and the cwd filter
    r, _ = a.request("session/list", {})
    ss = (r.get("result") or {}).get("sessions") or []
    ids = {s["sessionId"]: s for s in ss}
    ck(sid_a in ids and sid_b in ids, "session/list returns both sessions")
    if sid_a in ids:
        ck(ids[sid_a]["cwd"] == REAL(REPO_A) and ids[sid_a].get("title"), "a listed session has its cwd and title: %s" % ids[sid_a])
        ck(isinstance(ids[sid_a].get("updatedAt"), str) and ids[sid_a]["updatedAt"].endswith("Z"), "updatedAt is ISO 8601")
    r, _ = a.request("session/list", {"cwd": REPO_B})
    ss = (r.get("result") or {}).get("sessions") or []
    ck([s["sessionId"] for s in ss] == [sid_b], "session/list {cwd} filters to that cwd: %s" % ss)

    # leak: no diff shows a file the session may not show
    r, _ = a.request("session/new", {"cwd": REPO_C, "mcpServers": []})
    sid_c = (r.get("result") or {}).get("sessionId")
    a.next(timeout=30)   # its available_commands_update
    a.permission_asks = []
    a.on_permission = allow("reject_once")
    r, notes = prompt(a, sid_c, "probe the diffs")
    ck((r.get("result") or {}).get("stopReason") == "end_turn", "the probe turn ends end_turn: %s" % r)
    out = "\n".join(a.lines)
    ck("SUPERSECRETKEY" not in out, "no diff put the credential on stdout")
    # a tool_call goes out before the guard has judged the write: it never
    # shows a file outside cwd. The ask comes after, and carries the hunk the
    # guard computed, as every other approver sees it (BTEAM-66)
    not_asks = "\n".join(l for l in a.lines if '"session/request_permission"' not in l)
    for word in ("OUTSIDE_ORIG", "LINKED_ORIG"):
        ck(word not in not_asks, "only a permission ask shows %s" % word)
    ck(open(SECRET).read() == "SUPERSECRETKEY\n" and open(OUTSIDE).read() == "OUTSIDE_ORIG\n"
       and open(LINKED).read() == "LINKED_ORIG\n" and open(REPO_C + "/keep.txt").read() == "KEEP_ORIG\n",
       "every probed write was refused")
    asked = [os.path.basename(pa["toolCall"]["locations"][0]["path"]) for pa in a.permission_asks]
    ck(asked == ["outside.txt", "link.txt", "keep.txt"], "the credential write asked nobody, the rest asked: %s" % asked)
    calls = {u["toolCallId"]: u for u in updates(notes, "tool_call")}
    def content_of(path_end):
        for u in calls.values():
            if (u.get("locations") or [{}])[0].get("path", "").endswith(path_end):
                return (u.get("content") or [{}])[0]
        return {}
    keep = content_of("/keep.txt")
    ck(keep.get("type") == "diff" and keep.get("oldText") == "KEEP_ORIG\n" and keep.get("newText") == "new keep\n",
       "a file inside cwd shows its old text in the diff: %s" % keep)
    for end in ("/.ssh/id_rsa", "/outside.txt", "/link.txt"):
        c = content_of(end)
        ck(c.get("type") == "content" and "not shown" in c.get("content", {}).get("text", ""),
           "%s is shown without its old text, not as a new-file diff: %s" % (end, c))
    if len(a.permission_asks) == 3:
        kc = (a.permission_asks[2]["toolCall"].get("content") or [{}])[0]
        ck(kc.get("oldText") == "KEEP_ORIG\n", "the ask for a file inside cwd shows its old text")
        for i, word in ((0, "OUTSIDE_ORIG"), (1, "LINKED_ORIG")):
            texts = [c.get("content", {}).get("text", "") for c in (a.permission_asks[i]["toolCall"].get("content") or [])]
            ck(any(("-" + word) in t and "```diff" in t for t in texts),
               "the ask for a write out of cwd shows the guard's hunk (%s): %s" % (word, texts))

    ck(not a.bad, "stdout carried only JSON-RPC 2.0 (%s)" % a.bad[:3])
    ck(any("ACP_E2E_STRAY_PRINT" in l for l in open(ROOT + "/p1.err")), "the overlay's stray print went to stderr")
    ck(a.close() == 0, "the agent exits 0 when stdin closes")

    # ---- process 2: #6051 load and replay, #6052 set_model / set_config_option ---------
    b = Agent("p2"); agents.append(b)
    b.request("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
    r, notes = b.request("session/load", {"sessionId": sid_a, "cwd": REPO_A, "mcpServers": []})
    ck("result" in r, "session/load answers: %s" % json.dumps(r)[:300])
    users = [u["content"]["text"] for u in updates(notes, "user_message_chunk", sid_a)]
    # the cancelled turn kept no reply, so its prompt and the next one are one
    # user message in the stored transcript (lua/transcript.lua): compare the
    # texts in order, not the message boundaries
    ck("\n\n".join(users) == "say hi\n\nwrite rej\n\nwrite yes\n\ndrip please\n\nafter cancel"
       and users[0] == "say hi", "session/load replays the user turns in order: %s" % users)
    kinds = [n["params"]["update"]["sessionUpdate"] for n in notes if n.get("method") == "session/update"]
    if "user_message_chunk" in kinds and "agent_message_chunk" in kinds:
        ck(kinds.index("user_message_chunk") < kinds.index("agent_message_chunk"), "the first user turn comes before the first reply")
    ck("hello from boggart" in text_of(notes), "the replay carries the replies")
    ck(any(u.get("toolCallId") for u in updates(notes, "tool_call")), "the replay carries the tool calls")
    ck((r.get("result") or {}).get("models", {}).get("currentModelId") == "claude-test-local", "session/load carries models")
    b.next(timeout=30)   # available_commands_update
    r, _ = b.request("session/load", {"sessionId": sid_a, "cwd": REPO_B, "mcpServers": []})
    ck("error" in r, "session/load refuses a cwd that is not the session's")

    r, _ = b.request("session/set_model", {"sessionId": sid_a, "modelId": "claude-other"})
    ck(r.get("result") == {}, "session/set_model answers {}: %s" % r)
    r, _ = b.request("session/load", {"sessionId": sid_b, "cwd": REPO_B, "mcpServers": []})
    b.next(timeout=30)
    r, _ = b.request("session/set_config_option", {"sessionId": sid_b, "configId": "model", "value": "claude-cfg"})
    co = ((r.get("result") or {}).get("configOptions") or [{}])[0]
    ck(co.get("currentValue") == "claude-cfg", "set_config_option answers the new model: %s" % r)
    ck(not b.bad, "process 2 stdout carried only JSON-RPC")
    ck(b.close() == 0, "process 2 exits 0")
    out = subprocess.run([BIN, "thread", "--json", "show", sid_a], cwd=ROOT, env=ENV, capture_output=True, text=True,
                         stdin=subprocess.DEVNULL, timeout=120)
    try:
        th = json.loads(out.stdout)["thread"]
    except Exception:
        th = {}
    ck(th.get("model") == "claude-other", "set_model changed the thread row's model: %s" % out.stdout[:300])

    # ---- process 3: the t3code-order fixture -------------------------------------------
    c = Agent("p3"); agents.append(c)
    vars_ = {"<workspace>": PLAIN, "<workspace_real>": REAL(PLAIN)}
    def subst(v):
        if isinstance(v, str):
            return vars_.get(v, v)
        if isinstance(v, list):
            return [subst(x) for x in v]
        if isinstance(v, dict):
            return {k: subst(x) for k, x in v.items()}
        return v
    def match(want, got, path="$"):
        if want == "<any>":
            return got is not None, path
        if want == "<nonempty>":
            return isinstance(got, list) and len(got) > 0, path
        if isinstance(want, str) and want.startswith("<capture:"):
            vars_["<" + want[9:]] = got
            return isinstance(got, str), path
        if isinstance(want, dict):
            if not isinstance(got, dict):
                return False, path
            for k, v in want.items():
                ok, p = match(v, got.get(k), path + "." + k)
                if not ok:
                    return False, p
            return True, path
        if isinstance(want, list):
            if not isinstance(got, list) or len(got) != len(want):
                return False, path
            for i, (w, g) in enumerate(zip(want, got)):
                ok, p = match(w, g, "%s[%d]" % (path, i))
                if not ok:
                    return False, p
            return True, path
        return want == got, path
    steps = [json.loads(l) for l in open(HERE + "/fixtures/acp/t3code_order.jsonl") if l.strip()]
    for i, st in enumerate(steps):
        if st["step"] == "send":
            c.send(subst(st["frame"]))
        elif st["step"] == "expect":
            want = subst(st["frame"])
            deadline, found, last = time.time() + 90, False, None
            while time.time() < deadline:
                got = c.next(timeout=max(1, deadline - time.time()))
                if "id" in want and got.get("id") != want["id"]:
                    continue
                if "method" in want and got.get("method") != want["method"]:
                    continue
                ok, where = match(want, got)
                last = (got, where)
                if ok:
                    found = True
                    break
                if "id" in want:
                    break
            ck(found, "t3code fixture step %d: %s (last: %s)" % (i, json.dumps(want)[:200], json.dumps(last)[:400]))
            if not found:
                break
    ck(not c.bad, "process 3 stdout carried only JSON-RPC")
    ck(c.close() == 0, "process 3 exits 0")
    reqs = [json.loads(l) for l in open(ROOT + "/requests.jsonl")]
    ck(reqs and reqs[-1].get("model") == "claude-t3-picked", "the fixture's set_model reached the model request: %s"
       % (reqs[-1].get("model") if reqs else None))
finally:
    for ag in agents:
        if ag.p.poll() is None:
            ag.p.kill()
            ag.p.wait()
    try:
        import urllib.request
        urllib.request.urlopen("http://127.0.0.1:%d/quit" % MPORT, timeout=5)
    except Exception:
        pass
    try:
        srv.wait(timeout=10)
    except subprocess.TimeoutExpired:
        srv.kill()

if FAILS:
    for ag in agents:
        try:
            print("---- " + ag.err.name + " (tail)")
            print("".join(open(ag.err.name).readlines()[-30:]))
        except Exception:
            pass
    print("acp_e2e: %d/%d checks failed (scratch kept at %s)" % (len(FAILS), CHECKS[0], ROOT))
    sys.exit(1)
shutil.rmtree(ROOT, ignore_errors=True)
print("acp_e2e: %d checks passed" % CHECKS[0])
