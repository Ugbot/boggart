-- testrun/affected.lua -- only the suites a change can touch, in loop mode
-- (docs/testrun.md, "Affected selection").
--
--   plan = affected.narrow(plan, since)
--
-- A suite is touched when a changed file is one of its `inputs` or `files`, or an input
-- of a build it needs. One that declares no inputs, needs a build that declares none, or
-- has a pattern that names no file always runs: nobody knows what touches it.
local protect = require("testrun.protect")

local M = { MAX = 100 }

local function git(root, ...)
  local r = require("proc").run{ argv = { "git", "-C", root, ... }, timeout_s = 30, grace_s = 1 }
  return r.code == 0 and not r.truncated and r.out or nil
end

-- changed(root, since) -> { file }, commit, { file git knows } | nil, why.
-- Files relative to root, `../` for those beside it.
function M.changed(root, since)
  local sha = since:sub(1, 1) ~= "-" and (git(root, "rev-parse", "--verify", "--quiet", since .. "^{commit}") or ""):match("^%x+")
  if not sha then return nil, "no commit " .. since .. " to compare with" end
  local prefix = (git(root, "rev-parse", "--show-prefix") or ""):gsub("%s+$", "")
  local up = ("../"):rep(select(2, prefix:gsub("/", "")))
  local function list(...)
    local text, out = git(root, ...), {}
    if not text then return nil end
    for path in text:gmatch("[^\0]+") do
      out[#out + 1] = path:sub(1, #prefix) == prefix and path:sub(#prefix + 1) or up .. path
    end
    return out
  end
  local out = list("diff", "--name-only", "--no-relative", "--no-renames", "--no-ext-diff", "-z", sha)
  local new = list("ls-files", "-z", "--others", "--exclude-standard", "--full-name", ":/")
  local known = list("ls-files", "-z", "--full-name", ":/")
  if not (out and new and known) then return nil, "git did not say what changed" end
  table.move(new, 1, #new, #out + 1, out)
  table.move(out, 1, #out, #known + 1, known)
  table.sort(out)
  return out, sha, known
end

-- narrow(plan, since) -> the plan with fewer suites and `affected` = { base, changed,
-- left_out, unclaimed }; or with every suite and `unnarrowed`, why.
--   since   compare with this commit (default: where the checkout's task started,
--           else HEAD)
function M.narrow(plan, since)
  local p = {}
  for k, v in pairs(plan) do p[k] = v end
  local start = protect.start(plan.root)
  local changed, sha, known = M.changed(plan.root, since or start and start.sha or "HEAD")
  if not changed then p.unnarrowed = sha return p end
  local all, claimed, sound = false, {}, {}
  for _, rel in ipairs(changed) do
    -- a submodule or a nested repository: what changed inside it is not listed
    all = all or protect.is_config(rel) or sys.stat(plan.root .. "/" .. rel) == "dir"
  end
  local function names_a_file(g)
    for i = 1, sound[g] == nil and #known or 0 do
      if protect.match(known[i], { g }) then sound[g] = true break end
      if i % 5000 == 0 and coroutine.isyieldable() then require("proc").sleep(0.001) end
    end
    sound[g] = sound[g] or false
    return sound[g]
  end
  local builds, needed, spared, left = {}, {}, {}, {}
  for _, b in ipairs(plan.builds) do builds[b.name] = b end
  p.suites, p.builds = {}, {}
  for _, s in ipairs(plan.suites) do
    local lists, hit = { s.inputs or {}, s.files or {} }, all or not s.inputs
    for _, n in ipairs(s.needs or {}) do
      hit = hit or not builds[n].inputs
      lists[#lists + 1] = builds[n].inputs or {}
    end
    local globs = require("testrun.cache").globs(plan, lists)
    for _, g in ipairs(globs) do hit = hit or not names_a_file(g) end
    for _, rel in ipairs(changed) do
      if protect.match(rel, globs) then hit, claimed[rel] = true, true end
    end
    if hit then p.suites[#p.suites + 1] = s else left[#left + 1] = s.name end
    for _, n in ipairs(s.needs or {}) do (hit and needed or spared)[n] = true end
  end
  for _, b in ipairs(plan.builds) do
    if needed[b.name] or not spared[b.name] then p.builds[#p.builds + 1] = b end
  end
  local unclaimed = {}
  for _, rel in ipairs(changed) do
    if not claimed[rel] and not all and #unclaimed < M.MAX then unclaimed[#unclaimed + 1] = rel end
  end
  require("testrun.plan").stamp(p)
  p.affected = { base = sha, changed = #changed, left_out = left, unclaimed = unclaimed }
  return p
end

return M
