-- githubauth.lua -- `boggart auth github`: a GitHub token in boggart's own
-- credential store (BTEAM-55).
--
-- The token fills the "github" key slot (src/lauth.c): sealed in the auth
-- file, 0600, and never readable back from Lua. A request that asks for it
-- (http.request{auth = true, key_slot = "github", auth_style = "bearer"})
-- gets the header attached in C, and only when the slot registry agrees the
-- host is the API this token was checked against: login registers a
-- "github" provider row for that one URL, as lua/speak.lua does for its key.
-- So a host with no gh login and no GH_TOKEN can still reach GitHub, and the
-- key cannot be routed to another host by a mistake.
--
--   boggart auth github [--host HOST]   read the token from stdin (a tty is
--                                       asked with echo off), check it with
--                                       GET /user, store it; never from argv
--   boggart auth github --status        what doctor prints
--   boggart auth github --logout        clear the slot and the record
--
-- The login is checked BEFORE anything is stored: a 401 stores nothing. The
-- token is held in one local for that check and is never printed, logged or
-- put in an error; what is written beside the auth file (github.json) is the
-- login, the host and the API URL, none of them secret.
--
-- BOGGART_GITHUB_API overrides the API base (a stand-in server in the tests,
-- or a proxy); --host names a GitHub Enterprise host (https://HOST/api/v3).
local json = require("json")
local M = {}

M.SLOT = "github"
M.TIMEOUT = 15

local USAGE = [[usage: boggart auth github [--host HOST]   read a token from stdin, check it, store it
       boggart auth github --status        the stored login, or the gh fallback
       boggart auth github --logout        forget the stored token
       boggart auth account ...            whose key a model provider is used with]]

-- The API base for a host: github.com is api.github.com, an Enterprise host
-- serves the API under /api/v3.
function M.api_for(host)
  local env = os.getenv("BOGGART_GITHUB_API")
  if env and env ~= "" then return (env:gsub("/+$", "")) end
  if host == nil or host == "" or host == "github.com" then return "https://api.github.com" end
  return "https://" .. host .. "/api/v3"
end

local function meta_path()
  return ((auth.path() or ""):match("^(.*)/[^/]*$") or ".") .. "/github.json"
end

function M.read_meta()
  local f = io.open(meta_path(), "r")
  if not f then return nil end
  local s = f:read("a"); f:close()
  local ok, t = pcall(json.decode, s or "")
  return ok and type(t) == "table" and t or nil
end

local function write_meta(t)
  local path = meta_path()
  local f, e = io.open(path, "w")
  if not f then return nil, e end
  f:write(json.encode(t), "\n"); f:close()
  os.execute("chmod 600 '" .. path:gsub("'", "'\\''") .. "' 2>/dev/null")
  return true
end

-- verify(api, token) -> login | nil, why. The token goes in one header of one
-- request; nothing here formats it into a message.
function M.verify(api, token)
  if not (http and http.request) then return nil, "http is unavailable" end
  local ok, status, body = pcall(http.request, { url = api .. "/user", method = "GET", timeout = M.TIMEOUT,
    headers = { "Authorization: Bearer " .. token, "Accept: application/vnd.github+json",
                "User-Agent: boggart", "X-GitHub-Api-Version: 2022-11-28" } })
  if not ok then return nil, "the request failed" end
  if status == nil then return nil, "cannot reach " .. api .. ": " .. tostring(body) end
  if status == 401 then return nil, "invalid token (401 from " .. api .. "/user)" end
  if status ~= 200 then return nil, string.format("GET %s/user answered %s", api, tostring(status)) end
  local okj, u = pcall(json.decode, body or "")
  if not (okj and type(u) == "table" and type(u.login) == "string" and u.login ~= "") then
    return nil, "GET " .. api .. "/user answered no login"
  end
  return u.login
end

-- The slot may be sent to this API's host and no other (src/lauth.c checks
-- the providers table on every request that names the slot).
local function register(api)
  if not (bog and bog.db) then return nil, "the store is not open" end
  local okc, cat = pcall(require, "catalog")
  if not okc then return nil, "the catalog is unavailable" end
  local ok, e = pcall(cat.import, { providers = { github = {
    label = "GitHub API", url = api, wire = "github", auth = "bearer",
    key_slot = M.SLOT, env = "GITHUB_API_KEY" } } }, "user")
  if not ok then return nil, tostring(e) end
  return true
