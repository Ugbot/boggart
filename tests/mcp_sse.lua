-- mcp_sse.lua -- the legacy HTTP+SSE transport (2024-11-05) for upstream MCP
-- servers (BSWARM-79), against tests/mock_mcp.py --sse:
--
--   connect    GET /sse, the endpoint event names where to POST, initialize
--              over that pair; info() says transport sse, era legacy
--   tools      tools/list (paginated) and tools/call, the answers arriving on
--              the event stream rather than in the POST's body
--   notices    a notifications/tools/list_changed on the stream re-lists
--   config     an imported Claude entry of type "sse" is a connectable spec,
--              no longer skipped
--   gone       a server whose stream closes is marked down and reconnects
local json = require("json")
local proc = require("proc")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_mcp_sse"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local H = bog.mcphost
local procs = {}
local n = 0

local function serve(extra, port)
  n = n + 1
  local pf = bog.userdir .. "/port" .. n .. ".txt"
  local tr = bog.userdir .. "/wire" .. n .. ".jsonl"
  local argv = { "python3", "tests/mock_mcp.py", "--sse", "--portfile", pf, "--trace", tr }
  for _, a in ipairs(extra or {}) do argv[#argv + 1] = a end
  if port then argv[#argv + 1] = "--port"; argv[#argv + 1] = tostring(port) end
  local h = proc.start{ argv = argv, timeout_s = 120 }
  procs[#procs + 1] = h
  local deadline = os.time() + 20
  while os.time() < deadline do
    local fh = io.open(pf, "r")
    if fh then
      local body = fh:read("a") or ""
      fh:close()
      local p = body:match("^(%d+)\n")
      if p then return tonumber(p), h, tr end
    end
    mcp.pump(50)
  end
  return nil, h, tr
end

local function methods(path)
  local out = {}
  local fh = io.open(path, "r")
  if not fh then return out end
  for line in fh:lines() do
    local okj, m = pcall(json.decode, line)
    if okj and m.method then out[#out + 1] = m.method end
  end
  fh:close()
  return out
end

local function run(name, args)
  local t = bog.tools.registry[name]
  if not t then return "(no tool " .. name .. ")" end
  return t.run(args or {})
end

-- ---- connect, list, call ----
local port, h1, tr = serve({ "--instructions", "SSE server rules.", "--list-changed-after", "2" })
ok(port ~= nil, "sse mock bound a port")
if port then
  local url = "http://127.0.0.1:" .. port .. "/sse"
  local names, err = H.add{ name = "old", transport = "sse", url = url,
    headers = { "Authorization: Bearer sse-token" } }
  ok(names ~= nil, "an sse server connects (" .. tostring(err) .. ")")
  eq(names and #names, 2, "its tools are listed, every page")
  local info = H.info.old or {}
  eq(info.transport, "sse", "info says sse")
  eq(info.era, "legacy", "an sse server speaks the handshake generation")
  eq(H.instructions.old, "SSE server rules.", "its initialize instructions are kept")
  local m = methods(tr)
  eq(m[1], "initialize", "no server/discover probe: initialize first")
  ok(not (table.concat(m, " ")):find("server/discover", 1, true), "never probes server/discover")

  eq(run("mcp__old__echo", { text = "over sse" }), "echo: over sse", "tools/call answers over the stream")
  eq(run("mcp__old__add", { a = 40, b = 2 }), "42", "a second call too (its answer triggers list_changed)")

  -- the list_changed rides the stream after the second answer
  local by = os.time() + 20
  repeat mcp.pump(20); H.poll() until bog.tools.registry["mcp__old__extra"] or os.time() > by
  ok(bog.tools.registry["mcp__old__extra"] ~= nil, "list_changed over sse registers the new tool")
  ok(bog.tools.registry["mcp__old__add"] == nil, "and drops the removed one")

  -- the stream closes: down, then back on the next call (same port)
  h1:kill("sigkill")
  local deadline = os.time() + 10
  while h1:poll() ~= "done" and os.time() < deadline do mcp.pump(50) end
  for _ = 1, 10 do mcp.pump(20) end
  ok(H.conns.old and not H.conns.old:alive(), "a closed stream makes the connection not alive")
  H.poll()
  ok(H.conns.old == nil and H.down.old ~= nil, "poll marks the server down")
  local p2 = serve({}, port)
  eq(p2, port, "the server restarts on the same port")
  eq(run("mcp__old__echo", { text = "again" }), "echo: again", "the next call reconnects over sse")
  local r = tostring(run("mcp__old__echo", { text = ("x"):rep(17 << 20) }))
  ok(#r < 1000 and r:find("over 16 MB", 1, true) ~= nil, "a 17 MB event ends the stream, and says why: " .. r:sub(1, 300))
  H.drop("old")
end

-- ---- a stream that names an endpoint on another origin is refused ----
-- the configured headers go with every POST, so following it would hand them
-- to whatever host the stream named
do
  local p = serve({ "--endpoint", "http://elsewhere.invalid/messages" })
  local c, err = mcp.connect{ transport = "sse", url = "http://127.0.0.1:" .. tostring(p) .. "/sse", timeout_s = 5 }
  ok(c == nil, "an endpoint on another origin is refused")
  ok(tostring(err):find("another origin", 1, true) ~= nil, "and says why: " .. tostring(err))
  local c2, err2 = mcp.connect{ transport = "sse", url = "http://127.0.0.1:1/sse", timeout_s = 3 }
  ok(c2 == nil and err2 ~= nil, "an sse server that is not there fails to connect: " .. tostring(err2))
end

-- ---- configuration ----
do
  local C = require("mcpconfig")
  local spec, why = C.translate("legacy", { type = "sse", url = "https://example.invalid/sse",
    headers = { Authorization = "Bearer x" } }, {})
  ok(spec ~= nil, "an sse entry translates (" .. tostring(why) .. ")")
  eq(spec and spec.transport, "sse", "as transport sse")
  eq(spec and spec.headers[1], "Authorization: Bearer x", "with its headers")
  eq(C.describe({ spec = spec }), "sse https://example.invalid/sse", "described as sse")
end

for name in pairs(H.conns) do H.drop(name) end
for _, h in ipairs(procs) do pcall(function() h:kill("sigkill") end) end
if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
