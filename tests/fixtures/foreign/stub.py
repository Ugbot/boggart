# A stand-in for the Claude Code and Codex CLIs (tests/spawn_foreign_backend.lua,
# BSWARM-14/38). Never a real agent: it logs its argv, cwd and pid as one JSON
# line to $FOREIGN_STUB_LOG and replays a fixed stream for the prompt (the
# last argument), in Claude's stream-json or Codex's exec --json shape.
#   WRITE <name>   create <name> in the cwd, then answer
#   NOTHING        answer without creating anything
#   HANG           start a grandchild `sleep 300` (both pids appended to
#                  $FOREIGN_STUB_LOG.pids) and never finish
#   BURN           report 50000 output tokens, then hang
#   FAIL           report an error result and exit 1
#   USD            (claude) stop at --max-budget-usd: error_max_budget_usd
#                  with total_cost_usd 0.07, exit 1
# The log line also lists "leaked": the provider endpoint/key and BOGGART_*
# names in its environment, which the spawn must have dropped (BSWARM-65).
#   SLOW           (structured Fleet sessions) take 30 s, for an interrupt
#   ASK <name>     (structured claude with --permission-prompt-tool stdio)
#                  ask to Edit <name> with a control_request can_use_tool,
#                  wait for the control_response, log it as
#                  {"control_response": ...} and say whether it was allowed;
#                  ASK2 <name> asks twice, one after the other
# With --input-format stream-json (claude) it reads one user message per
# stdin line and answers each, logging {"prompt": ...}; each result carries
# total_cost_usd, 0.0125 per turn so far in that process. SIGINT is logged as
# {"signal": "SIGINT"} and otherwise ignored.
# The wrapper scripts (./claude, ./codex) pass the tool name first.
import json, os, signal, subprocess, sys, time

kind = sys.argv[1]
argv = sys.argv[2:]
prompt = argv[-1] if argv else ""
log = os.environ.get("FOREIGN_STUB_LOG")
leaked = sorted(n for n in os.environ
                if n.upper().startswith(("ANTHROPIC_", "OPENAI_", "BOGGART_")) or n.upper().endswith("_API_KEY"))
if log:
    with open(log, "a") as f:
        f.write(json.dumps({"tool": kind, "argv": argv, "cwd": os.getcwd(), "pid": os.getpid(),
                            "home": os.environ.get("HOME"), "leaked": leaked}) + "\n")


def out(o):
    sys.stdout.write(json.dumps(o) + "\n")
    sys.stdout.flush()


def flag(name):
    return argv[argv.index(name) + 1] if name in argv else None


if kind == "claude":
    resumed = "--resume" in argv
    sid = flag("--resume") if resumed else "sess-%d" % os.getpid()
else:
    resumed = argv[:2] == ["exec", "resume"]
    sid = argv[argv.index("--") + 1] if resumed else "thread-%d" % os.getpid()
mode = flag("--permission-mode")
sandbox = flag("-s")


def grandchild():
    g = subprocess.Popen(["sleep", "300"])
    if log:
        with open(log + ".pids", "a") as f:
            f.write("%d %d\n" % (os.getpid(), g.pid))


def hang():
    time.sleep(300)


def write_named():
    words = prompt.split()
    if "WRITE" in words:
        name = words[words.index("WRITE") + 1]
        with open(name, "w") as f:
            f.write("hello\n")
        return name
    return None


def logline(o):
    if log:
        with open(log, "a") as f:
            f.write(json.dumps(o) + "\n")


def on_sigint(signum, frame):
    logline({"tool": kind, "signal": "SIGINT", "pid": os.getpid()})


signal.signal(signal.SIGINT, on_sigint)

