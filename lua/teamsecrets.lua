-- teamsecrets.lua -- secrets that belong to teams (BTEAM-75).
--
-- A team secret is a named value in the sealed credential store
-- (src/lauth.c) with a team list sealed alongside it. A server's env or
-- headers refer to it as ${NAME}, exactly like a personal secret; src/lmcp.c
-- fills it in only when the teams of the principal starting the server meet
-- the secret's (lua/access.lua is where a principal's teams come from), and
-- with nothing otherwise. The value goes from the store to the child process
-- or the header line in C: never into Lua, the transcript, the store's
-- tables, or a file in the repository.
--
-- A personal secret of the same name wins: someone who has their own token
-- for a service uses it.
local M = {}

local function auth_c() return rawget(_G, "auth") end

function M.available()
  local a = auth_c()
  return a ~= nil and a.set_team_secret ~= nil
end

-- set(name, teams, value) -> true | nil, err. teams: "a,b" or { "a", "b" }.
function M.set(name, teams, value)
  if not M.available() then return nil, "the credential store has no team secrets" end
  local list = require("access").team_list(teams)
  if #list == 0 then return nil, "a team secret needs at least one team" end
  if type(value) ~= "string" or value == "" then return nil, "a team secret needs a value" end
  return auth_c().set_team_secret(name, table.concat(list, ","), value)
end

function M.remove(name)
  if not M.available() then return nil, "the credential store has no team secrets" end
  return auth_c().set_team_secret(name, "", "")
end

-- list() -> { { name, teams = { ... } }, ... }: names and teams, never values.
function M.list()
  if not M.available() then return {} end
  local out = {}
  for _, r in ipairs(auth_c().team_secrets()) do
    out[#out + 1] = { name = r.name, teams = require("access").team_list(r.teams) }
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

function M.exists(name)
  local a = auth_c()
  if not (a and a.has_team_secret) then return false end
  local ok, v = pcall(a.has_team_secret, name)
  return ok and v == true
end

-- may_use(name, principal?) -> bool: would this principal's servers get it?
function M.may_use(name, principal)
  local mine = {}
  for _, t in ipairs(require("access").teams(principal)) do mine[t] = true end
  for _, r in ipairs(M.list()) do
    if r.name == name then
      for _, t in ipairs(r.teams) do if mine[t] then return true end end
      return false
    end
  end
  return false
end

-- The team list src/lmcp.c checks a team secret against, for the principal
-- acting now (or the one named). "" when it is in no team.
function M.spawn_teams(principal)
  local ok, teams = pcall(function() return require("access").teams(principal) end)
  if not ok or type(teams) ~= "table" then return "" end
  return table.concat(teams, ",")
end

return M
