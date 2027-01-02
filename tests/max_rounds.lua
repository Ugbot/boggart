-- tests/max_rounds.lua -- the limit on one turn's tool rounds, for a run with
-- nobody watching it: --max-rounds sets it, the model is told before it is
-- reached, a run it cuts off exits 1, and a spawned agent runs under it too.
--
-- The real binary against a stand-in Messages API whose model asks for a tool
-- in every reply. Needs BOGGART_TEST_BIN (set by CMake), python3 and a POSIX
-- shell, and says so when it skips.
-- Run: boggart --eval tests/max_rounds.lua
local json = require("json")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local bin = os.getenv("BOGGART_TEST_BIN")
local p = io.popen("command -v python3 2>/dev/null")
local py = p and p:read("l"); if p then p:close() end
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/" and py and py ~= "") then
  io.write("max_rounds: skipped (needs BOGGART_TEST_BIN, python3, a POSIX shell)\n")
  return
end

local tmp = os.tmpname(); os.remove(tmp); sys.mkdir_p(tmp)
local NOTICE, LAST = "tool rounds are left in this turn", "This is the last tool round"

-- n replies that each list a directory, every one a different directory so the
-- loop guard has nothing to say
local function busy(n, tag)
  local out = {}
  for i = 1, n do
    sys.mkdir_p(string.format("%s/%s%d", tmp, tag, i))
    out[i] = { tool_use = { id = tag .. i, name = "list", input = { path = tag .. i } } }
  end
  return out
end

local nrun = 0
-- -> output, exit code, requests
local function run(args, script, envs)
  nrun = nrun + 1
  local base = tmp .. "/run" .. nrun
  local f = assert(io.open(base .. ".json", "w")); f:write(json.encode(script)); f:close()
  local srv = io.popen(string.format("python3 tests/fixtures/http/messages_server.py %q 90 %q", base .. ".log", base .. ".json"), "r")
  local port = tonumber(srv:read("l"))
  local h = io.popen(string.format(
    "cd %q && env HOME=%q BOGGART_HOME=%q ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:%d %s %q "
    .. "--model claude-test-local %s </dev/null 2>%q; echo \"EXIT=$?\"",
    tmp, base .. "-home", base .. "-home", port, envs or "", bin, args, base .. ".err"), "r")
  local out = h:read("a"); h:close()
  pcall(http.request, { url = "http://127.0.0.1:" .. port .. "/quit", method = "GET", timeout = 5 })
  srv:close()
  local reqs = {}
  for line in io.lines(base .. ".log") do
    local ok, t = pcall(json.decode, line)
    if ok and type(t) == "table" and t.messages then reqs[#reqs + 1] = line end
  end
  return out, tonumber(out:match("EXIT=(%d+)%s*$")), reqs
end
local function count(s, what)
  local n, at = 0, 1
  while true do
    local i, j = s:find(what, at, true)
    if not i then return n end
    n, at = n + 1, j + 1
  end
end

-- a run that never finishes is stopped at the limit, told once beforehand, and fails
local out, code, reqs = run("--max-rounds 12 -p 'keep going'", busy(40, "a"))
eq(#reqs, 12, "--max-rounds 12 is twelve requests")
eq(code, 1, "a run stopped by its rounds exits 1")
ck(out:find("max of 12 tool rounds", 1, true) ~= nil, "and says so [" .. out:sub(-300) .. "]")
for i, r in ipairs(reqs) do
  eq(count(r, NOTICE), i >= 8 and 1 or 0, "request " .. i .. " of 12 carries the notice " .. (i >= 8 and "once" or "not at all"))
  eq(count(r, LAST), i == 12 and 1 or 0, "request " .. i .. " of 12 " .. (i == 12 and "is" or "is not") .. " called the last round")
end
ck(reqs[8] and reqs[8]:find("5 tool rounds are left", 1, true) ~= nil, "the notice gives the number left")

-- the result object says the same, whichever way the limit was given
out, code = run("-p 'keep going' --output-format json", busy(40, "b"), "BOGGART_MAX_ROUNDS=3")
local okj, res = pcall(json.decode, out:match("^[^\n]*") or "")
res = okj and type(res) == "table" and res or {}
eq(code, 1, "json: exits 1")
eq(res.ok, false, "json: ok is false")
eq(res.stop, "max_rounds", "json: stop names the limit")
eq(res.verdict, "error", "json: the verdict is error")
ck(type(res.error) == "string" and res.error:find("max_rounds", 1, true) ~= nil, "json: so does the error")

-- a run that finishes inside its limit is not touched, and a short limit has
-- no room for a notice
out, code, reqs = run("--max-rounds 6 -p 'two steps'", busy(2, "c"))
eq(code, 0, "a run that finishes exits 0")
eq(#reqs, 3, "two tool rounds and the answer")
eq(count(table.concat(reqs), NOTICE), 0, "a limit this short is not announced")

-- told of the last round, a model that ends there has finished
out, code, reqs = run("--max-rounds 10 -p 'nine steps'", busy(9, "d"))
eq(#reqs, 10, "nine tool rounds and the answer")
eq(count(reqs[10] or "", LAST), 1, "the answer was given in the last round")
eq(code, 0, "which is a finished run")

-- a spawned agent runs under the run's limit
local sess = { model = "m", max_rounds = 33, messages = {} }
eq(bog.api.inherit_limits(sess, "another-model").max_rounds, 33, "a child inherits the limit, whatever its model")
eq(bog.api.inherit_limits({ model = "m" }, "m").max_rounds, nil, "and nothing when none was set")

if fails > 0 then io.write(string.format("FAIL max_rounds: %d check(s) failed\n", fails)); os.exit(1) end
io.write("ok  max_rounds: the limit on tool rounds, its notice and its exit code\n")
