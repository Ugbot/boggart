-- workflow_bindings.lua -- the user-facing way to declare a workflow trigger
-- binding (BRAIN-35).
--
-- lua/workflow_triggers.lua only runs bindings a trusted host reconstructs:
-- a persisted row names a workflow and a schedule but grants nothing, so after
-- a restart every binding is unavailable until the host binds it again. Until
-- now nothing in boggart called bind, so a person had no way to say "run the
-- followup workflow at 09:00" short of writing Lua against a registry.
--
-- A declaration here holds only names and timing: binding id, workflow,
-- project, schedule, timezone, hook, overlap, missed-run policy, lease,
-- deadline, plain context values (the workflow's inputs: strings, numbers,
-- booleans and tables of them, never a provider), and the id of the
-- trigger_authority binding it was declared under
-- (the control client's, for a POST /workflows). It never holds a registry, a
-- provider closure or an authority object. The host turns it into a binding:
--
--   registry   the learning registry open for the declared project
--              (learning.registry.find); none open, no binding;
--   authority  the declaring client's live trigger_authority context, so a
--              narrow token declares a binding that can only ever run with
--              that token's narrowed authority, and revoking the token revokes
--              the binding's future runs.
--
-- Declarations are kept in the store (kv "workflow.bindings") and `restore`
-- rebinds them at serve start. One whose registry or authority binding is
-- missing stays unavailable and says so; it is never bound with something
-- broader in its place.
local M = {}

local json = require("json")

local KV = "workflow.bindings"
local FIELDS = { "id", "workflow", "project", "schedule", "timezone", "on", "misfire", "overlap",
  "lease", "deadline_s", "context", "authority_binding" }

local function kv_get(k)
  local st = type(bog) == "table" and bog.store
  if not (st and st.kv_get) then return nil end
  local ok, v = pcall(st.kv_get, k)
  return ok and v or nil
end
local function kv_set(k, v)
  local st = type(bog) == "table" and bog.store
  if st and st.kv_set then pcall(st.kv_set, k, v) end
end

local function load()
  local raw = kv_get(KV)
  if type(raw) ~= "string" or raw == "" then return {} end
  local ok, t = pcall(json.decode, raw)
  return ok and type(t) == "table" and t or {}
end
local function save(t) kv_set(KV, json.encode(t)) end

local function name(v) return type(v) == "string" and v:match("^[%w_%-%.]+$") ~= nil and #v <= 128 end

-- Only plain declared fields survive: anything else a client sends (a
-- registry, a context provider, a policy) is dropped, not trusted.
local function clean(spec)
  local out = {}
  for _, k in ipairs(FIELDS) do out[k] = spec[k] end
  out.id = out.id or out.workflow
  return out
end

-- A declaration is data that went through JSON once; anything that is not
-- plain data (a function a Lua caller slipped in) is refused, because the
-- context runtime would call it as a provider.
local function plain(v, depth)
  local t = type(v)
  if t == "string" or t == "number" or t == "boolean" then return true end
  if t ~= "table" or depth > 16 then return false end
  for k, x in pairs(v) do
    if (type(k) ~= "string" and type(k) ~= "number") or not plain(x, depth + 1) then return false end
  end
  return true
end

local function validate(d)
  if not name(d.id) then return nil, "binding_id_invalid" end
  if not name(d.workflow) then return nil, "binding_workflow_invalid" end
  if not name(d.project) then return nil, "binding_project_invalid" end
  -- authority binding ids carry a colon ("control:default")
  if not (type(d.authority_binding) == "string" and d.authority_binding:match("^[%w_%-%.:]+$")) then
    return nil, "binding_authority_invalid"
  end
  if d.context ~= nil and (type(d.context) ~= "table" or not plain(d.context, 0)) then
    return nil, "binding_context_invalid"
  end
  if d.schedule == nil and d.on == nil then return nil, "binding_occasion_required" end
  if d.on ~= nil and (type(d.on) ~= "string" or not d.on:match("^hook:[%w_%-%.]+$")) then
    return nil, "binding_hook_invalid"
  end
  return true
end

-- Turn a declaration into a live binding on the triggers coordinator.
local function bind(d)
  local registry = require("learning.registry").find(d.project)
  if not registry then return nil, { code = "learning_registry_unavailable", project = d.project } end
  local A = require("trigger_authority")
  if not A.available(d.authority_binding) then
    return nil, { code = "trigger_authority_unavailable" }
  end
  local binding_id = d.authority_binding
  return require("triggers").bind {
    id = d.id, workflow = d.workflow, project = d.project, registry = registry,
    authority = function() return A.context(binding_id) end,
    schedule = d.schedule, timezone = d.timezone, on = d.on, misfire = d.misfire,
    overlap = d.overlap, lease = d.lease, deadline_s = d.deadline_s,
    -- a copy, so a binding never shares a table with the stored declaration
    context_provider = d.context and json.decode(json.encode(d.context)) or nil,
  }
end

-- declare(spec) -> declaration | nil, {code}
-- Binds first and persists only what bound, so a malformed schedule or a
-- missing registry never leaves a declaration that restore would retry.
function M.declare(spec)
  if type(spec) ~= "table" then return nil, { code = "binding_invalid" } end
  local d = clean(spec)
  local okv, why = validate(d)
  if not okv then return nil, { code = why } end
  local bound, e = bind(d)
  if not bound then return nil, type(e) == "table" and e or { code = tostring(e) } end
  local all = load()
  all[d.id] = d
  save(all)
  return d
end

-- forget(id) pauses the live binding (its durable occurrences stay as
-- evidence) and drops the declaration so the next start does not rebind it.
function M.forget(id)
  local all = load()
  if not all[id] then return nil, { code = "binding_missing" } end
  all[id] = nil
  save(all)
  local w = require("triggers").workflows
  if w then pcall(w.pause, w, id, true) end
  return true
end

function M.list()
  local out = {}
  for _, d in pairs(load()) do out[#out + 1] = d end
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

-- restore() -> { bound = {ids}, unavailable = {{id, code}} }
-- Run by the host at start, after the learning registries and the control
-- client's authority binding exist.
function M.restore()
  local out = { bound = {}, unavailable = {} }
  for _, d in ipairs(M.list()) do
    local okv, why = validate(d)
    local bound, e
    if okv then bound, e = bind(d) else e = { code = why } end
    if bound then out.bound[#out.bound + 1] = d.id
    else out.unavailable[#out.unavailable + 1] = { id = d.id, code = type(e) == "table" and e.code or tostring(e) } end
  end
  return out
end

return M
