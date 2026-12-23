-- runjob_trace.lua -- a coding run's child exports its spans under the span
-- that started it (lua/runjob.lua, lua/otlp.lua, BBONE-96).
--
-- Real binary, real git, the stand-in Messages API
-- (tests/fixtures/http/messages_server.py) and a stub OTLP collector in this
-- process, on a loopback port:
--
--   parse      which traceparent strings are taken, and which are ignored
--   current    a span open around runjob.run: the child's turn is its child,
--              the model calls and tools under the turn, all in one trace,
--              and the last span (the turn) arrives before the child is gone
--   explicit   o.traceparent wins over the current span; the child's tools
--              are not handed the context in their environment
--   malformed  a bad traceparent does not fail the job; the turn is a root
--   none       no context: the turn is a root, as before
--
-- Needs BOGGART_TEST_BIN (CMake sets it), git and python3; exits 77 without.
local json = require("json")
local uv = require("uv")
local otlp = require("otlp")

local passed, failed = 0, 0
local function ok(c, name) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end end
local function eq(a, b, name)
  ok(a == b, string.format("%s (got %s, want %s)", name, tostring(a), tostring(b)))
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\"")
  local out = p:read("a"); p:close()
  local body, code = out:match("^(.-)::(%d+)%s*$")
  return ((body or out):gsub("%s+$", "")), tonumber(code)
