"""boggart_serve -- a minimal client for the HTTP API of `boggart serve`.

One file, the standard library only, so it can be copied into a script or a
CI job. It covers the routes a client starts with: health, prompts, threads
and their turns, and boggart_run over /mcp. Every other route is reachable
through ``request``; docs/openapi.json (or GET /openapi.json on a running
serve) describes them all.

    from boggart_serve import Serve
    s = Serve("http://127.0.0.1:7777")          # token from the environment
    t = s.open_thread(repo="/path/to/repo", title="fix it", prompt="fix the test", run=True)
    s.wait_idle(t["id"], timeout=600)
    print(s.history(t["id"])["items"][-1])

The bearer token is never taken on a command line: pass it in, or set
BOGGART_SERVE_TOKEN, or BOGGART_SERVE_TOKEN_FILE naming a file that holds it.
Every call has a deadline (``timeout``, seconds).
"""

import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

__all__ = ["Serve", "ServeError"]


class ServeError(Exception):
    """A non-2xx answer: .status, .body (decoded JSON when it was JSON)."""

    def __init__(self, status, body):
        msg = body.get("error") if isinstance(body, dict) else body
        super().__init__("HTTP %s: %s" % (status, msg))
        self.status = status
        self.body = body


def _token_from_env():
    tok = os.environ.get("BOGGART_SERVE_TOKEN")
    if tok:
        return tok.strip()
    path = os.environ.get("BOGGART_SERVE_TOKEN_FILE")
    if path:
        with open(path, "r", encoding="utf-8") as f:
            return f.read().strip()
    return None


class Serve:
    def __init__(self, base_url=None, token=None, timeout=30.0):
        self.base_url = (base_url or os.environ.get("BOGGART_SERVE_URL") or "http://127.0.0.1:7777").rstrip("/")
        self.token = token or _token_from_env()
        self.timeout = timeout

    # ---- transport ------------------------------------------------------
    def request(self, method, path, body=None, query=None, timeout=None):
        """Send one request; return the decoded JSON body (or text). Raises
        ServeError on a status of 400 or more."""
        url = self.base_url + path
        if query:
            q = {k: v for k, v in query.items() if v is not None}
            if q:
                url += "?" + urllib.parse.urlencode(q)
        data = None
        headers = {"Accept": "application/json"}
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        if self.token:
            headers["Authorization"] = "Bearer " + self.token
        req = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=timeout or self.timeout) as r:
                return self._decode(r.read())
        except urllib.error.HTTPError as e:
            raise ServeError(e.code, self._decode(e.read())) from None

    @staticmethod
    def _decode(raw):
        text = raw.decode("utf-8", "replace")
        if not text:
            return None
        try:
            return json.loads(text)
        except ValueError:
            return text

    # ---- the serve --------------------------------------------------------
    def health(self):
        return self.request("GET", "/health")

    def routes(self):
        return self.request("GET", "/routes")["routes"]

    def openapi(self):
        return self.request("GET", "/openapi.json")

    def prompt(self, text, sid=None, thread=None, approvals=None):
        """Queue a turn (POST /prompt): {accepted, id}. Watch /events, or use
        a thread and wait_idle, to see it end. A thread that held an older
        prompt answers {accepted, delivery: "queue", item} instead: the turn
        that sends it carries item's id as its `item`."""
        body = {"text": text}
        if sid is not None:
            body["sid"] = sid
        if thread is not None:
            body["thread"] = thread
        if approvals is not None:
            body["approvals"] = approvals
        return self.request("POST", "/prompt", body)

    # ---- threads ----------------------------------------------------------
    def threads(self, view=None, repo=None, state=None, limit=None, q=None):
        return self.request("GET", "/threads", query={"view": view, "repo": repo, "state": state,
                                                      "limit": limit, "q": q})["threads"]

    def open_thread(self, repo=None, **fields):
        """POST /threads: a managed worktree on a new branch. fields are the
        route's (title, base, branch, model, prompt, run, approvals, ...).
        Returns the thread (or {op} for a {pr}/{issue} thread)."""
        body = dict(fields)
        if repo is not None:
            body["repo"] = repo
        res = self.request("POST", "/threads", body)
        return res.get("thread", res) if isinstance(res, dict) else res

    def thread(self, thread_id):
        return self.request("GET", "/threads/" + urllib.parse.quote(thread_id, safe=""))["thread"]

    def thread_prompt(self, thread_id, text, approvals=None, delivery=None):
        body = {"text": text}
        if approvals is not None:
            body["approvals"] = approvals
        if delivery is not None:
            body["delivery"] = delivery
        return self.request("POST", "/threads/%s/prompt" % urllib.parse.quote(thread_id, safe=""), body)

    def history(self, thread_id, before=None, limit=None):
        return self.request("GET", "/threads/%s/history" % urllib.parse.quote(thread_id, safe=""),
                            query={"before": before, "limit": limit})

    def cancel(self, thread_id):
        return self.request("POST", "/threads/%s/cancel" % urllib.parse.quote(thread_id, safe=""), {})

    def wait_idle(self, thread_id, timeout=600.0, poll=0.25):
        """Poll until the thread has no active turn; return the thread.
        Raises TimeoutError past the deadline."""
        deadline = time.monotonic() + timeout
        while True:
            t = self.thread(thread_id)
            if t.get("active_turn") is None:
                return t
            if time.monotonic() >= deadline:
                raise TimeoutError("thread %s still has an active turn after %ss" % (thread_id, timeout))
            time.sleep(poll)

    # ---- MCP --------------------------------------------------------------
    def run(self, prompt, session_id=None, wait_s=None):
        """boggart_run over POST /mcp: the turn's {ok, answer, session_id} when
        it ends within wait_s, else {accepted, job_id, still_running}. The
        serve must allow boggart_run (BOGGART_MCP_ALLOW)."""
        args = {"prompt": prompt}
        if session_id is not None:
            args["session_id"] = session_id
        if wait_s is not None:
            args["wait_s"] = wait_s
        msg = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
               "params": {"name": "boggart_run", "arguments": args}}
        wait = 50 if wait_s is None else wait_s
        res = self.request("POST", "/mcp", msg, timeout=max(self.timeout, wait + 10))
        if "error" in res:
            raise ServeError(200, res["error"])
        result = res["result"]
        if result.get("isError"):
            raise ServeError(200, {"error": result["content"][0]["text"]})
        return result.get("structuredContent", {})
