#!/usr/bin/env python3
"""A serve that has run many agents holds no more open files than one that ran a few.

Each agent's turns run on a worker with an HTTP pool of its own, and the pool
was left behind when the worker ended: two descriptors an agent, three when
the model keeps its connection open. tests/worker_http_close.lua covers the
worker; this counts the files of a real serve whose threads each fan out to
three agents, with a stand-in model. Needs lsof or /proc.

    python3 tests/serve_open_files.py BOGGART [ROUNDS [THREADS]]

More rounds make it a soak: it prints files, threads and memory after each.
"""
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
LSOF = shutil.which("lsof") or ("/usr/sbin/lsof" if os.path.exists("/usr/sbin/lsof") else None)
SLACK = 4  # the store may open a second connection to its database


def open_files(pid):
    proc = f"/proc/{pid}/fd"
    if os.path.isdir(proc):
        return len(os.listdir(proc))
    out = subprocess.run([LSOF, "-nP", "-p", str(pid)], capture_output=True, text=True).stdout
    return sum(1 for line in out.splitlines()[1:] if re.match(r"\d", line.split()[3]))


def memory_mb(pid):
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout
    return int(out or 0) // 1024


def until(what, seconds, check):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        got = check()
        if got:
            return got
        time.sleep(0.05)
    raise SystemExit(f"FAIL: waited {seconds} s for {what}")


def spawn(call, name):
    return {"tool_use": {"id": call, "name": "spawn", "input": {"task": f"AGENT-{name} say hello", "name": "helper"}}}


def script(rounds, threads):
    """A route plays its replies once, so each thread has its own; the agents say the same each time."""
    lead = [spawn("toolu_1", "a"), spawn("toolu_2", "b"), spawn("toolu_3", "c"),
            {"await_spawned": {"id": "toolu_w", "timeout_s": 120}}, {"text": "all three are back"}]
    routes = [{"match": f"LEAD-{n}-{i} ", "replies": lead} for n in range(rounds) for i in range(threads)]
    return {"routes": routes + [{"match": "AGENT-", "replies": [{"text": "hello"}], "repeat": True}]}


def main():
    if os.name == "nt" or not (LSOF or os.path.isdir("/proc/self/fd")):
        print("serve_open_files: nothing here lists a program's open files, skipping")
        return 77
    boggart = os.path.abspath(sys.argv[1])
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 4
    threads = int(sys.argv[3]) if len(sys.argv) > 3 else 2
    base = tempfile.mkdtemp(prefix="serve-open-files-")
    home, repo, asked = f"{base}/home", f"{base}/repo", f"{base}/asked.jsonl"
    os.mkdir(home)
    git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "-C", repo]
    subprocess.run(["git", "init", "-q", "-b", "main", repo], check=True)
    subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", "init"], check=True)
    with open(f"{base}/script.json", "w") as f:
        json.dump(script(rounds, threads), f)
    running = []
    try:
        model = subprocess.Popen([sys.executable, "-u", f"{HERE}/fixtures/http/messages_server.py", asked, "900",
                                  f"{base}/script.json"], stdout=subprocess.PIPE, text=True)
        running.append(model)
        url = "http://localhost:" + re.match(r"\d+", model.stdout.readline()).group()
        env = {"PATH": os.environ["PATH"], "LANG": "en_GB.UTF-8", "TMPDIR": base, "HOME": home,
               "BOGGART_HOME": f"{home}/.boggart", "ANTHROPIC_API_KEY": "test-key",
               "ANTHROPIC_BASE_URL": url, "BOGGART_BASE_URL": url}
        for name in ("ASAN_OPTIONS", "TSAN_OPTIONS", "UBSAN_OPTIONS"):
            if name in os.environ:
                env[name] = os.environ[name]
        log = f"{base}/serve.log"
        with open(log, "w") as out:
            serve = subprocess.Popen([boggart, "serve", "--port", "0", "--model", "claude-test-local"],
                                     cwd=base, env=env, stdout=out, stderr=out)
        running.append(serve)

        def up():
            said = open(log).read()
            where, key = re.search(r"serving on (http://\S+)", said), re.search(r"token file: (\S+)", said)
            return where and key and (where[1], open(key[1]).read().strip())
        address, token = until("the serve", 60, up)

        def ask(method, path, body=None):
            r = urllib.request.Request(address + path, method=method,
                                       data=None if body is None else json.dumps(body).encode(),
                                       headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
            with urllib.request.urlopen(r, timeout=60) as answer:
                return json.loads(answer.read() or b"{}")

        counts = []
        for n in range(rounds):
            ids = []
            for i in range(threads):
                title = f"LEAD-{n}-{i} go"
                thread = ask("POST", "/threads", {"repo": repo, "title": title})["thread"]["id"]
                ask("POST", f"/threads/{thread}/prompt", {"text": title})
                ids.append(thread)
            for thread in ids:
                until("a thread to finish", 240, lambda: not ask("GET", f"/threads/{thread}")["thread"].get("active_turn"))
            # a worker closes its files as it goes, which may be just after its turn
            most = counts[0] + SLACK if counts else None
            end = time.monotonic() + 10
            files = open_files(serve.pid)
            while most and files > most and time.monotonic() < end:
                time.sleep(0.2)
                files = open_files(serve.pid)
            counts.append(files)
            print(f"round {n + 1}: {files} open files, {memory_mb(serve.pid)} MB", flush=True)
        with open(asked) as f:
            calls = sum(1 for _ in f)
        want = rounds * threads * (5 + 3)
        if calls != want:
            print(f"FAIL: the model was asked {calls} times, not {want}: the agents did not all run")
            return 1
        if counts[-1] > counts[0] + SLACK:
            print(f"FAIL: {rounds * threads * 3} agents left the serve with {counts[-1] - counts[0]} more open files")
            return 1
        print("serve_open_files: passed")
        return 0
    finally:
        for p in reversed(running):
            p.send_signal(signal.SIGTERM)
        for p in running:
            try:
                p.wait(timeout=30)
            except subprocess.TimeoutExpired:
                p.kill()
        shutil.rmtree(base, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
