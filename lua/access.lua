-- access.lua -- teams and the one access rule (BTEAM-70):
--
--   visible(principal, artifact) iff
--     artifact.owner == principal, or
--     bits(principal.teams) AND bits(artifact.teams) ~= 0
--
-- There is no "shared" flag. An artifact with no teams is its owner's alone;
-- the way to share one is to put it in a team (docs/moot.md: a team folder of
-- the file binding). Something with neither an owner nor teams is not a team
-- artifact at all -- a built-in tool, a server from your own config -- and the
-- rule does not govern it.
--
-- Teams are bits over an append-only index (kv team.index, a JSON array of
-- names; the position is the bit), the same scheme as the role catalog
-- (lua/roles.lua), so a check is one AND however many teams there are and a
-- bit never changes meaning once handed out. Memberships are rows
-- (team_members in lua/store.lua). The local principal's teams also include
-- the user setting `teams` (BOGGART_TEAMS overrides), which is what MCP
-- servers were checked against before teams had members (BTEAM-72).
--
-- The rule is checked where an artifact becomes usable, not only where it is
-- listed: the skill loader (lua/skills.lua), the tool registry's names and
-- its dispatch descriptor (lua/tools.lua), the MCP server list
-- (lua/mcpconfig.lua), and what the file binding serves (lua/moot.lua).
local json = require("json")
local R = require("roles")
local M = {}

local INDEX_KEY = "team.index"

local function db() return bog and bog.db end
local function store()
  local st = rawget(_G, "bog") and bog.store
  if not (st and st.kv_get and st.kv_set) then return nil end
  return st
end

-- A team name: what a folder of the file binding is called, so it must be a
-- plain path segment. A leading '_' is reserved for the binding's own
-- folders (_private).
function M.valid_team(name)
  return type(name) == "string" and #name <= 64 and name:match("^[%w][%w_.-]*$") ~= nil
end

