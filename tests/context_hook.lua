-- context_hook.lua -- plan_new and `tracker task create` consult an installed
-- context provider and record what it cited (lua/context_hook.lua). A fake
-- provider stands in for a knowledge base; a failing one must not block.
for _, t in ipairs{ "trk_projects", "trk_tasks", "trk_criteria", "trk_deps", "trk_tags", "trk_tag_rules", "trk_commits", "trk_issues" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
bog.store.kv_del("config.tracker.backend")
local hook = require("context_hook")
local tc = require("tracker_core")
local plansup = require("plansup")
local tools = require("tools")
plansup.ensure(bog.db)

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n)
  ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s))
end

local tag = "ctxhook-" .. os.time() .. "-" .. math.random(100000, 999999)
local function plan_context(out)
  local id = tonumber(tostring(out):match("plan #(%d+)"))
  local row = id and bog.db:query("SELECT context FROM plans WHERE id=?", { id })[1]
  if id then
    bog.db:run("DELETE FROM plan_steps WHERE plan_id=?", { id })
    bog.db:run("DELETE FROM plans WHERE id=?", { id })
  end
  return row and row.context
end
local function task_desc(out)
  local key = tostring(out):match("`(CTX%-%d+)`")
  local row = key and bog.db:query("SELECT description FROM trk_tasks WHERE key=?", { key })[1]
  return row and row.description
end

ok(tc.call{ noun = "project", action = "create", key = "CTX", name = "ctx" }:find("Created project"), "project")

-- ---- no provider: nothing changes --------------------------------------------
hook.set_provider(nil)
ok(hook.consult("x", "plan") == nil, "consult is nil with no provider")
local out = tools.run("plan_new", { goal = tag .. " plain", context = "keep", project = tag })
ok(plan_context(out) == "keep", "plan context untouched with no provider")
ok(task_desc(tc.call{ noun = "task", action = "create", project = "CTX", title = "plain", description = "d" }) == "d",
  "ticket description untouched with no provider")

-- ---- a provider with two records ---------------------------------------------
local seen = {}
ok(hook.set_provider("fake-kb", function(req)
  seen[#seen + 1] = req
  return {
    { id = "urn:rec:decision-1", title = "Use the queue", status = "decided" },
    { iri = "urn:rec:research-2", title = "Queue benchmarks" },
    { title = "no id: dropped" },
  }
end), "provider installs")
ok(hook.provider() == "fake-kb", "provider is named")

out = tools.run("plan_new", { goal = tag .. " queue rework", context = "step note", project = tag })
has(out, "urn:rec:decision-1", "plan_new reply cites record 1")
local ctx = plan_context(out)
has(ctx, "step note", "plan context keeps the caller's text")
has(ctx, "urn:rec:decision-1 [decided] Use the queue", "plan context cites record 1")
has(ctx, "urn:rec:research-2", "plan context cites record 2")
ok(not tostring(ctx):find("no id", 1, true), "records without an id are dropped")
ok(seen[1] and seen[1].kind == "plan" and seen[1].topic == tag .. " queue rework", "plan topic is the goal")
ok(seen[1] and seen[1].timeout <= 5, "provider is given a timeout of at most 5 s")

local tout = tc.call{ noun = "task", action = "create", project = "CTX", title = "Rework the queue", description = "why" }
local desc = task_desc(tout)
has(desc, "why", "ticket keeps its description")
has(desc, "urn:rec:decision-1", "ticket description cites record 1")
has(desc, "urn:rec:research-2", "ticket description cites record 2")
ok(seen[2] and seen[2].kind == "task" and seen[2].topic:find("Rework the queue", 1, true), "ticket topic is its title")

-- ---- a failing provider: success, with an unreachable note --------------------
hook.set_provider("fake-kb", function() return nil, "connection refused" end)
out = tools.run("plan_new", { goal = tag .. " down", project = tag })
has(out, "plan #", "plan still created when the provider fails")
has(plan_context(out), "fake-kb unreachable (connection refused)", "plan records the failure")
desc = task_desc(tc.call{ noun = "task", action = "create", project = "CTX", title = "down" })
has(desc, "fake-kb unreachable", "ticket created and records the failure")

hook.set_provider("fake-kb", function() error("boom") end)
desc = task_desc(tc.call{ noun = "task", action = "create", project = "CTX", title = "raises" })
has(desc, "unreachable (raised:", "a raising provider is recorded, not propagated")

-- an answer past the budget is discarded, not acted on
local uv = require("uv")
local saved = hook.TIMEOUT
hook.TIMEOUT = 0.02
hook.set_provider("fake-kb", function()
  local t0 = uv.hrtime()
  while (uv.hrtime() - t0) / 1e9 < 0.05 do end
  return { { id = "urn:rec:late" } }
end)
desc = task_desc(tc.call{ noun = "task", action = "create", project = "CTX", title = "slow" })
has(desc, "timed out", "a late answer is recorded as a timeout")
ok(not tostring(desc):find("urn:rec:late", 1, true), "and its records are not cited")
hook.TIMEOUT = saved
ok(hook.TIMEOUT <= 5, "the default budget is at most 5 s")

hook.set_provider(nil)
io.write(string.format("context_hook: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
