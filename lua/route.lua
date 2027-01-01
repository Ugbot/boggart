-- route.lua -- which model, on which endpoint, over which wire.
--
-- `model` was per-session but the endpoint, the wire and the key were global,
-- so "use a different model" only worked if the other model lived on the same
-- server behind the same protocol. A fleet could not put a cheap local critic
-- next to a strong cloud coder, which is the obvious thing to want the moment
-- you have more than one agent.
--
-- A ROUTE is the whole destination -- { model, url, wire } -- resolved per
-- request instead of read from global state. Everything else stays where it
-- was: presets already bundle exactly this trio under a name, and the key still
-- lives in C, matched to the endpoint the request is going to (see
-- boggart_auth_header_for in src/lauth.c). Lua names a destination; C picks the
-- credential. The secret never crosses.
--
-- A spec can be:
--   nil                  the configured endpoint -- unchanged behaviour
--   "claude-opus-5"      that model, on the current endpoint/wire
--   "ds4"                a preset by name: its url, wire AND model
--   "ds4/deepseek-v4"    that preset's endpoint, overriding its model
--   { model=, url=, wire= }   spelled out
--
-- The preset-name form is what makes this usable in a spawn: `spawn{ model =
-- "ds4" }` is a whole provider switch for one child, in one word.
local M = {}

local presets = require "presets"

-- The configured destination: what every request used before routes existed.
function M.current()
  local api = require "api"
  local model = (bog.session and bog.session.model) or auth.model()
  -- The one per-model capability the configured endpoint still honours: a
  -- catalogued model marked reasoning_echo = false keeps that on the default
  -- route too (an uncatalogued one is nil, i.e. the default, unchanged).
  local okc, row = pcall(function() return require("catalog").model(model) end)
  local echo = nil
  if okc and type(row) == "table" then echo = row.reasoning_echo end
  return {
    model = model,
    url   = auth.base_url(),
    wire  = api.wire(),
    name  = "current",
    reasoning_echo = echo,
  }
end

-- Is `prefix` a name we know, such that "prefix/rest" means "that endpoint,
-- this model"? The guard matters because OpenRouter's own model ids contain
-- slashes -- "anthropic/claude-opus-5" is a model, not a provider and a model --
-- so splitting unconditionally would send it to the wrong place.
-- It is also what a thread's `provider` may be (threadmodel.lua).
local function known_prefix(name)
  if type(name) ~= "string" or name == "" then return false end
  local presets_t = presets.load() or {}
  if presets_t[name] then return true end
  local catalog = require "catalog"
  return catalog.provider(name) ~= nil
end
M.known_provider = known_prefix

-- The endpoint the user named, if any: ANTHROPIC_BASE_URL or a stored base_url
-- (auth.base_url() applies the environment-wins rule). nil means "no endpoint
-- configured", the only case in which the catalog may say where a model lives.
local function explicit_base()
  local ok, base = pcall(auth.base_url)
  if ok and type(base) == "string" and base ~= "" then return base end
  return nil
end

-- A catalog destination with the configured endpoint put in place of the
-- catalog's. Everything that describes the ENDPOINT (url, wire, auth style,
-- key slot, headers, provider) comes from the configuration; everything that
-- describes the MODEL (window, longest reply, effort/tools/vision) stays.
--
-- Why the configured endpoint wins: a run pointed at a local server or a proxy
-- with ANTHROPIC_BASE_URL used to leave it the moment its model id was one the
-- catalog knew -- `--model claude-opus-5` went to api.anthropic.com with
-- whatever key was in the environment. A setting that only holds for model
-- names the catalog has never heard of is not a setting anyone can rely on, and
-- the failure is the expensive kind: requests to a vendor nobody meant to call.
local function on_configured_endpoint(dest, cur)
  local out = {}
  for k, v in pairs(dest) do out[k] = v end
  out.url, out.wire = cur.url, cur.wire
  out.auth, out.key_slot, out.headers, out.provider = nil, nil, nil, nil
  out.cache_control = nil  -- the catalog's provider is not where this goes
  out.name = "model"
  return out
end

