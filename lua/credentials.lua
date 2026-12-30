-- credentials.lua -- per-request credential providers (auth.add_credential_provider).
--
-- By default a model request carries `auth = true` and C picks the key for its
-- destination: <PROVIDER>_API_KEY, then the sealed store (src/lauth.c). That is
-- one key per provider for the whole process. A deployment that brokers keys
-- (a key per tenant, a short-lived token from a vault, a budgeted key handed
-- out per request) needs to choose the credential for EACH request, so this
-- module lets code register providers that are asked first.
--
-- A provider is fn(req) where req = { provider, model, url, wire, key_slot,
-- session }. It answers with one of:
--   nil                  no opinion; the next provider (or the default) decides
--   "sk-..."             this key
--   { key = "sk-..." }   the same
--   { secret = "name" }  the sealed secret `name` (auth.set_secret); C reads it,
--                        so its value never enters Lua
--   { env = "VAR" }      the environment variable VAR
--   { command = "..." }  the trimmed stdout of a command (a password manager,
--                        a vault CLI); exit status non-zero is a refusal
--   { none = true }      send no key, though there may be one
--   nil, "reason"        refuse: the request fails with `reason`, unsent
-- An error raised by a provider refuses the same way, with its message.
--
-- auth.exclusive = true means the providers are the ONLY source: with no
-- answer, the request fails instead of falling back to *_API_KEY or the store.
-- That is the switch for a broker that must see every credential use.
--
-- After the registered providers come the accounts: whose key a provider's
-- requests use, by principal (lua/provideraccounts.lua). A principal that is
-- suspended or expired is refused there, whoever would have answered.
--
-- Providers hang off the C `auth` table rather than this module, so a harness
-- reload (which re-requires every Lua module) does not drop them.
local M = {}

local function list()
  local l = rawget(auth, "__credential_providers")
  if not l then l = {}; rawset(auth, "__credential_providers", l) end
  return l
end

