-- tests/thread_cli.lua -- `boggart thread` (BMUX-190, docs/thread-cli.md),
-- driven as a user would: the built binary, an isolated HOME and
-- BOGGART_HOME, a scratch repository with a local bare origin and the
-- stand-in Messages API (tests/fixtures/http/messages_server.py).
--
-- Three ways to reach the thread loop, one contract:
--   1. in-process (no serve running): the CLI starts the serve core itself
--   2. a serve on a private unix socket (--socket / BOGGART_SERVE_SOCKET)
--   3. a serve on TCP, found through its token file with no flags at all
-- Checked: usage and exit codes, --json bodies passed through as serve sent
-- them, open with an immediate diff summary, a streamed turn, a parked ask
-- answered by a second CLI call, 409 turn_active, cancel, diff/stat/file,
-- commit (428 without --yes, the Boggart-Thread trailer), push to the bare
-- origin, diff surviving the commit, pr against a fake gh (428 without
-- --yes, the URL printed and stored on the thread, gh's argv), archive,
-- remove, a wrong token (4), an unreachable serve (6), the serve token
-- never sent to a listener on another host (BMUX-228); turns, revert and
-- resume (BMUX-140, BMUX-145).
--
-- Needs BOGGART_TEST_BIN (set by CMake), git, python3, curl and a POSIX shell.
local json = require("json")

local fails, checks = 0, 0
local function ck(ok, msg)
  checks = checks + 1
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
  return ok
end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 600)) end

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has(cmd)
  local p = io.popen("command -v " .. cmd .. " 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix) then
  io.write("thread_cli: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL thread_cli: " .. tool .. " is required and was not found on PATH\n")
    os.exit(1)
  end
end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function sh(cmd) local p = io.popen(cmd .. " 2>&1"); local s = p:read("a"); p:close(); return s end
local function sleep(s) os.execute("sleep " .. s) end

local cwd = (io.popen("pwd"):read("l"))
local root = string.format("/tmp/gd-tcli-%d", math.random(1, 1e8))
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh"); sys.mkdir_p(root .. "/s")
os.execute(string.format("chmod 700 %q %q %q %q", root, root .. "/home", root .. "/bh", root .. "/s"))
local env = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_SOCKET -u BOGGART_SERVE_URL "
  .. "HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 "
  .. "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
  .. "GIT_COMMITTER_EMAIL=t@example.invalid ANTHROPIC_API_KEY=test-key",
  root .. "/home", root .. "/bh")

local origin, repo = root .. "/origin.git", root .. "/repo"
sh("git init -q --bare -b main " .. q(origin))
sh("git init -q -b main " .. q(repo))
local G = "git -C " .. q(repo) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
write_file(repo .. "/a.txt", "one\n")
do   -- a file long enough to have several hunks
  local l = {}
  for i = 1, 40 do l[i] = "l" .. i end
  write_file(repo .. "/big.txt", table.concat(l, "\n") .. "\n")
end
sh(G .. "add -A"); sh(G .. "commit -q -m init")
sh(G .. "remote add origin " .. q(origin)); sh(G .. "push -q -u origin main"); sh(G .. "remote set-head origin main")

write_file(root .. "/script.json", json.encode({
  -- 1. in-process: headless, the write is allowed by BOGGART_HEADLESS_POLICY=allow
  { tool_use = { id = "toolu_a1", name = "write", input = { path = "hello.txt", content = "hi\n" } } },
  { text = "made hello" },
  -- 2. socket serve: the write parks and a second CLI call approves it
  { tool_use = { id = "toolu_b1", name = "write", input = { path = "b.txt", content = "bee\n" } } },
  { text = "made bee" },
  -- 2b. a person at a terminal: one ask settled elsewhere, one answered there
  { tool_use = { id = "toolu_p1", name = "write", input = { path = root .. "/p1.txt", content = "p1\n" } } }, -- outside the worktree: an ask with a reason
  { text = "made p1" },
  { tool_use = { id = "toolu_p2", name = "write", input = { path = "p2.txt", content = "p2\n" } } },
  { text = "made p2" },
  -- 2c. an answer with terminal escapes, one cut in two by the stream
  { drip = { parts = { "safe \27]0;ow", "ned\7text \27[2", "Jdone\27[31m!\n", "tail \27[" }, gap = 0.3 } },
  { hang = true },                -- a turn left running, for 409 turn_active and cancel
}))
local srv = io.popen(string.format("python3 %q %q 1500 %q",
  cwd .. "/tests/fixtures/http/messages_server.py", root .. "/requests.jsonl", root .. "/script.json"), "r")
local mport = tonumber(srv:read("l"))
ck(mport ~= nil, "stand-in server started")
env = env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", mport or 0)

-- cli(args, extra env) -> rc, stdout, stderr. Always run from the repo.
local runs = 0
local function cli(args, extra)
  runs = runs + 1
  local o, e = root .. "/cli" .. runs .. ".out", root .. "/cli" .. runs .. ".err"
  local rc = select(3, os.execute(string.format("cd %q && %s %s %q thread %s >%q 2>%q </dev/null",
    repo, env, extra or "", bin, args, o, e)))
  return rc, read_file(o) or "", read_file(e) or ""