-- "a, b" | { "a", "b" } | { a = true } -> sorted list of valid names.
function M.team_list(v)
  local seen, out = {}, {}
  local function add(w)
    w = tostring(w):match("^%s*(.-)%s*$")
    if M.valid_team(w) and not seen[w] then seen[w] = true; out[#out + 1] = w end
  end
  if type(v) == "string" then
    for w in v:gmatch("[^,]+") do add(w) end
  elseif type(v) == "table" then
    for k, x in pairs(v) do
      if type(k) == "number" then add(x) elseif x == true then add(k) end
    end
  end
  table.sort(out)
  return out
end

-- ---- the team index ----------------------------------------------------------------

function M.index()
  local st = store()
  local raw = st and st.kv_get(INDEX_KEY)
  if not raw or raw == "" then return {}, raw end
  local ok, list = pcall(json.decode, raw)
  if not ok or type(list) ~= "table" then return {}, raw end
  return list, raw
end

-- The bit of a team, appended when new and `create`. -> index (0-based) | nil.
-- Compare-and-set, so two processes naming new teams at once cannot both be
-- handed the same bit.
function M.bit_of(team, create)
  if not M.valid_team(team) then return nil, "not a team name: '" .. tostring(team) .. "'" end
  local st = store()
  for _ = 1, 20 do
    local list, raw = M.index()
    for i, t in ipairs(list) do if t == team then return i - 1 end end
    if not (create and st) then return nil end
    list[#list + 1] = team
    local nxt = json.encode(list)
    local ok
    if st.kv_compare_set then ok = st.kv_compare_set(INDEX_KEY, raw, nxt)
    else st.kv_set(INDEX_KEY, nxt); ok = true end
    if ok then return #list - 1 end
  end
  return nil, "the team index kept changing under this write"
end

-- A team list -> bitset. A team nobody has joined on this machine has no bit
-- yet and so matches no principal here, which is the right answer: nobody
-- here is in it.
function M.bits_of(teams)
  local b = {}
  for _, t in ipairs(M.team_list(teams)) do
    local i = M.bit_of(t, false)
    if i then R.bit_set(b, i, true) end
  end
  return b
end

-- ---- membership -------------------------------------------------------------------

local function norm(p) return require("principals").normalize(p) end

function M.join(principal, team)
  local pid = norm(principal)
  if not pid then return nil, "a membership needs a principal" end
  if not M.valid_team(team) then return nil, "not a team name: '" .. tostring(team) .. "'" end
  local c = db()
  if not c then return nil, "the store is not open" end
  local _, err = M.bit_of(team, true)
  if err then return nil, err end
  local P = require("principals")
  if not P.get(pid) then P.put({ id = pid }) end
  c:run("INSERT INTO team_members(team,principal_id,created) VALUES(?,?,?) ON CONFLICT DO NOTHING",
    { team, pid, os.time() })
  return pid
end

function M.leave(principal, team)
  local c = db()
  local pid = norm(principal)
  if not (c and pid) then return false end
  local r = c:run("DELETE FROM team_members WHERE team=? AND principal_id=?", { team, pid })
  return type(r) == "table" and (r.changes or 0) > 0
end

function M.members(team)
  local c = db()
  if not c then return {} end
  local out = {}
  for _, r in ipairs(c:query("SELECT principal_id FROM team_members WHERE team=? ORDER BY principal_id",
    { team })) do out[#out + 1] = r.principal_id end
  return out
end

-- Every team with a member or a bit, with its members.
function M.list()
  local c = db()
  local by, out = {}, {}
  for _, t in ipairs(M.index()) do by[t] = by[t] or {} end
  if c then
    for _, r in ipairs(c:query("SELECT team, principal_id FROM team_members ORDER BY team, principal_id")) do
      by[r.team] = by[r.team] or {}
      table.insert(by[r.team], r.principal_id)
    end
  end
  for t, m in pairs(by) do out[#out + 1] = { team = t, members = m } end
  table.sort(out, function(a, b) return a.team < b.team end)
  return out
end

local function setting_teams()
  local v = os.getenv("BOGGART_TEAMS")
  if v == nil or v == "" then
    local st = store()
    local ok, kv = pcall(function() return st and st.kv_get("teams") end)
    v = ok and kv or nil
  end
  return M.team_list(v)
end

-- teams(principal?) -> sorted names. Default: who is acting now.
function M.teams(principal)
  local P = require("principals")
  local pid = norm(principal) or P.acting()
  -- one that may not act is in no team, so no secret, server, role or artifact
  -- a team shares reaches it; it is a member again when it is resumed
  if P.refused(pid) then return {} end
  local set = {}
  local c = db()
  if c and pid then
    for _, r in ipairs(c:query("SELECT team FROM team_members WHERE principal_id=?", { pid })) do
      set[r.team] = true
    end
  end
  -- The setting is this machine's person's, not every principal's: an agent
  -- or a remote caller here is in only the teams it was made a member of.
  local okl, lid = pcall(P.local_id)
  if okl and lid == pid then
    for _, t in ipairs(setting_teams()) do set[t] = true end
  end
  return M.team_list(set)
end

-- The principal's team bitset. Setting teams get bits on first sight so the
-- AND has something to meet.
function M.bits(principal)
  local b = {}
  for _, t in ipairs(M.teams(principal)) do
    local i = M.bit_of(t, store() ~= nil)
    if i then R.bit_set(b, i, true) end
  end
  return b
end

-- ---- the rule ---------------------------------------------------------------------

-- access_of(x) -> { owner, teams } | nil: the access fields of a registry
-- entry, a skill, an MCP entry or a moot artifact, wherever they are kept.
local function access_of(a)
  if type(a) ~= "table" then return nil end
  if type(a.access) == "table" then return a.access end
  return a
end

-- governed(artifact) -> bool: does the rule apply at all?
function M.governed(artifact)
  local a = access_of(artifact)
  if not a then return false end
  return (a.owner ~= nil and a.owner ~= "") or #M.team_list(a.teams) > 0
end

-- visible(principal|nil, artifact) -> bool, why. principal nil = acting now.
function M.visible(principal, artifact)
  if not M.governed(artifact) then return true end
  local a = access_of(artifact)
  local pid = norm(principal) or require("principals").acting()
  local barred = require("principals").refused(pid)
  if barred then return false, barred end
  local owner = a.owner and norm(a.owner)
  if owner and owner == pid then return true end
  local teams = M.team_list(a.teams)
  if #teams == 0 then return false, "private to " .. tostring(owner) end
  -- The principal's bits first: that hands its teams their bits, so the
  -- artifact's side, which never creates any, can meet them.
  if store() then
    if R.intersects(M.bits(pid), M.bits_of(teams)) then return true end
  else
    -- No store, no index: the same rule over names (an embedder, a tool
    -- listing before the store opens).
    local mine = {}
    for _, t in ipairs(M.teams(pid)) do mine[t] = true end
    for _, t in ipairs(teams) do if mine[t] then return true end end
  end
  return false, "for teams " .. table.concat(teams, ", ")
end

-- filter(principal, list, get?) -> the visible entries, in order. get(entry)
-- returns the artifact to judge when the entry wraps it.
function M.filter(principal, list, get)
  local out = {}
  for _, e in ipairs(list or {}) do
    if M.visible(principal, get and get(e) or e) then out[#out + 1] = e end
  end
  return out
end

-- ---- CLI: boggart team ------------------------------------------------------------

M.USAGE = [[
usage: boggart team list [--json]
       boggart team join TEAM [PRINCIPAL] | URL#join=CODE
       boggart team leave TEAM [PRINCIPAL]
       boggart team mine [PRINCIPAL] [--json]
       boggart team principal [list | add | suspend | resume | expire | key] ...
       boggart team artifacts [--json] [--principal P]
       boggart team share KIND ID [--team TEAM] [--file PATH] [--project P]
       boggart team move KIND ID --team TEAM | --private
       boggart team withdraw KIND ID [--team TEAM]   (ID of a memory: its title)
       boggart team handoff [inbox | list | show ID | to P TITLE --team T | accept ID | decline ID REASON]

  PRINCIPAL defaults to the local principal. A team artifact lives in the
  repository's .boggart/team/ (docs/moot.md); one in .boggart/team/TEAM/ is
  visible to that team's members, anything else to its author alone.]]

function M.main(args)
  args = args or {}
  if args[1] == "principal" then return require("principalcli").main({ table.unpack(args, 2) }) end
  local flags, rest = {}, {}
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--json" or a == "--private" or a == "--once" or a == "--from-now" then flags[a:sub(3)] = true
    elseif a == "--team" or a == "--principal" or a == "--file" or a == "--ttl" or a == "--url"
      or a == "--label" or a == "--project" or a == "--timeout" or a == "--body" then
      i = i + 1
      if args[i] == nil then return M.USAGE, 2 end
      flags[a:sub(3)] = args[i]
    elseif a == "-h" or a == "--help" then rest = { "help" }; break
    else rest[#rest + 1] = a end
    i = i + 1
  end
  local verb = table.remove(rest, 1)
  if verb == nil or verb == "help" then return M.USAGE .. "\n\n" .. require("teamhub").USAGE, verb and 0 or 2 end
  if not db() then return "team: the store is not open", 1 end
  local P = require("principals")
  if verb == "list" or verb == "ls" then
    local list = M.list()
    if flags.json then return json.encode(#list > 0 and list or json.array), 0 end
    if #list == 0 then return "no teams (boggart team join TEAM)", 0 end
    local out = {}
    for _, t in ipairs(list) do
      out[#out + 1] = string.format("%-20s %s", t.team, #t.members > 0 and table.concat(t.members, ", ") or "-")
    end
    return table.concat(out, "\n"), 0
  elseif verb == "join" or verb == "leave" then
    local team, who = rest[1], rest[2] or P.local_id()
    if not team then return M.USAGE, 2 end
    if verb == "join" then
      -- an invite link joins its hub, which grants the teams (BTEAM-74)
      if team:find("#join=", 1, true) then return require("teamhub").cli("hub", { "join", team }, flags) end
      local pid, err = M.join(who, team)
      if not pid then return "team: " .. tostring(err), 1 end
      return pid .. " joined " .. team, 0
    end
    if not M.leave(who, team) then return "team: " .. tostring(who) .. " is not in " .. team, 1 end
    return tostring(norm(who)) .. " left " .. team, 0
  elseif verb == "mine" then
    local who = rest[1] or P.local_id()
    local ts = M.teams(who)
    if flags.json then return json.encode({ principal = norm(who), teams = #ts > 0 and ts or json.array }), 0 end
    return (norm(who) or "?") .. ": " .. (#ts > 0 and table.concat(ts, ", ") or "no teams"), 0
  end
  -- passing work to another principal, across machines through the team folder
  if verb == "handoff" or verb == "handoffs" then return require("handoff").cli(rest, flags) end
  -- a hub and its members (lua/teamhub.lua, BTEAM-22, BTEAM-31)
  local out, code = require("teamhub").cli(verb, rest, flags)
  if out ~= nil then return out, code end
  return require("moot").cli(verb, rest, flags)
end

return M
