#!/usr/bin/env python3
# A stand-in for an MCP-served tracker (the tracker_<noun> tool family:
# tracker_project, tracker_task, tracker_status, tracker_criteria,
# tracker_deps, tracker_query, ...) for the `mcp` tracker backend's tests.
# Stdio, newline-delimited JSON-RPC, the handshake protocol generation.
#
# It answers from a fixed fixture in the shapes such a server prints:
# tracker_query renders markdown tables (with a "*Rows a-b of N*" footer when
# it pages), project list a bullet list, criteria list checkbox lines. The
# fixture deliberately has a cell holding a '|' (escaped as '\|') and a
# description with a newline in it, since a table parser that splits on every
# bar or every line gets exactly those wrong.
#
# --trace FILE appends {"tool", "arguments"} for every tools/call, so a test
# can tell "the server never saw the call" from "the call failed".
import sys, json, argparse

TOOL_NAMES = ["tracker_project", "tracker_task", "tracker_status", "tracker_criteria",
              "tracker_tag", "tracker_commits", "tracker_deps", "tracker_issue", "tracker_query"]

PROJECTS = [
    {"key": "MOCK", "name": "Mock project", "next": "MOCK-6"},
    {"key": "SIDE", "name": "Side project", "next": "SIDE-2"},
]

# key, project, parent, kind, status, priority, title, description, tags
TASKS = [
    ("MOCK-1", "MOCK", "", "epic", "open", 2, "Epic | with a bar", "The epic.\nSecond line of it.", ""),
    ("MOCK-2", "MOCK", "MOCK-1", "story", "in_progress", 1, "First story", "Doing it.", "alpha"),
    ("MOCK-3", "MOCK", "MOCK-1", "story", "open", 2, "Second story", "Waits on MOCK-2.", ""),
    ("MOCK-4", "MOCK", "MOCK-2", "task", "done", 3, "A finished task", "", "alpha, beta"),
    ("MOCK-5", "MOCK", "", "task", "open", 3, "A loose task", "", ""),
    ("SIDE-1", "SIDE", "", "task", "open", 3, "Side work", "", ""),
]
DEPS = [("MOCK-3", "MOCK-2")]
CRITERIA = {"MOCK-2": [(11, "it works", "pass"), (12, "it is fast", "")]}

args = None


def esc(v):
    return str(v).replace("|", "\\|")


def table(title, cols, rows, total=None, offset=0):
    out = ["**" + title + "**", "", "| " + " | ".join(cols) + " |",
           "| " + " | ".join("---" for _ in cols) + " |"]
    for r in rows:
        out.append("| " + " | ".join(esc(r.get(c, "")) for c in cols) + " |")
    if total is not None and total > len(rows):
        out.append("")
        out.append("*Rows %d-%d of %d*" % (offset + 1, offset + len(rows), total))
    return "\n".join(out)


def task_dict(t):
    key, proj, parent, kind, status, prio, title, desc, tags = t
    crit = CRITERIA.get(key, [])
    depth = 0
    p = parent
    while p:
        depth += 1
        p = next((x[2] for x in TASKS if x[0] == p), "")
    return {"key": key, "project": proj, "parent": parent, "depth": depth, "kind": kind, "status": status,
            "priority": prio, "title": title, "description": desc,
            "n_children": sum(1 for x in TASKS if x[2] == key), "n_criteria": len(crit),
            "n_passed": sum(1 for c in crit if c[2] == "pass"), "tags": tags,
            "created_at": "2026-01-01T00:00:00+00:00", "updated_at": "2026-01-01T00:00:00+00:00"}


def query(a):
    view = a.get("view") or "tasks"
    proj = a.get("project")
    limit = min(int(a.get("limit") or 50), 200)
    offset = int(a.get("offset") or 0)
    if view == "tasks":
        rows = [task_dict(t) for t in TASKS if (not proj or t[1] == proj)
                and (not a.get("status") or t[4] == a.get("status"))]
        page = rows[offset:offset + limit]
        cols = ["key", "project", "parent", "depth", "kind", "status", "priority", "title", "description",
                "n_children", "n_criteria", "n_passed", "tags", "created_at", "updated_at"]
        return table("Tracker tasks" + (", " + proj if proj else ""), cols, page, len(rows), offset)
    if view == "deps":
        rows = [{"task": d[0], "depends_on": d[1],
                 "depends_on_status": next(t[4] for t in TASKS if t[0] == d[1]), "created_at": ""}
                for d in DEPS if not proj or d[0].startswith(proj + "-")]
        return table("Tracker deps", ["task", "depends_on", "depends_on_status", "created_at"], rows)
    if view == "rollup":
        agg = {}
        for t in TASKS:
            if proj and t[1] != proj:
                continue
            r = agg.setdefault((t[1], t[3]), {"project": t[1], "kind": t[3], "total": 0, "open": 0,
                                              "in_progress": 0, "blocked": 0, "done": 0, "cancelled": 0,
                                              "criteria": 0, "criteria_passed": 0})
            r["total"] += 1
            r[t[4]] = r.get(t[4], 0) + 1
        cols = ["project", "kind", "total", "open", "in_progress", "blocked", "done", "cancelled",
                "criteria", "criteria_passed"]
        return table("Tracker rollup", cols, [agg[k] for k in sorted(agg)])
    return "Error: unknown view " + view


def call(name, a):
    if name == "tracker_query":
        return query(a)
    action = a.get("action")
    if name == "tracker_project" and action == "list":
        return "**Projects (%d):**\n" % len(PROJECTS) + "\n".join(
            "- **%s** %s (policy=advisory, next=%s)" % (p["key"], p["name"], p["next"]) for p in PROJECTS)
    if name == "tracker_criteria" and action == "list":
        key = a.get("key")
        rows = CRITERIA.get(key, [])
        return "**Criteria on `%s` (%d):**\n" % (key, len(rows)) + "\n".join(
            "- [%s] #%d %s" % ("x" if r[2] == "pass" else ("!" if r[2] == "fail" else " "), r[0], r[1])
            for r in rows)
    if name == "tracker_task" and action == "create":
        return "Created `MOCK-6` [%s/open] P3 %s" % (a.get("kind") or "task", a.get("title"))
    if name == "tracker_task" and action == "get":
        return "**%s**: (mock card)" % a.get("key")
    if name == "tracker_task" and action == "breakdown":
        return "Broke down into %d: %s" % (len(a.get("subtasks") or []), json.dumps(a.get("subtasks")))
    if name == "tracker_status":
        return "Status `%s` -> %s" % (a.get("key"), a.get("status"))
    return "Error: mock has no %s %s" % (name, action)


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def main():
    global args
    ap = argparse.ArgumentParser()
    ap.add_argument("--trace")
    args = ap.parse_args()
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        mid, method = msg.get("id"), msg.get("method")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": "2025-11-25", "capabilities": {"tools": {}},
                "serverInfo": {"name": "mock-tracker", "version": "0.1"}}})
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": mid, "result": {"tools": [
                {"name": n, "description": "mock " + n,
                 "inputSchema": {"type": "object", "properties": {}}} for n in TOOL_NAMES]}})
        elif method == "tools/call":
            p = msg.get("params") or {}
            name, a = p.get("name"), p.get("arguments") or {}
            if args.trace:
                with open(args.trace, "a") as fh:
                    fh.write(json.dumps({"tool": name, "arguments": a}) + "\n")
            text = call(name, a)
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "content": [{"type": "text", "text": text}], "isError": text.startswith("Error:")}})
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "method not found"}})


if __name__ == "__main__":
    main()
