-- tests/thread_cli_modes.lua -- `boggart thread` mode, plan, accept, reject,
-- questions and answer (BMUX-194, BMUX-195, BMUX-197), driven as a user
-- would: the built binary, an isolated HOME and BOGGART_HOME, a TCP serve
-- found through its token file, a scratch repository and the stand-in
-- Messages API (tests/fixtures/http/messages_server.py).
--
-- Needs BOGGART_TEST_BIN (set by CMake), git, python3, curl and a POSIX shell.
local json = require("json")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 600)) end

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has(cmd)
  local p = io.popen("command -v " .. cmd .. " 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix) then
  io.write("thread_cli_modes: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL thread_cli_modes: " .. tool .. " is required and was not found on PATH\n")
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
-- the scratch root under TMPDIR, and every process this test starts, are
-- gone at the end, pass, fail or killed (BMUX-256)
local SG = dofile("tests/scratch_guard.lua")("tclm")
local root = SG.root
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q", root .. "/home", root .. "/bh"))
local env = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_SOCKET -u BOGGART_SERVE_URL "
  .. "-u BOGGART_HEADLESS_POLICY HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 "
  .. "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
  .. "GIT_COMMITTER_EMAIL=t@example.invalid ANTHROPIC_API_KEY=test-key BOGGART_PERM_MODE=smart",
  root .. "/home", root .. "/bh")

local repo = root .. "/repo"
sh("git init -q -b main " .. q(repo))
write_file(repo .. "/a.txt", "one\n")
sh("git -C " .. q(repo) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false add -A")
sh("git -C " .. q(repo) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m init")

write_file(root .. "/script.json", json.encode({
  { text = "PLAN:\n1. write p.txt saying planned" },                                   -- plan turn
  { tool_use = { id = "toolu_x1", name = "write", input = { path = "p.txt", content = "planned\n" } } },
  { text = "done" },                                                                    -- accepted plan
  { tool_use = { id = "toolu_q1", name = "choose", input = { prompt = "Which colour?",
    options = { { label = "red" }, { label = "blue" } } } } },
  { text = "blue it is" },
}))
local srv = io.popen(string.format("python3 %q %q 170 %q",
  cwd .. "/tests/fixtures/http/messages_server.py", root .. "/requests.jsonl", root .. "/script.json"), "r")
local mport = tonumber(srv:read("l"))
ck(mport ~= nil, "stand-in server started")
env = env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", mport or 0)

local runs = 0
local function cli(args)
  runs = runs + 1
  local o, e = root .. "/cli" .. runs .. ".out", root .. "/cli" .. runs .. ".err"
  local rc = select(3, os.execute(string.format("cd %q && %s %q thread %s >%q 2>%q </dev/null",
    repo, env, bin, args, o, e)))
  return rc, read_file(o) or "", read_file(e) or ""
end
local function wait_for(pred, tries)
  for _ = 1, tries or 100 do
    local v = pred()
    if v then return v end
    sleep(0.1)
  end
  return nil
end

local pid
local log = root .. "/serve.log"
local function stop_serve()
  if not pid then return end
  SG.stop(pid)
  pid = nil
end

local result_ok, err = xpcall(function()
  local p = io.popen(string.format("(cd %q && exec %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, bin, log), "r")
  pid = SG.track(p:read("l")); p:close()
  ck(wait_for(function() return (read_file(log) or ""):match("token file: ") end, 200), "serve up [" .. oneline(read_file(log)) .. "]")

  local rc, out, e = cli("new --title modes --mode bogus")
  eq(rc, 2, "new with an unknown mode -> exit 2")
  rc, out, e = cli("new --title modes --mode edits")
  eq(rc, 0, "new --mode edits [" .. oneline(e) .. "]")
  local id = out:match("(t_[2-7a-z]+)")
  ck(id ~= nil, "new prints the id")
  rc, out = cli("mode " .. id)
  eq(out, "edits\n", "mode shows edits")
  eq((cli("mode " .. id .. " bogus")), 2, "an unknown mode -> exit 2")
  rc, out = cli("show " .. id)
  ck(out:find("mode%s+edits"), "show prints the mode")
  eq((cli("reject " .. id)), 5, "reject with no plan -> exit 5 (409)")
  eq((cli("answer " .. id .. " a")), 3, "answer with no open question -> exit 3 (404)")

  -- plan, then accept
  rc, out, e = cli("plan " .. id .. " plan the p file")
  eq(rc, 0, "plan turn [" .. oneline(e) .. "]")
  ck(out:find("1. write p.txt saying planned", 1, true), "plan prints the plan")
  ck(e:find("boggart thread accept " .. id, 1, true), "plan says how to accept it")
  rc, out = cli("mode " .. id)
  eq(out, "plan\n", "the thread is in plan mode")
  rc, out = cli("plan " .. id)
  ck(rc == 0 and out:find("write p.txt", 1, true), "plan with no text prints the newest plan")
  rc, out, e = cli("accept " .. id)
  eq(rc, 0, "accept runs the plan [" .. oneline(e) .. "]")
  ck(e:find("plan accepted; mode edits", 1, true), "accept says the mode it went back to")
  rc, out = cli("show " .. id)
  local cwdt = out:match("worktree%s+(%S+)")
  eq(read_file((cwdt or "") .. "/p.txt"), "planned\n", "the accepted plan wrote p.txt in edits mode")
  rc, out = cli("mode " .. id)
  eq(out, "edits\n", "back in edits")
  rc, out = cli("mode " .. id .. " process")
  ck(rc == 0 and out:find("^serve %(smart%)"), "mode process follows the serve (" .. oneline(out) .. ")")

  -- a question answered by a second CLI call
  local bo, be, brc = root .. "/bg.out", root .. "/bg.err", root .. "/bg.rc"
  local bgp = io.popen(string.format("(cd %q && %s %q thread prompt %s ask me >%q 2>%q </dev/null; echo $? >%q) "
    .. ">/dev/null 2>&1 & echo $!", repo, env, bin, id, bo, be, brc), "r")
  SG.track(bgp:read("l")); bgp:close()
  local listed = wait_for(function()
    local _, o2 = cli("questions " .. id)
    return o2:find("Which colour?", 1, true) and o2
  end, 200)
  ck(listed and listed:find("b%) blue"), "questions lists the open question with its options")
  ck(wait_for(function() return (read_file(be) or ""):find("[question]", 1, true) end, 100),
    "the streaming prompt shows the question and how to answer it")
  rc, out, e = cli("answer " .. id .. " b")
  eq(rc, 0, "answer b [" .. oneline(e) .. "]")
  ck(out:find("answered: b) blue", 1, true), "answer echoes the choice")
  -- the shell creates the file before it writes the code: wait for the code
  ck(wait_for(function() return (read_file(brc) or ""):match("%d") end, 200), "the prompt ends after the answer")
  eq((read_file(brc) or ""):gsub("%s+", ""), "0", "the prompt exits 0")
  ck((read_file(bo) or ""):find("blue it is", 1, true), "the turn carried on with the answer")
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end
if fails > 0 then
  -- the root goes with the test: show the serve's log before it does
  local slog = read_file(root .. "/serve.log") or ""
  io.write("---- serve log (tail)\n", slog:sub(-4000), "\n")
end
for _, problem in ipairs(SG.finish()) do fails = fails + 1; io.write("  FAIL: left behind: ", problem, "\n") end
if fails == 0 then
  io.write("ok  thread_cli_modes: mode, plan, accept, questions and answer from the CLI\n")
  os.exit(0)
end
io.write(string.format("FAIL thread_cli_modes: %d check(s) failed\n", fails))
os.exit(1)