end
local function write_file(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end

-- ---- parse --------------------------------------------------------------------
local T, S = ("0af7651916cd43dd8448eb211c80319c"), ("b7ad6b7169203331")
do
  local p = otlp.parse_traceparent("00-" .. T .. "-" .. S .. "-01")
  ok(p and p.trace_id == T and p.span_id == S, "the spec's example is read")
  ok(otlp.parse_traceparent("00-" .. T .. "-" .. S .. "-00"), "an unsampled context still names a parent")
  ok(otlp.parse_traceparent("cc-" .. T .. "-" .. S .. "-01-what"), "a later version may carry more fields")
  for _, bad in ipairs({ "", "x", "00-" .. T .. "-" .. S, "00-" .. T .. "-" .. S .. "-01-what",
    "ff-" .. T .. "-" .. S .. "-01", "00-" .. T:upper() .. "-" .. S .. "-01", "00-" .. T .. "-" .. S .. "-01\n",
    "00-" .. ("0"):rep(32) .. "-" .. S .. "-01", "00-" .. T .. "-" .. ("0"):rep(16) .. "-01",
    "00-" .. T:sub(2) .. "-" .. S .. "-01", "cc-" .. T .. "-" .. S .. "-01what" }) do
    eq(otlp.parse_traceparent(bad), nil, "ignored: " .. bad)
  end
  eq(otlp.parse_traceparent(nil), nil, "no value is no context")
  eq(otlp.context(), nil, "nothing current: no context to pass on")
  otlp.set_remote_parent("00-" .. T .. "-" .. S .. "-01")
  eq(otlp.context(), "00-" .. T .. "-" .. S .. "-01", "a process hands on the context it was given")
  otlp.reset()
  eq(otlp.context(), nil, "reset forgets it")
end

local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/")
   or select(2, sh("git --version")) ~= 0 or select(2, sh("python3 -c 1")) ~= 0 then
  io.write("runjob_trace: skipped (needs BOGGART_TEST_BIN, git and python3)\n")
  os.exit(failed > 0 and 1 or 77)
end

local cwd = uv.cwd()
local tmp = os.tmpname(); os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_rjt"))
local root = assert(uv.fs_realpath(tmp .. "_rjt"))
bog.userdir = root .. "/home"
assert(sys.mkdir_p(bog.userdir))
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
local runjob = require("runjob")

local repo = root .. "/proj"
assert(sys.mkdir_p(repo))
local G = "git -C " .. q(repo) .. " "
assert(select(2, sh(G .. "init -q -b main")) == 0)
sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid"); sh(G .. "config commit.gpgsign false")
write_file(repo .. "/README", "hello\n")
assert(select(2, sh(G .. "add README && " .. G .. "commit -q -m init")) == 0)

-- ---- the stub collector ---------------------------------------------------------
local got = {}
local collector = uv.new_tcp()
assert(uv.tcp_bind(collector, "127.0.0.1", 0))
assert(uv.listen(collector, 16, function()
  local c = uv.new_tcp()
  uv.accept(collector, c)
  local buf = ""
  c:read_start(function(err, chunk)
    if err or not chunk then c:close(); return end
    buf = buf .. chunk
    local head_end = buf:find("\r\n\r\n", 1, true)
    if not head_end then return end
    local len = tonumber(buf:sub(1, head_end):lower():match("content%-length:%s*(%d+)")) or 0
    if #buf - (head_end + 3) < len then return end
    got[#got + 1] = buf:sub(head_end + 4, head_end + 3 + len)
    c:write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
      function() c:close() end)
  end)
end))
local endpoint = "http://127.0.0.1:" .. uv.tcp_getsockname(collector).port

local function take_spans()
  local out = {}
  for _, body in ipairs(got) do
    for _, rs in ipairs(json.decode(body).resourceSpans or {}) do
      for _, ss in ipairs(rs.scopeSpans or {}) do
        for _, s in ipairs(ss.spans or {}) do out[#out + 1] = s end
      end
    end
  end
  got = {}
  return out
end
local function named(spans, prefix)
  local out = {}
  for _, s in ipairs(spans) do if s.name:sub(1, #prefix) == prefix then out[#out + 1] = s end end
  return out
end

-- One job whose agent runs a shell command, reads its inbox, then answers.
local counter = 0
local function job(extra)
  counter = counter + 1
  local dir = root .. "/srv" .. counter
  sys.mkdir_p(dir)
  write_file(dir .. "/script.json", json.encode({
    { tool_use = { id = "b" .. counter, name = "bash",
      input = { command = "printf '%s' \"[${TRACEPARENT-unset}]\" > env.txt" } } },
    { tool_use = { id = "l" .. counter, name = "inbox", input = json.decode("{}") } },
    { text = "done" } }))
  local p = io.popen(string.format("python3 %q %q 120 %q", cwd .. "/tests/fixtures/http/messages_server.py",
    dir .. "/requests.jsonl", dir .. "/script.json"), "r")
  local port = tonumber(p:read("l"))
  local o = { repo = repo, prompt = "make the change", task_id = "trace-" .. counter, bin = bin, commit = "never",
    env = { ANTHROPIC_API_KEY = "test-key", ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(port),
            BOGGART_OTLP_ENDPOINT = endpoint },
    agent = { model = "claude-test-local",
              perm_base = { mode = "smart", headless = "deny", rules = { bash = { ["*"] = "allow" }, inbox = { ["*"] = "allow" } } } } }
  for k, v in pairs(extra or {}) do o[k] = v end
  local res, why = runjob.run(o)
  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
  p:close()
  ok(res ~= nil and res.agent_ok ~= false, "job " .. counter .. " ran (" .. tostring(why) .. ")")
  local spans = take_spans()
  local turns = named(spans, "invoke_agent ")
  eq(#turns, 1, "job " .. counter .. ": one turn span reached the collector")
  return turns[1] or {}, spans, res or {}
end

-- ---- current --------------------------------------------------------------------
do
  -- The parent's own exporter is on only so a span can be open; its spans go
  -- to the same collector and are named apart.
  otlp.configure{ endpoint = endpoint }
  local run = otlp.start{ name = "caller", trace_key = "caller-trace" }
  local prev = otlp.push(run)
  local turn, spans, res = job()
  otlp.restore(prev)
  otlp.reset()
  eq(turn.traceId, run.trace_id, "current: the turn is in the caller's trace")
  eq(turn.parentSpanId, run.span_id, "current: the turn hangs under the caller's span")
  local chats, tools = named(spans, "chat "), named(spans, "execute_tool ")
  eq(#chats, 3, "current: all model calls exported")
  eq(#tools, 2, "current: both tool calls exported")
  for _, s in ipairs(chats) do eq(s.parentSpanId, turn.spanId, "current: a model call stays under the turn") end
  for _, s in ipairs(tools) do eq(s.parentSpanId, turn.spanId, "current: a tool call stays under the turn") end
  for _, s in ipairs(spans) do eq(s.traceId, run.trace_id, "current: " .. s.name .. " is in the caller's trace") end
  -- The turn runs on a worker thread; bash runs there too, a swarm tool comes back to
  -- the child's main thread. Each one's gate nests under its own tool span.
  for _, name in ipairs({ "bash", "inbox" }) do
    local tool, inv = named(spans, "execute_tool " .. name)[1], named(spans, "invoke " .. name)[1]
    ok(tool ~= nil and inv ~= nil, "current: " .. name .. " has a tool span and an invocation span")
    eq(inv and inv.parentSpanId, tool and tool.spanId, "current: the " .. name .. " invocation is under its tool call")
  end
  local f = io.open(tostring(res.worktree) .. "/env.txt", "rb")
  eq(f and f:read("a"), "[unset]", "the agent's tools are not handed the job's context")
  if f then f:close() end
end

-- ---- explicit ---------------------------------------------------------------------
do
  otlp.configure{ endpoint = endpoint }
  local prev = otlp.push(otlp.start{ name = "caller", trace_key = "caller-trace" })
  local turn = job({ traceparent = "00-" .. T .. "-" .. S .. "-01" })
  otlp.restore(prev)
  otlp.reset()
  eq(turn.traceId, T, "explicit: o.traceparent's trace")
  eq(turn.parentSpanId, S, "explicit: under o.traceparent's span")
end

-- ---- malformed, none ----------------------------------------------------------------
do
  local turn = job({ traceparent = "not-a-context" })
  eq(turn.parentSpanId, nil, "malformed: the turn is a root")
  local turn2 = job()
  eq(turn2.parentSpanId, nil, "none: the turn is a root")
  ok(turn2.traceId and turn2.traceId ~= turn.traceId, "none: each run has its own trace")
end

collector:close()
io.write(string.format("runjob_trace: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