if kind == "codex" and argv[:1] == ["app-server"]:
    # codex app-server (BMUX-334): JSON-RPC lines on stdio, as codex-cli 0.174
    # speaks them. Each client request is logged as {"rpc": method, "params"};
    # an answer to one of its own approval requests as {"approval": result}.
    #   ASKCMD <cmd>    ask item/commandExecution/requestApproval for <cmd>
    #   ASKEDIT <name>  start a fileChange item editing <name>, then ask
    #                   item/fileChange/requestApproval for it
    #   SLOW            run until turn/interrupt (30 s at most)
    #   LATEID          name the turn only once ./lateid.go exists
    # Each turn reports thread/tokenUsage/updated: 30 in, 9 out a turn on top
    # of the thread's running total (a resumed thread starts at 100/50).
    import select
    pending = []
    state = {"thread": None, "turns": 0, "next": 1000, "total_in": 0, "total_out": 0}

    buf = [b""]

    # raw reads, not sys.stdin: select cannot see lines already buffered there
    def read_msg(timeout=None):
        if pending:
            return pending.pop(0)
        while b"\n" not in buf[0]:
            r, _, _ = select.select([0], [], [], timeout)
            if not r:
                return None
            chunk = os.read(0, 65536)
            if not chunk:
                sys.exit(0)
            buf[0] += chunk
        line, buf[0] = buf[0].split(b"\n", 1)
        try:
            return json.loads(line)
        except ValueError:
            return {}

    def server_request(method, params):
        state["next"] += 1
        rid = state["next"]
        out({"id": rid, "method": method, "params": params})
        while True:
            m = read_msg()
            if m is None:
                continue
            if m.get("id") == rid and "method" not in m:
                logline({"tool": kind, "approval": m.get("result"), "error": m.get("error"), "method": method,
                         "pid": os.getpid()})
                out({"method": "serverRequest/resolved", "params": {"threadId": state["thread"], "requestId": rid}})
                return m.get("result")
            pending.append(m)

    def run_turn(tid, turn_id, text):
        out({"method": "turn/started", "params": {"threadId": tid, "turn": {"id": turn_id, "items": [], "status": "inProgress"}}})
        words = text.split()
        ms = int(time.time() * 1000)
        status = "completed"
        answer = "codex app-server stub heard: " + text
        if "ASKCMD" in words:
            cmd = " ".join(words[words.index("ASKCMD") + 1:])
            res = server_request("item/commandExecution/requestApproval", {
                "threadId": tid, "turnId": turn_id, "itemId": "cmd-1", "startedAtMs": ms,
                "command": cmd, "cwd": os.getcwd(), "reason": "needs to run"})
            answer = "codex app-server stub asked: %s" % (res or {}).get("decision")
        if "ASKEDIT" in words:
            name = words[words.index("ASKEDIT") + 1]
            item = {"id": "fc-1", "type": "fileChange", "status": "inProgress", "changes": [
                {"path": name, "kind": {"type": "update", "move_path": None},
                 "diff": "--- a/%s\n+++ b/%s\n@@ -1 +1 @@\n-two\n+TWO\n" % (name, name)}]}
            out({"method": "item/started", "params": {"threadId": tid, "turnId": turn_id, "startedAtMs": ms, "item": item}})
            res = server_request("item/fileChange/requestApproval", {
                "threadId": tid, "turnId": turn_id, "itemId": "fc-1", "startedAtMs": ms})
            answer = "codex app-server stub asked: %s" % (res or {}).get("decision")
        if "SLOW" in words:
            end = time.time() + 30
            later = []
            while time.time() < end:
                m = read_msg(0.1)
                if m and m.get("method") == "turn/interrupt":
                    logline({"tool": kind, "rpc": "turn/interrupt", "params": m.get("params"), "pid": os.getpid()})
                    out({"id": m.get("id"), "result": {}})
                    status = "interrupted"
                    break
                if m:
                    later.append(m)
            pending.extend(later)
        if status == "completed":
            out({"method": "item/completed", "params": {"threadId": tid, "turnId": turn_id, "completedAtMs": ms,
                                                       "item": {"id": "msg-%s" % turn_id, "type": "agentMessage", "text": answer}}})
            state["total_in"] += 30
            state["total_out"] += 9
            out({"method": "thread/tokenUsage/updated", "params": {"threadId": tid, "turnId": turn_id, "tokenUsage": {
                "last": {"inputTokens": 30, "outputTokens": 9, "cachedInputTokens": 0, "reasoningOutputTokens": 0, "totalTokens": 39},
                "total": {"inputTokens": state["total_in"], "outputTokens": state["total_out"], "cachedInputTokens": 0,
                          "reasoningOutputTokens": 0, "totalTokens": state["total_in"] + state["total_out"]}}}})
        out({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn_id, "items": [], "status": status}}})

    while True:
        m = read_msg()
        if m is None:
            continue
        method, rid, params = m.get("method"), m.get("id"), m.get("params") or {}
        if method is None or rid is None:
            continue
        logline({"tool": kind, "rpc": method, "params": params, "pid": os.getpid()})
        if method == "initialize":
            out({"id": rid, "result": {"userAgent": "codex-stub/0"}})
        elif method in ("thread/start", "thread/resume"):
            if method == "thread/resume":
                state["thread"] = params["threadId"]
                state["total_in"], state["total_out"] = 100, 50
            else:
                state["thread"] = "thread-%d" % os.getpid()
            thread = {"id": state["thread"], "cwd": params.get("cwd"), "turns": [], "status": {"type": "idle"}}
            out({"id": rid, "result": {"thread": thread, "cwd": params.get("cwd"), "model": "stub",
                                       "modelProvider": "stub", "approvalPolicy": params.get("approvalPolicy"),
                                       "approvalsReviewer": "user", "sandbox": {"type": params.get("sandbox")}}})
            out({"method": "thread/started", "params": {"thread": thread}})
        elif method == "turn/start":
            state["turns"] += 1
            turn_id = "turn-%d" % state["turns"]
            text = "".join(i.get("text", "") for i in params.get("input", []))
            logline({"tool": kind, "prompt": text, "pid": os.getpid()})
            while "LATEID" in text and not os.path.exists("lateid.go"):
                time.sleep(0.01)
            out({"id": rid, "result": {"turn": {"id": turn_id, "items": [], "status": "inProgress"}}})
            run_turn(params.get("threadId"), turn_id, text)
        else:
            out({"id": rid, "error": {"code": -32601, "message": "stub: " + method}})

