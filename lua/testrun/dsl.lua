-- testrun/dsl.lua -- the verbs a boggart.tests.lua manifest may call, and the
-- empty environment it runs in (docs/testrun.md, "Manifest").
--
-- A manifest is data written as Lua. Its _ENV holds only:
--   * the verbs project, build, suite, when and profile;
--   * bounded copies of string, table and math (no math.random: a manifest
--     must give the same plan every time it is loaded);
--   * a read-only `host` (os, shell_kind, path_sep from sys.caps());
--   * ipairs, pairs (sorted by key), select, type, tostring (plain values
--     only), tonumber, error, assert, rawequal, rawlen.
-- There is no `next`: its order follows Lua's per-process string hash seed,
-- so a manifest walking a table with it would declare in a different order
-- in each process. pairs walks string, number and boolean keys in sorted
-- order and refuses any other key; tostring refuses a table or function,
-- whose text is an address that changes between processes.
-- Anything else (io, os, require, load, dofile, pcall, ...) is an error that
-- names the global. Assigning a global is an error too: use `local`.
--
-- The verbs only append declarations. They run nothing, read no file and
-- touch no state, so loading a manifest is safe on any checkout:
--
--   build "debug" { cmd = { "make" } }
--   suite "unit"  { adapter = "ctest", needs = { "debug" } }
--   when { "os:macos" } { suite "unit" { env = { X = "1" } } }
--
-- `when` scopes by construction rather than by state: the declarations in its
-- body are marked conditional, and nothing declared after the block is
-- affected (premake's stateful filter{} was rejected for exactly that leak).
local M = {}

M.SIZES = { small = 60, medium = 300, large = 900, enormous = 3600 }
M.WHEN_KEYS = { os = true, arch = true, tier = true }
-- The fixed token grammar. Nothing else inside ${...} is accepted, and no Lua
-- is ever evaluated: '%{...}' (premake's loadstring tokens) is plain text.
M.TOKENS = {
  root = true, ["run.home"] = true, ["run.tmp"] = true, ["run.out"] = true,
  ["cell.os"] = true, ["cell.arch"] = true, ["cell.tier"] = true, TEST_REPORT = true,
}

-- ---- value checks ---------------------------------------------------------------

local function is_list(v)
  if type(v) ~= "table" then return false end
  local n = 0
  for k in next, v do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
    n = n + 1
  end
  return n == #v
end

-- Check every ${...} in s against the token grammar.
function M.check_tokens(s)
  local i = 1
  while true do
    local a = s:find("${", i, true)
    if not a then return true end
    local b = s:find("}", a + 2, true)
    if not b then return nil, string.format("unterminated token in %q", s) end
    local name = s:sub(a + 2, b - 1)
    if not M.TOKENS[name] then
      return nil, string.format("unknown token '${%s}' in %q (known: ${root} ${run.home} ${run.tmp} "
        .. "${run.out} ${cell.os} ${cell.arch} ${cell.tier} $TEST_REPORT)", name, s)
    end
    i = b + 1
  end
end

-- Substitute the fixed tokens in s from vars (keys as in M.TOKENS). Plain
-- text substitution only; a token with no value in vars is left as written.
function M.expand(s, vars)
  vars = vars or {}
  local out = s:gsub("%${([^}]*)}", function(name)
    if M.TOKENS[name] and vars[name] ~= nil then return tostring(vars[name]) end
    return nil
  end)
  if vars.TEST_REPORT ~= nil then
    local rep = tostring(vars.TEST_REPORT):gsub("%%", "%%%%")
    out = out:gsub("%$TEST_REPORT%f[^%w_]", rep)
  end
  return out
end

local function str(what, v)
  if type(v) ~= "string" then return nil, what .. " must be a string" end
  return v
end

local function tokstr(what, v)
  local s, err = str(what, v)
  if not s then return nil, err end
  local okt, terr = M.check_tokens(s)
  if not okt then return nil, what .. ": " .. terr end
  return s
end

local function list_of(check)
  return function(what, v)
    if not is_list(v) then return nil, what .. " must be a list" end
    local out = {}
    for i, x in ipairs(v) do
      local y, err = check(what .. "[" .. i .. "]", x)
      if y == nil then return nil, err end
      out[i] = y
    end
    return out
  end
end

local function name_str(what, v)
  if type(v) ~= "string" or not v:find("^[%w_][%w_.:%-]*$") then
    return nil, what .. " must be a name ([A-Za-z0-9_.:-], got " .. tostring(v) .. ")"
  end
  return v
end

local function env_name(what, v)
  if type(v) ~= "string" or not v:find("^[%a_][%w_]*$") then
    return nil, what .. " must be an environment variable name (got " .. tostring(v) .. ")"
  end
  return v
end

local function one_of(set)
  return function(what, v)
    if type(v) ~= "string" or not set[v] then
      local keys = {}
      for k in next, set do keys[#keys + 1] = k end
      table.sort(keys)
      return nil, string.format("%s must be one of %s (got %s)", what, table.concat(keys, ", "), tostring(v))
    end
    return v
  end
end

local function count(what, v)
  if math.type(v) ~= "integer" or v < 0 then return nil, what .. " must be a non-negative integer" end
  return v
end

local function positive(what, v)
  if type(v) ~= "number" or v ~= v or v <= 0 or v == math.huge then return nil, what .. " must be a positive number" end
  return v
end

local function boolean(what, v)
  if type(v) ~= "boolean" then return nil, what .. " must be true or false" end
  return v
end

local function env_map(what, v)
  if type(v) ~= "table" then return nil, what .. " must be a table of NAME = value" end
  local out = {}
  local names = {}
  for k in next, v do
    local okn, err = env_name(what .. " key", k)
    if not okn then return nil, err end
    names[#names + 1] = k
  end
  table.sort(names)   -- check in name order, so the first error is the same in every process
  for _, k in ipairs(names) do
    local x = v[k]
    local s, serr = tokstr(what .. "." .. k, x)
    if not s then return nil, serr end
    out[k] = s
  end
  return out
end

-- A command is an argv list (run directly) or a string (run by sh -c, and
-- stamped trust = "shell": its meaning depends on a shell's parsing).
local function command(what, v)
  if type(v) == "string" then
    local s, err = tokstr(what, v)
    if not s then return nil, err end
    return { argv = { "sh", "-c", s }, trust = "shell" }
  end
  local argv, err = list_of(tokstr)(what, v)
  if not argv then return nil, err end
  if #argv == 0 then return nil, what .. " must not be empty" end
  return { argv = argv }
end

local function rlimits(what, v)
  if type(v) ~= "table" then return nil, what .. " must be a table of limits" end
  local known, out, n = { "pids", table.unpack(require("proc").RLIMITS) }, {}, 0
  for _, k in ipairs(known) do
    if v[k] ~= nil then
      if math.type(v[k]) ~= "integer" or v[k] < 1 then return nil, what .. "." .. k .. " must be a whole number above 0" end
      out[k], n = v[k], n + 1
    end
  end
  for _ in next, v do n = n - 1 end
  if n ~= 0 then return nil, what .. " takes " .. table.concat(known, ", ") end
  return out
end

local function files(what, v)
  if type(v) == "string" then return tokstr(what, v) end
  return list_of(tokstr)(what, v)
end

-- { os = { ... }, arch = { ... }, tier = { ... } }: the names go into paths.
M.MAX_CELLS = 64
local function matrix(what, v)
  if type(v) ~= "table" then return nil, what .. " must be a table of os, arch and tier" end
  local out, n, axes = {}, 1, 0
  for _, axis in ipairs({ "os", "arch", "tier" }) do
    if v[axis] ~= nil then
      local list, err = list_of(str)(what .. "." .. axis, v[axis])
      if not list then return nil, err end
      local seen = {}
      for _, x in ipairs(list) do
        if not x:find("^%w[%w_.]*$") or #x > 40 or seen[x] then
          return nil, string.format("%s.%s: %q must be letters, digits, '_' and '.', and there once", what, axis, x)
        end
        seen[x] = true
      end
      if #list == 0 then return nil, what .. "." .. axis .. " must not be empty" end
      out[axis], n, axes = list, n * #list, axes + 1
    end
  end
  for _ in next, v do axes = axes - 1 end
  if axes ~= 0 then return nil, what .. " takes os, arch and tier" end
  if n > M.MAX_CELLS then return nil, string.format("%s has %d cells; at most %d", what, n, M.MAX_CELLS) end
  return out
end

local SIZE = one_of({ small = true, medium = true, large = true, enormous = true })

M.FIELDS = {
  project = {
    env_allow = list_of(env_name),
    protect = list_of(str), caches = list_of(str), matrix = matrix,
  },
  build = {
    cmd = command, inputs = list_of(tokstr), outputs = list_of(tokstr),
    size = SIZE, env = env_map, timeout_s = positive,
  },
  suite = {
    adapter = name_str, cmd = command, args = list_of(tokstr), needs = list_of(name_str),
    files = files, size = SIZE, labels = list_of(name_str), min_tests = count, retries = count,
    locks = list_of(str), network = one_of({ none = true, localhost = true, any = true }),
    expect = one_of({ pass = true, fail = true }), env = env_map, timeout_s = positive, rlimits = rlimits,
    inputs = list_of(tokstr),
  },
  profile = {
    labels = list_of(name_str), retries = count, select = one_of({ all = true, affected = true }),
    flaky = one_of({ inconclusive = true, fail = true }),
    no_tests = one_of({ fail = true, inconclusive = true }),
    require_trust = one_of({ parsed = true, exit_only = true, shell = true, inferred = true }),
    shuffle = boolean, sandbox = one_of({ none = true, best = true, required = true }),
    timeout_mult = positive,
  },
  -- keyed fields in a when body
  settings = { timeout_mult = positive },
}

-- What the runner does with each field in M.FIELDS. A manifest field must
-- either change what runs or be named in the verdict as not applied: a
-- declaration that is accepted and then quietly ignored reads as a promise the
-- run did not keep (`network = "none"` with the network wide open).
--   true                 the plan, scheduler or verdict acts on it
--   function(value, r)   nil when this value is acted on, else the reason it
--                        is not; the verdict lists it under `unenforced`. r is
--                        what the run did with the step ({ sandbox, ... }); of
--                        a project or a profile, with the run
-- tests/testrun_enforce.lua checks every field in M.FIELDS has an entry.
M.ENFORCEMENT = {
  project = {
    env_allow = true,
    protect = true,
    caches = function(_, r) if not (r and r.sandbox) then return "no step was confined: they may write anywhere" end end,
    matrix = function(v)
      local n = #(v.os or { 1 }) * #(v.arch or { 1 }) * #(v.tier or { 1 })
      if n > 1 then return string.format("a run is one cell of %d: the others are for other runs", n) end
    end,
  },
  build = {
    cmd = true, size = true, env = true, timeout_s = true,
    inputs = true,                         -- with those of the suites that need it (testrun.cache)
    outputs = function(_, r)
      if not (r and r.sandbox) then return "the build was not confined to them" end
    end,
  },
  suite = {
    adapter = true, cmd = true, args = true, needs = true, size = true, labels = true, min_tests = true,
    retries = true, locks = true, expect = true, env = true, timeout_s = true,
    rlimits = function(v, r)
      local have, out = sys.caps().rlimits or {}, {}
      for _, k in ipairs(require("proc").RLIMITS) do if v[k] and not have[k] then out[#out + 1] = k end end
      -- a cgroup's (testrun.cgroup), so asked of the run
      if v.pids and not (r and (r.pids_held or r.status == "not_run")) then out[#out + 1] = "pids" end
      if #out > 0 then return "this OS holds no limit on " .. table.concat(out, ", ") .. ": the suite ran without it" end
    end,
    inputs = function(_, r) if r and r.uncached then return "its result is not reused: " .. r.uncached end end,
    files = function(_, r)
      if not (r and (r.inputs or r.adapter == "boggart")) then return "without `inputs` beside it nothing reads it" end
    end,
    network = function(v, r)
      if v == "any" or (r and (r.network_enforced or r.status == "not_run")) then return nil end
      return tostring(r and r.unheld or "the profile runs it unconfined") .. "; the suite had the host's network"
    end,
  },
  profile = {
    labels = true, retries = true, flaky = true, no_tests = true, require_trust = true, shuffle = true,
    timeout_mult = true,
    -- best runs without one where there is none, and the verdict's `sandbox`
    -- says so; required does not run at all then.
    sandbox = true,
    select = function(v, r)
      if v == "all" or r and r.affected then return nil end
      return "every selected suite ran: " .. tostring(r and r.unnarrowed or "the run was asked for all of them")
    end,
  },
  settings = { timeout_mult = true },
}

-- unenforced(kind, field, value, r) -> reason | nil
function M.unenforced(kind, field, value, r)
  local e = (M.ENFORCEMENT[kind] or {})[field]
  if type(e) == "function" then return e(value, r) end
  if e == nil then return "the runner has no rule for this field" end
  return nil
end

-- Check a spec table against a kind's fields. Returns the normalized spec or
-- nil, err. `cmd` is stored as `command` ({argv, trust}).
function M.check_spec(kind, label, spec)
  if type(spec) ~= "table" then return nil, string.format("%s: expected a table of fields", label) end
  local fields = M.FIELDS[kind]
  local out = {}
  local names = {}
  for k in next, spec do
    if type(k) ~= "string" then
      return nil, string.format("%s: unexpected list entry (fields are name = value)", label)
    end
    names[#names + 1] = k
  end
  table.sort(names)   -- check in field order, so the first error is the same in every process
  for _, k in ipairs(names) do
    local v = spec[k]
    local check = fields[k]
    if not check then
      local known = {}
      for f in next, fields do known[#known + 1] = f end
      table.sort(known)
      return nil, string.format("%s: unknown field '%s' (known: %s)", label, k, table.concat(known, ", "))
    end
    local val, err = check(label .. "." .. k, v)
    if val == nil then return nil, err end
    out[k == "cmd" and "command" or k] = val
  end
  return out
end

-- ---- when conditions --------------------------------------------------------------

function M.check_cond(c)
  if type(c) ~= "string" then return nil, "a when condition must be a string like 'os:macos'" end
  local neg, key, val = c:match("^(!?)(%a+):([%w_.%-]+)$")
  if not key then return nil, string.format("bad when condition %q (expected 'key:value' or '!key:value')", c) end
  if not M.WHEN_KEYS[key] then
    return nil, string.format("unknown when key '%s' in %q (known: os, arch, tier)", key, c)
  end
  return { key = key, value = val, negate = neg == "!" }
end

-- ---- the environment -----------------------------------------------------------------

-- pairs in key order, so a manifest that loops over a table declares in the
-- same order on every load (Lua's own order depends on per-process hashing).
local TYPE_RANK = { number = 1, string = 2, boolean = 3 }
local function key_less(a, b)
  local ta, tb = type(a), type(b)
  if ta ~= tb then return (TYPE_RANK[ta] or 9) < (TYPE_RANK[tb] or 9) end
  if ta == "number" or ta == "string" then return a < b end
  return (not a) and b       -- booleans: the only other rank pairs admits
end
local function plain_tostring(v)
  local tv = type(v)
  if tv ~= "string" and tv ~= "number" and tv ~= "boolean" and tv ~= "nil" then
    error(string.format("tostring of a %s is not available in a test manifest (its text is an address)", tv), 2)
  end
  return tostring(v)
end
local function sorted_pairs(t)
  if type(t) ~= "table" then
    error(string.format("bad argument to pairs (table expected, got %s)", type(t)), 2)
  end
  local keys = {}
  for k in next, t do
    if not TYPE_RANK[type(k)] then
      -- A table, function or other reference key has no stable order: its
      -- only identity is an address. No declaration is named by one.
      error(string.format("pairs in a test manifest needs string, number or boolean keys (got a %s key)",
        type(k)), 2)
    end
    keys[#keys + 1] = k
  end
  table.sort(keys, key_less)
  local i = 0
  return function()
    i = i + 1
    local k = keys[i]
    if k ~= nil then return k, t[k] end
  end, t, nil
end

-- Build a fresh manifest environment. Returns env and a `state` holding the
-- declarations; call M.finish(state) after the chunk ran.
--   opts.host = { os=, shell_kind=, path_sep= }  (default: sys.caps())
--   opts.libs = { string=, table=, math= }       (bounded copies)
function M.new(opts)
  opts = opts or {}
  local state = { decls = {}, pending = {}, tokens = setmetatable({}, { __mode = "k" }), seq = 0 }

  local function token(payload)
    local t = setmetatable({}, { __metatable = false,
      __index = function() error("a declaration has no fields to read", 2) end,
      __newindex = function() error("a declaration cannot be changed", 2) end })
    state.tokens[t] = payload
    return t
  end

  local function declare(kind, name, spec)
    state.seq = state.seq + 1
    local d = { kind = kind, name = name, spec = spec, seq = state.seq }
    state.decls[#state.decls + 1] = d
    return token({ decl = d })
  end

  local function verb(kind)
    return function(name)
      local n, err = name_str(kind .. " name", name)
      if not n then error(err, 2) end
      local key = {}
      state.pending[key] = kind .. " '" .. n .. "'"
      return function(spec)
        state.pending[key] = nil
        local s, serr = M.check_spec(kind, kind .. " '" .. n .. "'", spec)
        if not s then error(serr, 2) end
        return declare(kind, n, s)
      end
    end
  end

  local env = {}
  env.project = function(name)
    local n, err = name_str("project name", name)
    if not n then error(err, 2) end
    local key = {}
    state.pending[key] = "project '" .. n .. "'"
    return function(spec)
      state.pending[key] = nil
      if state.project then error("project is declared twice", 2) end
      local s, serr = M.check_spec("project", "project '" .. n .. "'", spec or {})
      if not s then error(serr, 2) end
      s.name = n
      state.project = s
    end
  end
  env.build = verb("build")
  env.suite = verb("suite")
  env.profile = verb("profile")

  env.when = function(conds)
    if type(conds) == "string" then conds = { conds } end
    if not is_list(conds) or #conds == 0 then error("when expects a list of conditions, e.g. when { 'os:macos' }", 2) end
    local parsed = {}
    for i, c in ipairs(conds) do
      local p, err = M.check_cond(c)
      if not p then error(err, 2) end
      parsed[i] = p
    end
    local key = {}
    state.pending[key] = "when block"
    return function(body)
      state.pending[key] = nil
      if type(body) ~= "table" then error("when { ... } expects a body table", 2) end
      local covered = {}
      for k, v in next, body do
        if type(k) == "number" then
          local payload = type(v) == "table" and state.tokens[v]
          if not payload then error("a when body holds declarations (build, suite, profile, when) and settings", 2) end
          if payload.claimed then error("a declaration appears in two when blocks", 2) end
          payload.claimed = true
          local ds = payload.decl and { payload.decl } or payload.decls
          for _, d in ipairs(ds) do covered[#covered + 1] = d end
        end
      end
      local settings = {}
      for k, v in next, body do
        if type(k) == "string" then settings[k] = v end
      end
      if next(settings) then
        local s, err = M.check_spec("settings", "when settings", settings)
        if not s then error(err, 2) end
        state.seq = state.seq + 1
        local d = { kind = "settings", name = "settings", spec = s, seq = state.seq }
        state.decls[#state.decls + 1] = d
        covered[#covered + 1] = d
      end
      for _, d in ipairs(covered) do
        local w = {}
        for i, p in ipairs(parsed) do w[i] = p end
        for _, p in ipairs(d.when or {}) do w[#w + 1] = p end
        d.when = w
      end
      return token({ decls = covered })
    end
  end

  local h = opts.host or {}
  local host = setmetatable({}, { __metatable = false,
    __index = { os = h.os, shell_kind = h.shell_kind, path_sep = h.path_sep },
    __newindex = function() error("host is read-only", 2) end })
  env.host = host

  local libs = opts.libs or {}
  env.string, env.table, env.math = libs.string, libs.table, libs.math
  env.ipairs, env.pairs, env.select = ipairs, sorted_pairs, select
  env.type, env.tostring, env.tonumber = type, plain_tostring, tonumber
  env.error, env.assert, env.rawequal, env.rawlen = error, assert, rawequal, rawlen

  setmetatable(env, { __metatable = false,
    __index = function(_, k)
      error(string.format("'%s' is not available in a test manifest (allowed: project, build, suite, "
        .. "when, profile, host, string, table, math and the basic functions)", tostring(k)), 2)
    end,
    __newindex = function(_, k)
      error(string.format("a test manifest cannot set the global '%s'; use local", tostring(k)), 2)
    end })
  return env, state
end

-- Check what the whole chunk declared: no unfinished verb, no duplicate
-- unconditional declaration. Returns true or nil, err.
function M.finish(state)
  local dangling = {}
  for _, what in next, state.pending do dangling[#dangling + 1] = what end
  if #dangling > 0 then
    table.sort(dangling)
    return nil, "declared without a body: " .. table.concat(dangling, ", ")
  end
  local seen = {}
  for _, d in ipairs(state.decls) do
    if not d.when and d.kind ~= "settings" then
      local key = d.kind .. ":" .. d.name
      if seen[key] then return nil, string.format("%s '%s' is declared twice", d.kind, d.name) end
      seen[key] = true
    end
  end
  return true
end

return M
