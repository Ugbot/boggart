-- spawn_skill_unit.lua -- a child spawned to carry out skills runs their
-- lifecycle (BCALL-1, BCALL-2; docs/callables.md "When the lifecycle runs").
--
-- spawn{ skills = {...} } is a unit invocation: each skill's `before` runs at
-- the child's start and may answer for it with { done } (no model call at all)
-- or { set } facts its first turn starts with; its verify FUNCTION gates the
-- child's result; its `finally` always runs. A provided tool declaring
-- `saves = "path"` records the file it wrote into the unit's ctx, so a verify
-- FUNCTION can check the file the model chose. A child given skills by any
-- other route (here: thread.spawn without unit_skills, as a routed delegate
-- is) runs none of it.
--
-- Deterministic model: every agent's call goes through a scripted transport
-- (opts.stream) injected by wrapping thread.agent_opts. The scheduler, the bus,
-- the spawn and await tools and the exit contract are the real ones.
-- Run: boggart --eval tests/spawn_skill_unit.lua
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n  got:  ", tostring(a), "\n  want: ", tostring(b), "\n") end
end

require("toolsearch").mode = function() return false end
bog.userdir = os.tmpname() .. "_boggart_skill_unit_test"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)

bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
auth.set("api_key", "test-key")
bog.thread.max_agents = 32 -- finished children count, and every case spawns its own
if bog.dispatch and bog.dispatch.set_enabled then pcall(bog.dispatch.set_enabled, false) end
bog.approve = function() return true end
require("uv").os_setenv("BOGGART_HEADLESS_POLICY", "allow")

-- ---- test skills ------------------------------------------------------------
local counts = { done_before = 0, done_finally = 0, facts_finally = 0, plain_before = 0 }
local finally_saw
local function skill(name, def)
  package.preload["skills." .. name] = function() return def end
  package.loaded["skills." .. name] = nil
end
skill("__u_done", {
  description = "answers in code when it can", instructions = "answer the question",
  before = function()
    counts.done_before = counts.done_before + 1
    return { done = "answered by code" }
  end,
  finally = function() counts.done_finally = counts.done_finally + 1 end,
})
skill("__u_facts", {
  description = "threads gathered facts into the turn",
  before = function() return { set = { fact = "FACT-7781" } } end,
  instructions = function(ctx) return "The pinned fact is " .. ((ctx and ctx.fact) or "(not gathered)") .. "." end,
  finally = function(_, res) counts.facts_finally = counts.facts_finally + 1; finally_saw = res end,
})
skill("__u_verify", {
  description = "a code check of the child's answer", instructions = "say GOOD",
  verify = function(res) return tostring(res):find("GOOD", 1, true) and true or "answer lacks GOOD" end,
})
skill("__u_plain", {
  description = "counts its setup runs", instructions = "do the work",
  before = function() counts.plain_before = counts.plain_before + 1; return { set = { x = 1 } } end,
})
local drafts = bog.userdir .. "/drafts"
sys.mkdir_p(drafts)
skill("__u_saves", {
  description = "writes a draft and checks the file it wrote", instructions = "save a draft",
  provides = {
    save_draft = {
      description = "save the draft", saves = "path", effect = "pure",
      input_schema = { type = "object", properties = { path = { type = "string" }, text = { type = "string" } } },
      run = function(a)
        local f = assert(io.open(a.path, "w")); f:write(a.text or ""); f:close()
        return "saved " .. a.path
      end,
    },
  },
  verify = function(_, ctx)
    local p = ctx and ctx.saved_path
    if not p then return "no draft was saved" end
    local f = io.open(p, "r")
    if not f then return "the saved draft is missing: " .. p end
    local text = f:read("a"); f:close()
    if text:find("delve", 1, true) then return "draft " .. p .. " uses a banned word" end
    return true
  end,
})
require("tools").materialize_skill("__u_saves", true)
ok(bog.tools.registry["skill____u_saves__save_draft"] ~= nil, "the provided save tool is registered")