if kind == "claude" and flag("--input-format") == "stream-json":
    # a structured Fleet session (BMUX-182): one user message per stdin line
    started = False
    serial = [0]
    serial_turns = [0]

    def ask(name):
        serial[0] += 1
        rid = "req-%d-%d" % (os.getpid(), serial[0])
        out({"type": "control_request", "request_id": rid, "request": {
            "subtype": "can_use_tool", "tool_name": "Edit", "tool_use_id": "tu-%d" % serial[0],
            "input": {"file_path": name, "old_string": "two\n", "new_string": "TWO %d\n" % serial[0]}}})
        while True:
            line = sys.stdin.readline()
            if not line:
                sys.exit(0)
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if m.get("type") == "control_response" and m.get("response", {}).get("request_id") == rid:
                logline({"tool": kind, "control_response": m["response"], "pid": os.getpid()})
                return m["response"].get("response", {}).get("behavior")

    while True:
        raw = sys.stdin.readline()
        if not raw:
            break
        try:
            msg = json.loads(raw)
        except ValueError:
            continue
        if msg.get("type") != "user":
            continue
        text = "".join(b.get("text", "") for b in msg.get("message", {}).get("content", []))
        logline({"tool": kind, "prompt": text, "pid": os.getpid()})
        if not started:
            out({"type": "system", "subtype": "init", "session_id": sid, "cwd": os.getcwd(), "permissionMode": mode})
            started = True
        if "SLOW" in text:
            time.sleep(30)
        answer = "claude stub heard: " + text
        words = text.split()
        for word in ("ASK", "ASK2"):
            if word in words and flag("--permission-prompt-tool") == "stdio":
                name = words[words.index(word) + 1]
                verdicts = [ask(name) for _ in range(2 if word == "ASK2" else 1)]
                answer = "claude stub asked: " + " ".join(str(v) for v in verdicts)
        out({"type": "assistant", "session_id": sid, "message": {
            "content": [{"type": "text", "text": answer}], "usage": {"input_tokens": 3, "output_tokens": 4}}})
        # total_cost_usd is the whole process's spend so far, as Claude Code
        # reports it: 0.0125 per turn here
        serial_turns[0] += 1
        out({"type": "result", "subtype": "success", "is_error": False, "session_id": sid, "result": answer,
             "total_cost_usd": 0.0125 * serial_turns[0]})
    sys.exit(0)

if kind == "codex" and "SLOW" in prompt:
    out({"type": "thread.started", "thread_id": sid})
    time.sleep(30)

if kind == "claude":
    out({"type": "system", "subtype": "init", "session_id": sid, "cwd": os.getcwd(), "permissionMode": mode})
    if "HANG" in prompt:
        grandchild()
        hang()
    if "BURN" in prompt:
        grandchild()
        out({"type": "assistant", "session_id": sid, "message": {
            "content": [{"type": "text", "text": "burning"}],
            "usage": {"input_tokens": 10, "output_tokens": 50000}}})
        hang()
    name = write_named()
    if name:
        out({"type": "assistant", "session_id": sid, "message": {
            "content": [{"type": "tool_use", "name": "Write", "input": {"file_path": name}}],
            "usage": {"input_tokens": 10, "output_tokens": 7}}})
    if "FAIL" in prompt:
        out({"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": sid})
        sys.exit(1)
    if "USD" in prompt:
        out({"type": "assistant", "session_id": sid, "message": {
            "content": [{"type": "text", "text": "spending"}], "usage": {"input_tokens": 10, "output_tokens": 3}}})
        out({"type": "result", "subtype": "error_max_budget_usd", "is_error": True, "session_id": sid,
             "total_cost_usd": 0.07, "usage": {"input_tokens": 40, "output_tokens": 3}})
        sys.exit(1)
    answer = "claude stub done (%s)%s" % (mode, " resumed" if resumed else "")
    out({"type": "assistant", "session_id": sid, "message": {
        "content": [{"type": "text", "text": answer}], "usage": {"input_tokens": 10, "output_tokens": 5}}})
    out({"type": "result", "subtype": "success", "is_error": False, "session_id": sid, "result": answer,
         "total_cost_usd": 0.0012, "usage": {"input_tokens": 20, "output_tokens": 12}})
else:
    out({"type": "thread.started", "thread_id": sid})
    out({"type": "turn.started"})
    if "HANG" in prompt:
        grandchild()
        hang()
    name = write_named()
    if name:
        out({"type": "item.completed", "item": {"id": "i1", "type": "file_change", "changes": [{"path": name}]}})
    if "FAIL" in prompt:
        out({"type": "turn.failed", "error": {"message": "stub failure"}})
        sys.exit(1)
    # a retry notice is an "error" event that does not end the turn
    out({"type": "error", "message": "Reconnecting... 1/5"})
    answer = "codex stub done (%s)%s" % (sandbox, " resumed" if resumed else "")
    out({"type": "item.completed", "item": {"id": "i2", "type": "agent_message", "text": answer}})
    out({"type": "turn.completed", "usage": {"input_tokens": 30, "cached_input_tokens": 0, "output_tokens": 9}})
