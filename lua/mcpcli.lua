-- mcpcli.lua -- `boggart mcp servers|approve|deny|secret|auth` (BPROJ-11,
-- BPROJ-12, BMUX-224, BBONE-151): the MCP servers boggart connects as a
-- client, from a shell.
-- `boggart mcp` with no verb (or any other) is still the stdio MCP server
-- (lua/mcpserve.lua). See lua/mcpconfig.lua for where servers come from.
local json = require("json")
local M = {}

M.USAGE = [[
usage: boggart mcp <command> [args]

  servers [--repo PATH] [--probe] [--json]
                          every configured server: source, state, transport
                          and why one is skipped. --probe connects each one
                          that may connect (within mcp.connect_timeout_s) and
                          says whether it is up. Never prints env or header
                          values.
  approve NAME [--repo PATH]
                          approve a repository's .mcp.json server for this
                          root and this exact spec (a changed spec asks again)
  deny NAME [--repo PATH] never connect it for this root
  secret set NAME         store a secret, read as one line from stdin; a
                          server's env or headers use it as ${NAME}
  secret set NAME --team T[,T]
                          a team secret: filled in only for a server started
                          by a member of one of the teams
  secret rm NAME [--team] remove it (--team: the team secret)
  secret list             the stored names (never values); team secrets
                          with their teams
  auth NAME [--device] [--client-id ID] [--scope S] [--repo PATH]
                          sign in to an http server that needs OAuth: a
                          browser and a loopback redirect, or with --device a
                          code to enter on another machine. The tokens are
                          sealed in the credential store and refreshed before
                          they expire; nothing prints them.
  auth NAME --status      whether it is signed in, and until when
  auth NAME --logout      revoke its tokens at the server (RFC 7009) and
                          forget them
  auth --client-metadata URL [--check]
                          print the client ID metadata document (JSON) to
                          host at that https URL, for authorization servers
                          that take one instead of registration; --check
                          fetches the URL and says what is wrong with it
  In a session the same sign-in is /mcp auth NAME [--device]; under serve it
  is POST /mcp/servers/NAME/auth.

--repo defaults to the current directory's project root.
settings: boggart config set mcp.import off | mcp.exclude a,b | mcp.connect_timeout_s N]]

