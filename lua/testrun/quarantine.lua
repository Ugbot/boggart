-- testrun/quarantine.lua -- a known-bad test that runs and does not gate, for a
-- while and with a person's yes (docs/testrun.md, "Quarantine").
--
--   local q, err = quarantine.propose(plan, { test = "unit::t", owner=, ticket=, days=, reason=, by= })
--   quarantine.approve(plan, q.id, name)          -- a person, from their own shell
--   local by_suite = quarantine.active(root)      -- the verdict: { unit = { t = entry } }
--
-- An entry has an owner, a ticket and an end. Anybody may propose one; it does
-- nothing until a person approves it, and nothing again once it has ended. A
-- suite that expects to fail guards the harness itself: its tests are refused
-- here and the verdict ignores an entry for one. The entries belong to the
-- repository, so every checkout of it sees them.
local M = {}

M.MAX_DAYS = 90
M.MAX_OPEN = 200           -- pending and approved, per project
M.PENDING = "it does nothing until a person approves it: boggart test --quarantine-approve %d"

local function store() return require("runstore").tests end

local function text(what, v, max)
  if type(v) ~= "string" or not v:find("%S") then return nil, "a quarantine needs " .. what end
  if #v > max or v:find("%c") then return nil, what .. " must be one line of at most " .. max .. " bytes" end
  return v
end

local function project(plan) return (require("testrun.history").project(plan.root)) end

-- The suite as the manifest declares it for this host, or nil, why not.
local function suite_of(plan, name)
  for _, s in ipairs(plan.suites) do
    if s.name == name then
      if s.expect == "fail" then
        return nil, string.format("suite '%s' expects to fail: a guard's tests are never quarantined", name)
      end
      return s
    end
  end
  return nil, string.format("no suite '%s' in the manifest for this host", name)
end

-- propose(plan, e) -> entry | nil, err. plan: every suite, no profile.
function M.propose(plan, e)
  local id, err = text("a test, as <suite>::<test>", e.test, 1000)
  if not id then return nil, err end
  local suite, test = id:match("^([^:]+)::(.+)$")
  if not suite then return nil, "a quarantine is for one test, as <suite>::<test>, not '" .. id .. "'" end
  local ok, why = suite_of(plan, suite)
  if not ok then return nil, why end
  local row = { suite = suite, test = test, by = e.by == "human" and "human" or "agent" }
  for _, f in ipairs({ { "owner", "an owner" }, { "ticket", "a ticket" }, { "reason", "a reason" } }) do
    row[f[1]], err = text(f[2], e[f[1]], 300)
    if err then return nil, err end
  end
  local days = math.tointeger(tonumber(e.days))
  if not days or days < 1 or days > M.MAX_DAYS then
    return nil, string.format("a quarantine needs an end: days from 1 to %d", M.MAX_DAYS)
  end
  row.expires = os.time() + days * 86400
  local n = store().add_quarantine(project(plan), row, M.MAX_OPEN)
  if not n then return nil, string.format("%s is in a quarantine already, or %d are open", id, M.MAX_OPEN) end
  return store().quarantine(project(plan), n)
end

-- approve(plan, id, name) -> entry | nil, err. The caller has made sure that a
-- person asks.
function M.approve(plan, id, name)
  local p = project(plan)
  local e = store().quarantine(p, id)
  if not e then return nil, "no quarantine #" .. tostring(id) .. " in this project" end
  local ok, why = suite_of(plan, e.suite)
  if not ok then return nil, why end
  if not store().set_quarantine(p, id, "pending", "approved", name) then
    return nil, string.format("quarantine #%d is %s", id, M.state(e))
  end
  return store().quarantine(p, id)
end

-- finish(plan, id, name): the test gates again. Anybody may, it only makes a
-- gate stricter.
function M.finish(plan, id, name)
  local p = project(plan)
  if store().set_quarantine(p, id, "pending", "ended", name) or store().set_quarantine(p, id, "approved", "ended", name) then
    return store().quarantine(p, id)
  end
  return nil, "no open quarantine #" .. tostring(id) .. " in this project"
end

function M.state(e)
  if (e.state == "pending" or e.state == "approved") and e.expires <= os.time() then return "expired" end
  return e.state
end

function M.list(plan) return store().quarantines(project(plan)) end

-- active(root) -> { [suite] = { [test id] = entry } }, the approved ones that
-- have not ended. Raises when the store cannot be read.
function M.active(root)
  if not (bog and bog.db) or type(root) ~= "string" or not store().any_quarantine() then return {} end
  local out = {}
  for _, e in ipairs(store().quarantines((require("testrun.history").project(root)))) do
    if M.state(e) == "approved" then
      out[e.suite] = out[e.suite] or {}
      out[e.suite][e.test] = e
    end
  end
  return out
end

function M.line(e)
  return string.format("#%d %s %s::%s until %s, owner %s, ticket %s, proposed by %s%s: %s", e.id, M.state(e), e.suite, e.test,
    os.date("%Y-%m-%d", e.expires), e.owner, e.ticket, e.by,
    e.state == "approved" and ", approved by " .. e.decided_by or "", e.reason)
end

return M