-- ---- scripted transport -----------------------------------------------------
local calls, scripts, systems = {}, {}, {}
local function text_of(msg)
  if type(msg.content) == "string" then return msg.content end
  local t = {}
  for _, b in ipairs(msg.content or {}) do
    if b.type == "text" then t[#t + 1] = b.text end
    if b.type == "tool_result" then t[#t + 1] = tostring(b.content) end
  end
  return table.concat(t, "\n")
end
local function script_for(rec, body)
  if scripts[rec.id] then return scripts[rec.id] end
  local mark = text_of(body.messages[1] or {}):match("T:(%w+)")
  scripts[rec.id] = mark and scripts[mark]
  return scripts[rec.id]
end
local real_agent_opts = bog.thread.agent_opts
bog.thread.agent_opts = function(rec)
  local o = real_agent_opts(rec)
  o.stream = function(body, sink)
    calls[rec.id] = (calls[rec.id] or 0) + 1
    if calls[rec.id] == 1 then
      local sys_text = body.system
      if type(sys_text) ~= "string" then sys_text = json.encode(sys_text) end
      systems[rec.id] = sys_text
    end
    local fn = script_for(rec, body)
    local msg, stop
    if fn then msg, stop = fn(body, calls[rec.id]) end
    msg = msg or { role = "assistant", content = { { type = "text", text = "(no script)" } } }
    for _, b in ipairs(msg.content) do if b.type == "text" and sink then sink(b.text) end end
    msg.usage = { input_tokens = 10, output_tokens = 5 }
    return msg, stop or "end_turn"
  end
  return o
end
local function say(text) return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn" end
local function call(text, id, name, input)
  return { role = "assistant", content = {
    { type = "text", text = text },
    { type = "tool_use", id = id, name = name, input = input } } }, "tool_use"
end
local function last_result(body)
  local m = body.messages[#body.messages]
  for _, b in ipairs(m.content) do if b.type == "tool_result" then return b.content end end
end
local function root_like(title)
  local rec = bog.thread.new_agent{ title = title }
  rec.skills, rec.allow, rec.instructions = {}, nil, nil
  rec.opts = bog.thread.agent_opts(rec)
  return rec
end

-- Spawn one child with `skills` through the real spawn tool, await it, and
-- return its id and the await text.
local function spawn_and_await(skills, mark)
  local child, out
  local coord = root_like("coordinator " .. mark)
  scripts[coord.id] = function(body, n)
    if n == 1 then return call("Spawning.", "tu_s", "spawn", { task = "T:" .. mark .. " do it", skills = skills }) end
    if n == 2 then
      child = (json.decode(last_result(body)) or {}).spawned
      return call("Waiting.", "tu_a", "await", { ids = { child } })
    end
    out = last_result(body)
    return say("done")
  end
  bog.sched.add(coord.id, coroutine.create(function()
    bog.api.run_on(coord.session, "go", nil, coord.opts)
  end))
  bog.sched.run()
  return child, out
end

-- ===== 1. a before's { done } answers for the child: no model call ==========
do
  local child, out = spawn_and_await({ "__u_done" }, "done")
  ok(type(child) == "number", "spawn returned a child id")
  eq(calls[child], nil, "the child made no model call")
  eq(counts.done_before, 1, "the skill's before ran once")
  eq(counts.done_finally, 1, "its finally ran once, after the short-circuit")
  ok(out and out:find("answered by code", 1, true), "await carries the before's answer")
  ok(out and out:find("1 of 1 agents succeeded", 1, true), "and counts the child a success")
end

-- ===== 2. { set } facts reach the child's first turn; finally sees the result
do
  scripts.facts = function() return say("used the fact") end
  local child, out = spawn_and_await({ "__u_facts" }, "facts")
  eq(calls[child], 1, "the child ran one model call")
  ok(systems[child] and systems[child]:find("FACT-7781", 1, true),
    "the child's first prompt holds the fact its skill's before set")
  ok(systems[child] and not systems[child]:find("(not gathered)", 1, true),
    "and not the ambient prose")
  eq(counts.facts_finally, 1, "the finally ran once")
  ok(type(finally_saw) == "string" and finally_saw:find("used the fact", 1, true),
    "the finally saw the child's answer")
  ok(out and out:find("1 of 1 agents succeeded", 1, true), "the child succeeded")
end

-- ===== 3. a verify FUNCTION gates the child's result ========================
do
  scripts.badv = function() return say("this is fine") end
  local _, out = spawn_and_await({ "__u_verify" }, "badv")
  ok(out and out:find("0 of 1 agents succeeded", 1, true), "a failed code verify fails the child")
  ok(out and out:find("answer lacks GOOD", 1, true), "and says why")
  scripts.goodv = function() return say("GOOD work") end
  local _, out2 = spawn_and_await({ "__u_verify" }, "goodv")
  ok(out2 and out2:find("1 of 1 agents succeeded", 1, true), "a passing code verify lets it succeed")
end

-- ===== 4. the saved-file path reaches the verify (BCALL-2) =================
do
  local good, bad = drafts .. "/good.md", drafts .. "/bad.md"
  scripts.sgood = function(_, n)
    if n == 1 then return call("Saving.", "tu_d", "skill____u_saves__save_draft",
      { path = good, text = "a plain draft" }) end
    return say("saved it")
  end
  local _, out = spawn_and_await({ "__u_saves" }, "sgood")
  ok(out and out:find("1 of 1 agents succeeded", 1, true),
    "a clean draft at the path the model chose passes the code verify (" .. tostring(out) .. ")")
  scripts.sbad = function(_, n)
    if n == 1 then return call("Saving.", "tu_d", "skill____u_saves__save_draft",
      { path = bad, text = "let us delve in" }) end
    return say("saved it")
  end
  local _, out2 = spawn_and_await({ "__u_saves" }, "sbad")
  ok(out2 and out2:find("0 of 1 agents succeeded", 1, true), "a bad draft fails the child")
  ok(out2 and out2:find(bad, 1, true), "the verify names the file the model wrote")
  scripts.snone = function() return say("I saved nothing") end
  local _, out3 = spawn_and_await({ "__u_saves" }, "snone")
  ok(out3 and out3:find("no draft was saved", 1, true), "no save: the verify says so")
  eq(bog.skills.open_units(), 0, "every unit scope was closed")
end

-- ===== 5. skills granted any other way do not run the lifecycle ============
do
  scripts.plain = function() return say("plain") end
  local before = counts.plain_before
  local id = bog.thread.spawn{ task = "T:plain go", skills = { "__u_plain" } }
  bog.sched.run()
  eq(counts.plain_before, before, "a child with skills but no unit never runs a before")
  eq(calls[id], 1, "and makes its model call")
end

-- ===== 6. outside a unit, a save is not recorded anywhere ==================
do
  local r = bog.tools.registry["skill____u_saves__save_draft"].run({ path = drafts .. "/x.md", text = "x" })
  ok(r:find("saved", 1, true), "the provided tool runs outside a unit")
  eq(bog.skills.record_saved(drafts .. "/x.md"), false, "and no unit takes the path")
end

-- ===== 7. skills.invoke records saves for its own verify =====================
do
  skill("__u_direct", {
    description = "direct unit with a saving body", instructions = "x",
    provides = { save = { description = "s", saves = "path", run = function() return "ok" end } },
    run = function(args) return bog.tools.registry["skill____u_direct__save"].run({ path = args.path }) end,
    verify = function(_, ctx) return ctx.saved_path == drafts .. "/direct.md" or ("saw " .. tostring(ctx.saved_path)) end,
  })
  require("tools").materialize_skill("__u_direct", true)
  local res = bog.skills.as_callable("__u_direct"):result({ path = drafts .. "/direct.md" })
  eq(res.status, "success", "a direct invocation's verify sees the path its tool saved: " .. tostring(res.error))
  eq(bog.skills.open_units(), 0, "and its scope is closed")
end

-- ===== 8. built-in write/edit need no save tool (BCALL-2) ===================
-- The skill is pure data: instructions, the two file tools, and a checker named
-- by verify = { tool, code = true }. Nothing in it mentions the path.
do
  skill("__u_checker", {
    description = "drafts with the built-in tools", instructions = "write a draft",
    tools = { "write", "edit" },
    provides = {
      check_draft = {
        description = "check a draft", effect = "read",
        input_schema = { type = "object", properties = { path = { type = "string" } } },
        body = [[
          if not args.path then return "VERDICT: ISSUE -- no draft was saved" end
          local text = assert(sys.read(args.path))
          if text:find("delve", 1, true) then return "looked\nVERDICT: ISSUE -- banned word in " .. args.path end
          return "looked\nVERDICT: PASS"]],
      },
    },
    verify = { tool = "check_draft", code = true },
  })
  require("tools").materialize_skill("__u_checker", true)
  local p = drafts .. "/builtin.md"
  scripts.wbad = function(_, n)
    if n == 1 then return call("Writing.", "tu_w", "write", { path = p, content = "let us delve in" }) end
    return say("wrote it")
  end
  local _, out = spawn_and_await({ "__u_checker" }, "wbad")
  ok(out and out:find("0 of 1 agents succeeded", 1, true), "a bad file written with `write` fails the run: " .. tostring(out))
  ok(out and out:find("VERDICT: ISSUE -- banned word in " .. p, 1, true), "with the checker's verdict, on the file written")
  scripts.wfix = function(_, n)
    if n == 1 then return call("Writing.", "tu_w", "write", { path = p, content = "let us delve in" }) end
    if n == 2 then return call("Fixing.", "tu_e", "edit", { path = p, old = "delve", new = "look" }) end
    return say("wrote and fixed it")
  end
  local _, out2 = spawn_and_await({ "__u_checker" }, "wfix")
  ok(out2 and out2:find("1 of 1 agents succeeded", 1, true), "the file fixed with `edit` passes: " .. tostring(out2))
  -- edit alone, on a file that already existed
  local f = assert(io.open(p, "w")); f:write("a plain draft"); f:close()
  scripts.ebad = function(_, n)
    if n == 1 then return call("Editing.", "tu_e", "edit", { path = p, old = "plain", new = "delve" }) end
    return say("edited it")
  end
  local _, out3 = spawn_and_await({ "__u_checker" }, "ebad")
  ok(out3 and out3:find("0 of 1 agents succeeded", 1, true), "a file only edited is checked too: " .. tostring(out3))
  scripts.wnone = function() return say("I wrote nothing") end
  local _, out4 = spawn_and_await({ "__u_checker" }, "wnone")
  ok(out4 and out4:find("no draft was saved", 1, true), "no write: the checker is told of no path")
  eq(bog.skills.open_units(), 0, "every unit scope was closed")
end

-- ===== 9. a declared save outranks built-in writes ==========================
do
  local reg = bog.tools.registry
  local seen, all
  skill("__u_both", {
    description = "saves a draft, then keeps notes", instructions = "x",
    provides = { save = { description = "s", saves = "path", run = function() return "ok" end } },
    run = function(args)
      reg.write.run({ path = drafts .. "/scratch.md", content = "before" })
      reg["skill____u_both__save"].run({ path = args.path })
      reg.write.run({ path = drafts .. "/notes.md", content = "after" })
      reg.write.run({ path = drafts, content = "a directory: this write fails" })
      return "ok"
    end,
    verify = function(_, ctx) seen, all = ctx.saved_path, table.concat(ctx.saved_paths, "|"); return true end,
  })
  require("tools").materialize_skill("__u_both", true)
  local res = bog.skills.as_callable("__u_both"):result({ path = drafts .. "/declared.md" })
  eq(res.status, "success", "the unit ran: " .. tostring(res.error))
  eq(seen, drafts .. "/declared.md", "notes written afterwards do not displace the declared deliverable")
  eq(all, drafts .. "/scratch.md|" .. drafts .. "/declared.md|" .. drafts .. "/notes.md",
    "saved_paths lists every file written, in order, and no failed write")
end

-- ===== 10. a child resumed in the middle of its work =========================
-- Its befores gather their facts again, but one that would answer "nothing to
-- do" (the conflicts it was to resolve are resolved) does not end it there.
do
  local ran, facts, closed
  skill("__u_mid", {
    description = "may have nothing to do", instructions = "x",
    before = function() return { done = "nothing to do", set = { fact = "f" } } end,
    finally = function() closed = true end,
  })
  local function unit(opts)
    ran, facts, closed = nil, nil, nil
    return bog.skills.unit({ "__u_mid" }, function(_, ctx) ran, facts = true, ctx.fact; return "worked" end, opts):result({})
  end
  local res = unit()
  ok(not ran and res.value == "nothing to do", "a new child is answered by its before")
  res = unit({ resumed = true })
  ok(ran and res.value == "worked", "a resumed one goes on with its turn")
  eq(facts, "f", "with the facts the before found")
  ok(closed, "and its finally runs")
end

if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)
io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