-- add(fn [, name]) -> handle. Providers are asked in registration order.
function M.add(fn, name)
  assert(type(fn) == "function", "credential provider must be a function")
  local h = { fn = fn, name = name or ("provider" .. (#list() + 1)) }
  local l = list()
  l[#l + 1] = h
  return h
end

-- remove(handle or name) -> true when something was removed.
function M.remove(h)
  local l = list()
  for i = #l, 1, -1 do
    if l[i] == h or (type(h) == "string" and l[i].name == h) then
      table.remove(l, i)
      return true
    end
  end
  return false
end

function M.clear() rawset(auth, "__credential_providers", {}) end
function M.count() return #list() end
function M.exclusive() return rawget(auth, "exclusive") == true end

-- Is there anything for resolve() to do? Lets the request path skip building
-- `req` entirely in the common no-provider case.
function M.active() return #list() > 0 or M.exclusive() or require("provideraccounts").active() end

-- error("denied") from a provider arrives as "file.lua:12: denied"; the
-- position is noise to whoever reads the turn's error.
local function clean(err)
  if type(err) ~= "string" then return tostring(err) end
  return (err:gsub("^[^\n]-:%d+: ", ""))
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- Command answers are cached for a short while: a vault CLI that takes a
-- second per call would otherwise add that second to every model round.
-- Keyed by the command string; `ttl = 0` on the answer turns it off.
local command_cache = {}
M.COMMAND_TTL = 300

local function run_command(cmd, ttl)
  ttl = tonumber(ttl) or M.COMMAND_TTL
  local now = os.time()
  local c = command_cache[cmd]
  if c and ttl > 0 and now - c.at < ttl then return c.key end
  local r = sys.exec(cmd, 30)
  if not r or r.code ~= 0 then
    return nil, "credential command failed (exit " .. tostring(r and r.code) .. ")"
  end
  -- Last non-empty line: a CLI that prints a banner or warning to stderr (which
  -- sys.exec folds in) must not have it glued onto the key.
  local key
  for line in ((r.out or "") .. "\n"):gmatch("(.-)\r?\n") do
    local t = trim(line)
    if t ~= "" then key = t end
  end
  if not key then return nil, "credential command printed nothing" end
  if ttl > 0 then command_cache[cmd] = { key = key, at = now } end
  return key
end
function M.forget() command_cache = {} end

-- Normalise one answer to { key = } or { secret = }, or nil, err.
local function settle(a)
  if type(a) == "string" then a = { key = a } end
  if type(a) ~= "table" then return nil, "credential provider returned " .. type(a) end
  if a.none == true then return { none = true } end
  if type(a.key) == "string" and a.key ~= "" then return { key = a.key } end
  if type(a.account) == "string" then return { secret = a.secret, account = a.account, slot = a.slot } end
  if type(a.secret) == "string" and a.secret ~= "" then
    if not (auth.has_secret and auth.has_secret(a.secret)) then
      return nil, "credential secret '" .. a.secret .. "' is not in the store"
    end
    return { secret = a.secret }
  end
  if type(a.env) == "string" and a.env ~= "" then
    local v = os.getenv(a.env)
    if not v or v == "" then return nil, "credential variable " .. a.env .. " is not set" end
    return { key = v }
  end
  if type(a.command) == "string" and a.command ~= "" then
    local k, err = run_command(a.command, a.ttl)
    if not k then return nil, err end
    return { key = k }
  end
  return nil, "credential provider answer names no key, secret, env or command"
end

-- resolve(req) -> cred | nil, err
--   cred = { key = }, { secret = } or { none = true }, with .by = the provider's
--   name; a secret that is an account's has .account and .slot, which go with it
--   nil, nil  no provider answered and the default lookup may proceed
--   nil, err  the request must fail with err
function M.resolve(req)
  local P = require("principals")
  local barred = P.refused(req and req.principal or P.acting())
  if barred then return nil, barred end
  for _, h in ipairs(list()) do
    local ok, a, why = pcall(h.fn, req)
    if not ok then return nil, clean(a) end
    if a == nil and why ~= nil then return nil, tostring(why) end
    if a ~= nil and a ~= false then
      local cred, err = settle(a)
      if not cred then return nil, err end
      cred.by = h.name
      return cred
    end
  end
  local acct, why = require("provideraccounts").choose(req or {})
  if why then return nil, why end
  if acct then acct.by = "account"; return acct end
  if M.exclusive() then
    return nil, "no credential provider supplied a credential for "
      .. tostring(req and req.provider or "this request") .. " (auth.exclusive is set)"
  end
  return nil, nil
end

-- ---- backends --------------------------------------------------------------
-- Ready-made providers for the common sources. Each takes either one value
-- (used for every provider) or a table keyed by provider name, and answers
-- nil for a provider it has no entry for, so several can be stacked.
local function pick(map, req)
  if type(map) ~= "table" then return map end
  return map[req.provider] or map["*"]
end

-- credentials.env("VAR") / env{ anthropic = "TEAM_A_KEY" }
function M.env(map)
  return function(req)
    local v = pick(map, req)
    if v then return { env = v } end
  end
end

-- credentials.store("name") / store{ anthropic = "team-a" }: a sealed secret
-- set with `auth.set_secret` (or `/auth secret`).
function M.store(map)
  return function(req)
    local v = pick(map, req)
    if v then return { secret = v } end
  end
end

-- credentials.command("vault read -field=key ...") / command{ openai = "..." }:
-- an external reference resolved by running a command. ttl (seconds) caches
-- the answer; 0 re-runs it for every request.
function M.command(map, ttl)
  return function(req)
    local v = pick(map, req)
    if v then return { command = v, ttl = ttl } end
  end
end

-- The public spelling: auth.add_credential_provider(fn [, name]) and
-- auth.remove_credential_provider(handle or name). Installed on the C table
-- once; rawset so a reload re-pointing them at this module's fresh closures
-- is harmless.
if type(auth) == "table" then
  rawset(auth, "add_credential_provider", M.add)
  rawset(auth, "remove_credential_provider", M.remove)
end

return M
