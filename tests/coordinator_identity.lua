-- coordinator_identity.lua -- what an agent does on a worker thread is recorded
-- as that agent's (BSWARM-118).
--
-- A child runs its turn on a worker actor, which has a Lua state of its own.
-- What it writes to the store from there (its turns, tool calls and permission
-- decisions, the files it holds, what it remembers) has to name the child, its
-- run and its project, as it does when the turn is on the main loop; and who
-- watches tool calls and files on the main thread hears of those made there.
-- Run: boggart --eval tests/coordinator_identity.lua
local uv = require("uv")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

if not bog.db then bog.store.open() end
bog.activate_agents()
auth.set("api_key", "test-key")
bog.api.agent_free_main = false
uv.os_setenv("BOGGART_TOOL_SEARCH", "off")

local MODEL = [=[
local json = require("json")
local round = 0
return { stream = function(body, sink)
  round = round + 1
  local first = body.messages[1].content
  if type(first) == "table" then first = first[1].text end
  local calls = {}
  for name, input in first:gmatch("call:([%w_]+):(%b{})") do calls[#calls + 1] = { name, input } end
  local c = calls[round]
  if c then
    return { role = "assistant", content = { { type = "tool_use", id = "c" .. round, name = c[1],
      input = json.decode(c[2]) } }, usage = { input_tokens = 5, output_tokens = 2 } }, "tool_use"
  end
  local seen = {}
  for _, m in ipairs(body.messages) do
    for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
      if b.type == "tool_result" then seen[#seen + 1] = "[" .. tostring(b.content) .. "]" end
    end
  end
  local w = rawget(_G, "worker")
  local text = ((type(w) == "table" and w.stopped ~= nil) and "on-actor " or "on-main ") .. table.concat(seen, "")
  if sink then sink(text) end
  return { role = "assistant", content = { { type = "text", text = text } },
    usage = { input_tokens = 5, output_tokens = 2 } }, "end_turn"
end }
]=]

local tmp = os.tmpname(); os.remove(tmp)
tmp = tmp .. "_ci"
assert(sys.mkdir_p(tmp))
-- a suite's home is kept from run to run
if not require("project").get("orchard") then assert(require("project").create("orchard", {})) end
local stamp = tostring(uv.hrtime())
assert(require("project").switch("orchard"))

-- who holds a file, asked from the main thread in the middle of the turn
local held = {}
bog.tools.register("who_holds", { description = "who holds a file", input_schema = { type = "object" },
  run = function(i)
    held[#held + 1] = (require("claims").holder(i.path) or {}).writer
    return "ok"
  end })
local policy = require("perm").state()
policy.mode, policy.workspace = "auto", tmp
policy.tool_policy = { who_holds = "allow", write = "allow", bash = "allow", remember = "allow" }

-- the check of a skill hears of a file in the coroutine of the agent that wrote it
local saved, SK = {}, require("skills")
local record_saved = SK.record_saved
SK.record_saved = function(path, ...)
  saved[#saved + 1] = tostring(bog.sched.current()) .. " " .. tostring(path)
  return record_saved(path, ...)
end

local function rows(sql, args) return bog.db:query(sql, args or {}) or {} end
local function sessions() return rows("SELECT COUNT(*) AS n FROM sessions")[1].n end

local function turn(on_actor)
  local file = tmp .. "/" .. (on_actor and "there" or "here") .. ".txt"
  local heard, wrote = {}, {}
  local h1 = bog.events.on("tool:before", function(_, d) heard[#heard + 1] = { d.name, d.session } end)
  local h2 = bog.events.on("file:write", function(_, d) wrote[#wrote + 1] = d.path end)
  bog.thread.child_actors = on_actor
  bog.thread.child_actor_setup = on_actor and MODEL or nil
  held, saved = {}, {}
  local last = rows("SELECT COALESCE(MAX(id),0) AS id FROM records")[1].id
  local before = sessions()
  local task = 'call:write:{"path":"' .. file .. '","content":"x"} '
    .. 'call:who_holds:{"path":"' .. file .. '"} call:bash:{"command":"echo hello"} '
    .. 'call:remember:{"title":"seen ' .. (on_actor and "there" or "here") .. stamp .. '","body":"b"}'
  local rec = bog.thread.new_agent({ task = task }, nil)
  if not on_actor then rec.opts.stream = assert(load(MODEL))().stream end
  bog.sched.add(rec.id, coroutine.create(function() bog.thread._run(rec, task) end))
  bog.sched.run()
  bog.events.off(h1); bog.events.off(h2)
  return { rec = rec, text = rec.answer_text or "", heard = heard, wrote = wrote, file = file, held = held, saved = saved,
    made = sessions() - before,
    records = rows("SELECT * FROM records WHERE id > ? ORDER BY id", { last }) }
end

local function check(t, where)
  local id = t.rec.id
  local run = t.rec.run_id or id
  ok(t.text:find(where, 1, true) == 1, "the turn ran " .. where .. " (" .. t.text .. ")")
  ok(not t.text:find("Tool error", 1, true), where .. ": every call ran (" .. t.text .. ")")
  local count, stray = {}, {}
  for _, r in ipairs(t.records) do
    -- the watchdog files a decision too, for a turn a busy machine held up:
    -- that is no permission, and it can come on one side and not the other
    local kind = r.kind
    if kind == "decision" and tostring(r.payload):find("watchdog", 1, true) then kind = "watchdog" end
    count[kind] = (count[kind] or 0) + 1
    if r.agent_id ~= id or r.run_id ~= run then
      stray[#stray + 1] = r.kind .. " agent " .. tostring(r.agent_id) .. " run " .. tostring(r.run_id)
    end
  end
  ok(#stray == 0, where .. ": every record names the agent and its run (" .. id .. "/" .. tostring(run) .. "): "
    .. table.concat(stray, ", "))
  ok(t.made == 1, where .. ": the child has one session row and no other was made (" .. t.made .. ")")
  ok(tostring(t.held[1]) == tostring(id), where .. ": the file it wrote is held by it (" .. tostring(t.held[1]) .. ")")
  ok(require("claims").holder(t.file) == nil, where .. ": and let go when it ended")
  local names = {}
  for i, h in ipairs(t.heard) do
    names[i] = h[1]
    ok(h[2] == t.rec.session.id, where .. ": " .. h[1] .. " was heard under the child's session (" .. tostring(h[2]) .. ")")
  end
  ok(table.concat(names, " ") == "write who_holds bash remember", where .. ": each call was heard once ("
    .. table.concat(names, " ") .. ")")
  ok(#t.wrote == 1, where .. ": and the file it wrote (" .. #t.wrote .. ")")
  ok(#t.saved == 1 and t.saved[1] == id .. " " .. t.file, where .. ": which its skill's check hears of once ("
    .. table.concat(t.saved, ", ") .. ")")
  local kept = rows("SELECT project FROM memory WHERE title=?", { "seen " .. (where == "on-main" and "here" or "there") .. stamp })
  ok(kept[1] and kept[1].project == "orchard", where .. ": what it remembered is the project's ("
    .. tostring(kept[1] and kept[1].project) .. ")")
  return count
end
local a, b = check(turn(false), "on-main"), check(turn(true), "on-actor")
for _, kind in ipairs({ "span:turn", "span:tool", "decision" }) do
  ok((a[kind] or 0) > 0 and a[kind] == b[kind], "as many " .. kind .. " records on either side ("
    .. tostring(a[kind]) .. ", " .. tostring(b[kind]) .. ")")
end

-- the tokens it spent come back to its session
local r = turn(true).rec
ok(r.session.usage and r.session.usage.input == 25, "its session counts the tokens spent there ("
  .. tostring(r.session.usage and r.session.usage.input) .. ")")

require("project").switch("global")
bog.thread.child_actors, bog.thread.child_actor_setup = false, nil
sys.rmtree(tmp)
io.write(string.format("coordinator_identity: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
