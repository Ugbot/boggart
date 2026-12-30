-- coordinator_tools.lua -- an agent is offered the same tools wherever its turn
-- runs (BSWARM-118).
--
-- The same child is run twice, once on the main loop and once on a worker
-- actor, and the tool lists the two model requests carried are compared whole:
-- names, order, descriptions and schemas. The lists are compared rather than a
-- few names checked, so a tool added later is covered here without a change.
-- Then the tools a worker state does not have are called from one: a tool
-- registered after start, one that replaced a built-in, an MCP server's and the
-- tracker, each run once on the main thread, with one question to the approver.
-- Run: boggart --eval tests/coordinator_tools.lua
local uv, json = require("uv"), require("json")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

if not bog.db then bog.store.open() end
bog.activate_agents()
auth.set("api_key", "test-key")
bog.api.agent_free_main = false

-- The child's model, the same source on either side. Each request's tool list
-- goes to a file; `call:NAME:{json}` in the task is a call to make, in turn.
local MODEL = [=[
local json = require("json")
local round = 0
return { stream = function(body, sink)
  round = round + 1
  local first = body.messages[1].content
  if type(first) == "table" then first = first[1].text end
  local f = assert(io.open(first:match("into:(%S+)") .. "." .. round, "w"))
  f:write(json.encode(body.tools or {})); f:close()
  local calls = {}
  for name, input in first:gmatch("call:([%w_]+):(%b{})") do calls[#calls + 1] = { name, input } end
  local c = calls[round]
  if c then
    return { role = "assistant", content = { { type = "tool_use", id = "c" .. round, name = c[1],
      input = json.decode(c[2]) } } }, "tool_use"
  end
  local seen = {}
  for _, m in ipairs(body.messages) do
    for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
      if b.type == "tool_result" then
        seen[#seen + 1] = "[" .. (type(b.content) == "string" and b.content or json.encode(b.content)) .. "]"
      end
    end
  end
  local w = rawget(_G, "worker")
  local text = ((type(w) == "table" and w.stopped ~= nil) and "on-actor " or "on-main ") .. table.concat(seen, "")
  if sink then sink(text) end
  return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn"
end }
]=]

local tmp = os.tmpname(); os.remove(tmp)
tmp = tmp .. "_ct"
assert(sys.mkdir_p(tmp))
local function slurp(p) local f = io.open(p); local s = f and f:read("a"); if f then f:close() end; return s end

-- One turn of a child, there or here -> its answer, and the tool list of each
-- request it made.
local runs = 0
local function turn(on_actor, calls, p)
  runs = runs + 1
  local into = tmp .. "/" .. runs
  p = p or {}
  p.task = "into:" .. into .. " " .. (calls or "")
  bog.thread.child_actors = on_actor
  bog.thread.child_actor_setup = on_actor and MODEL or nil
  local rec = bog.thread.new_agent(p, nil)
  if p.only then rec.allow = p.only end -- agent_opts reads it live
  if not on_actor then rec.opts.stream = assert(load(MODEL))().stream end
  bog.sched.add(rec.id, coroutine.create(function() bog.thread._run(rec, p.task) end))
  bog.sched.run()
  local lists, n = {}, 1
  while true do
    local s = slurp(into .. "." .. n)
    if not s then break end
    lists[n], n = json.decode(s), n + 1
  end
  local text = rec.answer_text or ""
  ok(text:find(on_actor and "on-actor" or "on-main", 1, true), "the turn ran where it was put (" .. text .. ")")
  return text, lists, rec
end

local function names(list)
  local out = {}
  for i, t in ipairs(list or {}) do out[i] = t.name end
  return out
end
local function same(what, calls, p)
  local _, a = turn(false, calls, p and p())
  local _, b = turn(true, calls, p and p())
  ok(#a > 0 and #a == #b, what .. ": both made the same requests (" .. #a .. ", " .. #b .. ")")
  for r = 1, math.max(#a, #b) do
    local here, there = {}, {}
    for _, t in ipairs(a[r] or {}) do here[t.name] = t end
    for _, t in ipairs(b[r] or {}) do there[t.name] = t end
    local miss, extra, differ = {}, {}, {}
    for n, t in pairs(here) do
      if not there[n] then miss[#miss + 1] = n
      elseif t.description ~= there[n].description or json.encode(t) ~= json.encode(there[n]) then
        differ[#differ + 1] = n
      end
    end
    for n in pairs(there) do if not here[n] then extra[#extra + 1] = n end end
    table.sort(miss); table.sort(extra); table.sort(differ)
    local at = what .. ", request " .. r .. ": "
    ok(#miss == 0, at .. "offered on main and not on a worker: " .. table.concat(miss, " "))
    ok(#extra == 0, at .. "offered on a worker and not on main: " .. table.concat(extra, " "))
    ok(#differ == 0, at .. "described differently: " .. table.concat(differ, " "))
    ok(table.concat(names(a[r]), " ") == table.concat(names(b[r]), " "), at .. "in the same order")
  end
  return a
end
local function has(list, name)
  for _, t in ipairs(list or {}) do if t.name == name then return true end end
  return false
end

-- ---- the lists ------------------------------------------------------------------
local ran = {}
local function here(name, text)
  return function(input)
    local w = rawget(_G, "worker")
    ran[#ran + 1] = { name = name, main = not (type(w) == "table" and w.stopped ~= nil), input = input }
    return text
  end
end
local function add_late()
  bog.tools.register("late_tool", { description = "registered after start",
    input_schema = { type = "object", properties = { a = { type = "string" } } }, run = here("late_tool", "LATE-RAN") })
  bog.tools.register("mcp__stand__in", { description = "a server's tool",
    input_schema = { type = "object" }, run = here("mcp__stand__in", "MCP-RAN") })
end
uv.os_setenv("BOGGART_TOOL_SEARCH", "off")
local plain = same("every tool")
ok(#(plain[1] or {}) > 60, "the whole registry was offered (" .. #(plain[1] or {}) .. ")")
for _, n in ipairs({ "tracker", "judge", "story", "spawn", "test_run", "read", "bash" }) do
  ok(has(plain[1], n), "with " .. n)
end
add_late()
local late = same("with a tool registered late")
ok(has(late[1], "late_tool") and has(late[1], "mcp__stand__in"), "both late tools are in the list")
-- a built-in replaced on the main thread (an extension's own `history`)
local builtin = bog.tools.registry.history
bog.tools.register("history", { description = "another history", input_schema = { type = "object" },
  run = here("history", "OTHER-HISTORY") })
same("with a built-in replaced")
-- a built-in taken away
local gone = bog.tools.registry.web_fetch
bog.tools.registry.web_fetch = nil
local without = same("with a built-in removed")
ok(not has(without[1], "web_fetch"), "a tool main does not have is offered on neither side")
bog.tools.registry.web_fetch = gone
-- an agent held to a set of tools
local narrow = same("a narrowed agent", nil, function()
  return { only = { read = true, tracker = true, late_tool = true } }
end)
ok(#(narrow[1] or {}) == 3, "a narrowed agent is offered its own set (" .. table.concat(names(narrow[1]), " ") .. ")")
uv.os_unsetenv("BOGGART_TOOL_SEARCH")
same("with tool search as it ships")
same("with a tool found by search", 'call:tool_search:{"query":"select:tracker,late_tool"}')
uv.os_setenv("BOGGART_TOOLS", "core")
same("under a tool profile", 'call:load_tools:{"names":["tracker","late_tool"]}')
uv.os_unsetenv("BOGGART_TOOLS")
uv.os_setenv("BOGGART_TOOL_SEARCH", "off")

-- ---- each runs, from a worker -------------------------------------------------------
ran = {}
local policy = require("perm").state()
policy.tool_policy = { late_tool = "allow", mcp__stand__in = "allow", define_tool = "allow", made_here = "allow" }
local text = turn(true,
  'call:late_tool:{"a":"x"} call:mcp__stand__in:{} call:history:{} call:tracker:{"noun":"project","action":"list"}')
ok(text:find("[LATE-RAN]", 1, true), "a tool registered late runs (" .. text .. ")")
ok(text:find("[MCP-RAN]", 1, true), "an MCP server's tool runs")
ok(text:find("[OTHER-HISTORY]", 1, true), "a replaced built-in runs as replaced")
ok(#ran == 3 and ran[1].main and ran[2].main and ran[3].main, "each once, on the main thread (" .. #ran .. ")")
ok(not text:lower():find("error", 1, true), "and the tracker answered (" .. text .. ")")
bog.tools.registry.history = builtin
-- a tool that changes which tools there are, from a worker
bog.tools.registry.made_here = nil -- a run before this one saved it
text = turn(true, 'call:define_tool:{"name":"made_here","description":"d","lua":"return \'MADE\'"} call:made_here:{}')
ok(bog.tools.registry.made_here ~= nil, "a tool defined from a worker is the main thread's")
ok(text:find("[MADE]", 1, true), "and is there for the next call (" .. text .. ")")
-- a name nobody has
text = turn(true, "call:no_such_tool:{}")
ok(text:find("no_such_tool", 1, true) and text:lower():find("tool error", 1, true),
  "a name neither side has is an error (" .. text .. ")")

-- ---- one question for one call ----------------------------------------------------
local asks = {}
bog.approve = function(name) asks[#asks + 1] = name; return true end
policy.tool_policy = { late_tool = "ask", mcp__stand__in = "ask", bash = "ask" }
ran = {}
text = turn(true, 'call:late_tool:{} call:mcp__stand__in:{} call:bash:{"command":"echo BASH-RAN"}')
ok(text:find("[LATE-RAN][MCP-RAN]", 1, true) and text:find("BASH-RAN", 1, true), "the three calls ran (" .. text .. ")")
ok(table.concat(asks, " ") == "late_tool mcp__stand__in bash", "each was asked about once (" .. table.concat(asks, " ") .. ")")
bog.approve = function(name) asks[#asks + 1] = name; return false, "no thanks" end
ran = {}
text = turn(true, "call:late_tool:{}")
ok(#ran == 0 and text:find("no thanks", 1, true), "a refusal on main stops the call (" .. text .. ")")
bog.approve = nil
policy.tool_policy = {}

bog.thread.child_actors, bog.thread.child_actor_setup = false, nil
sys.rmtree(tmp)
io.write(string.format("coordinator_tools: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
