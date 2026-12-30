-- testrun/history.lua -- what earlier runs say about this one (docs/testrun.md,
-- "Flakes and the ratchet").
--
--   local h = history.open(plan, cell)       -- nil when there is no store
--   local last_green, flaked = h:lookup()    -- suite -> tests, suite -> flaky runs
--   h:record(verdict)
--
-- The rows live in the run store (runstore.tests). A suite's rows are found by
-- the project and the selector: its name, the cell, and the tests a caller
-- narrowed it to. The suite's own cmd and args are not in it, so narrowing
-- those is seen as the drop it is.
--
-- Every checkout of a repository shares the rows, but a green run only binds a
-- checkout that contains it: its commit must be an ancestor of HEAD, so a
-- branch from before some tests were added is not blamed for lacking them. A
-- green run of an uncommitted tree binds only the checkout it ran in.
local M = {}
M.__index = M

local git = function(root, args) return require("testrun.verdict").git(root, args) end

local function store() return require("runstore").tests end

-- project(root[, sha]) -> the key every checkout of a repository shares, the
-- real root, HEAD
function M.project(root, sha)
  if sha == nil then sha = require("testrun.verdict").git_state(root) end
  root = require("uv").fs_realpath(root) or root
  local project = root
  if sha then
    -- The common dir is one per repository, whichever worktree this is; the
    -- path inside it tells apart the projects of one repository.
    local common = git(root, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
    local prefix = git(root, { "rev-parse", "--show-prefix" })
    if common and prefix then project = common:gsub("%s+$", "") .. "\0" .. prefix:gsub("%s+$", "") end
  end
  return project, root, sha
end

function M.open(plan, cell, sha)
  if not (bog and bog.db) or type(plan.root) ~= "string" then return nil end
  local project, root
  project, root, sha = M.project(plan.root, sha)
  return setmetatable({ root = root, project = project, sha = sha or nil, cell = tostring(cell or ""), plan = plan,
                        ancestors = {} }, M)
end

function M:selector(spec)
  local only = {}
  for i, id in ipairs(spec.select_tests or {}) do only[i] = tostring(id) end
  table.sort(only)
  return require("hash_c").sha256(table.concat({ spec.name, self.cell, table.unpack(only) }, "\0"))
end

-- Is commit a in the history of commit b (or b itself)?
function M:within(a, b)
  if a == b then return true end
  local key = a .. ".." .. b
  if self.ancestors[key] == nil then
    self.ancestors[key] = git(self.root, { "merge-base", "--is-ancestor", a, b }) ~= nil
  end
  return self.ancestors[key]
end

-- Tests collected by the green run that binds this checkout: the newest, unless
-- one of a later commit binds it too (a run made in an older checkout since
-- says nothing about the tests added after it).
function M:last_green(spec)
  local best
  for _, g in ipairs(store().greens(self.project, self:selector(spec))) do
    local here = g.root == self.root
    if here or g.dirty == 0 then
      if g.sha == "" or not self.sha then
        if here then best = best or g end
      elseif self:within(g.sha, self.sha)
          and (not best or (best.sha ~= g.sha and best.sha ~= "" and self:within(best.sha, g.sha))) then
        best = g
      end
    end
  end
  return best and best.collected
end

function M:lookup()
  local green, flaked = {}, {}
  for _, s in ipairs(self.plan.suites or {}) do
    green[s.name] = self:last_green(s)
    local runs, n = {}, 0
    for _, f in ipairs(store().flakes(self.project, self:selector(s))) do
      if not runs[f.run_id] then runs[f.run_id] = true; n = n + 1 end
    end
    if n > 0 then flaked[s.name] = n end
  end
  return green, flaked
end

-- One row per suite that passed outright, and one per flaky test. A flaky, held
-- back or skipped suite sets no new mark.
function M:record(v)
  local json = require("json")
  local specs = {}
  for _, s in ipairs(self.plan.suites or {}) do specs[s.name] = s end
  for _, e in ipairs(v.suites == json.array and {} or v.suites) do
    local sel = self:selector(specs[e.name] or e)
    if e.verdict == "pass" and not e.cached and not e.flaky and e.rule ~= "quarantined" and e.expect ~= "fail" then
      store().add_green(self.project, sel, { root = self.root, sha = self.sha, dirty = v.dirty == true, run_id = v.run_id,
                                             collected = require("testrun.verdict").collected(e) })
    end
  end
  for _, t in ipairs(v.tests == json.array and {} or v.tests) do
    if t.status == "flaky" then
      local level = "suite"
      for _, e in ipairs(v.suites) do if e.name == t.suite then level = e.flaky_level or "test" end end
      store().add_flake(self.project, self:selector(specs[t.suite] or { name = t.suite }),
        { test = t.id, level = level, mode = v.mode, seed = v.seed, run_id = v.run_id })
    end
  end
end

return M
