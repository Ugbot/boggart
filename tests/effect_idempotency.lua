-- effect_idempotency: an effectful tool call runs at most once per key
-- (thread, tool_use id, tool, input), and a call that started and never
-- recorded an outcome is not run again (BSWARM-44).
-- (The interrupted sessions below hold the assistant message at index 2,
-- which is the round the key names.)
--   1. a turn resumed with the same tool_use (no result saved) gets the
--      recorded result, and the tool's counter stays at 1; a turn that
--      finished drops its keys;
--   2. a key with an intent and no done (a crash mid-call) answers
--      outcome_unknown, and the tool is not run;
--   3. read tools write no effect rows and simply run again;
--   4. an MCP tools/call made under a key carries _meta.idempotency_key, on
--      both protocol generations, and a read-only MCP tool's does not.
local json = require("json")
bog.userdir = os.tmpname() .. "_boggart_effects"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
local effects = require("effects")
-- Nobody is here to approve: these fixture tools are allowed outright.
local st = require("perm").state()
st.mode, st.guards = "auto", false

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local writes, reads = 0, 0
bog.tools.register("eff_write", { description = "test write", effect = "write",
  input_schema = { type = "object" },
  run = function(a) writes = writes + 1; return "wrote " .. tostring(a.n) .. " (#" .. writes .. ")" end })
bog.tools.register("eff_read", { description = "test read", effect = "read",
  input_schema = { type = "object" },
  run = function() reads = reads + 1; return "read #" .. reads end })

-- A session whose last assistant message asked for one tool and has no
-- result: what a crash between the tool and the save leaves behind.
local function interrupted(id, use)
  return { id = id, messages = {
    { role = "user", content = "go" },
    { role = "assistant", content = { { type = "tool_use", id = use.id, name = use.name, input = use.input } } } } }
end
local function resume(sess)
  bog.api.run_on(sess, nil, nil, {
    stream = function() return { role = "assistant", content = { { type = "text", text = "ok" } } }, "end_turn" end,
    system = function() return "" end, tools = function() return {} end,
    run_tool = bog.tools.run, on_tool = function() end })
  for _, m in ipairs(sess.messages) do
    if m.role == "user" and type(m.content) == "table" then
      for _, b in ipairs(m.content) do if b.type == "tool_result" then return b.content end end
    end
  end
end
local function rows() return bog.db:query("SELECT COUNT(*) AS n FROM tool_effects")[1].n end

-- ---- 1. same tool_use runs once ------------------------------------------------
-- The crashed process ran the write and recorded it, and died before the
-- transcript with its result was saved.
local use1 = { id = "tu_1", name = "eff_write", input = { n = 1 } }
local key1 = effects.key("s_eff", "tu_1", "eff_write", { n = 1 }, 2)
local first = effects.run({ thread_id = "s_eff", round = 2, tool_use_id = "tu_1", name = "eff_write", input = { n = 1 } },
  bog.tools.run, "eff_write", { n = 1 })
eq(writes, 1, "the write ran")
local row = effects.get(key1)
eq(row and row.state, "done", "the call is recorded done")
eq(row and row.result, first, "with the result the model was given")
local again = resume(interrupted("s_eff", use1))
eq(writes, 1, "the resumed turn does not run the write again")
eq(again, first, "it gets the recorded result")
eq(effects.get(key1), nil, "a turn that finished drops its keys: the transcript is the record now")
resume(interrupted("s_other", use1))
eq(writes, 2, "the same tool_use id on another thread is another call")
resume(interrupted("s_eff", use1))
eq(writes, 3, "and once its turn finished, a new turn reusing the thread id is not mistaken for a replay")

-- ---- 2. an intent with no outcome ----------------------------------------------
local use2 = { id = "tu_2", name = "eff_write", input = { n = 2 } }
local key2 = effects.key("s_eff", "tu_2", "eff_write", { n = 2 }, 2)
bog.db:run("INSERT INTO tool_effects(key,thread_id,tool_use_id,tool,state,created,updated) VALUES(?,?,?,?,'intent',?,?)",
  { key2, "s_eff", "tu_2", "eff_write", os.time(), os.time() })
local unknown = resume(interrupted("s_eff", use2))
eq(writes, 3, "a call that started and never finished is not run again")
ck(type(unknown) == "string" and unknown:find("outcome_unknown", 1, true) ~= nil,
  "it answers outcome unknown: " .. tostring(unknown))

-- ---- 3. reads are not recorded ---------------------------------------------------
local before = rows()
local use3 = { id = "tu_3", name = "eff_read", input = {} }
resume(interrupted("s_eff", use3)); resume(interrupted("s_eff", use3))
eq(reads, 2, "a read runs every time")
eq(rows(), before, "and writes no effect rows")

-- ---- 4. MCP _meta.idempotency_key ------------------------------------------------
local function wire(path)
  local out = {}
  local fh = io.open(path, "r")
  if not fh then return out end
  for line in fh:lines() do
    local okj, m = pcall(json.decode, line)
    if okj and type(m) == "table" and m.method == "tools/call" then out[#out + 1] = m end
  end
  fh:close()
  return out
end
for _, era in ipairs({ "v1", "v2" }) do
  local trace = bog.userdir .. "/wire-" .. era .. ".jsonl"
  local server = "anno" .. era
  local names, err = bog.mcphost.add{ name = server, command = "python3",
    args = { "tests/mock_mcp.py", "--annotated", "--era", era, "--trace", trace } }
  ck(names ~= nil, era .. ": mock server connects (" .. tostring(err) .. ")")
  if names then
    local boom = "mcp__" .. server .. "__boom"
    local out = effects.run({ thread_id = "s_mcp", tool_use_id = "tu_m", name = boom, input = {} },
      bog.tools.run, boom, {})
    ck(tostring(out):find("boom ran", 1, true) ~= nil, era .. ": the destructive tool ran: " .. tostring(out))
    effects.run({ thread_id = "s_mcp", tool_use_id = "tu_r", name = "mcp__" .. server .. "__ro", input = {} },
      bog.tools.run, "mcp__" .. server .. "__ro", {})
    local calls = wire(trace)
    eq(#calls, 2, era .. ": two tools/call went out")
    local meta1 = calls[1] and calls[1].params and calls[1].params._meta or {}
    eq(meta1.idempotency_key, effects.key("s_mcp", "tu_m", boom, {}), era .. ": the effectful call carries its key")
    if era == "v2" then
      ck(meta1["io.modelcontextprotocol/protocolVersion"] ~= nil, era .. ": and the reserved _meta keys too")
    end
    local meta2 = calls[2] and calls[2].params and calls[2].params._meta or {}
    eq(meta2.idempotency_key, nil, era .. ": a read-only tool's call has no key")
    bog.mcphost.drop(server)
  end
end

if fails > 0 then io.write("FAIL effect_idempotency: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("effect_idempotency: " .. count .. " checks passed")
