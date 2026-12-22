-- mcp_resources_prompts.lua -- an MCP server's resources and prompts reach
-- boggart (BPROJ-14), against the mock stdio server (tests/mock_mcp.py).
--
--   resources  resources/list follows every page; resources/read returns the
--              text; both through the generic mcp_resource tool
--   prompts    prompts/list shows each prompt's arguments; /mcp:<server>:<p>
--              key=value expands it into the next user message
--   absent     a server that does not offer the capability says so, and no
--              request for it goes over the wire
--   modern     the same over the stateless 2026-07-28 generation
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_mcp_resources"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local function methods(path)
  local out = {}
  local fh = io.open(path, "r")
  if not fh then return out end
  for line in fh:lines() do
    local okj, m = pcall(json.decode, line)
    if okj and type(m) == "table" and m.method then out[#out + 1] = m.method end
  end
  fh:close()
  return out
end

local H = bog.mcphost
local plain_trace = bog.userdir .. "/plain.jsonl"

ok(H.add{ name = "rich", command = "python3", args = { "tests/mock_mcp.py", "--resources", "--prompts" } },
  "a server offering resources and prompts connects")
ok(H.add{ name = "mock", command = "python3", args = { "tests/mock_mcp.py", "--trace", plain_trace } },
  "a server offering neither connects")

-- ---- resources ----
do
  local list, err = H.resources("rich")
  ok(list ~= nil, "resources/list (" .. tostring(err) .. ")")
  local uris = {}
  for _, r in ipairs(list or {}) do uris[#uris + 1] = r.uri end
  eq(table.concat(uris, ","), "mem://a,mem://b", "list returns both URIs (the second is on page two)")

  local out = bog.tools.run("mcp_resource", { op = "list", server = "rich" })
  ok(tostring(out):find("mem://a", 1, true) and tostring(out):find("mem://b", 1, true),
    "mcp_resource op=list names both (" .. tostring(out) .. ")")
  eq(bog.tools.run("mcp_resource", { op = "read", server = "rich", uri = "mem://b" }), "contents of mem://b",
    "mcp_resource op=read returns the text")
  local missing = tostring(bog.tools.run("mcp_resource", { op = "read", server = "rich", uri = "mem://zz" }))
  ok(missing:find("Resource not found", 1, true), "an unknown URI is the server's error (" .. missing .. ")")
end

-- ---- prompts ----
do
  local list, err = H.prompts("rich")
  ok(list ~= nil, "prompts/list (" .. tostring(err) .. ")")
  local greet = list and list[1] or {}
  eq(greet.name, "greet", "the prompt is listed")
  local arg = (greet.arguments or {})[1] or {}
  eq(arg.name, "arg", "prompts list their arguments")
  eq(arg.required, true, "and say which are required")

  local r = bog.handle_command("/mcp:rich:greet arg=x")
  ok(type(r) == "table", "/mcp:<server>:<prompt> starts a turn")
  eq(type(r) == "table" and r.run, "Say hello to x", "the expansion is the next user message")
  local q = bog.handle_command('/mcp:rich:greet arg="two words"')
  eq(type(q) == "table" and q.run, "Say hello to two words", "a quoted value may hold spaces")

  local text, perr = H.prompt_command("/mcp:rich:greet")
  ok(text == nil and tostring(perr):find("missing required argument", 1, true),
    "a missing argument is the server's error, not a turn (" .. tostring(perr) .. ")")
  local _, aerr = H.parse_prompt_args("arg")
  ok(tostring(aerr):find("key=value", 1, true), "a bare word is a usage error")
end

-- ---- a server without the capability ----
do
  local list, err = H.resources("mock")
  ok(list == nil, "no resources from a server that does not offer them")
  eq(err, "server mock does not offer resources", "and it says so")
  local out = tostring(bog.tools.run("mcp_resource", { op = "list", server = "mock" }))
  ok(out:find("server mock does not offer resources", 1, true), "through the tool too (" .. out .. ")")
  local _, perr = H.prompts("mock")
  eq(perr, "server mock does not offer prompts", "prompts likewise")
  local _, nerr = H.resources("nobody")
  ok(tostring(nerr):find("no MCP server named 'nobody'", 1, true), "an unknown server is named")
  for _, m in ipairs(methods(plain_trace)) do
    ok(not m:find("^resources/") and not m:find("^prompts/"), "nothing was asked of it: " .. m)
  end
end

-- ---- the stateless generation ----
do
  ok(H.add{ name = "modern", command = "python3",
    args = { "tests/mock_mcp.py", "--era", "v2", "--resources", "--prompts" } }, "a v2 server connects")
  local list = H.resources("modern") or {}
  eq(#list, 2, "v2: resources/list with _meta, both pages")
  eq(H.read_resource("modern", "mem://a"), "contents of mem://a", "v2: resources/read")
  eq(H.prompt_text("modern", "greet", { arg = "y" }), "Say hello to y", "v2: prompts/get")
end

for _, c in pairs(H.conns) do pcall(function() c:close() end) end
if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
