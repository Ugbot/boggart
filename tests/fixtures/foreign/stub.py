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
