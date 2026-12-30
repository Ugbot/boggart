-- provideraccounts.lua -- whose key a model request is made with (BBONE-150).
--
-- Without an account a provider has one key for this machine, *_API_KEY or the
-- stored one, and every session uses it. An account says something else:
--
--   none         no key is sent, even when there is one
--   individual   each principal's own. One without a key is refused; nobody
--                else's is used for it, the machine's included
--   shared       one key. With teams, only for the principals in them; without,
--                it is the machine's own key, as when there is no account
--
-- The principal is the one acting (lua/principals.lua): a named agent is itself,
-- not the person who started it, and one that is suspended or expired sends
-- nothing, with an account or without. lua/credentials.lua asks here once per
-- request, after the providers code registered, so a broker still decides first.
--
-- The settings are kv `provider.accounts`: a JSON object, provider ->
-- {mode, teams}. The keys are in the credential store (src/lauth.c): an
-- individual one is a named secret, one shared by teams is a team secret, whose
-- teams C checks again as it makes the header. A key is given on stdin and is
-- never shown, returned or logged.
local json = require("json")
local M = {}

M.KEY = "provider.accounts"
M.MODES = { none = true, individual = true, shared = true }

local function P() return require("principals") end
local function store() return rawget(_G, "bog") and bog.store end

function M.valid_provider(name)
  return type(name) == "string" and #name <= 28 and name:match("^%l[%w_-]*$") ~= nil
end

-- all() -> { [provider] = {mode, teams} } | nil, why. Settings that cannot be
-- read are an error, never "no accounts".
function M.all()
  local st = store()
  if not (st and st.kv_get and bog.db) then return {} end
  local okg, raw = pcall(st.kv_get, M.KEY)
  if not (okg and bog.repo) then return nil, "the provider accounts cannot be read" end
  if raw == nil or raw == "" then return {} end
  local ok, t = pcall(json.decode, raw)
  if not ok or type(t) ~= "table" then return nil, "the provider accounts (" .. M.KEY .. ") are not readable" end
  return t
end

-- Where a key is kept. A secret's name is [A-Za-z0-9_] and at most 63 long, a
-- principal's id is neither, so the name has its hash. C hands a secret with
-- this prefix to a model request only.
M.PREFIX = "PROVIDER_ACCOUNT_"
local function word(s) return (s:upper():gsub("[^%w]", "_")) end
function M.own_name(provider, principal)
  return M.PREFIX .. word(provider) .. "_" .. require("hash_c").sha256(principal):sub(1, 16)
end
function M.team_name(provider) return M.PREFIX .. word(provider) .. "_SHARED" end

local function has(fn, name)
  local ok, v = pcall(function() return auth[fn](name) end)
  return ok and v == true
end

-- active() -> could choose() have anything to say?
function M.active()
  if not (rawget(_G, "bog") and bog.db) then return false end
  local all = M.all()
  return all == nil or next(all) ~= nil or P().any_refusable()
end

