-- clients.lua -- how each MCP client registers `boggart mcp --code-mode`.
--
-- Every client wants the same thing (a command and its arguments) written in
-- its own format, and a hand-copied snippet is where the path goes wrong: a
-- client starts servers with a thinner PATH than a login shell, so a bare
-- `boggart` that works in a terminal is "command not found" there. The
-- snippets carry the absolute path of the binary that printed them.
local json = require("json")

local M = {}

M.SERVER = "boggart-code"
-- --pane: in a pane of `boggart serve`, that server runs the programs
-- (lua/mcppane.lua); anywhere else it changes nothing
M.ARGS = { "mcp", "--code-mode", "--pane" }
-- what --pane reads. Codex hands an MCP server only the variables named here.
M.PANE_ENV = { "BOGGART_SOCKET", "BOGGART_PANE_ID", "BOGGART_PANE_TOKEN", "BOGGART_SERVE_SOCKET", "BOGGART_SERVE_URL" }
M.CLIENTS = { "claude", "codex", "json" }

-- A TOML basic string. Codex reads ~/.codex/config.toml; a path with a quote
-- or a backslash (Windows) must not end the string early.
local function toml_str(s)
  return '"' .. s:gsub('[\\"]', "\\%0"):gsub("\n", "\\n"):gsub("\t", "\\t") .. '"'
end

-- A word for a POSIX shell command line, quoted only when it needs to be.
local function sh_word(s)
  if s:match("^[%w%._/%-+:=@]+$") then return s end
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function cmdline(bin, name)
  local words = { sh_word(bin) }
  for _, a in ipairs(M.ARGS) do words[#words + 1] = a end
  return table.concat(words, " ")
end

local function json_config(bin, name)
  -- mcpServers is the shape Claude Code's .mcp.json, Cursor, Windsurf and
  -- Claude Desktop all read.
  return json.encode({ mcpServers = { [name] = { command = bin, args = M.ARGS } } })
end

local builders = {
  claude = function(bin, name)
    return table.concat({
      "# Claude Code: add the server for this user (or -s project for .mcp.json)",
      "claude mcp add -s user " .. sh_word(name) .. " -- " .. cmdline(bin, name),
      "",
      "# or put this in .mcp.json:",
      json_config(bin, name),
    }, "\n")
  end,
  codex = function(bin, name)
    local args, vars = {}, {}
    for _, a in ipairs(M.ARGS) do args[#args + 1] = toml_str(a) end
    for _, v in ipairs(M.PANE_ENV) do vars[#vars + 1] = toml_str(v) end
    return table.concat({
      "# Codex: add this table to ~/.codex/config.toml",
      "# (`codex mcp add` cannot set env_vars, which a pane of boggart serve needs)",
      -- A key with a dash is a bare key in TOML; the name is checked below to
      -- stay one.
      "[mcp_servers." .. name .. "]",
      "command = " .. toml_str(bin),
      "args = [" .. table.concat(args, ", ") .. "]",
      "env_vars = [" .. table.concat(vars, ", ") .. "]",
      -- exec holds a reply up to 30 s (wait_ms); the client's own per-call
      -- limit has to be longer or it gives up on a run that is still fine.
      "tool_timeout_sec = 60",
    }, "\n")
  end,
  json = function(bin, name) return json_config(bin, name) end,
}

-- snippet(client, bin, name?) -> text | nil, err
function M.snippet(client, bin, name)
  name = name or M.SERVER
  local b = builders[client]
  if not b then
    return nil, "unknown client '" .. tostring(client) .. "' (one of: " .. table.concat(M.CLIENTS, ", ") .. ")"
  end
  if type(bin) ~= "string" or bin == "" then return nil, "needs the boggart binary's path" end
  if not tostring(name):match("^[%w_%-]+$") then
    return nil, "server name '" .. tostring(name) .. "' must be letters, digits, - or _"
  end
  return b(bin, name)
end

return M
