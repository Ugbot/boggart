-- testrun/remote.lua -- the seam a remote test backend plugs into
-- (docs/testrun.md, "Remote backends").
--
--   local remote = require("testrun.remote")
--   remote.register("ci", function(req, opts) return verdict end)
--   remote.register("ci", { run = function(req, opts) ... end })   -- same thing
--   remote.call{ profile = "gate" }                                -> verdict
--
-- Core runs tests on this machine only. A backend that fans a run out to
-- other machines lives outside core and registers here at boot; core knows
-- nothing about where it sends the work. With nothing registered, call
-- returns an infra verdict ('no remote backend'): a remote run that could not
-- happen proved nothing, so it must never read as a pass.
--
-- Whatever a backend returns is checked before anyone sees it: a raise, a
-- non-table or a status outside pass/fail/inconclusive/infra/planned is infra
-- with the reason, so a broken backend cannot report a pass by accident.
local M = {}

local EXIT = { pass = 0, fail = 1, inconclusive = 2, infra = 3 }
M.EXIT = EXIT

-- name -> { name, run = fn(req, opts) -> verdict }, and the order they came in
local backends, order = {}, {}

-- infra(reason[, extra]) -> a verdict-shaped table with status infra
function M.infra(reason, extra)
  local v = { status = "infra", exit = EXIT.infra, reasons = { tostring(reason) } }
  for k, x in pairs(extra or {}) do if v[k] == nil then v[k] = x end end
  return v
end

-- register(name, backend) -> true | nil, err
-- backend: a function(req, opts) -> verdict, or a table with that as `run`.
-- Registering a name again replaces it (a reload re-registers).
function M.register(name, backend)
  if type(name) ~= "string" or name == "" then return nil, "a backend needs a name" end
  local run = backend
  if type(backend) == "table" then run = backend.run end
  if type(run) ~= "function" then return nil, "backend '" .. name .. "' has no run function" end
  if not backends[name] then order[#order + 1] = name end
  backends[name] = { name = name, run = run }
  return true
end

function M.unregister(name)
  if not backends[name] then return false end
  backends[name] = nil
  for i, n in ipairs(order) do if n == name then table.remove(order, i) break end end
  return true
end

-- list() -> { name, ... } in registration order
function M.list()
  local out = {}
  for i, n in ipairs(order) do out[i] = n end
  return out
end

-- The backend a request goes to: the one it names, else the most recent.
-- The most recent, not the first: a host that registers a replacement at
-- boot means it to be used.
local function pick(req)
  if req.backend ~= nil and req.backend ~= "" then
    local b = backends[tostring(req.backend)]
    if not b then return nil, "no remote backend '" .. tostring(req.backend) .. "'" end
    return b
  end
  local n = order[#order]
  if not n then return nil, "no remote backend" end
  return backends[n]
end

-- call(req[, opts]) -> verdict (never nil, never raises)
-- req: { profile, suites, labels, root, repo, sha, list, backend } -- what to
-- run; a backend fills what it needs from the checkout (commit, plan, clone
-- URL). The verdict carries at least status and exit, plus reasons; a
-- backend may add run_id, digest, counts and its own fields.
function M.call(req, opts)
  req = type(req) == "table" and req or {}
  local b, why = pick(req)
  if not b then return M.infra(why) end
  local ok, v = pcall(b.run, req, opts or {})
  if not ok then return M.infra("remote backend '" .. b.name .. "' raised: " .. tostring(v), { backend = b.name }) end
  if type(v) ~= "table" then
    return M.infra("remote backend '" .. b.name .. "' returned " .. type(v) .. ", not a verdict", { backend = b.name })
  end
  local st = v.status
  if EXIT[st] == nil and st ~= "planned" then
    return M.infra("remote backend '" .. b.name .. "' returned status '" .. tostring(st) .. "'", { backend = b.name })
  end
  v.backend = v.backend or b.name
  if st ~= "planned" then v.exit = EXIT[st] end
  if type(v.reasons) ~= "table" then v.reasons = {} end
  return v
end

return M