-- The account a request falls under: that of the key it would be sent with, as
-- src/lauth.c picks one (the slot it names, else the host's own), else that of
-- the provider it says it is.
local function account_of(all, req)
  local by_url = not req.key_slot and type(req.url) == "string" and auth.provider(req.url) or nil
  for _, name in ipairs({ req.key_slot or by_url or "", req.provider or "" }) do
    if all[name] ~= nil then return name, all[name] end
  end
end

-- choose(req) -> answer | nil | nil, why. req as lua/credentials.lua has it,
-- with `principal` when the request is another state's. nil: the machine's key.
-- An account's key comes with `slot`, the provider it is for.
function M.choose(req)
  local who = req.principal or P().acting()
  local all, why = M.all()
  if not all then return nil, why end
  local name, a = account_of(all, req)
  if a == nil then return nil end
  if type(a) ~= "table" or not M.MODES[a.mode] then return nil, "the account of " .. name .. " has no mode this boggart knows" end
  if a.mode == "none" then return { none = true } end
  if a.mode == "individual" then
    local own = M.own_name(name, who)
    if not has("has_secret", own) then
      return nil, who .. " has no key of its own for " .. name .. " (boggart auth account key " .. name .. " --for " .. who .. ")"
    end
    return { secret = own, account = "", slot = name }
  end
  local A = require("access")
  local teams, mine = A.team_list(a.teams), A.teams(who)
  if #teams == 0 then return nil end
  local member = false
  for _, t in ipairs(teams) do for _, m in ipairs(mine) do member = member or t == m end end
  if not member then return nil, who .. " is in none of the teams that share the " .. name .. " account" end
  if not has("has_team_secret", M.team_name(name)) then
    return nil, "the shared " .. name .. " account has no key (boggart auth account key " .. name .. ")"
  end
  return { secret = M.team_name(name), account = table.concat(mine, ","), slot = name }
end

-- attach(spec) -> true | nil, why: the same for a request built outside
-- lua/api.lua (an image, speech, a judge, a search, a model list), with
-- `auth = true` as src/lhttp.c takes it.
function M.attach(spec)
  if not (spec.auth and M.active()) then return true end
  local barred = P().refused(P().acting())
  if barred then return nil, barred end
  local a, why = M.choose({ key_slot = spec.key_slot, url = spec.url })
  if why then return nil, why end
  if a then
    spec.auth, spec.auth_secret, spec.auth_account = nil, a.secret, a.account
    spec.key_slot = a.slot or spec.key_slot
  end
  return true
end

-- ---- settings ----------------------------------------------------------------------

local function save(change)
  local st = store()
  for _ = 1, 20 do
    local raw = st.kv_get(M.KEY)
    local all, why = M.all()
    if not all then return nil, why end
    change(all)
    if st.kv_compare_set(M.KEY, raw, next(all) and json.encode(all) or "{}") then return true end
  end
  return nil, "the provider accounts kept changing under this write"
end

-- set(provider, mode, teams?) -> account | nil, why
function M.set(provider, mode, teams)
  if not M.valid_provider(provider) then return nil, "not a provider name" end
  if not M.MODES[mode] then return nil, "an account is none, individual or shared" end
  local list = require("access").team_list(teams)
  if teams and #list == 0 then return nil, "not a team name: " .. tostring(teams) end
  if #list > 0 and mode ~= "shared" then return nil, "teams go with a shared account" end
  -- a shared key is sealed with its teams: another list needs the key again
  local was = (M.all() or {})[provider]
  local before = was and table.concat(require("access").team_list(was.teams), ",") or ""
  if before ~= "" and before ~= table.concat(list, ",") then require("teamsecrets").remove(M.team_name(provider)) end
  local a = { mode = mode, teams = #list > 0 and list or nil }
  local ok, why = save(function(all) all[provider] = a end)
  if not ok then return nil, why end
  return a
end

-- remove(provider) -> true | nil, why: back to the machine's own key. Keys of
-- the account go with it.
function M.remove(provider)
  local all, why = M.all()
  if not all then return nil, why end
  if not all[provider] then return nil, "no account for " .. tostring(provider) end
  local ok
  ok, why = save(function(t) t[provider] = nil end)
  if not ok then return nil, why end
  local mine = M.PREFIX .. word(provider) .. "_"
  for _, n in ipairs(auth.secret_names()) do
    if n:sub(1, #mine) == mine and #n == #mine + 16 then auth.set_secret(n, "") end
  end
  if has("has_team_secret", M.team_name(provider)) then require("teamsecrets").remove(M.team_name(provider)) end
  return true
end

-- key(provider, value, principal?) -> where it went | nil, why. "" forgets it.
function M.key(provider, value, principal)
  local all, why = M.all()
  if not all then return nil, why end
  local a = all[provider]
  if not a then return nil, "no account for " .. tostring(provider) .. " (boggart auth account set)" end
  if a.mode == "none" then return nil, "the " .. provider .. " account is none: it has no key" end
  if a.mode == "individual" then
    local who = P().normalize(principal or P().local_id())
    if not who or not P().get(who) then return nil, "no principal " .. tostring(principal) end
    local ok, err = auth.set_secret(M.own_name(provider, who), value)
    if not ok then return nil, err end
    return who
  end
  if principal then return nil, "the " .. provider .. " account is shared: its key is nobody's own" end
  local ok, err
  if a.teams then
    if value == "" then ok, err = require("teamsecrets").remove(M.team_name(provider))
    else ok, err = require("teamsecrets").set(M.team_name(provider), a.teams, value) end
  else
    ok, err = auth.set("api_key", value, provider)
  end
  if not ok then return nil, err end
  return a.teams and "teams " .. table.concat(a.teams, ", ") or "this machine"
end

-- list() -> { {provider, mode, teams?, keys = {who has one}}, ... } | nil, why
function M.list()
  local all, why = M.all()
  if not all then return nil, why end
  local out = {}
  for name, a in pairs(all) do
    local keys = {}
    if a.mode == "individual" then
      for _, p in ipairs(P().list()) do
        if has("has_secret", M.own_name(name, p.id)) then keys[#keys + 1] = p.id end
      end
    elseif a.mode == "shared" then
      if a.teams then keys[1] = has("has_team_secret", M.team_name(name)) and "teams" or nil
      else keys[1] = has("has_key", name) and "this machine" or nil end
    end
    out[#out + 1] = { provider = name, mode = a.mode, teams = a.teams, keys = keys }
  end
  table.sort(out, function(x, y) return x.provider < y.provider end)
  return out
end

-- ---- boggart auth account ----------------------------------------------------------

M.USAGE = [[
usage: boggart auth account list [--json]
       boggart auth account set PROVIDER none|individual|shared [--teams a,b]
       boggart auth account key PROVIDER [--for PRINCIPAL] [--forget]
       boggart auth account rm PROVIDER

  Whose key a model request uses. none: no key is sent. individual: each person
  and agent has its own, and one without is refused. shared: one key, for the
  teams named or, with none named, for everyone on this machine. Without an
  account a provider uses this machine's key. `key` reads the key from stdin.]]

-- cli(args, read) -> text, exit code. read() gives the one line of stdin.
function M.cli(args, read)
  local opts, pos, i = {}, {}, 1
  while i <= #args do
    local a = args[i]
    if a == "--json" or a == "--forget" then opts[a:sub(3)] = true
    elseif (a == "--teams" or a == "--for") and args[i + 1] then opts[a:sub(3)] = args[i + 1]; i = i + 1
    elseif a:sub(1, 1) == "-" then return M.USAGE, (a == "--help" or a == "-h") and 0 or 2
    else pos[#pos + 1] = a end
    i = i + 1
  end
  local verb, provider = pos[1] or "list", pos[2]
  if verb == "list" and #pos <= 1 then
    local list, why = M.list()
    if not list then return "auth account: " .. why, 1 end
    if opts.json then
      for _, a in ipairs(list) do if #a.keys == 0 then a.keys = json.array end end
      return json.encode({ accounts = #list > 0 and list or json.array }), 0
    end
    if #list == 0 then return "no provider accounts: every request uses this machine's key", 0 end
    local out = {}
    for _, a in ipairs(list) do
      out[#out + 1] = string.format("%-14s %-10s %s%s", a.provider, a.mode,
        a.teams and "teams " .. table.concat(a.teams, ", ") .. "; " or "",
        a.mode == "none" and "no key is sent" or #a.keys == 0 and "no key"
          or "key: " .. table.concat(a.keys, ", "))
    end
    return table.concat(out, "\n"), 0
  end
  if not provider or #pos > (verb == "set" and 3 or 2) then return M.USAGE, 2 end
  -- whose key is used is a person's to say, as who is trusted is
  local who, pwhy = require("packtrust").person()
  if not who then return "auth account: " .. tostring(pwhy), 1 end
  if verb == "set" then
    local a, why = M.set(provider, pos[3], opts.teams)
    if not a then return "auth account: " .. why, 2 end
    return provider .. ": " .. a.mode .. (a.teams and " (teams " .. table.concat(a.teams, ", ") .. ")" or "")
      .. (a.mode ~= "none" and "; `boggart auth account key " .. provider .. "` gives it a key" or ""), 0
  elseif verb == "rm" then
    local ok, why = M.remove(provider)
    if not ok then return "auth account: " .. why, 1 end
    return provider .. ": no account; requests use this machine's key", 0
  elseif verb == "key" then
    local value = ""
    if not opts.forget then
      value = read(provider .. " key")
      if not value or value == "" then return "auth account key reads the key as one line from stdin", 2 end
      if value:find("%s") then return "a key is one word", 2 end
    end
    local where, why = M.key(provider, value, opts["for"])
    if not where then return "auth account: " .. tostring(why), 1 end
    return provider .. ": key " .. (opts.forget and "forgotten" or "stored") .. " for " .. where, 0
  end
  return M.USAGE, 2
end

return M