local function parse(args)
  local o, pos = {}, {}
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--repo" then i = i + 1; o.repo = args[i]
    elseif a:match("^%-%-repo=") then o.repo = a:match("^%-%-repo=(.*)$")
    elseif a == "--json" then o.json = true
    elseif a == "--probe" then o.probe = true
    elseif a == "--device" then o.device = true
    elseif a == "--status" then o.status = true
    elseif a == "--logout" then o.logout = true
    elseif a == "--client-id" then i = i + 1; o.client_id = args[i]
    elseif a == "--client-metadata" then i = i + 1; o.client_metadata = args[i] or ""
    elseif a == "--check" then o.check = true
    elseif a == "--scope" then i = i + 1; o.scope = args[i]
    elseif a == "--team" then
      -- `--team T` names the teams; a bare `--team` (on removal) only says
      -- which kind of secret
      if args[i + 1] and not args[i + 1]:match("^%-") and #pos >= 3 then
        i = i + 1; o.team = args[i]
      else o.team = true end
    elseif a == "-h" or a == "--help" then o.help = true
    else pos[#pos + 1] = a end
    i = i + 1
  end
  return o, pos
end

local function root_for(o)
  local C = require("mcpconfig")
  return C.root_of(o.repo or C.cwd())
end

local function servers(o)
  local C = require("mcpconfig")
  local root = root_for(o)
  local settings = C.settings()
  local entries = C.collect({ root = root, settings = settings })
  local rows = {}
  for _, e in ipairs(entries) do
    local row = { name = e.name, source = e.source, state = e.state, reason = e.reason,
                  where = C.describe(e), review = e.review }
    if e.spec and type(e.spec.url) == "string" then
      local O = require("mcpoauth")
      if O.record(e.spec.url) then row.oauth = O.status(e.spec.url) end
    end
    if o.probe and e.state == "ready" then
      local spec = {}
      for k, v in pairs(e.spec) do spec[k] = v end
      spec.timeout_s = spec.timeout_s or settings.timeout_s
      local names, err = bog.mcphost.add(spec)
      if names then row.state, row.tools = "connected", #names
      else row.state, row.reason = "down", C.clean(err) end
      bog.mcphost.drop(e.name)
    end
    rows[#rows + 1] = row
  end
  if o.json then
    return json.encode({ root = root, import = settings.import, servers = rows }), 0
  end
  local out = { string.format("root: %s   import: %s", tostring(root), settings.import and "on" or "off") }
  if #rows == 0 then out[#out + 1] = "(no MCP servers configured)" end
  for _, r in ipairs(rows) do
    local line = string.format("  %-28s %-16s %-14s %s", tostring(r.name or "?"), tostring(r.source),
      tostring(r.state) .. (r.tools and (" " .. r.tools .. " tools") or ""), r.where or "")
    out[#out + 1] = line
    if r.reason then out[#out + 1] = "      " .. r.reason end
    if r.oauth then out[#out + 1] = "      oauth: " .. r.oauth end
    if r.review and r.state ~= "connected" then out[#out + 1] = "      " .. r.review end
  end
  return table.concat(out, "\n"), 0
end

local function decide(o, name, decision)
  if not name then return M.USAGE, 2 end
  local ok, err = bog.mcphost.decide(name, decision, { root = root_for(o), connect = false })
  if not ok then return tostring(err), 1 end
  return string.format("%s '%s' for %s", decision == "approve" and "approved" or "denied", name,
    tostring(root_for(o))), 0
end

local function secret(o, pos)
  local verb, name = pos[2], pos[3]
  local a = rawget(_G, "auth")
  if not (a and a.set_secret) then return "the credential store is not available", 1 end
  local TS = require("teamsecrets")
  if verb == "list" then
    local lines = {}
    for _, n in ipairs(a.secret_names()) do lines[#lines + 1] = n end
    for _, r in ipairs(TS.list()) do
      lines[#lines + 1] = r.name .. "   (team: " .. table.concat(r.teams, ", ") .. ")"
    end
    if #lines == 0 then return "(no secrets stored)", 0 end
    return table.concat(lines, "\n"), 0
  elseif verb == "set" and name then
    if o.team == true then return "secret set NAME --team T[,T] names the teams", 2 end
    local v = io.stdin:read("l")
    if not v or v == "" then return "secret set reads the value as one line from stdin", 2 end
    if o.team then
      local ok, err = TS.set(name, o.team, v)
      if not ok then return tostring(err), 1 end
      return "stored team secret " .. name .. " for " .. o.team
        .. " (a member's server gets it as ${" .. name .. "})", 0
    end
    local ok, err = a.set_secret(name, v)
    if not ok then return tostring(err), 1 end
    return "stored secret " .. name .. " (use it as ${" .. name .. "} in a server's env or headers)", 0
  elseif (verb == "rm" or verb == "clear" or verb == "unset") and name then
    if o.team then
      local ok, err = TS.remove(name)
      if not ok then return tostring(err), 1 end
      return "removed team secret " .. name, 0
    end
    local ok, err = a.set_secret(name, "")
    if not ok then return tostring(err), 1 end
    return "removed secret " .. name, 0
  end
  return M.USAGE, 2
end

-- The configured HTTP server NAME, for a sign-in: found by name in the
-- configuration, so its URL (what the token is bound to) is never typed by
-- hand. Shared by the CLI, the TUI's /mcp auth and serve's auth route.
-- -> spec | nil, why
function M.oauth_server(name, root)
  local C = require("mcpconfig")
  local entries = C.collect({ root = root, settings = C.settings() })
  local e
  for _, x in ipairs(entries) do
    if x.name == name and x.state ~= "shadowed" then e = x; break end
  end
  if not e then return nil, "no configured server named '" .. C.clean(tostring(name), 64) .. "'" end
  if e.state ~= "ready" or not e.spec then
    return nil, "'" .. name .. "' is " .. tostring(e.state) .. (e.reason and (": " .. e.reason) or "")
  end
  if not (e.spec.transport == "http" or e.spec.transport == "sse") then
    return nil, "'" .. name .. "' is a stdio server; OAuth is for http servers"
  end
  return e.spec
end

-- The login options for a spec: its configured oauth block, overridden by
-- what was asked for.
function M.oauth_opts(spec, o)
  local cfg = type(spec.oauth) == "table" and spec.oauth or {}
  return { device = o.device, client_id = o.client_id or cfg.client_id, scope = o.scope or cfg.scope,
    client_metadata_url = cfg.client_metadata_url, callback_port = cfg.callback_port }
end

-- "signed out" plus what the authorization server was told.
function M.logout_line(name, had, revoked, failed)
  local line = name .. ": " .. (had and "signed out" or "was not signed in")
  if revoked and #revoked > 0 then line = line .. " (revoked the " .. table.concat(revoked, " and ") .. " token)" end
  if failed and #failed > 0 then line = line .. "; revocation failed: " .. table.concat(failed, "; ") end
  return line
end

-- `mcp auth NAME ...`
local function oauth(o, name)
  local O = require("mcpoauth")
  if o.client_metadata then
    local url = o.client_metadata
    if name or url == "" then return M.USAGE, 2 end
    if o.check then
      local good, problems = O.fetch_client_metadata(url)
      if good then return url .. ": ok", 0 end
      return "mcp auth: " .. url .. ":\n  " .. table.concat(problems, "\n  "), 1
    end
    local why = O.client_metadata_url_problem(url)
    if why then return "mcp auth: " .. why, 1 end
    return json.encode(O.client_metadata_document(url)), 0
  end
  if not name then return M.USAGE, 2 end
  local spec, why = M.oauth_server(name, root_for(o))
  if not spec then return "mcp auth: " .. why, 1 end
  if o.status then return name .. ": " .. O.status(spec.url), 0 end
  if o.logout then
    local had, revoked, failed = O.logout(spec.url)
    if had == nil then return "mcp auth: " .. tostring(revoked), 1 end
    return M.logout_line(name, had, revoked, failed), 0
  end
  local rec, err = O.login(name, spec.url, M.oauth_opts(spec, o))
  if not rec then return "mcp auth: " .. name .. ": " .. tostring(err), 1 end
  return name .. ": " .. O.status(spec.url), 0
end

function M.main(args)
  local o, pos = parse(args or {})
  if o.help or #pos == 0 then return M.USAGE, o.help and 0 or 2 end
  local cmd = pos[1]
  if cmd == "servers" then return servers(o)
  elseif cmd == "approve" then return decide(o, pos[2], "approve")
  elseif cmd == "deny" then return decide(o, pos[2], "deny")
  elseif cmd == "secret" then return secret(o, pos)
  elseif cmd == "auth" then return oauth(o, pos[2]) end
  return M.USAGE, 2
end

return M