end
local function cli_json(args, extra)
  local rc, out, err = cli("--json " .. args, extra)
  local okj, dec = pcall(json.decode, out)
  return rc, okj and dec or nil, out, err
end
-- Waits and curls are sized for a loaded machine (ctest -j8 beside an outside
-- VM): a 10 s curl or 20 s of polls ran out there with nothing wrong, and a
-- DELETE that checkpoints, removes a worktree and drops refs needs more
-- (BTEST-40). They bound only a failure; a passing run is no slower.
local function wait_for(pred, tries)
  for _ = 1, math.max(tries or 600, 600) do
    local v = pred()
    if v then return v end
    sleep(0.1)
  end
  return nil
end

local pid
local function stop_serve()
  if not pid then return end
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  local waited = 0
  while waited < 80 and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) do sleep(0.1); waited = waited + 1 end
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
  pid = nil
end
local function start_serve(args, log, ready)
  local p = io.popen(string.format("(cd %q && exec %s BOGGART_HEADLESS_POLICY=deny %q serve %s --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, bin, args, log), "r")
  pid = tonumber(p:read("l")); p:close()
  return wait_for(function() return (read_file(log) or ""):match(ready) end, 200)
end

local result_ok, err = xpcall(function()
  local rc, out, e, j
  local LOCAL = "BOGGART_HEADLESS_POLICY=allow"

  -- ---- usage and help -----------------------------------------------------------
  rc, out, e = cli("")
  eq(rc, 2, "no command -> exit 2"); ck(e:find("usage: boggart thread", 1, true), "no command prints usage")
  rc, out = cli("--help")
  eq(rc, 0, "--help -> 0"); ck(out:find("exit codes:", 1, true), "--help documents the exit codes")
  eq((cli("frobnicate")), 2, "unknown command -> 2")
  eq((cli("list --bogus")), 2, "unknown option -> 2")
  eq((cli("show")), 2, "a missing id -> 2")
  ck(sh(string.format("%s %q --help", env, bin)):find("boggart thread <command>", 1, true),
    "boggart --help lists the thread verb")

  -- ---- 1. in-process ----------------------------------------------------------------
  -- BMUX-354: only a turn needs the user's MCP servers; no other verb loads them
  sys.mkdir_p(root .. "/bh/lua")
  local mcp_mark = root .. "/bh/mcp_loaded"
  write_file(root .. "/bh/lua/mcp_servers.lua",
    string.format("local f = io.open(%q, 'w'); if f then f:close() end\n"
      .. "return { { name = 'clitools', command = 'python3', args = { %q } } }\n", mcp_mark, cwd .. "/tests/mock_mcp.py"))
  cli("--help")
  eq(sys.stat(mcp_mark), nil, "--help loads no MCP servers")
  rc, j, out = cli_json("list", LOCAL)
  eq(rc, 0, "in-process list")
  ck(out:find('"threads":[]', 1, true), "--json keeps an empty array as [] [" .. oneline(out) .. "]")
  eq((cli("show t_nosuchthread", LOCAL)), 3, "no such thread -> 3")
  eq((cli("show ../etc", LOCAL)), 2, "an invalid id -> 2")
  rc, j, out, e = cli_json("new --title alpha", LOCAL)
  eq(rc, 0, "in-process new [" .. oneline(e) .. "]")
  local A = j and j.thread or {}
  ck(type(A.id) == "string" and A.id:match("^t_"), "new returns the thread")
  ck(type(A.diff) == "table" and A.diff.files == 0 and A.diff.added == 0, "a new thread has a zero diff at once")
  ck(A.repo == repo or A.repo == "/private" .. repo, "the repo defaults to the cwd [" .. tostring(A.repo) .. "]")
  eq(sys.stat(mcp_mark), nil, "nor do list, show and new")
  rc, out, e = cli("prompt " .. A.id .. " write hello please", LOCAL)
  eq(rc, 0, "in-process prompt [" .. oneline(e) .. "]")
  ck(sys.stat(mcp_mark) ~= nil, "a turn run in this process does")
  ck((read_file(root .. "/requests.jsonl") or ""):find("mcp__clitools__", 1, true), "... and the model is offered their tools")
  os.remove(root .. "/bh/lua/mcp_servers.lua")
  ck(out:find("made hello", 1, true), "the turn's text streams to stdout [" .. oneline(out) .. "]")
  ck(e:find("[tool] write", 1, true), "the tool call is shown on stderr")
  ck(not out:find("»", 1, true), "no REPL tool line in the CLI's stdout")
  ck(read_file(A.cwd .. "/hello.txt") == "hi\n", "the agent wrote in the thread's worktree")
  ck(read_file(repo .. "/hello.txt") == nil, "and not in the source checkout")
  rc, j = cli_json("show " .. A.id, LOCAL)
  ck(rc == 0 and j and type(j.thread.diff) == "table" and j.thread.diff.files == 1,
    "show waits for the in-process diff summary [" .. oneline(j and json.encode(j.thread.diff)) .. "]")
  rc, j = cli_json("diff --stat " .. A.id, LOCAL)
  ck(rc == 0 and j and j.files[1] and j.files[1].path == "hello.txt" and j.patch == nil, "diff --stat")
  rc, out = cli("diff " .. A.id, LOCAL)
  ck(rc == 0 and out:find("+hi", 1, true), "diff prints the patch")
  rc, out = cli("diff " .. A.id .. " --file hello.txt", LOCAL)
  ck(rc == 0 and out:find("+hi", 1, true), "diff --file")
  local err
  require("util").write_file(A.cwd .. "/long.txt", ("a line of text\n"):rep(200))
  rc, out, err = cli("diff " .. A.id .. " --max-bytes 1024", LOCAL)
  os.remove(A.cwd .. "/long.txt")
  ck(rc == 1 and err:find("truncated", 1, true), "a patch that was cut on its way to a pipe is a failure [" .. tostring(rc) .. " " .. oneline(err) .. "]")
  rc, out = cli("history " .. A.id, LOCAL)
  ck(rc == 0 and out:find("> write hello please", 1, true) and out:find("made hello", 1, true), "history")
  eq((cli("prompt " .. A.id .. " x --detach", LOCAL)), 2, "--detach needs a serve -> 2")
  rc, out, e = cli("commit " .. A.id .. " -m 'add hello'", LOCAL)
  eq(rc, 4, "commit without --yes is refused with 428 -> 4 [" .. oneline(e) .. "]")
  ck(e:find("--yes", 1, true), "and says how to confirm")
  rc, j, out, e = cli_json("commit " .. A.id .. " -m 'add hello' --yes", LOCAL)
  ck(rc == 0 and j and j.op and j.op.state == "done", "commit --yes [" .. oneline(out .. e) .. "]")
  local msg = sh("git -C " .. q(A.cwd) .. " log -1 --format=%B")
  ck(msg:find("Boggart-Thread: " .. A.id, 1, true), "the commit carries the trailer")
  rc, j = cli_json("show " .. A.id, LOCAL)
  ck(rc == 0 and j and j.thread.dirty == false and j.thread.diff.files == 1, "after the commit: clean, diff still 1 file")
  eq((cli("commit " .. A.id .. " -m again --yes", LOCAL)), 5, "nothing to commit -> 5")
  rc, j, out, e = cli_json("push " .. A.id .. " --yes", LOCAL)
  ck(rc == 0 and j and j.op.state == "done", "push --yes [" .. oneline(out .. e) .. "]")
  ck(sh("git -C " .. q(origin) .. " branch --list " .. q(A.branch)):find(A.branch, 1, true), "the branch reached origin")
  -- pr: POST /threads/:id/pr against a fake gh (BMUX-233)
  local gh, gh_argv = root .. "/gh.sh", root .. "/gh.argv"
  -- `pr view` answers JSON: a second pr on a linked PR reads its state first
  write_file(gh, "#!/bin/sh\nif [ \"$1 $2\" = 'pr view' ]; then echo '{\"number\":42,"
    .. "\"url\":\"https://github.com/e2e/repo/pull/42\",\"state\":\"OPEN\"}'; exit 0; fi\n"
    .. "printf '%s\\n' \"$@\" > " .. q(gh_argv) .. "\necho https://github.com/e2e/repo/pull/42\n")
  os.execute("chmod 700 " .. q(gh))
  local GH = LOCAL .. " BOGGART_GH=" .. q(gh)
  rc, out, e = cli("pr " .. A.id .. " --title 'add hello'", GH)
  eq(rc, 4, "pr without --yes is refused with 428 -> 4 [" .. oneline(e) .. "]")
  ck(e:find("--yes", 1, true), "and says how to confirm")
  eq(read_file(gh_argv), nil, "gh did not run before the confirmation")
  rc, out, e = cli("pr " .. A.id .. " --title 'add hello' --body - --yes", GH .. " sh -c 'echo the body | exec \"$0\" \"$@\"'")
  eq(rc, 0, "pr --yes [" .. oneline(out .. e) .. "]")
  ck(out:find("opened https://github.com/e2e/repo/pull/42", 1, true), "pr prints the URL [" .. oneline(out) .. "]")
  local argv = read_file(gh_argv) or ""
  ck(argv:find("pr\ncreate\n--head\n" .. A.branch .. "\n--base\nmain\n--title\nadd hello\n--body\nthe body\n", 1, true),
    "gh saw pr create --head/--base/--title/--body (body from stdin) [" .. oneline(argv) .. "]")
  rc, j = cli_json("show " .. A.id, LOCAL)
  ck(rc == 0 and j and j.thread.prs and j.thread.prs[1] and j.thread.prs[1].url == "https://github.com/e2e/repo/pull/42",
    "the PR link is stored on the thread")
  rc, j, out = cli_json("pr " .. A.id .. " --yes", GH)
  ck(rc == 0 and j and j.op and j.op.state == "done" and j.op.result.url == "https://github.com/e2e/repo/pull/42",
    "pr --json gives {api, op} with op.result.url [" .. oneline(out) .. "]")
  -- BMUX-278: `pr open <id>` is the documented alias of `pr <id>`
  rc, j, out = cli_json("pr open " .. A.id .. " --yes", GH)
  ck(rc == 0 and j and j.op and j.op.kind == "pr" and j.op.state == "done"
    and j.op.result.url == "https://github.com/e2e/repo/pull/42", "pr open <id> opens (here: updates) the PR [" .. oneline(out) .. "]")
  rc, out = cli("help", LOCAL)
  ck(out:find("pr [open] <id>", 1, true), "help documents `pr open` [" .. oneline(out):sub(1, 200) .. "]")
  eq((cli("archive " .. A.id, LOCAL)), 0, "archive")
  eq((cli("prompt " .. A.id .. " hi", LOCAL)), 5, "prompting an archived thread -> 5")
  rc, out = cli("list --view archived", LOCAL)
  ck(rc == 0 and out:find(A.id, 1, true), "list --view archived")
  eq((cli("unarchive " .. A.id, LOCAL)), 0, "unarchive")
  -- BMUX-242: a dirty thread's remove names the CLI's flag, not the HTTP query
  write_file(A.cwd .. "/scratch.txt", "dirty\n")
  rc, out, e = cli("remove " .. A.id, LOCAL)
  ck(rc == 5 and e:find("--discard", 1, true) and not e:find("?discard=1", 1, true),
    "remove of a dirty thread says --discard [" .. oneline(e) .. "]")
  rc, j = cli_json("remove " .. A.id .. " --discard", LOCAL)
  ck(rc == 0 and j and j.thread.state == "removed", "remove")
  rc, out = cli("list --view all", LOCAL)
  ck(rc == 0 and out:find("--view removed", 1, true), "list --view all with no live thread points at --view removed [" .. oneline(out) .. "]")
  eq(sys.stat(A.cwd), nil, "the worktree is gone")
  ck(sh("git -C " .. q(repo) .. " branch --list " .. q(A.branch)):find(A.branch, 1, true), "the branch is kept")
  -- BMUX-151 from the CLI: not landed -> 5; gc --dry-run reports; once merged,
  -- cleanup deletes the kept branch of the removed thread
  rc, out, e = cli("cleanup " .. A.id, LOCAL)
  eq(rc, 5, "cleanup of an unmerged thread -> 5 [" .. oneline(e) .. "]")
  rc, out, e = cli("gc --dry-run --older-than 0d", LOCAL)
  ck(rc == 0 and out:find("worktrees: ", 1, true) and out:find("KiB before", 1, true), "gc --dry-run [" .. oneline(out .. e) .. "]")
  sh("git -C " .. q(repo) .. " merge -q --ff-only " .. q(A.branch))
  rc, out, e = cli("gc --older-than 0", LOCAL)
  ck(rc == 0 and out:find("cleaned " .. A.id, 1, true), "gc cleans the removed thread once its branch landed [" .. oneline(out .. e) .. "]")
  ck(not sh("git -C " .. q(repo) .. " branch --list " .. q(A.branch)):find("%S"), "... and deletes the branch")
  eq(sh("ls -A " .. q(root .. "/bh/run") .. " 2>/dev/null"):gsub("%s+", ""), "", "no in-process socket left behind")

  -- ---- 2. a serve on a private unix socket ----------------------------------------------
  local sock = root .. "/s/sock"
  ck(start_serve("--socket " .. q(sock), root .. "/serve1.log", "socket: "), "socket serve up")
  local S = "BOGGART_SERVE_SOCKET=" .. q(sock)
  rc, j, out, e = cli_json("new --title bravo", S)
  eq(rc, 0, "new over the socket [" .. oneline(e) .. "]")
  local B = j and j.thread or {}
  -- the turn parks its write; a second CLI call answers it
  local bg = io.popen(string.format("cd %q && %s %s %q thread --json prompt %s 'write bee' >%q 2>%q </dev/null; echo $? >%q",
    repo, env, S, bin, B.id, root .. "/bg.out", root .. "/bg.err", root .. "/bg.rc"), "r")
  local asks = wait_for(function()
    local r2, j2 = cli_json("approvals " .. B.id, S)
    return r2 == 0 and j2 and #(j2.approvals or {}) == 1 and j2.approvals
  end, 150)
  ck(asks, "the write parked as an approval ask")
  if asks then
    rc, out = cli("approve " .. B.id, S)
    ck(rc == 0 and out:find(asks[1].request_id .. " approve", 1, true), "approve the only pending ask")
  end
  bg:read("a"); bg:close()
  eq((read_file(root .. "/bg.rc") or ""):gsub("%s+", ""), "0", "the streamed prompt exits 0 [" .. oneline(read_file(root .. "/bg.err")) .. "]")
  local lines, last = 0, nil
  for line in (read_file(root .. "/bg.out") or ""):gmatch("[^\n]+") do
    local okj, d = pcall(json.decode, line)
    ck(okj, "every --json prompt line is JSON")
    lines = lines + 1; last = okj and d or last
  end
  ck(lines > 3 and last and last.type == "result" and last.turn.state == "done", "the last line is the turn result")
  ck((read_file(root .. "/bg.out") or ""):find('"event":"permission:ask"', 1, true), "the ask is in the event lines")
  ck(not (read_file(root .. "/bg.out") or ""):find("control:GET", 1, true), "the CLI's own requests are not thread events")
  ck(read_file(B.cwd .. "/b.txt") == "bee\n", "the approved write happened")
  -- 2b. a person at a terminal (BMUX-231): the prompt is on a pty. Its first
  -- ask is approved by another CLI call: the prompt goes away and the turn
  -- ends with nothing typed. The second is answered there.
  write_file(root .. "/at_tty.py", [[
import os, pty, select, signal, subprocess, sys, time
mark, answer, argv = sys.argv[1], sys.argv[2], sys.argv[3:]
master, slave = pty.openpty()
p = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
os.close(slave)
buf, asked, end = b"", False, time.time() + 150
while time.time() < end:
    if select.select([master], [], [], 0.2)[0]:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        if not asked and b"approve? [y/N]" in buf:
            asked = True
            open(mark, "w").write("asked")
            if answer:
                os.write(master, answer.encode() + b"\n")
    elif p.poll() is not None:
        break
try:
    rc = p.wait(20)
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    rc = 99
sys.stdout.write(buf.decode("utf-8", "replace") + "\n::%d\n" % rc)
]])
  rc, j = cli_json("new --title person", S)
  local Pt = j and j.thread or {}
  local function at_tty(n, answer, text)
    return io.popen(string.format("cd %q && %s %s python3 %q %q %q %q thread prompt %s %s 2>&1 </dev/null", repo, env, S,
      root .. "/at_tty.py", root .. "/asked" .. n, answer, bin, tostring(Pt.id), q(text)), "r")
  end
  local tty = at_tty(1, "", "write p1")
  ck(wait_for(function() return read_file(root .. "/asked1") end), "the terminal shows the approval prompt")
  rc, j = cli_json("approvals " .. tostring(Pt.id), S)
  local ask = rc == 0 and j and j.approvals and j.approvals[1] or {}
  ck(type(ask.why) == "string" and ask.why ~= "", "approvals --json carries why the ask was raised (BMUX-259) ["
    .. oneline(json.encode(ask)) .. "]")
  rc, out = cli("approvals " .. tostring(Pt.id), S)
  ck(rc == 0 and out:find("why: " .. tostring(ask.why), 1, true), "and so does the table [" .. oneline(out) .. "]")
  local arg
  for k, v in pairs(type(ask.args) == "table" and ask.args or {}) do if type(v) == "string" then arg = k .. ": " .. v:sub(1, 20) end end
  ck(arg and (out:find(arg, 1, true) or type(ask.diff) == "table"), "...with the call's arguments [" .. oneline(out) .. "]")
  eq((cli("approve " .. tostring(Pt.id), S)), 0, "approve it from another shell")
  local seen = tty:read("a"); tty:close()
  ck(seen:find("::0\n", 1, true), "the prompt ended by itself and the turn went on [" .. oneline(seen) .. "]")
  ck(seen:find("settled elsewhere", 1, true) and seen:find("made p1", 1, true), "it says the ask was settled elsewhere")
  tty = at_tty(2, "y", "write p2")
  seen = tty:read("a"); tty:close()
  ck(seen:find("::0\n", 1, true) and seen:find("made p2", 1, true), "a typed y approves [" .. oneline(seen) .. "]")
  eq(read_file(tostring(Pt.cwd) .. "/p2.txt"), "p2\n", "and the write happened")
  -- a title a model or a repository wrote reaches the terminal clean (BMUX-287)
  rc, j = cli_json("new --title " .. q("evil\27]0;owned\7\27[2Jtitle"), S)
  local Ev = j and j.thread and j.thread.id or "?"
  for _, args in ipairs({ "list", "show " .. Ev }) do
    rc, out = cli(args, S)
    ck(rc == 0 and out:find("eviltitle", 1, true) and not out:find("[\27\7]"), args .. " prints a clean title [" .. oneline(out) .. "]")
  end
  -- and so does the answer itself, also when an escape spans two deltas
  rc, out = cli("prompt " .. tostring(Pt.id) .. " escapes", S)
  ck(rc == 0 and out:find("safe text done!\ntail", 1, true) and not out:find("[\27\7]") and not out:find("owned", 1, true),
    "a streamed answer is printed without escapes [" .. string.format("%q", out) .. "]")
  rc, out = cli("history " .. tostring(Pt.id), S)
  ck(rc == 0 and out:find("safe text done!", 1, true) and not out:find("[\27\7]"), "history too [" .. oneline(out) .. "]")
  rc, j = cli_json("history " .. tostring(Pt.id), S)
  ck(json.encode(j or {}):find("owned", 1, true), "--json keeps what the model wrote")
  -- a patch is a terminal's text only on a terminal: a pipe gets git's bytes
  write_file(tostring(Pt.cwd) .. "/esc.txt", "crlf\r\n\27[31mred\n")
  rc, out = cli("diff " .. tostring(Pt.id), S)
  ck(rc == 0 and out:find("+crlf\r\n+\27[31mred", 1, true), "a piped patch keeps its bytes [" .. string.format("%q", out) .. "]")
  local dtty = io.popen(string.format("cd %q && %s %s python3 %q %q '' %q thread diff %s 2>&1 </dev/null", repo, env, S,
    root .. "/at_tty.py", root .. "/asked3", bin, tostring(Pt.id)), "r")
  out = dtty:read("a"); dtty:close()
  ck(out:find("+red", 1, true) and not out:find("\27", 1, true), "on a terminal it has no escapes [" .. string.format("%q", out) .. "]")
  -- discard --hunk names a hunk by number: an edit made after the person read
  -- the diff must not put another hunk in its place (BMUX-348)
  rc, j = cli_json("new --title hunks", S)
  local Hk = j and j.thread or {}
  local function edit(edits)
    local t = {}
    for i = 1, 40 do t[i] = edits[i] or ("l" .. i) end
    write_file(tostring(Hk.cwd) .. "/big.txt", table.concat(t, "\n") .. "\n")
    return table.concat(t, "\n") .. "\n"
  end
  local function discard(args) return cli("discard " .. tostring(Hk.id) .. " " .. args, S) end
  edit({ [30] = "THIRTY" })
  rc, out, e = discard("--hunk big.txt:1")
  eq(rc, 4, "a hunk without a yes is refused [" .. oneline(e) .. "]")
  ck(e:find("+THIRTY", 1, true), "... showing the hunk [" .. oneline(e) .. "]")
  local pin = e:match("%-%-hunk '?(big%.txt:1@%x+)")
  ck(pin ~= nil, "... and the spec that names just that hunk [" .. oneline(e) .. "]")
  local kept = edit({ [3] = "THREE", [30] = "THIRTY" })
  rc, out, e = discard("--yes --hunk " .. tostring(pin))
  eq(rc, 5, "the hunk edited since is not discarded -> 5 [" .. oneline(out .. e) .. "]")
  ck(e:find("hunk_changed", 1, true), "... hunk_changed [" .. oneline(e) .. "]")
  eq(read_file(tostring(Hk.cwd) .. "/big.txt"), kept, "... and nothing moved")
  rc, out, e = discard("--yes --hunk big.txt:7")
  ck(rc ~= 0 and e:find("no hunk 7", 1, true), "a hunk that is not there [" .. oneline(e) .. "]")
  -- on a terminal: the edit lands while the question is open
  write_file(root .. "/at_confirm.py", [[
import os, pty, select, signal, subprocess, sys, time
mark, argv = sys.argv[1], sys.argv[2:]
master, slave = pty.openpty()
p = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
os.close(slave)
buf, asked, said, end = b"", False, False, time.time() + 150
while time.time() < end:
    if select.select([master], [], [], 0.2)[0]:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
    elif p.poll() is not None:
        break
    if not asked and b"confirm? [y/N]" in buf:
        asked = True
        open(mark, "w").write("asked")
    if asked and not said and os.path.exists(mark + ".go"):
        said = True
        os.write(master, b"y\n")
if p.poll() is None and time.time() >= end:
    os.killpg(p.pid, signal.SIGKILL)
sys.stdout.write(buf.decode("utf-8", "replace") + "\n::%d\n" % p.wait())
]])
  local dt = io.popen(string.format("cd %q && %s %s python3 %q %q %q thread discard %s --hunk big.txt:1 2>&1 </dev/null", repo, env,
    S, root .. "/at_confirm.py", root .. "/asked4", bin, tostring(Hk.id)), "r")
  ck(wait_for(function() return read_file(root .. "/asked4") end), "the discard asks on a terminal")
  kept = edit({ [1] = "ONE", [15] = "FIFTEEN", [30] = "THIRTY" })
  write_file(root .. "/asked4.go", "y")
  out = dt:read("a"); dt:close()
  ck(out:find("+THREE", 1, true) and out:find("hunk_changed", 1, true), "it showed one hunk and refuses another [" .. oneline(out) .. "]")
  eq(read_file(tostring(Hk.cwd) .. "/big.txt"), kept, "... and nothing moved")
  -- turn N's own numbering, and a plain number with nothing edited meanwhile
  rc, out, e = discard("--yes --to turn:0 --hunk big.txt:1")
  eq(rc, 0, "--to turn:0 --hunk discards the hunk it read [" .. oneline(out .. e) .. "]")

  -- the cleaner: whatever the cut, the pieces read as the whole does
  local src = require("threadsource")
  local evil = "a\27[31mb\27]8;;http://x\27\\c\27]0;t\7d\xC2\x9Be\xE2\x80\xAEf\27Pq\27\\g\xC3\xA9\r\nh"
  local cut_ok = true
  for a = 0, #evil do
    for b = a, #evil do
      local f = src.cleaner()
      if f(evil:sub(1, a)) .. f(evil:sub(a + 1, b)) .. f(evil:sub(b + 1)) .. f() ~= src.clean(evil) then cut_ok = false end
    end
  end
  ck(cut_ok, "the stream cleaner agrees with clean() at every cut")
  local f = src.cleaner()
  ck(#(f("x\27]" .. ("y"):rep(10000)) .. f("z")) > 10000, "a sequence that never ends is not held for good")
  -- the events of a replay frame are printed as serve wrote them (BMUX-231)
  local items = require("threadcli").raw_items(
    '{"type":"replay","gap":{"events":[9]},"n":"a],\\"b","events":[{"a":[],"s":"x,]}\\\\"}, {"b":{"events":[1,2]}}],"z":[3]}', "events")
  eq(#items, 2, "raw_items: both events")
  eq(items[1], '{"a":[],"s":"x,]}\\\\"}', "raw_items: [] stays []"); eq(items[2], '{"b":{"events":[1,2]}}', "raw_items: nested")
  eq(#require("threadcli").raw_items('{"type":"replay","events":[]}', "events"), 0, "raw_items: none")
  -- one active turn per thread
  rc, out = cli("prompt " .. B.id .. " hang now --detach", S)
  eq(rc, 0, "--detach returns once accepted")
  ck(wait_for(function() local r2, j2 = cli_json("show " .. B.id, S); return r2 == 0 and j2.thread.active_turn ~= json.null end),
    "the detached turn is active")
  eq((cli("prompt " .. B.id .. " another", S)), 5, "a second prompt -> 409 -> 5")
  rc, j = cli_json("cancel " .. B.id, S)
  ck(rc == 0 and j and j.accepted == true, "cancel")
  ck(wait_for(function() local r2, j2 = cli_json("show " .. B.id, S); return r2 == 0 and j2.thread.active_turn == json.null end, 150),
    "the cancelled turn ends")
  eq((cli("cancel " .. B.id, S)), 5, "nothing to cancel -> 5")
  stop_serve()
  eq((cli("list", S)), 6, "a configured socket nobody serves -> 6")

  -- ---- 3. a TCP serve found by its token file ----------------------------------------------
  local log2 = root .. "/serve2.log"
  ck(start_serve("--port 0", log2, "token file: "), "TCP serve up")
  local port = (read_file(log2) or ""):match("serving on http://127%.0%.0%.1:(%d+)")
  rc, out = cli("list")
  ck(rc == 0 and out:find(B.id, 1, true), "no flags: the CLI finds the running serve [" .. oneline(out) .. "]")
  eq((cli("list --url http://127.0.0.1:" .. tostring(port) .. " --token wrong")), 4, "a wrong token -> 4")
  rc, out = cli("list --url http://127.0.0.1:" .. tostring(port))
  ck(rc == 0 and out:find(B.id, 1, true), "--url reads the token file")
  eq((cli("list --url http://127.0.0.1:1")), 6, "an unreachable --url -> 6")
  -- BMUX-228: the token file names the host it was written for, and its
  -- token goes only to that listener (host AND port), never elsewhere.
  local hf = read_file(root .. "/bh/serve/" .. tostring(port) .. ".host") or ""
  eq(hf, "127.0.0.1\n", "<port>.host beside the token file records the bound host")
  rc, out = cli("list --url http://localhost:" .. tostring(port))
  ck(rc == 0 and out:find(B.id, 1, true), "--url http://localhost:PORT is the same listener and gets the token")
  -- a listener on [::1] at the serve's port is another listener: no token
  local hdrs = root .. "/v6.headers"
  local v6 = io.popen(string.format("python3 -c %s %d %q 2>&1", q([[
import socket, sys
s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("::1", int(sys.argv[1]))); s.listen(1)
except OSError as e:
    print("nobind", e, flush=True); sys.exit(0)
print("ready", flush=True)
s.settimeout(20)
for _ in range(2):  # GET /health, then GET /threads
    try:
        c, _ = s.accept()
    except OSError:
        break
    s.settimeout(3)
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = c.recv(4096)
        if not chunk: break
        data += chunk
    open(sys.argv[2], "ab").write(data)
    body = b'{"ok":true,"api":"threads/1","threads":[]}'
    c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
    c.close()
]]), tonumber(port) or 0, hdrs), "r")
  local first = v6:read("l") or ""
  if first == "ready" then
    rc = cli("list --url http://[::1]:" .. tostring(port))
    v6:read("a"); v6:close()
    local h = read_file(hdrs) or ""
    ck(h:find("GET /health", 1, true) and h:find("GET /threads", 1, true), "the [::1] listener got the requests [" .. oneline(h) .. "]")
    eq(rc, 0, "the CLI talked to the [::1] listener")
    ck(not h:lower():find("authorization", 1, true), "and no Authorization header: the local token stays home")
  else
    v6:close()
    io.write("  note: [::1] listener unavailable (" .. first .. "); host-alias check skipped\n")
  end
  local tc = require("threadcli")
  ck(tc.token_file_matches("127.0.0.1", "127.0.0.1"), "token file: same loopback host")
  ck(tc.token_file_matches("127.0.0.1", nil), "token file: an old file goes to 127.0.0.1 only")
  ck(not tc.token_file_matches("::1", nil), "token file: an old file never goes to ::1")
  ck(not tc.token_file_matches("::1", "127.0.0.1"), "token file: ::1 is not the 127.0.0.1 listener")
  ck(tc.token_file_matches("127.0.0.1", "0.0.0.0"), "token file: a wildcard bind is reached on loopback")
  ck(not tc.token_file_matches("192.168.1.20", "0.0.0.0"), "token file: never to a non-loopback host")
  ck(not tc.token_file_matches("10.0.0.5", "10.0.0.5"), "token file: not even the non-loopback host it is bound to")
  ck(not tc.token_file_matches("example.com", nil), "token file: never to a name")
  -- BMUX-242: a server that answers 401 with no Content-Length (not a serve:
  -- a proxy, another service) is reported as refused (4), not unreachable (6)
  do
    write_file(root .. "/u401.py", [[
import os, socket, sys
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(4)
print(s.getsockname()[1], os.getpid(), flush=True)
s.settimeout(30)
for _ in range(4):
    try:
        c, _ = s.accept()
    except Exception:
        break
    c.settimeout(5)
    try:
        c.recv(65536)
        c.sendall(b"HTTP/1.1 401 Unauthorized\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nno entry")
    except Exception:
        pass
    c.close()
]])
    local u = io.popen("python3 " .. q(root .. "/u401.py"), "r")
    local uline = u:read("l") or ""
    local uport, upid = uline:match("^(%d+) (%d+)$")
    uport, upid = tonumber(uport), tonumber(upid)
    rc, out, e = cli("--url http://127.0.0.1:" .. tostring(uport) .. " --token wrong list")
    ck(rc == 4 and e:find("unauthorized", 1, true) and not e:find("invalid response length", 1, true),
      "a 401 with no Content-Length -> 4, unauthorized [" .. oneline(e) .. "]")
    -- stop it now: closing the pipe waits for it to exit, and it would sit
    -- out its 30 s accept timeout first, half this suite's run time (and
    -- past ctest's limit once a loaded machine stretched the rest)
    if upid then os.execute(string.format("kill %d 2>/dev/null", upid)) end
    pcall(function() u:close() end)
  end
  eq((cli("list --local --socket /tmp/x")), 2, "--local with --socket -> 2")
  -- turns, revert, resume (BMUX-140, BMUX-145): B has turn 1 (b.txt) and
  -- turn 2 (cancelled, no change)
  rc, j = cli_json("turns " .. B.id)
  ck(rc == 0 and j and #(j.turns or {}) == 3 and j.turns[1].n == 0, "turns lists 0..2 [" .. oneline(j and json.encode(j)) .. "]")
  rc, out = cli("turns " .. B.id)
  ck(rc == 0 and out:find("start", 1, true), "turns in text")
  eq((cli("revert " .. B.id)), 2, "revert without --turn -> 2")
  eq((cli("revert " .. B.id .. " --turn 9 --yes")), 3, "revert to an unknown turn -> 3")
  -- BMUX-242: no terminal and no --yes: refused (4), nothing reverted
  rc, out, e = cli("revert " .. B.id .. " --turn 0")
  ck(rc == 4 and e:find("--yes", 1, true), "revert with no terminal and no --yes -> 4 [" .. oneline(out .. e) .. "]")
  rc, j = cli_json("turns " .. B.id)
  ck(rc == 0 and j and #(j.turns or {}) == 3, "and nothing was reverted")
  -- off a terminal (stdin is not a TTY here) revert needs --yes, as commit
  -- and push do: an agent calling the CLI cannot drop work by itself (BMUX-237)
  local b_before = read_file(B.cwd .. "/b.txt")
  rc, out, e = cli("revert " .. B.id .. " --turn 0 --force")
  eq(rc, 4, "revert without --yes off a terminal is refused with 428 -> 4 [" .. oneline(out .. e) .. "]")
  ck(e:find("--yes", 1, true), "and says how to confirm")
  ck(b_before ~= nil and read_file(B.cwd .. "/b.txt") == b_before, "and nothing moved")
  rc, out, e = cli("revert " .. B.id .. " --turn 0 --yes")
  ck(rc == 0 and out:find("reverted " .. B.id .. " to turn 0", 1, true), "revert --turn 0 --yes [" .. oneline(out .. e) .. "]")
  ck(e:find("pre-revert", 1, true), "it names the pre-revert ref")
  eq(read_file(B.cwd .. "/b.txt"), nil, "the turn's file is gone")
  rc, out = cli("history " .. B.id)
  ck(rc == 0 and not out:find("write bee", 1, true), "and so is its conversation [" .. oneline(out) .. "]")
  rc, j = cli_json("turns " .. B.id)
  ck(rc == 0 and j and #(j.turns or {}) == 1, "only turn 0 is left")
  rc, out = cli("resume " .. B.id)
  ck(rc == 0 and out:find("resumed " .. B.id, 1, true), "resume [" .. oneline(out) .. "]")
  stop_serve()
  eq(sys.stat(root .. "/bh/serve/" .. tostring(port) .. ".host"), nil, "the host file is removed on stop")
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write(string.format("ok  thread_cli: %d checks: boggart thread in-process, over a socket and over TCP\n", checks))
  os.exit(0)
end
io.write(string.format("FAIL thread_cli: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
