-- portable.lua -- `boggart export --role <r> [--dir d]` (BTEAM-71): a role
-- written out in the plain formats other agents read, so it travels to
-- Claude Code or any AGENTS.md agent.
--
--   <dir>/.claude/skills/<name>/SKILL.md   one per skill of the role
--   <dir>/AGENTS.md                        a section for the role
--   <dir>/.mcp.json                        only the MCP servers the role's
--                                          skills grant (mcp__<server>__*)
--
-- The Lua skill stays the source of truth: this is a rendering, not a second
-- copy to keep in step. Computed instructions (a function) are rendered the
-- way skills.resolve renders them for an agent. A provided tool with a
-- sandboxed `body` is written as a "## Tools" section, which skills.import
-- reads back as code; one implemented as a Lua `run` function cannot travel
-- and is listed as skipped. The paths are the ones boggart itself reads, so
-- exporting into a repository and opening boggart there imports the skills
-- again (lua/claudeskills.lua) and offers the servers (lua/mcpconfig.lua).
--
-- .mcp.json never holds a secret's value. Every env value and header value
-- is written as a ${VAR} reference: one the source already wrote that way
-- keeps its name, any other becomes ${<SERVER>_<KEY>}. The same goes for an
-- argument after a flag that names a token, key, secret or password, and for
-- such a URL query parameter. The variables the reader has to set are listed.
local json = require("json")
local M = {}

M.USAGE = [[
usage: boggart export --role ROLE [--dir DIR] [--json]

  ROLE is a role bundle (boggart role list) or an agent spec. Writes the role's skills as DIR/.claude/skills/<name>/SKILL.md, the role
  as a section of DIR/AGENTS.md (replacing that role's section if there is
  one) and the MCP servers its skills grant to DIR/.mcp.json (other servers
  already in that file are kept). Secrets are written as ${VAR} references,
  never values. DIR defaults to the current directory.]]

-- ---- SKILL.md ----------------------------------------------------------------------

