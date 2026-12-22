-- mcp_instructions.lua -- what a connected MCP server says about its tools
-- (the `instructions` of its initialize answer) reaches the model (BSWARM-75).
--
--   request    the next model request's system prompt carries each server's
--              instructions, in server-name order whatever order they
--              connected in
--   bounded    per server (INSTRUCTIONS_PER_SERVER) and in total
--              (INSTRUCTIONS_TOTAL); control bytes are dropped
--   head       the cached head is byte-identical with and without servers, and
--              the whole prompt is byte-identical between two requests while
--              the servers say the same thing
--   lifecycle  a dropped server's instructions go; the lazy tool cache keeps
--              them, so a server offered before it connects is described too
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_mcp_instructions"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local H = bog.mcphost
local MODEL = "claude-test-local" -- not in any catalog; nothing leaves the machine

-- The system prompt of the request a turn actually sends.
local function sent_system()
  local body
  bog.api.run_on({ model = MODEL, messages = {} }, "hello", nil, {
    stream = function(b)
      body = b
      return { role = "assistant", content = { { type = "text", text = "ok" } },
               usage = { input_tokens = 10, output_tokens = 1 } }, "end_turn"
    end,
    tools = function() return {} end,
  })
  return body and body.system or {}
end

local function mcp_block(system)
  for _, b in ipairs(system) do
    if type(b) == "table" and type(b.text) == "string" and b.text:find("# MCP server instructions", 1, true) then
      return b
    end
  end
  return nil
end

local before = sent_system()
ok(#before >= 2, "a request carries a system prompt")
ok(mcp_block(before) == nil, "no servers: no MCP instructions block")

-- zeta connects first; alpha's text is long enough to be cut
local long = string.rep("a", 5000)
local z = H.add{ name = "zeta", command = "python3",
  args = { "tests/mock_mcp.py", "--instructions", "Zeta rules: call echo first.\7" } }
local a = H.add{ name = "alpha", command = "python3",
  args = { "tests/mock_mcp.py", "--instructions", "Alpha says " .. long } }
local quiet = H.add{ name = "mute", command = "python3", args = { "tests/mock_mcp.py" } }
ok(z and a and quiet, "three mock servers connect")

local sys1 = sent_system()
local blk = mcp_block(sys1)
ok(blk ~= nil, "the next request's system prompt carries the servers' instructions")
local text = blk and blk.text or ""
local pa, pz = text:find("## alpha", 1, true), text:find("## zeta", 1, true)
ok(pa and pz and pa < pz, "in server-name order, not connect order")
ok(text:find("Zeta rules: call echo first.", 1, true) ~= nil, "zeta's text is there")
ok(not text:find("\7", 1, true), "control bytes are dropped")
ok(not text:find("## mute", 1, true), "a server with no instructions has no section")
ok(text:find("[...truncated...]", 1, true) ~= nil, "a long text is cut and says so")
ok(not text:find(long, 1, true), "the whole long text is not there")
ok(#text <= H.INSTRUCTIONS_TOTAL + 64, "the block stays within the total cap")
ok(blk and blk.cache_control == nil, "the block is not inside a cached breakpoint")

-- the head is untouched, and the bytes are stable between requests
eq(json.encode(sys1[1]), json.encode(before[1]), "head block 1 is byte-identical with servers connected")
eq(json.encode(sys1[2]), json.encode(before[2]), "head block 2 (the first breakpoint) is byte-identical")
local sys2 = sent_system()
eq(json.encode(sys2), json.encode(sys1), "unchanged instructions: the whole prompt is byte-identical")

-- the total cap leaves out whole servers rather than half of one
do
  local saved = H.INSTRUCTIONS_TOTAL
  -- room for everything up to zeta's section, and not for zeta
  local full = H.instructions_block() or ""
  H.INSTRUCTIONS_TOTAL = (full:find("\n## zeta", 1, true) or 1) + 4
  local t = H.instructions_block() or ""
  ok(t:find("## alpha", 1, true) and not t:find("## zeta", 1, true),
     "past the total cap later servers are left out")
  ok(t:find("omitted: size cap", 1, true) ~= nil, "and the block says so")
  H.INSTRUCTIONS_TOTAL = saved
end

-- a dropped server's instructions go with it
H.drop("zeta")
local t2 = (mcp_block(sent_system()) or {}).text or ""
ok(not t2:find("## zeta", 1, true), "a dropped server's instructions leave the prompt")
ok(t2:find("## alpha", 1, true) ~= nil, "the others stay")

-- the lazy cache carries them
do
  local spec = { name = "cached", command = "python3", args = { "tests/mock_mcp.py" } }
  H.cache_put(spec, { { name = "ping" } }, "Cached rules.")
  local tools, ins = H.cache_get(spec)
  ok(tools and tools[1] and tools[1].name == "ping", "the cache keeps the tools")
  eq(ins, "Cached rules.", "and the instructions")
end

for name in pairs(H.conns) do H.drop(name) end
ok(mcp_block(sent_system()) == nil, "no servers again: no block")
if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