end

local function gh_on_path()
  local bin = os.getenv("BOGGART_GH") or "gh"
  if bin:find("/", 1, true) then return sys.stat(bin) == "file" end
  for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
    if sys.stat(dir .. "/" .. bin) == "file" then return true end
  end
  return false
end

-- status() -> one line: "token (user LOGIN[, HOST])", "gh fallback" or "none".
function M.status()
  local has = auth and auth.has_key and auth.has_key(M.SLOT)
  if has then
    local m = M.read_meta() or {}
    local who = m.login and ("user " .. m.login) or "user unknown"
    if m.host and m.host ~= "github.com" then who = who .. ", " .. m.host end
    return "token (" .. who .. ")"
  end
  if (os.getenv("GH_TOKEN") or "") ~= "" or (os.getenv("GITHUB_TOKEN") or "") ~= "" then
    return "GH_TOKEN in the environment"
  end
  if gh_on_path() then return "gh fallback" end
  return "none"
end

local function read_token(what)
  local tty = term and term.istty and term.istty()
  if tty then
    io.stderr:write(what or "GitHub token", " (input hidden): "); io.stderr:flush()
    os.execute("stty -echo 2>/dev/null")
  end
  local line = io.stdin:read("l")
  if tty then os.execute("stty echo 2>/dev/null"); io.stderr:write("\n") end
  return line and line:match("^%s*(.-)%s*$") or nil
end

-- cli(args) -> text, exit code. args are what follows `boggart auth`.
function M.cli(args)
  args = args or {}
  for _, a in ipairs(args) do
    if a == "-h" or a == "--help" then return USAGE, 0 end
  end
  if args[1] == "account" then return require("provideraccounts").cli({ table.unpack(args, 2) }, read_token) end
  if args[1] ~= "github" then return USAGE, 2 end
  local host, mode = nil, "login"
  local i = 2
  while i <= #args do
    local a = args[i]
    if a == "--host" and args[i + 1] then host = args[i + 1]; i = i + 2
    elseif a == "--status" then mode = "status"; i = i + 1
    elseif a == "--logout" then mode = "logout"; i = i + 1
    else
      -- a token on the command line would sit in shell history and ps output
      return "boggart auth github reads the token from stdin, never from the command line\n" .. USAGE, 2
    end
  end
  if not (auth and auth.set) then return "the credential store is not available", 1 end
  if mode == "status" then return "github: " .. M.status(), 0 end
  if mode == "logout" then
    local ok, e = auth.clear("key." .. M.SLOT)
    if ok == nil and e then return tostring(e), 1 end
    pcall(os.remove, meta_path())
    return "github: token forgotten", 0
  end
  if host and not host:match("^[%w%.%-]+$") then return "--host takes a host name (github.example.com)", 2 end
  local token = read_token()
  if not token or token == "" then return "boggart auth github reads the token as one line from stdin", 2 end
  if token:find("%s") then token = nil; return "a GitHub token is one word", 2 end
  local api = M.api_for(host)
  local login, why = M.verify(api, token)
  if not login then token = nil; return "github: " .. why .. "; nothing stored", 1 end
  local ok, e = auth.set("api_key", token, M.SLOT)
  token = nil
  if not ok then return "github: cannot store the token: " .. tostring(e), 1 end
  local okr, re = register(api)
  write_meta({ login = login, host = host or "github.com", api = api, verified_at = os.time() })
  local out = "github: token stored for user " .. login .. " (" .. api .. ")"
  if not okr then out = out .. "\nwarning: the slot is not bound to " .. api .. ": " .. tostring(re) end
  return out, 0
end

return M
