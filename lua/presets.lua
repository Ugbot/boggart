-- presets.lua -- named endpoint presets.
--
-- boggart keeps ONE active endpoint (url + wire + model) in the credential
-- store, so hopping between two servers means retyping the trio each time. A
-- preset bundles those three under a name, so `/endpoint gpt-oss` <-> `/endpoint
-- ds4` (or `/model <name>`) is one command. The API KEY is deliberately NOT part
-- of a preset -- keys live per-provider in the C store, matched by endpoint, and
-- must never land in a plain JSON file the model could read. Presets are stored
-- as JSON next to the credential store, owner-only (0600) like it: the names,
-- URLs and models still map out which private endpoints a user talks to.
--
-- Another program that knows about endpoints (a model switcher, a fleet
-- config) can add its own: a JSON file named by config.presets.catalog, or a
-- function given to M.register_provider. Its entries are merged read-only
-- under the user's -- see "the catalog hook" below.
local json = require("json")

local M = {}

local function path()
  local p = auth.path()                        -- .../boggart/<authfile>
  local dir = p:match("^(.*)/[^/]*$") or "."
  return dir .. "/presets.json"
end
M.path = path

local function read_json(p)
  local f = io.open(p, "r")
  if not f then return {} end
  local data = f:read("*a"); f:close()
  local ok, t = pcall(json.decode, data)
  return (ok and type(t) == "table") and t or {}
end

-- The user's own presets: what the file holds, and all that is ever written.
local function own() return read_json(path()) end

-- ---- the catalog hook ----------------------------------------------------------
-- A provider returns { [name] = { url, wire, model, effort, active } }, the
-- shape of presets.json plus `active`: true or false when it knows whether the
-- endpoint is up, anything else reads as "unknown". The file named by
-- config.presets.catalog holds the same table. Entries carry readonly = true
-- and source = <provider>; a user preset of the same name wins, and none is
-- ever saved to presets.json. Called on every load, so a provider must be
-- quick; one that raises adds nothing.
local providers = {}   -- { { name =, fn = } } in registration order

