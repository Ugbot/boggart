-- coordinator_worktree.lua -- a worktree child and a pack-pinned child run
-- their turns on worker actors (actors-and-bus Phase 4; BSWARM-83).
--
-- A child with a worktree of its own (BMUX-148) reads, writes and runs bash
-- there because its main-side run_tool rewrites each tool's paths into it
-- (thread.in_workdir) and tools.bash_dir finds its record. Neither exists on
-- a worker, so such a child used to stay on the main thread. Here, with
-- api.agent_free_main on (so a turn on main is refused), a worktree child's
-- turn runs on an actor: a relative read resolves in its worktree and bash
-- starts there.
--
-- A child started under one pack revision calls that revision's tools by
-- name even after an upgrade (loader.with_pin). A worker has no packs
-- loaded, so on an actor such a tool was neither offered nor runnable. Here
-- the actor inherits the child's pin, offers the pinned tool and runs the
-- pinned version after a newer one went live.
-- Run: boggart --eval tests/coordinator_worktree.lua
local util = require("util")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

bog.userdir = os.tmpname() .. "_coordwt"
sys.mkdir_p(bog.userdir)
if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
auth.set("api_key", "test-key")
local perm = require("perm")
perm.state().mode = "auto"

-- The child's model, on its actor: calls each tool the task names in turn
-- ("call:<tool>:<json input>" lines), then reports where it ran, what it was
-- offered and every result it saw.
local CHILD = [=[
local json = require("json")
local round = 0
return {
  stream = function(body, sink)
    round = round + 1
    local first = body.messages[1] and body.messages[1].content
    if type(first) == "table" then first = first[1] and first[1].text end
    local calls = {}
    for name, input in tostring(first):gmatch("call:([%w_]+):(%b{})") do
      calls[#calls + 1] = { name = name, input = json.decode(input) }
    end
    local c = calls[round]
    if c then
      return { role = "assistant", content = { { type = "tool_use", id = "c" .. round,
        name = c.name, input = c.input } } }, "tool_use"
    end
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "on-actor" or "on-main"
    local offered = {}
    for _, t in ipairs(body.tools or {}) do offered[#offered + 1] = t.name end
    table.sort(offered)
    local seen = {}
    for _, m in ipairs(body.messages) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" then
          seen[#seen + 1] = "[" .. (type(b.content) == "string" and b.content or json.encode(b.content)) .. "]"
        end
      end
    end
    local text = string.format("child %s offered=%s seen=%s", where,
      table.concat(offered, ","), table.concat(seen, ""))
    if sink then sink(text) end
    return { role = "assistant", content = { { type = "text", text = text } },
      usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
  end,
}
]=]

local function run_child(p)
  local rec = bog.thread.new_agent(p, nil)
  bog.sched.add(rec.id, coroutine.create(function() bog.thread._run(rec, p.task) end))
  bog.sched.run()
  return rec, rec.answer_text or ""
end

bog.api.agent_free_main = true
bog.thread.child_actors = true
bog.thread.child_actor_setup = CHILD
local main0 = bog.api.main_turns

-- ---- a worktree child on an actor -------------------------------------------
local wd = os.tmpname() .. "_wt"
sys.mkdir_p(wd)
util.write_file(wd .. "/hello.txt", "WT-CONTENT")
-- as threadkids.claim_root does for a worktree it made: the child's tree is
-- inside the parent's workspace (here the process's directory) while it runs
perm.add_child_root(sys.cwd(), wd)
local okw, recw, out = pcall(run_child, { workdir = wd,
  task = 'call:read:{"path":"hello.txt"} call:write:{"path":"made.txt","content":"MADE"} call:bash:{"command":"pwd"}' })
ok(okw, "the worktree child ran (" .. tostring(okw and "" or recw) .. ")")
out = out or ""
ok(bog.thread.on_actor({ workdir = wd, opts = recw and recw.opts }) == true,
  "a worktree child is placed on an actor")
ok(out:find("child on-actor", 1, true), "its turn ran on a worker actor (" .. out .. ")")
ok(out:find("WT-CONTENT", 1, true), "a relative read resolved in its worktree (" .. out .. ")")
ok(util.read_file(wd .. "/made.txt") == "MADE", "a relative write landed in its worktree")
local base = wd:match("([^/]+)$")
ok(out:find("/" .. base .. "]", 1, true) or out:find("/" .. base .. "\n", 1, true),
  "bash started in its worktree")
ok(bog.api.main_turns == main0, "no agent turn started on the main thread")
perm.remove_child_root(sys.cwd(), wd)

-- ---- a pack-pinned child on an actor ----------------------------------------
local loader = require("extensions.loader")
local function write_pack(version)
  local dir = bog.userdir .. "/src/pin-" .. version
  sys.mkdir_p(dir .. "/tools")
  util.write_file(dir .. "/pack.lua", "return { format = 1, id = 'acme.pin', version = '"
    .. version .. "', host = '^1.0', tools = { acme_pinned = 'tools/t.lua' } }")
  util.write_file(dir .. "/tools/t.lua", "return { description = 'pinned fixture', body = "
    .. string.format("%q", "return 'pinned " .. version .. "'") .. " }\n")
  return dir
end
assert(loader.install(write_pack("1.0.0")))
assert(loader.install(write_pack("2.0.0")))
assert(loader.activate("acme.pin", "1.0.0"))
main0 = bog.api.main_turns
local p = { task = 'call:acme_pinned:{}' }
local rec = bog.thread.new_agent(p, nil)
ok(rec.skill_pin and rec.skill_pin.packs["acme.pin"].version == "1.0.0", "the child is pinned to v1")
assert(loader.activate("acme.pin", "2.0.0"))
bog.sched.add(rec.id, coroutine.create(function() bog.thread._run(rec, p.task) end))
bog.sched.run()
local pout = rec.answer_text or ""
ok(pout:find("child on-actor", 1, true), "the pinned child ran on an actor (" .. pout .. ")")
ok(("," .. (pout:match("offered=(%S*)") or "") .. ","):find(",acme_pinned,", 1, true),
  "its pack tool was offered on the actor")
ok(pout:find("[pinned 1.0.0]", 1, true), "the actor ran the pinned v1 tool after v2 went live (" .. pout .. ")")
ok(not pout:find("pinned 2.0.0", 1, true), "never the active v2")
ok(bog.api.main_turns == main0, "no agent turn started on the main thread")

bog.api.agent_free_main = false
bog.thread.child_actors = false
bog.thread.child_actor_setup = nil
io.write(string.format("coordinator_worktree: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
