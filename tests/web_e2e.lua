-- web_e2e.lua -- web_fetch and web_search through a whole `boggart -p` turn
-- against the stand-in Messages API (tests/fixtures/http/messages_server.py).
--
--   * web_fetch: the model asks for a page; the tool runs and its text goes
--     back as the tool_result of the next request (a local page, with private
--     addresses allowed for this home). BOGGART_LIVE_NET=1 adds the same turn
--     against https://example.com.
--   * web_search with the anthropic provider: the request carries the server
--     tool, not boggart's; the fake streams server_tool_use and
--     web_search_tool_result blocks, which are shown with the reply; a
--     pause_turn is resumed by sending the paused reply back unchanged as the
--     last message.
-- Needs BOGGART_TEST_BIN, python3 and a POSIX shell; skips (77) without them.
local json = require("json")

local bin = os.getenv("BOGGART_TEST_BIN")
local function has_python()
  local p = io.popen("command -v python3 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/" and has_python()) then
  io.write("web_e2e: skipped (needs BOGGART_TEST_BIN, python3, a POSIX shell)\n")
  os.exit(77)
end

local fails = 0
local function ck(c, msg) if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s):gsub("%s+", " "):sub(1, 600)) end
local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function lines(path)
  local out = {}
  local f = io.open(path, "r")
  if not f then return out end
  for l in f:lines() do out[#out + 1] = l end
  f:close()
  return out
end

local root = os.tmpname()
os.remove(root)
sys.mkdir_p(root)
local cwd = io.popen("pwd"):read("l")
-- Not in the catalog: nothing here leaves the machine (but the opt-in live fetch).
local MODEL = "claude-test-local"
local counter = 0

-- run(script, setup_lua) -> output of `boggart -p`, the decoded request bodies
local function run(script, setup_lua)
  counter = counter + 1
  local dir = root .. "/r" .. counter
  sys.mkdir_p(dir .. "/work")
  sys.mkdir_p(dir .. "/home")
  write_file(dir .. "/script.json", json.encode(script))
  if setup_lua then
    write_file(dir .. "/setup.lua", "bog.store.open()\n" .. setup_lua .. "\nreturn 0\n")
    local p = io.popen(string.format("cd %q && env BOGGART_HOME=%q %q --eval %q 2>&1",
      dir .. "/work", dir .. "/home", bin, dir .. "/setup.lua"), "r")
    local out = p:read("a"); p:close()
    ck(not out:find("error", 1, true), "setup ran [" .. oneline(out) .. "]")
  end
  local srv = io.popen(string.format("python3 %q %q 60 %q",
    cwd .. "/tests/fixtures/http/messages_server.py", dir .. "/requests.jsonl", dir .. "/script.json"), "r")
  local port = tonumber(srv:read("l")) or 0
  local cmd = string.format("cd %q && env BOGGART_HOME=%q ANTHROPIC_API_KEY=test-key "
    .. "ANTHROPIC_BASE_URL=http://127.0.0.1:%d BOGGART_HEADLESS_POLICY=allow %q -p %q --model %s "
    .. "</dev/null 2>&1; echo \"EXIT=$?\"", dir .. "/work", dir .. "/home", port, bin, "go", MODEL)
  local p = io.popen(cmd, "r")
  local out = p:read("a"); p:close()
  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
  srv:close()
  local reqs = {}
  for _, l in ipairs(lines(dir .. "/requests.jsonl")) do
    local ok, t = pcall(json.decode, l)
    reqs[#reqs + 1] = ok and t or {}
  end
  return out, reqs
end

local function find_tool(body, name)
  for _, t in ipairs(body.tools or {}) do if t.name == name then return t end end
end
-- The tool_result text for `id` in a request body, or nil.
local function tool_result(body, id)
  for _, m in ipairs(body.messages or {}) do
    if type(m.content) == "table" then
      for _, b in ipairs(m.content) do
        if b.type == "tool_result" and b.tool_use_id == id then
          if type(b.content) == "string" then return b.content end
          local parts = {}
          for _, c in ipairs(b.content or {}) do parts[#parts + 1] = c.text or "" end
          return table.concat(parts)
        end
      end
    end
  end
end

-- ---- web_fetch: the page reaches the model as a tool_result ----------------------------
do
  local wsrv = io.popen("python3 tests/fixtures/http/web_server.py 2>/dev/null", "r")
  local wport = tonumber(wsrv:read("l"))
  ck(wport ~= nil, "page server started")
  local url = "http://127.0.0.1:" .. tostring(wport) .. "/page"
  local out, reqs = run({ { tool_use = { id = "toolu_f1", name = "web_fetch", input = { url = url } } },
                          { text = "read it" } },
    'bog.store.kv_set("config.web.allow_private", "on")')
  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(wport) .. "/quit", method = "GET", timeout = 5 })
  wsrv:close()
  ck(out:match("EXIT=0%s*$"), "web_fetch turn finished [" .. oneline(out) .. "]")
  eq(#reqs, 2, "two requests: the call, then its result")
  local res = reqs[2] and tool_result(reqs[2], "toolu_f1")
  ck(res and res:find("Main heading", 1, true), "the page text is the tool_result [" .. oneline(res) .. "]")
  ck(res and not res:find("SCRIPT-SHOULD-VANISH", 1, true), "its script is gone")
  ck(res and res:find("[the intro](", 1, true), "its links are kept")
end

-- ...and the same with private addresses refused (the default): the refusal is the result
do
  local out, reqs = run({ { tool_use = { id = "toolu_f2", name = "web_fetch",
                                         input = { url = "http://127.0.0.1:9/x" } } },
                          { text = "ok" } })
  ck(out:match("EXIT=0%s*$"), "refused fetch turn finished [" .. oneline(out) .. "]")
  local res = reqs[2] and tool_result(reqs[2], "toolu_f2")
  ck(res and res:find("private address", 1, true), "a loopback fetch is refused by default [" .. oneline(res) .. "]")
end

-- Opt-in: the real web. Not in the default run, which never leaves the machine.
if os.getenv("BOGGART_LIVE_NET") == "1" then
  local out, reqs = run({ { tool_use = { id = "toolu_live", name = "web_fetch",
                                         input = { url = "https://example.com" } } },
                          { text = "ok" } })
  ck(out:match("EXIT=0%s*$"), "live fetch turn finished [" .. oneline(out) .. "]")
  local res = reqs[2] and tool_result(reqs[2], "toolu_live")
  ck(res and res:find("Example Domain", 1, true), "live: example.com came back [" .. oneline(res) .. "]")
  io.write("web_e2e: live fetch of https://example.com ran\n")
end

-- ---- web_search, anthropic provider: server tool out, server blocks back --------------
local SEARCH_SETUP = 'require("web").set_search_config({ provider = "anthropic" })'
do
  local out, reqs = run({ { server_search = { id = "srvtoolu_1", query = "boggart agent",
      results = { { title = "Boggart home", url = "https://boggart.example.test/" },
                  { title = "Boggart docs", url = "https://boggart.example.test/docs" } },
      text = "Here is what I found." } } }, SEARCH_SETUP)
  ck(out:match("EXIT=0%s*$"), "search turn finished [" .. oneline(out) .. "]")
  eq(#reqs, 1, "one request: the server ran the search")
  local ws = reqs[1] and find_tool(reqs[1], "web_search")
  eq(ws and ws.type, "web_search_20250305", "the request carries the server web_search tool")
  ck(ws and ws.input_schema == nil, "and not boggart's client definition")
  ck(out:find("[web_search: boggart agent]", 1, true), "the search call is shown [" .. oneline(out) .. "]")
  ck(out:find("Boggart docs", 1, true) and out:find("https://boggart.example.test/docs", 1, true),
     "the results are shown")
  ck(out:find("Here is what I found.", 1, true), "the reply text follows")
end

-- pause_turn: the paused reply goes back unchanged, as the last message
do
  local out, reqs = run({
    { server_search = { id = "srvtoolu_p", query = "long search", pause = true,
                        results = { { title = "Partial", url = "https://p.example.test/",
                                      encrypted_content = "ENC-P" } } } },
    { text = "finished after the pause" } }, SEARCH_SETUP)
  ck(out:match("EXIT=0%s*$"), "paused turn finished [" .. oneline(out) .. "]")
  eq(#reqs, 2, "the paused turn was resumed once")
  local msgs = reqs[2] and reqs[2].messages or {}
  local last = msgs[#msgs] or {}
  eq(last.role, "assistant", "the resume ends with the paused reply, no extra user message")
  local c = type(last.content) == "table" and last.content or {}
  eq(c[1] and c[1].type, "server_tool_use", "its server call is sent back")
  eq(c[2] and c[2].type, "web_search_tool_result", "with its result")
  eq(c[2] and c[2].content and c[2].content[1] and c[2].content[1].encrypted_content, "ENC-P",
     "the result's encrypted_content intact")
  ck(out:find("finished after the pause", 1, true), "the resumed reply is shown")
end

if fails == 0 then
  io.write("ok  web_e2e: web_fetch results and server-side web_search through a real turn\n")
else
  io.write(string.format("FAIL web_e2e: %d check(s) failed\n", fails))
  os.exit(1)
end