local function one_line(s)
  return (tostring(s or ""):gsub("[%c\127]+", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Double-quoted with YAML's escapes, which skills.unquote undoes: a colon,
-- a '#' or a quote in a description is then data to both readers.
local function yaml_str(s)
  return '"' .. one_line(s):gsub('[\\"]', "\\%0") .. '"'
end

-- The file-system and frontmatter name: Claude's convention is hyphens, and
-- skills.normalize_name turns them back into the module name on import.
function M.file_name(name)
  return (tostring(name):gsub("^claude:", ""):gsub("_", "-"))
end

local function render_instructions(skill)
  local it = skill.instructions
  if type(it) == "function" then
    local ok, res = pcall(it)
    it = ok and res or nil
  end
  return type(it) == "string" and it or ""
end

-- skill_md(name, skill) -> text, skipped. `skipped` names the provided tools
-- that are not in the file: Lua functions, and those of someone's shared pack.
function M.skill_md(name, skill)
  local fm = { "---", "name: " .. M.file_name(name), "description: " .. yaml_str(skill.description or name) }
  local tools = {}
  for _, t in ipairs(skill.tools or {}) do
    tools[#tools + 1] = require("skills").TO_CLAUDE[t] or t
  end
  if #tools > 0 then fm[#fm + 1] = "allowed-tools: " .. table.concat(tools, ", ") end
  if skill.invocation == "user" then fm[#fm + 1] = "disable-model-invocation: true" end
  local vf = skill.verify
  local vtool = type(vf) == "string" and vf or (type(vf) == "table" and type(vf.tool) == "string" and vf.tool)
  if vtool then fm[#fm + 1] = "verify: " .. one_line(vtool) end
  fm[#fm + 1] = "---"

  local body = { table.concat(fm, "\n"), "", render_instructions(skill):match("^%s*(.-)%s*$") }
  local names, skipped = {}, {}
  for tname, p in pairs(type(skill.provides) == "table" and skill.provides or {}) do
    -- The bodies of a shared pack stay behind: read back from the file they would
    -- be this person's own, free of the trust the pack is held to
    -- (lua/packtrust.lua).
    if type(p) == "table" and type(p.body) == "string" and not skill.origin then names[#names + 1] = tname
    else skipped[#skipped + 1] = tname end
  end
  table.sort(names); table.sort(skipped)
  if #names > 0 then
    body[#body + 1] = ""
    body[#body + 1] = "## Tools"
    for _, tname in ipairs(names) do
      local p = skill.provides[tname]
      body[#body + 1] = ""
      body[#body + 1] = "### " .. tname
      body[#body + 1] = one_line(p.description or tname)
      body[#body + 1] = ""
      body[#body + 1] = "```lua"
      body[#body + 1] = p.body
      body[#body + 1] = "```"
    end
  end
  return table.concat(body, "\n") .. "\n", skipped
end

-- ---- AGENTS.md ---------------------------------------------------------------------

local function markers(role)
  return "<!-- boggart:role " .. role .. " -->", "<!-- /boggart:role " .. role .. " -->"
end

function M.agents_section(role, spec, skill_names)
  local open, close = markers(role)
  local out = { open, "## Role: " .. role, "" }
  local sys = type(spec.system) == "string" and spec.system or ""
  if sys ~= "" then out[#out + 1] = sys; out[#out + 1] = "" end
  if #skill_names > 0 then
    out[#out + 1] = "Skills (in `.claude/skills/`):"
    for _, n in ipairs(skill_names) do
      out[#out + 1] = "- `" .. M.file_name(n) .. "`"
    end
    out[#out + 1] = ""
  end
  if type(spec.model) == "string" and spec.model ~= "" then
    out[#out + 1] = "Model: `" .. one_line(spec.model) .. "`"
    out[#out + 1] = ""
  end
  out[#out + 1] = close
  return table.concat(out, "\n")
end

-- Replace the role's section in an existing AGENTS.md, or append it, so a
-- second export updates the file instead of growing it.
function M.upsert_section(existing, role, section)
  local open, close = markers(role)
  existing = existing or ""
  local s = existing:find(open, 1, true)
  local e = s and select(2, existing:find(close, s, true))
  if s and e then return existing:sub(1, s - 1) .. section .. existing:sub(e + 1) end
  if existing == "" then return section .. "\n" end
  return existing:gsub("\n*$", "") .. "\n\n" .. section .. "\n"
end

-- ---- .mcp.json ---------------------------------------------------------------------

local SECRETY = { "token", "key", "secret", "password", "passwd", "auth", "credential" }
local function secrety(word)
  word = tostring(word or ""):lower()
  for _, w in ipairs(SECRETY) do if word:find(w, 1, true) then return true end end
  return false
end

local function var_name(server, key)
  return ((server .. "_" .. key):upper():gsub("[^%w]+", "_"):gsub("^_+", ""):gsub("_+$", ""))
end

-- A value that is only ${VAR} references (and an auth scheme word in front)
-- holds no secret and is kept; anything else becomes a reference.
local function scrub(value, server, key, vars)
  value = tostring(value or "")
  local rest = value:gsub("%${[^}]*}", "")
  if value:find("${", 1, true) and rest:match("^%s*%a*%s*$") then
    for v in value:gmatch("%${([%w_]+)") do vars[v] = true end
    return value
  end
  local v = var_name(server, key)
  vars[v] = true
  local scheme = value:match("^(Bearer)%s") or value:match("^(Basic)%s") or value:match("^(Token)%s")
  return scheme and (scheme .. " ${" .. v .. "}") or ("${" .. v .. "}")
end

local function scrub_url(url, server, vars)
  return (url:gsub("([?&])([^=&#]+)=([^&#]*)", function(sep, k, v)
    if secrety(k) then return sep .. k .. "=" .. scrub(v, server, k, vars) end
  end))
end

local function scrub_args(args, server, vars)
  local out, i = {}, 1
  while i <= #args do
    local a = tostring(args[i])
    local flag, val = a:match("^(%-%-?[%w_%-]+)=(.*)$")
    if flag and secrety(flag) then
      out[#out + 1] = flag .. "=" .. scrub(val, server, flag:gsub("^%-+", ""), vars)
    elseif a:match("^%-%-?[%w_%-]+$") and secrety(a) and args[i + 1] ~= nil then
      out[#out + 1] = a
      i = i + 1
      out[#out + 1] = scrub(args[i], server, a:gsub("^%-+", ""), vars)
    else
      out[#out + 1] = a
    end
    i = i + 1
  end
  return out
end

-- mcp_entry(e, vars) -> the Claude-format entry for one collected server.
-- From the file's own entry when there is one (references intact), else from
-- the overlay's boggart spec. ${CLAUDE_PLUGIN_ROOT} is resolved: the reader
-- has no plugin of that name.
function M.mcp_entry(e, vars)
  local name = e.name
  local raw = e.raw
  local function plugin_path(s)
    s = tostring(s)
    if e.vars and e.vars.CLAUDE_PLUGIN_ROOT then
      s = s:gsub("%${CLAUDE_PLUGIN_ROOT}", function() return e.vars.CLAUDE_PLUGIN_ROOT end)
    end
    return s
  end
  local out = {}
  if type(raw) == "table" then
    local kind = raw.type or (raw.url and "http" or "stdio")
    if raw.url then
      out.type = kind
      out.url = scrub_url(plugin_path(raw.url), name, vars)
      if type(raw.headers) == "table" and next(raw.headers) then
        out.headers = {}
        for k, v in pairs(raw.headers) do out.headers[k] = scrub(v, name, k, vars) end
      end
    else
      out.command = plugin_path(raw.command)
      local args = {}
      for i, a in ipairs(type(raw.args) == "table" and raw.args or {}) do args[i] = plugin_path(a) end
      if #args > 0 then out.args = scrub_args(args, name, vars) end
    end
    if type(raw.env) == "table" and next(raw.env) then
      out.env = {}
      for k, v in pairs(raw.env) do out.env[k] = scrub(v, name, k, vars) end
    end
  elseif type(e.spec) == "table" then
    local sp = e.spec
    if sp.url then
      out.type = "http"
      out.url = scrub_url(sp.url, name, vars)
      if type(sp.headers) == "table" and #sp.headers > 0 then
        out.headers = {}
        for _, line in ipairs(sp.headers) do
          local k, v = tostring(line):match("^([^:]+):%s*(.*)$")
          if k then out.headers[k] = scrub(v, name, k, vars) end
        end
      end
    else
      out.command = sp.command
      if type(sp.args) == "table" and #sp.args > 0 then out.args = scrub_args(sp.args, name, vars) end
      if type(sp.env) == "table" and next(sp.env) then
        out.env = {}
        for k, v in pairs(sp.env) do out.env[k] = scrub(v, name, k, vars) end
      end
    end
  else
    return nil
  end
  return out
end

-- The servers a set of granted tool names reaches: mcp__<server>__<tool> and
-- mcp__<server>__* both name <server>.
function M.servers_of(allow)
  local set = {}
  for t in pairs(allow or {}) do
    local s = tostring(t):match("^mcp__(.-)__")
    if s and s ~= "" then set[s] = true end
  end
  return set
end

-- ---- export ------------------------------------------------------------------------

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local d = f:read("a"); f:close()
  return d
end

local function write_file(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]*$"))
  local f, err = io.open(path, "wb")
  if not f then return nil, "cannot write " .. path .. ": " .. tostring(err) end
  f:write(text); f:close()
  return true
end

-- export{role=, spec=?, dir=, mcp=?{overlay=, home=, root=, settings=}}
--   -> report { skills = {...paths}, agents_md, mcp_json, servers, vars, skipped, missing }
--   | nil, err
function M.export(o)
  o = o or {}
  local role = o.role
  if type(role) ~= "string" or not role:match("^[%w_%-]+$") then
    return nil, "a role name (letters, digits, _ and -) is required"
  end
  -- A role bundle (lua/roles.lua) first, then an agent spec of that name.
  local spec = o.spec or require("roles").as_spec(role) or require("agents").load(role)
  if type(spec) ~= "table" then return nil, "no role named '" .. role .. "'" end
  local dir = o.dir or "."
  local S = require("skills")
  local names = type(spec.skills) == "table" and spec.skills or {}

  local report = { role = role, dir = dir, skills = {}, skipped = {}, missing = {}, servers = {}, vars = {} }
  local exported = {}
  for _, n in ipairs(names) do
    local sk = S.load(n)
    if not sk then
      report.missing[#report.missing + 1] = n
    else
      local text, skipped = M.skill_md(n, sk)
      local path = dir .. "/.claude/skills/" .. M.file_name(n) .. "/SKILL.md"
      local ok, err = write_file(path, text)
      if not ok then return nil, err end
      report.skills[#report.skills + 1] = path
      exported[#exported + 1] = n
      for _, t in ipairs(skipped) do report.skipped[#report.skipped + 1] = n .. "." .. t end
    end
  end

  local apath = dir .. "/AGENTS.md"
  local ok, err = write_file(apath, M.upsert_section(read_file(apath), role, M.agents_section(role, spec, exported)))
  if not ok then return nil, err end
  report.agents_md = apath

  -- Only the servers this role's skills grant: the rest of the user's
  -- configuration is theirs, not the role's.
  local _, allow = S.resolve(exported)
  local wanted = M.servers_of(allow)
  -- and the servers a role bundle holds outright (mcp:<server> members)
  for _, srv in ipairs(type(spec.mcp) == "table" and spec.mcp or {}) do wanted[srv] = true end
  if next(wanted) then
    local C = require("mcpconfig")
    local mo = o.mcp or {}
    local entries, by_name = C.collect({ overlay = mo.overlay, home = mo.home, root = mo.root, settings = mo.settings })
    -- A server skipped here only because a ${VAR} is unset on this machine is
    -- still the role's: the file entry travels, and the reader sets the
    -- variable. The first one listed wins, as it would connect.
    for _, e in ipairs(entries) do
      if e.name and not by_name[e.name] and e.state == "skipped" and type(e.raw) == "table" then
        by_name[e.name] = e
      end
    end
    local mpath = dir .. "/.mcp.json"
    local doc = {}
    local prior = read_file(mpath)
    if prior then
      local okd, d = pcall(json.decode, prior)
      if okd and type(d) == "table" then doc = d end
    end
    if type(doc.mcpServers) ~= "table" then doc.mcpServers = {} end
    local vars, list = {}, {}
    for s in pairs(wanted) do list[#list + 1] = s end
    table.sort(list)
    for _, s in ipairs(list) do
      local e = by_name[s]
      local entry = e and M.mcp_entry(e, vars)
      if entry then
        doc.mcpServers[s] = entry
        report.servers[#report.servers + 1] = s
      else
        report.missing[#report.missing + 1] = "mcp:" .. s
      end
    end
    if #report.servers > 0 then
      local okw, werr = write_file(mpath, json.encode(doc) .. "\n")
      if not okw then return nil, werr end
      report.mcp_json = mpath
    end
    for v in pairs(vars) do report.vars[#report.vars + 1] = v end
    table.sort(report.vars)
  end
  return report
end

-- ---- CLI ---------------------------------------------------------------------------

function M.main(args)
  local o, i = {}, 1
  while i <= #args do
    local a = args[i]
    if a == "--role" then i = i + 1; o.role = args[i]
    elseif a:match("^%-%-role=") then o.role = a:match("^%-%-role=(.*)$")
    elseif a == "--dir" then i = i + 1; o.dir = args[i]
    elseif a:match("^%-%-dir=") then o.dir = a:match("^%-%-dir=(.*)$")
    elseif a == "--json" then o.json = true
    elseif a == "-h" or a == "--help" then return M.USAGE, 0
    else return "export: unknown argument '" .. one_line(a) .. "'\n" .. M.USAGE, 2 end
    i = i + 1
  end
  if not o.role then return M.USAGE, 2 end
  local rep, err = M.export(o)
  if not rep then return "export: " .. err, 1 end
  if o.json then return json.encode(rep), 0 end
  local out = {}
  for _, p in ipairs(rep.skills) do out[#out + 1] = "skill    " .. p end
  out[#out + 1] = "agents   " .. rep.agents_md
  if rep.mcp_json then
    out[#out + 1] = "mcp      " .. rep.mcp_json .. " (" .. table.concat(rep.servers, ", ") .. ")"
  end
  if #rep.vars > 0 then out[#out + 1] = "set      " .. table.concat(rep.vars, " ") end
  if #rep.skipped > 0 then
    out[#out + 1] = "skipped  " .. table.concat(rep.skipped, ", ") .. " (Lua tools, not portable)"
  end
  if #rep.missing > 0 then out[#out + 1] = "missing  " .. table.concat(rep.missing, ", ") end
  return table.concat(out, "\n"), 0
end

return M
