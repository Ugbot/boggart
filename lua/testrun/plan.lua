-- testrun/plan.lua -- turn a loaded manifest into an ordered plan.
--
--   local p, err = plan.make(m, { host = { os = "linux" }, cell = { tier = "asan" }, profile = "gate" })
--
-- 1. Unconditional declarations are taken as written.
-- 2. Each `when` declaration whose conditions hold for this host and cell is
--    merged over the declaration of the same kind and name (env tables merge by
--    key; every other field is replaced), or, if there is none, stands as a
--    declaration of its own. `when` settings (timeout_mult) go to p.settings.
-- 3. A profile, when given, selects the suites carrying any of its labels and
--    the builds those suites need.
-- 4. Checks: every suite has an adapter, an `exit` or `tap` suite has a cmd, every
--    `needs` names a build. A failure is a plan error naming what is wrong.
--
-- The plan is plain data in declaration order. p.manifest_digest is the
-- sha256 of the manifest source; p.plan_digest is the sha256 of the plan's
-- canonical encoding (M.encode), so the same manifest on the same host and
-- cell gives byte-identical plans.
local adapters = require("testrun.adapters")

local M = {}

M.SCHEMA = 1

-- ---- canonical encoding ------------------------------------------------------------

local function is_seq(t)
  local n = 0
  for _ in next, t do n = n + 1 end
  return n == #t
end