-- Resolve a spec to a complete route. Never errors: an unknown name is treated
-- as a model id on the current endpoint, because that is what it usually is,
-- and because failing a turn over a typo in a model name is worse than sending
-- it and letting the endpoint say it does not know that model.
--
-- Order (first match wins):
--   a table          as written
--   role:name / @name  the user's binding for that role
--   a preset name    user config outranks catalog knowledge
--   a catalog model  its provider's url, wire, auth, headers -- unless an
--                    endpoint is configured (ANTHROPIC_BASE_URL or a stored
--                    base_url): then that endpoint, with the catalog's
--                    knowledge of the model kept
--   prefix/rest      only when `prefix` is a known provider or preset (a
--                    catalog provider yields to a configured endpoint too)
--   anything else    a bare model id on the current endpoint
--
-- Presets and spelled-out tables keep their own url: each is a destination
-- someone wrote down on purpose, not the catalog's default for a model name.
function M.resolve(spec)
  local chain = M.resolve_chain(spec)
  return chain[1] or M.current()
end

-- The ordered candidates for a spec. Only a role produces more than one; every
-- other spec resolves to exactly one destination. Callers that can fall through
-- on failure (see api.lua) use this; callers that just need a destination use
-- resolve().
function M.resolve_chain(spec)
  local cur = M.current()
  if spec == nil or spec == "" then return { cur } end

  if type(spec) == "table" then
    -- a list of specs is a chain already (a role's binding, expanded)
    if #spec > 0 and type(spec[1]) == "string" then
      local out = {}
      for _, one in ipairs(spec) do
        for _, r in ipairs(M.resolve_chain(one)) do out[#out + 1] = r end
      end
      return #out > 0 and out or { cur }
    end
    return { {
      model = spec.model or cur.model,
      url   = spec.url   or cur.url,
      wire  = spec.wire  or cur.wire,
      auth  = spec.auth, key_slot = spec.key_slot, headers = spec.headers,
      name  = spec.name  or "inline", reasoning_echo = spec.reasoning_echo,
      cache_control = spec.cache_control,
    } }
  end

  spec = tostring(spec)

  -- a role: the user's binding, which may be a fallback chain
  local role_name = spec:match("^role:(.+)$") or spec:match("^@(.+)$")
  if role_name then
    local bound = require("catalog").role(role_name)
    if bound then
      local out = M.resolve_chain(bound)
      for _, r in ipairs(out) do r.role = role_name end
      return out
    end
    -- an unbound role falls through to the default rather than failing: an
    -- agent asking for "critic" on a machine that has never heard of one
    -- should still run.
    -- The default is the one the user bound. What every catalog is seeded with
    -- is a guess, and the model the session is on is a choice: following the
    -- guess sent a reviewer to a vendor its machine has no key for.
    local catalog = require "catalog"
    local dflt = catalog.role("default")
    if not dflt or catalog.role_is_seeded("default") then
      local own = bog.session and (bog.session.route or bog.session.model)
      local a_role = type(own) == "string" and (own:match("^role:") or own:match("^@"))
      if own and own ~= "" and not a_role then dflt = own end
    end
    local out = dflt and M.resolve_chain(dflt) or { cur }
    for _, r in ipairs(out) do r.role = role_name end
    return out
  end

  -- a preset: the user's own snapshot of an endpoint
  local presets_t = presets.load() or {}
  if presets_t[spec] then
    local p = presets_t[spec]
    return { { model = p.model or cur.model, url = p.url or cur.url,
               wire = p.wire or cur.wire, name = spec, effort = p.effort,
               reasoning_echo = p.reasoning_echo } }
  end

  -- a catalogued model: the whole destination comes with it
  local catalog = require "catalog"
  local dest = catalog.destination(spec)
  local configured = explicit_base()
  if dest then
    if configured then return { on_configured_endpoint(dest, cur) } end
    return { dest }
  end

  -- prefix/rest, only when the prefix is something we know
  local prefix, rest = spec:match("^([^/]+)/(.+)$")
  if prefix and rest and known_prefix(prefix) then
    if presets_t[prefix] then
      local p = presets_t[prefix]
      return { { model = rest, url = p.url or cur.url, wire = p.wire or cur.wire,
                 name = prefix, reasoning_echo = p.reasoning_echo } }
    end
    local p = catalog.provider(prefix)
    if p and configured then
      return { { model = rest, url = cur.url, wire = cur.wire, name = "model" } }
    end
    if p then
      return { { model = rest, url = p.url, wire = p.wire, auth = p.auth,
                 key_slot = p.key_slot or p.name, headers = p.headers,
                 provider = p.name, name = prefix, cache_control = p.cache_control } }
    end
  end

  -- not a preset: a bare model id on the endpoint already configured
  return { { model = spec, url = cur.url, wire = cur.wire, name = "model" } }
end

-- known(spec): whether a spec names something here: a catalogued model, a
-- preset, a bound role, or a model of a provider or preset we know. resolve()
-- sends anything else to the configured endpoint as a bare model id.
function M.known(spec)
  if type(spec) ~= "string" or spec == "" then return false end
  local catalog = require "catalog"
  if catalog.model(spec) or (presets.load() or {})[spec] then return true end
  local role = spec:match("^role:(.+)$") or spec:match("^@(.+)$")
  if role then return catalog.role(role) ~= nil end
  return known_prefix(spec:match("^([^/]+)/."))
end

-- How many single-character edits apart two short strings are.
local function edits(a, b)
  local row = {}
  for j = 0, #b do row[j] = j end
  for i = 1, #a do
    local diag; diag, row[0] = row[0], i
    for j = 1, #b do
      local cost = a:byte(i) == b:byte(j) and 0 or 1
      diag, row[j] = row[j], math.min(row[j] + 1, row[j - 1] + 1, diag + cost)
    end
  end
  return row[#b]
end

-- nearest(spec, n) -> up to n known ids closest to one nobody knows: those
-- that contain it (or that it contains) first, then those a few typing
-- mistakes away. Empty when nothing is close.
function M.nearest(spec, n)
  local want = tostring(spec or ""):lower():sub(1, 100)
  if want == "" then return {} end
  local found, seen = {}, {}
  local function consider(id)
    if type(id) ~= "string" or id == "" or seen[id] then return end
    seen[id] = true
    local low = id:lower():sub(1, 100)
    -- a hosted id's vendor prefix is not what was mistyped
    local short = want:find("/", 1, true) and low or low:match("([^/]+)$") or low
    local d
    if short:find(want, 1, true) or (#short > 3 and want:find(short, 1, true)) then
      d = math.abs(#short - #want) / 1000
    else
      d = edits(want, short)
      if d > math.max(2, #want // 3) then return end
    end
    found[#found + 1] = { id = id, d = d }
  end
  for _, m in ipairs(require("catalog").models{}) do consider(m.id) end
  for name in pairs(presets.load() or {}) do consider(name) end
  table.sort(found, function(a, b) if a.d ~= b.d then return a.d < b.d end; return a.id < b.id end)
  local out = {}
  for i = 1, math.min(n or 3, #found) do out[i] = found[i].id end
  return out
end

-- Every destination that can be named, for a picker or `/model`.
function M.list()
  local names, t = presets.list()
  local out = {}
  for _, n in ipairs(names) do
    local p = t[n] or {}
    out[#out + 1] = { name = n, model = p.model, url = p.url, wire = p.wire }
  end
  return out
end

local function host_of(url)
  return tostring(url or "https://api.anthropic.com"):lower():match("^%a[%w+.-]*://([^/]+)") or ""
end

-- The destinations the user has set up, for something other than the user to
-- choose among (an MCP server's modelPreferences): the presets they saved, and
-- the catalogue's models whose provider has a key here. Being catalogued is not
-- being set up: the seed lists every vendor. A configured endpoint is where
-- everything goes unless a preset says otherwise, so then only its own vendor's
-- models count. -> { { spec = for M.resolve, model = }, ... }, presets first
function M.usable()
  local catalog = require "catalog"
  local out, keyed, hosted = {}, {}, {}
  for _, p in ipairs(catalog.providers()) do
    local slot, host = p.key_slot or p.name, host_of(p.url)
    keyed[p.name] = p.wire ~= "systemone" and auth.has_key(slot) and auth.slot_allowed(p.url, slot) and host or nil
    hosted[host] = hosted[host] or keyed[p.name] ~= nil
  end
  local names, t = presets.list()
  for _, n in ipairs(names) do
    local p = t[n]
    -- a preset for a vendor we know of, saved before or without its key
    local no_key = hosted[host_of(p.url)] == false and not require("toolsearch").is_local(p.url)
    if type(p.model) == "string" and p.model ~= "" and p.active ~= false and not no_key then
      out[#out + 1] = { spec = n, model = p.model }
    end
  end
  local configured = explicit_base()
  for _, m in ipairs(catalog.models({})) do
    local host = keyed[m.provider or ""]
    if host and not t[m.id] and (not configured or host == host_of(configured)) then
      out[#out + 1] = { spec = m.id, model = m.id }
    end
  end
  return out
end

-- A one-line rendering, for a status bar or a log line: the model, and where it
-- is, when that is not the default.
function M.describe(r)
  if not r then return "?" end
  local where = r.url and r.url:match("^https?://([^/]+)") or nil
  if not where then return tostring(r.model) end
  return string.format("%s @ %s", tostring(r.model), where)
end

-- ---------------------------------------------------------------------------
-- Named roles: the cheap seat and the good seat
-- ---------------------------------------------------------------------------
--
-- Most per-model routing in practice is not "this exact id" but "something
-- cheap for the mechanical part". Two optional aliases give that a name without
-- inventing a model registry: set a preset called `cheap` (or `fast`) and
-- compaction, summarisation and other bookkeeping turns can use it, while the
-- work itself stays on whatever the session is. The `utility` role is the
-- newer name for the same seat; the catalog seeds it to a cheap Claude model,
-- which applies only where the work already goes to that endpoint (see
-- utility_for). Absent, everything falls back to the current route.
M.ALIASES = { cheap = true, fast = true, strong = true }

function M.alias(name)
  local t = presets.load() or {}
  if t[name] then return M.resolve(name) end
  return nil
end

-- The route a bookkeeping turn should use: the `utility` role, else a `cheap`
-- or `fast` preset, else current.
function M.utility()
  -- Nothing is required: with none of them configured (or only the seeded
  -- role, on an endpoint it does not belong to) this is the current route.
  return M.utility_configured() or M.current()
end

-- The seeded `utility` binding is a guess made for everyone, so it is held to
-- a stricter rule than one a person chose: it is used only when it lands on
-- the endpoint the work is already going to, with its catalog destination
-- intact. Otherwise a session on a local server, or on another vendor, would
-- have its transcript summarised by a model on Anthropic's API (a privacy
-- surprise, and a 401 without a key), and a session behind ANTHROPIC_BASE_URL
-- would send a claude-haiku id to a server that has never heard of it. A
-- binding the user made is honoured wherever it points.
local function endpoint_key(r)
  local url = r.url or "https://api.anthropic.com"
  local host = tostring(url):lower():match("^%a[%w+.-]*://([^/]+)") or tostring(url)
  return host .. "|" .. tostring(r.wire or "anthropic")
end

-- Binding `utility` to one of these turns the seat off: bookkeeping then stays
-- on the model doing the work. (A role cannot be unbound, and the seed would
-- come back on the next boot if it could.)
M.UTILITY_OFF = { none = true, off = true, session = true }

-- The configured bookkeeping route for work headed to `own`, and where it came
-- from, or nil when there is none. Order: a `utility` role the user bound, then
-- a `cheap` or `fast` preset (also the user's), then the seeded role -- a guess
-- never outranks a choice.
function M.utility_for(own)
  own = own or M.current()
  local role = require("catalog").role("utility")
  if role and #role == 1 and M.UTILITY_OFF[role[1]] then return nil end
  local seeded = role and require("catalog").role_is_seeded("utility")
  if role and not seeded then return M.resolve(role), "utility role" end
  local a = M.alias("cheap") or M.alias("fast")
  if a then return a, "cheap preset" end
  if role then
    local r = M.resolve(role)
    if r.name ~= "model" and endpoint_key(r) == endpoint_key(own) then
      return r, "utility role"
    end
  end
  return nil
end

-- The configured bookkeeping route, or nil when there is none -- for a caller
-- whose fallback is not the current route but its own.
function M.utility_configured()
  return (M.utility_for(M.current()))
end

-- The route a compaction summary goes to, and why: -> route, source, one of
-- "compact_route" (the caller's or the session's override), "utility role",
-- "cheap preset" or "session model". The fallback is the route of the session
-- being compacted, not route.current(): for a sub-agent on another model that
-- is bog.session's, the wrong model and the wrong window.
function M.compaction(sess, opts)
  opts = opts or {}
  sess = sess or bog.session or {}
  if opts.compact_route then return M.resolve(opts.compact_route), "compact_route" end
  if sess.compact_route then return M.resolve(sess.compact_route), "compact_route" end
  local own = sess.resolved_route or M.resolve(sess.route or sess.model)
  local r, why = M.utility_for(own)
  if r then return r, why end
  return own, "session model"
end

-- One line for /cost and /doctor: "compaction model: <model> (<source>)".
function M.compaction_line(sess)
  local r, why = M.compaction(sess)
  if not r then return nil end
  return string.format("compaction model: %s (%s)", tostring(r.model), why)
end

-- Model endpoint resolution above remains independent of learned execution.
function M.request(request, context, policy)
  return require('skillrouter').learned(request, context, policy)
end

return M
