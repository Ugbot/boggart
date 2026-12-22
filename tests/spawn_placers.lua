-- tests/spawn_placers.lua -- the spawn placer registry (BBONE-69).
--
-- A placer runs a child somewhere other than this process, chosen by spawn's
-- `placement`. The core decides only which placer gets it and holds the child
-- to the local shape: an agent id the caller can await, answered by one result
-- message. Checked here: the first accepting placer receives the placement,
-- its handle resolves through await, a placement nobody accepts is refused,
-- a fork cannot be placed, and with no placer the spawn schema is unchanged
-- byte for byte (the prompt cache depends on it).
-- Run: boggart --eval tests/spawn_placers.lua
local json = require("json")
local uv = require("uv")

local fails = 0
local function ck(cond, msg) if not cond then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end

bog.userdir = os.tmpname() .. "_boggart_spawn_placers_test"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)
bog.sched = require("sched")
bog.thread = require("thread")
bog.thread.max_agents = 8
local TS = require("tools_swarm")
bog.tools_swarm = TS
TS.register()

local spawn = bog.tools.registry.spawn
local function schema_text() return json.encode(spawn.input_schema) end
local baseline = schema_text()
ck(spawn.input_schema.properties.placement == nil, "no placer: no placement property")

-- ---- registry and schema ---------------------------------------------------
ck(type(swarm.add_placer) == "function", "swarm.add_placer is the public entry point")
local seen = {}
local function placer(tag, wants)
  return {
    description = tag .. " placer",
    accepts = function(p) return type(p) == "table" and p.where == wants end,
    spawn = function(ctx)
      seen[#seen + 1] = { tag = tag, placement = ctx.placement, task = ctx.task, id = ctx.id,
        has_placement_arg = ctx.args.placement ~= nil }
      -- answer later, off the loop, the way a remote child would
      local t = uv.new_timer()
      uv.timer_start(t, 20, 0, function()
        uv.close(t)
        ctx.report(true, tag .. " did: " .. ctx.task)
      end)
      return true
    end,
  }
end
swarm.add_placer("near", placer("near", "near"))
swarm.add_placer("far", placer("far", "far"))
ck(spawn.input_schema.properties.placement ~= nil, "a placer adds the placement property")
ck(tostring(spawn.input_schema.properties.placement.description):find("far placer", 1, true),
  "the property names what placers understand")

-- ---- run spawn + await inside an actor, as an agent would --------------------
local out = {}
local co = coroutine.create(function()
  out.spawned = spawn.run({ task = "count the files", placement = { where = "far" } })
  local okd, r = pcall(json.decode, out.spawned)
  out.id = okd and type(r) == "table" and r.spawned or nil
  if out.id then out.awaited = bog.tools.registry.await.run({ ids = { out.id }, timeout_s = 5 }) end
  out.nobody = spawn.run({ task = "x", placement = { where = "mars" } })
  out.fork = spawn.run({ task = "x", placement = { where = "far" }, fork = true })
  out.done = true
end)
-- the caller is a real agent: its id is a thread row, as a coordinator's is
local coord = bog.store.thread_create{ title = "coordinator", status = "running" }
bog.sched.add(coord, co)
local deadline = os.time() + 10
while not out.done and os.time() < deadline do
  bog.sched.resume_ready()
  if not out.done then uv.run("once") end
end
ck(out.done, "the actor finished")
ck(#seen == 1 and seen[1].tag == "far", "the first ACCEPTING placer got the child, and only it")
ck(seen[1] and seen[1].placement.where == "far", "the placer receives the placement")
ck(seen[1] and seen[1].task == "count the files", "and the task")
ck(seen[1] and not seen[1].has_placement_arg, "args do not repeat the placement")
ck(math.type(out.id) == "integer" and seen[1] and seen[1].id == out.id, "spawn returns the placed child's id: "
  .. tostring(out.spawned))
ck(tostring(out.awaited):find("1 of 1 agents succeeded", 1, true), "await resolves the placed handle: "
  .. tostring(out.awaited))
ck(tostring(out.awaited):find("far did: count the files", 1, true), "with the placer's result text")
ck(tostring(out.nobody):find("no placer for this placement", 1, true), "an unaccepted placement is refused: "
  .. tostring(out.nobody))
ck(tostring(out.fork):find("cannot be combined with fork", 1, true), "a fork cannot be placed: "
  .. tostring(out.fork))
ck(#seen == 1, "refused spawns reached no placer")

-- ---- removal restores the schema exactly ------------------------------------
swarm.remove_placer("near")
swarm.remove_placer("far")
ck(schema_text() == baseline, "with no placer the spawn schema is byte-identical again")
local none = spawn.run({ task = "x", placement = "anywhere" })
ck(tostring(none):find("no placer for this placement", 1, true), "placement with no placer at all is refused")

-- a placer that fails to start is an error, not a hung id
swarm.add_placer("broken", { accepts = function() return true end,
  spawn = function() return nil, "host unreachable" end })
local b = spawn.run({ task = "x", placement = "any" })
ck(tostring(b):find("host unreachable", 1, true), "a placer's failure is reported: " .. tostring(b))
swarm.remove_placer("broken")

io.write(fails == 0 and "spawn_placers: ok\n" or string.format("spawn_placers: %d failed\n", fails))
os.exit(fails == 0 and 0 or 1)