local function enc(v, out)
  local tv = type(v)
  if tv == "table" then
    if next(v) ~= nil and is_seq(v) then
      out[#out + 1] = "["
      for i, x in ipairs(v) do
        if i > 1 then out[#out + 1] = "," end
        enc(x, out)
      end
      out[#out + 1] = "]"
    else
      local keys = {}
      for k in next, v do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      out[#out + 1] = "{"
      for i, k in ipairs(keys) do
        if i > 1 then out[#out + 1] = "," end
        out[#out + 1] = string.format("%q:", k)
        local x = v[k]
        if x == nil then x = v[tonumber(k)] end
        enc(x, out)
      end
      out[#out + 1] = "}"
    end
  elseif tv == "string" then
    out[#out + 1] = string.format("%q", v)
  elseif tv == "number" then
    out[#out + 1] = math.type(v) == "integer" and string.format("%d", v) or string.format("%.17g", v)
  elseif tv == "boolean" then
    out[#out + 1] = v and "true" or "false"
  else
    out[#out + 1] = "null"
  end
end

-- Deterministic text for a plain-data value: keys sorted, numbers exact.
function M.encode(v)
  local out = {}
  enc(v, out)
  return table.concat(out)
end

-- ---- merging -------------------------------------------------------------------------

local function copy(v)
  if type(v) ~= "table" then return v end
  local t = {}
  for k, x in next, v do t[k] = copy(x) end
  return t
end

local MERGE_BY_KEY = { env = true }

local function merge(into, spec)
  for k, v in next, spec do
    if MERGE_BY_KEY[k] and type(into[k]) == "table" then
      for ek, ev in next, v do into[k][ek] = ev end
    else
      into[k] = copy(v)
    end
  end
end

local function holds(when, host, cell)
  for _, c in ipairs(when) do
    local actual
    if c.key == "os" then actual = cell.os or host.os
    elseif c.key == "arch" then actual = cell.arch or host.arch
    elseif c.key == "tier" then actual = cell.tier end
    local match = actual == c.value
    if c.negate then match = not match end
    if not match then return false end
  end
  return true
end

-- ---- plan ------------------------------------------------------------------------------

local function flatten(kind, name, spec)
  local out = { name = name }
  for k, v in next, spec do
    if k == "command" then
      out.argv = copy(v.argv)
      out.trust = v.trust
    else
      out[k] = copy(v)
    end
  end
  return out
end

-- What a cell is called: os[-arch][-tier].
function M.cell_name(cell)
  local out = { cell.os }
  out[#out + 1] = cell.arch
  out[#out + 1] = cell.tier
  return table.concat(out, "-")
end

-- cells(m) -> the cells of the manifest's `matrix`, in declared order: every os with
-- every arch with every tier; an axis it leaves out is this host's, or no tier.
-- here = this host can run it.
function M.cells(m)
  local x, host, out = m.project and m.project.matrix, m.host or {}, {}
  if not x then return out end
  for _, os in ipairs(x.os or { host.os }) do
    for _, arch in ipairs(x.arch or { false }) do
      for _, tier in ipairs(x.tier or { false }) do
        local c = { os = os, arch = arch or nil, tier = tier or nil }
        out[#out + 1] = { cell = c, name = M.cell_name(c), here = os == host.os and (not arch or arch == host.arch) }
      end
    end
  end
  return out
end

-- stamp(plan): its digest, over everything else in it.
function M.stamp(p)
  p.plan_digest = nil
  p.plan_digest = require("hash_c").sha256(M.encode(p))
  return p
end

function M.make(m, opts)
  opts = opts or {}
  if type(m) ~= "table" or type(m.decls) ~= "table" then return nil, "plan: not a loaded manifest" end
  local host = opts.host or m.host or {}
  -- A run is one cell; of a matrix, the first this host can run unless one is asked for.
  local ask = opts.cell
  if type(ask) == "string" or ask == nil and m.project and m.project.matrix then
    local names, want = {}, ask
    for _, c in ipairs(M.cells(m)) do
      names[#names + 1] = c.name
      if type(ask) ~= "table" and (want == c.name or want == nil and c.here) then ask = c.cell end
    end
    if type(ask) ~= "table" then
      return nil, string.format("plan: %s (cells: %s)", want and "no cell '" .. want .. "' in the matrix"
        or "no cell of the matrix is for this machine", #names > 0 and table.concat(names, ", ") or "the project declares no matrix")
    end
  end
  local cell = { os = ask and ask.os or host.os, arch = ask and ask.arch, tier = ask and ask.tier }

  -- 1 + 2: resolve declarations for this host and cell.
  local entries, order, settings = {}, {}, {}
  for _, d in ipairs(m.decls) do
    if not d.when and d.kind ~= "settings" then
      local key = d.kind .. ":" .. d.name
      entries[key] = { kind = d.kind, name = d.name, seq = d.seq, spec = copy(d.spec) }
      order[#order + 1] = entries[key]
    end
  end
  for _, d in ipairs(m.decls) do
    if d.when and holds(d.when, host, cell) then
      if d.kind == "settings" then
        merge(settings, d.spec)
      else
        local key = d.kind .. ":" .. d.name
        local e = entries[key]
        if e then merge(e.spec, d.spec)
        else
          e = { kind = d.kind, name = d.name, seq = d.seq, spec = copy(d.spec) }
          entries[key] = e
          order[#order + 1] = e
        end
      end
    end
  end
  table.sort(order, function(a, b) return a.seq < b.seq end)

  local builds, suites, profiles, build_names = {}, {}, {}, {}
  for _, e in ipairs(order) do
    if e.kind == "build" then
      builds[#builds + 1] = flatten(e.kind, e.name, e.spec)
      build_names[e.name] = true
    elseif e.kind == "suite" then
      suites[#suites + 1] = flatten(e.kind, e.name, e.spec)
    elseif e.kind == "profile" then
      profiles[e.name] = flatten(e.kind, e.name, e.spec)
    end
  end
  -- A guessed manifest proves no more than the guess: every step carries
  -- trust "inferred", so a profile's require_trust and gate mode see it.
  if m.source_kind == "inferred" then
    for _, list in ipairs({ builds, suites }) do
      for _, st in ipairs(list) do st.trust = adapters.weakest(st.trust, "inferred") end
    end
  end

  -- 4: checks on the whole set, before selection, so a broken suite is an
  -- error under every profile.
  for _, b in ipairs(builds) do
    if not b.argv then return nil, string.format("plan: build '%s' has no cmd", b.name) end
  end
  for _, s in ipairs(suites) do
    if not s.adapter then return nil, string.format("plan: suite '%s' has no adapter", s.name) end
    local ad = adapters.get(s.adapter)
    if ad and ad.needs_cmd and not s.argv then
      return nil, string.format("plan: suite '%s' uses adapter '%s' and has no cmd", s.name, s.adapter)
    end
    for _, n in ipairs(s.needs or {}) do
      if not build_names[n] then
        return nil, string.format("plan: suite '%s' needs build '%s', which is not declared for this host and cell",
          s.name, n)
      end
    end
  end

  -- 3: profile selection.
  local all_suites = suites
  local profile
  if opts.profile then
    profile = profiles[opts.profile]
    if not profile then return nil, string.format("plan: no profile '%s' in the manifest", tostring(opts.profile)) end
    if profile.labels then
      local want = {}
      for _, l in ipairs(profile.labels) do want[l] = true end
      local kept = {}
      for _, s in ipairs(suites) do
        for _, l in ipairs(s.labels or {}) do
          if want[l] then kept[#kept + 1] = s; break end
        end
      end
      suites = kept
    end
  end

  -- 4: narrowing from the caller (`boggart test --suite/--label`): applied
  -- after the profile, so it can only take suites away. A suite name that is
  -- not declared is an error, not an empty run that reads as "nothing failed".
  local selection
  if opts.suites or opts.labels or opts.tests then
    selection = { suites = opts.suites and copy(opts.suites) or nil, labels = opts.labels and copy(opts.labels) or nil,
                  tests = opts.tests and copy(opts.tests) or nil }
    if opts.suites then
      local declared = {}
      for _, s in ipairs(all_suites) do declared[s.name] = true end
      local want = {}
      for _, n in ipairs(opts.suites) do
        if not declared[n] then
          return nil, string.format("plan: no suite '%s' in the manifest for this host and cell", tostring(n))
        end
        want[n] = true
      end
      local kept = {}
      for _, s in ipairs(suites) do if want[s.name] then kept[#kept + 1] = s end end
      suites = kept
    end
    if opts.labels then
      local want = {}
      for _, l in ipairs(opts.labels) do want[l] = true end
      local kept = {}
      for _, s in ipairs(suites) do
        for _, l in ipairs(s.labels or {}) do
          if want[l] then kept[#kept + 1] = s; break end
        end
      end
      suites = kept
    end
  end
  -- opts.tests = { [suite] = { test id, ... } }: run just those tests of a
  -- suite, where its adapter can filter (sched applies it). It narrows tests,
  -- not suites, so a suite it does not mention runs whole; an undeclared
  -- suite is an error, as in opts.suites.
  if opts.tests then
    local declared = {}
    for _, s in ipairs(all_suites) do declared[s.name] = true end
    for name, ids in pairs(opts.tests) do
      if not declared[name] then
        return nil, string.format("plan: no suite '%s' in the manifest for this host and cell", tostring(name))
      end
      if type(ids) ~= "table" then return nil, string.format("plan: tests for suite '%s' must be a list", name) end
    end
    for _, s in ipairs(suites) do
      local ids = opts.tests[s.name]
      if ids and #ids > 0 then s.select_tests = copy(ids) end
    end
  end
  if opts.profile or selection then
    local needed = {}
    for _, s in ipairs(suites) do for _, n in ipairs(s.needs or {}) do needed[n] = true end end
    local kept = {}
    for _, b in ipairs(builds) do if needed[b.name] then kept[#kept + 1] = b end end
    builds = kept
  end

  local p = {
    schema = M.SCHEMA,
    root = m.root,
    project = copy(m.project),
    host = { os = host.os },
    cell = cell,
    profile = profile,
    selection = selection,
    settings = settings,
    builds = builds,
    suites = suites,
    manifest_digest = m.source_digest,
    manifest_source = m.source_kind or "inline",
  }
  return M.stamp(p)
end

return M