function M.register_provider(name, fn)
  assert(type(name) == "string" and name ~= "", "a preset provider needs a name")
  assert(fn == nil or type(fn) == "function", "a preset provider is a function")
  for i, p in ipairs(providers) do
    if p.name == name then
      if fn then p.fn = fn else table.remove(providers, i) end
      return true
    end
  end
  if fn then providers[#providers + 1] = { name = name, fn = fn } end
  return true
end

local function merge(into, source, entries)
  if type(entries) ~= "table" then return end
  for name, e in pairs(entries) do
    if type(name) == "string" and type(e) == "table" and into[name] == nil then
      local active = e.active
      if type(active) ~= "boolean" then active = "unknown" end
      into[name] = { url = e.url, wire = e.wire or "anthropic", model = e.model, effort = e.effort,
                     reasoning_echo = e.reasoning_echo, readonly = true, source = source, active = active }
    end
  end
end

-- Every preset that can be named: the user's, then each provider's.
function M.load()
  local t = own()
  for _, p in ipairs(providers) do
    local ok, entries = pcall(p.fn)
    if ok then merge(t, p.name, entries) end
  end
  local okf, file = pcall(function() return bog.store.kv_get("config.presets.catalog") end)
  if okf and type(file) == "string" and file ~= "" then merge(t, "catalog", read_json(file)) end
  return t
end

-- Written to a temp file made 0600 before anything is in it, then renamed
-- over the old one: io.open alone follows the umask (0644 on most systems),
-- and a rename also replaces a file an older build left world-readable, so
-- one save tightens it. A crash mid-write leaves the old file intact.
function M.save(t)
  local mine = {}                              -- a table that came from load() keeps out the merged rows
  for k, v in pairs(t) do if not (type(v) == "table" and v.readonly) then mine[k] = v end end
  t = mine
  local p = path()
  local tmp = string.format("%s.tmp.%d.%d", p, sys.pid and sys.pid() or 0, math.random(1, 1e9))
  local f = io.open(tmp, "w")
  if not f then return false end
  local ok, done = pcall(sys.chmod, tmp, 384) -- 0600
  if not (ok and done) then f:close(); os.remove(tmp); return false end
  local wrote = f:write(json.encode(t))
  local closed = f:close()                     -- a full disk shows up here
  if not (wrote and closed) then os.remove(tmp); return false end
  if not os.rename(tmp, p) then
    -- Windows' rename will not replace an existing file
    os.remove(p)
    if not os.rename(tmp, p) then os.remove(tmp); return false end
  end
  return true
end

-- Names, sorted, plus the raw table so callers can render details in one read.
function M.list()
  local t, names = M.load(), {}
  for k in pairs(t) do names[#names + 1] = k end
  table.sort(names)
  return names, t
end

-- Snapshot the CURRENT endpoint config under `name`.
function M.put(name)
  local t = own()
  t[name] = { url = auth.base_url(), wire = auth.wire() or "anthropic", model = auth.model(),
              effort = bog.session and bog.session.effort or nil }
  M.save(t)
  return t[name]
end

-- Define a preset explicitly (used to seed known endpoints).
function M.set(name, spec)
  local t = own()
  t[name] = { url = spec.url, wire = spec.wire or "anthropic", model = spec.model, effort = spec.effort,
              reasoning_echo = spec.reasoning_echo }
  M.save(t)
  return t[name]
end

function M.remove(name)
  local t = own()
  if t[name] == nil then return false end
  t[name] = nil; M.save(t)
  return true
end

-- ---- is anything there? ----------------------------------------------------------
-- Ask the preset's endpoint for its model list before switching to it: a preset
-- outlives the server it was saved for, and its port may be another program's
-- by now. -> true, or nil and one line saying what is wrong:
--   no answer from <url>            nothing answered within PROBE_S
--   not an LLM endpoint: <url>      it answered, but not with a model list
--   model <id> not served at <url>  the list does not have the preset's model
-- Only a local server is held to its list. A hosted service may publish none
-- (an error status passes), list a dated id for an alias that works, or list
-- one page of several, so there a missing model is true and a note. A preset
-- with no url (the default cloud endpoint) is not asked.
M.PROBE_S = 2

function M.check(p)
  local url = type(p) == "table" and p.url
  if type(url) ~= "string" or url == "" then return true end
  local base = url:gsub("/+$", ""):gsub("/chat/completions$", ""):gsub("/responses$", "")
    :gsub("/messages$", ""):gsub("/v1$", "")
  local wire = p.wire or "anthropic"
  local req = { url = base .. "/v1/models", method = "GET", timeout = M.PROBE_S, auth = true, wire = wire,
    headers = wire == "anthropic" and { "anthropic-version: 2023-06-01" } or nil }
  local oka, awhy = require("provideraccounts").attach(req)
  if not oka then return nil, awhy end
  local ok, status, body = pcall(http.request, req)
  if not ok or not status then return nil, "no answer from " .. url end
  local is_local = require("toolsearch").is_local(url)
  if status ~= 200 and not is_local then return true end
  local okj, t = pcall(json.decode, body or "")
  -- { data = [...] }, { models = [...] } or the bare array, as catalog reads them
  local rows = okj and type(t) == "table" and status == 200 and (t.data or t.models or t[1] and t)
  if type(rows) ~= "table" then return nil, "not an LLM endpoint: " .. url end
  if not p.model or p.model == "" then return true end
  for _, m in ipairs(rows) do
    if type(m) == "table" and (m.id == p.model or m.name == p.model) then return true end
  end
  if not is_local then return true, "note: " .. p.model .. " is not in the model list of " .. url end
  return nil, "model " .. p.model .. " not served at " .. url
end

-- Apply a preset to the live credential store. Empty strings clear a field (an
-- absent url means the default Anthropic cloud), so applying a preset fully
-- defines the endpoint rather than leaving a stale value from the last one.
function M.apply(name)
  local p = M.load()[name]
  if not p then return false end
  auth.set("base_url", p.url or "")
  auth.set("wire", p.wire or "anthropic")
  auth.set("model", p.model or "")
  -- Set the model on the session a turn actually runs on (the coordinator in the
  -- cTUI/swarm, else bog.session) -- not just bog.session -- so the request body
  -- carries the switched model and not the coordinator's stale one.
  if p.model and p.model ~= "" then
    if bog.set_model then bog.set_model(p.model)
    elseif bog.session then bog.session.model = p.model end
  end
  local active = bog.active_session and bog.active_session() or bog.session
  if active then active.effort = p.effort end          -- carry the preset's effort (or clear it)
  if bog.session then bog.session.effort = p.effort end
  bog.api.forget_auth()
  return p
end

return M
