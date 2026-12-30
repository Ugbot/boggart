-- testrun/cache.lua -- a suite whose inputs have not changed is not run again,
-- in loop mode (docs/testrun.md, "Reusing a result").
--
--   local c = cache.look(plan, opts, cell)   -- { hits = { suite -> result }, keys, why }
--   res = sched.run(plan, { cached = c.hits })
--   cache.keep(c, plan, res, verdict, opts)  -- the passes of this run
--
-- Only for a suite that declares `inputs`, as every build it needs does: what they
-- leave out is a change nobody sees here. A gate run never asks.
local json = require("json")
local dsl = require("testrun.dsl")

local M = { VERSION = 1, MAX_AGE = 7 * 86400, MAX_BODY = 1024 * 1024 }

local function store() return (bog and bog.db) and require("runstore").tests or nil end

-- Which program a name is now: an upgraded one is another tool.
local function program(name, root, path)
  local uv = require("uv")
  local tries = {}
  if name:find("/", 1, true) then tries[1] = name:sub(1, 1) == "/" and name or root .. "/" .. name
  else for d in tostring(path):gmatch("[^:]+") do tries[#tries + 1] = d .. "/" .. name end end
  for _, p in ipairs(tries) do
    local st = uv.fs_stat(p)
    if st and st.type == "file" then
      return string.format("%s %d %d.%d", uv.fs_realpath(p), st.size, st.mtime.sec, st.mtime.nsec)
    end
  end
end

-- s with the tokens a plan has values for.
local function expand(plan, s)
  local cell = plan.cell or {}
  return dsl.expand(s, { root = plan.root, ["cell.os"] = cell.os, ["cell.arch"] = cell.arch, ["cell.tier"] = cell.tier })
end

-- The patterns of some `inputs` and `files` values, relative to the root.
function M.globs(plan, lists)
  local out = {}
  for _, list in ipairs(lists) do
    for _, g in ipairs(type(list) == "table" and list or { list }) do
      g = expand(plan, g)
      out[#out + 1] = g:sub(1, #plan.root + 1) == plan.root .. "/" and g:sub(#plan.root + 2) or g
    end
  end
  return out
end

-- key(plan, suite, x) -> key | nil, why its result cannot be reused
local function key(plan, s, x)
  local steps, lists = { s }, { s.files or {} }
  for _, n in ipairs(s.needs or {}) do
    for _, b in ipairs(plan.builds) do if b.name == n then steps[#steps + 1] = b end end
  end
  local parts = { version = M.VERSION, harness = require("testrun.golden").digest(), exe = program(require("uv").exepath(), "", ""),
                  root = plan.root, cell = x.cell, sandbox = x.sandbox, project = plan.project, settings = plan.settings, steps = {} }
  for i, st in ipairs(steps) do
    local what = i == 1 and "" or "build '" .. st.name .. "': "
    if not st.inputs or #st.inputs == 0 then return nil, what .. "it declares no inputs" end
    if not st.argv then return nil, what .. "its cmd does not name the program" end
    if st.trust == "shell" or st.trust == "inferred" then return nil, what .. "what a shell command runs is not known" end
    local tool = program(expand(plan, st.argv[1]), plan.root, x.path)
    if not tool then return nil, what .. "there is no " .. tostring(st.argv[1]) end
    parts.steps[i] = { spec = st, tool = tool, env = x.env[(i == 1 and "suite " or "build ") .. st.name] }
    lists[#lists + 1] = st.inputs
  end
  local globs = M.globs(plan, lists)
  local protect = require("testrun.protect")
  local files, cut = protect.collect(plan.root, globs)
  if cut then return nil, "too many files are inputs" end
  -- a misspelt one would hide every change it was meant to see
  for _, g in ipairs(globs) do
    local any = false
    for rel in pairs(files) do any = any or protect.match(rel, { g }) ~= nil end
    if not any then return nil, "the input " .. g .. " names no file" end
  end
  for rel, h in pairs(files) do
    if not h:find("^%x+$") then return nil, "the input " .. rel .. " is a link or too large to read" end
  end
  parts.files = files
  return "suite:" .. require("hash_c").sha256(require("testrun.plan").encode(parts))
end

local function keys(plan, opts, cell)
  local out, why, any = {}, {}, false
  for _, s in ipairs(plan.suites) do any = any or s.inputs ~= nil end
  if not any then return out, why end
  local overlaid = #require("testrun.golden").overlay() > 0
  local sb = require("testrun.confine").ready(plan, opts.workspace)
  local held = sb and sb.held and "/" .. sb.held.mode .. "/" .. sb.held.network or ""
  local x = { cell = cell, sandbox = sb and sb.name and sb.name .. held, env = {}, path = (opts.parent_env or {}).PATH or os.getenv("PATH") or "" }
  for _, st in ipairs(require("testrun.sched").explain_env(plan, opts).steps) do x.env[st.kind .. " " .. st.name] = st.digest end
  for _, s in ipairs(plan.suites) do
    if s.inputs and overlaid then why[s.name] = "Lua files in the data directory change this Boggart"
    elseif s.inputs then out[s.name], why[s.name] = key(plan, s, x) end
  end
  return out, why
end

function M.look(plan, opts, cell)
  local c = { hits = {}, cell = cell }
  c.keys, c.why = keys(plan, opts, cell)
  local st = store()
  for name, k in pairs(st and c.keys or {}) do
    local okj, hit = pcall(json.decode, st.baseline(k) or "")
    if okj and type(hit) == "table" and (tonumber(hit.at) or 0) > os.time() - M.MAX_AGE then
      if hit.tests == json.array then hit.tests = {} end
      hit.at = nil
      c.hits[name] = hit
    end
  end
  return c
end

-- Plain passes of this run. The keys are made again: a file that changed while the
-- suites ran belongs to neither state.
function M.keep(c, plan, res, v, opts)
  local st = store()
  if not st or not next(c.keys) or res.status ~= "ok" then return end
  local now = keys(plan, opts, c.cell)
  local raw = {}
  for _, s in ipairs(res.suites) do raw[s.name] = s end
  for _, e in ipairs(v.suites) do
    local r, k = raw[e.name], c.keys[e.name]
    if k and k == now[e.name] and not r.cached_from and e.verdict == "pass" and e.rule == "pass" and r.status == "pass" and not r.flaky then
      local tests = {}
      for _, t in ipairs(r.tests or {}) do tests[#tests + 1] = { id = t.id, status = t.status, ms = t.ms } end
      local body = json.encode({ at = os.time(), status = "pass", cached_from = res.run_id, code = r.code, counts = r.counts, trust = r.trust,
        tests = #tests > 0 and tests or json.array, dir = r.dir, log = r.log, env_digest = r.env_digest, sandbox = r.sandbox,
        network_enforced = r.network_enforced, ms = 0 })
      if #body <= M.MAX_BODY then st.set_baseline(k, body) end
    end
  end
end

return M
