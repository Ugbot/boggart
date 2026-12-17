-- mcpcli.lua -- `boggart mcp servers|approve|deny|secret` (BPROJ-11, BPROJ-12,
-- BMUX-224): the MCP servers boggart connects as a client, from a shell.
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
  secret rm NAME          remove it
  secret list             the stored names (never values)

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

local function secret(pos)
  local verb, name = pos[2], pos[3]
  local a = rawget(_G, "auth")
  if not (a and a.set_secret) then return "the credential store is not available", 1 end
  if verb == "list" then
    local names = a.secret_names()
    if #names == 0 then return "(no secrets stored)", 0 end
    return table.concat(names, "\n"), 0
  elseif verb == "set" and name then
    local v = io.stdin:read("l")
    if not v or v == "" then return "secret set reads the value as one line from stdin", 2 end
    local ok, err = a.set_secret(name, v)
    if not ok then return tostring(err), 1 end
    return "stored secret " .. name .. " (use it as ${" .. name .. "} in a server's env or headers)", 0
  elseif (verb == "rm" or verb == "clear" or verb == "unset") and name then
    local ok, err = a.set_secret(name, "")
    if not ok then return tostring(err), 1 end
    return "removed secret " .. name, 0
  end
  return M.USAGE, 2
end

function M.main(args)
  local o, pos = parse(args or {})
  if o.help or #pos == 0 then return M.USAGE, o.help and 0 or 2 end
  local cmd = pos[1]
  if cmd == "servers" then return servers(o)
  elseif cmd == "approve" then return decide(o, pos[2], "approve")
  elseif cmd == "deny" then return decide(o, pos[2], "deny")
  elseif cmd == "secret" then return secret(pos) end
  return M.USAGE, 2
end

return M
