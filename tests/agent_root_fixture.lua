-- agent_root_fixture.lua -- shared setup for agent_root_git and
-- agent_root_tools: three directories (A and B, one per agent, and P, where
-- the process sits) and run(), which drives one agent in A and one in B
-- through a scripted list of tool calls and returns what each was told.
return function(name)
  local uv = require("uv")
  local F, fails = {}, 0
  function F.ck(cond, msg) if not cond then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
  function F.write(path, s) local f = assert(io.open(path, "wb")); f:write(s); f:close() end
  function F.read(path) local f = io.open(path, "rb"); if not f then return nil end
    local s = f:read("a"); f:close(); return s end

  local home = uv.cwd()
  F.base = uv.fs_realpath(assert(uv.fs_mkdtemp(sys.tmpdir() .. "/bog-" .. name .. "-XXXXXX")))
  for _, n in ipairs({ "A", "B", "P" }) do F[n] = F.base .. "/" .. n; sys.mkdir_p(F[n]) end

  bog.userdir = F.base .. "/home"
  sys.mkdir_p(bog.userdir)
  if bog.db then bog.db:close() end
  bog.db = nil
  bog.store.open()
  swarm.attach(bog.db)
  bog.sched = require("sched")
  bog.skills, bog.agents, bog.thread = require("skills"), require("agents"), require("thread")
  bog.tools_swarm = require("tools_swarm")
  bog.tools_swarm.register()
  if bog.dispatch and bog.dispatch.set_enabled then pcall(bog.dispatch.set_enabled, false) end
  bog.approve = function() return true end

  local script = {}
  local real_opts = bog.thread.agent_opts
  bog.thread.agent_opts = function(rec)
    local o = real_opts(rec)
    o.stream = function()
      local call = script[rec.id] and table.remove(script[rec.id], 1)
      if call then
        return { role = "assistant", usage = { output_tokens = 1 }, content = { { type = "tool_use",
          id = "t" .. tostring(#script[rec.id]), name = call[1], input = call[2] } } }, "tool_use"
      end
      return { role = "assistant", content = { { type = "text", text = "done" } }, usage = { output_tokens = 1 } }, "end_turn"
    end
    return o
  end

  -- run({A = {{tool, input}...}, B = ...}) -> {A = {result...}, B = ...}: both
  -- agents at once, one tool call a round
  function F.run(calls)
    local recs, out = {}, {}
    for n, list in pairs(calls) do
      local id = bog.thread.spawn({ task = "work in " .. n, workdir = F[n], model = "mock" })
      script[id] = list
      recs[n] = bog.thread.live_recs[id]
    end
    bog.sched.run()
    for n, rec in pairs(recs) do
      out[n] = {}
      for _, m in ipairs(rec.session.messages) do
        for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
          if b.type == "tool_result" then out[n][#out[n] + 1] = tostring(b.content) end
        end
      end
    end
    return out
  end

  function F.finish()
    uv.chdir(home)
    if bog.db then bog.db:close(); bog.db = nil end
    sys.rmtree(F.base)
    if fails > 0 then io.write(string.format("FAIL %s: %d check(s) failed\n", name, fails)); os.exit(1) end
    io.write("ok  ", name, "\n")
    os.exit(0)
  end
  return F
end
