-- threadconfig.lua -- the defaults a new thread opens with, in layers
-- (BMUX-215): what Boggart ships with, what the user set, and what the
-- repository's checked-in .boggart/project.json asks for. The later layer wins,
-- with one exception that is a landed rule: a repository's perm_mode can only
-- narrow, never widen (threadmode.lua says why).
--
--   default   the built-in value (M.KEYS[key].default)
--   user      kv `config.<key>` in the user's store: `boggart config set KEY V`
--   project   <repo>/.boggart/project.json:
--               { "thread": { "model": "...", "perm_mode": "...",
--                             "branch_prefix": "...", "setup": "...",
--                             "handoff_tokens": N } }
--             The older spellings are read too: a top-level "perm_mode" and
--             "worktree": {"setup": ...}. "thread" wins over them.
--
-- Between the user layer and the project layer sits what was used last in the
-- same repository (BMUX-336): switching a thread to model X or mode Y
-- (threadmodel.switch, threadmode.set from a client) is remembered per
-- repository, and the next thread opened there starts with X / Y. What a
-- client passes to open is that thread's alone and is not remembered. project.json
-- still wins over it, a client's explicit choice wins over everything, and a
-- remembered mode is capped at the process mode like the user's default (a
-- stored mode never widens a thread). plan is never remembered: it is a step,
-- not a way of working. M.last / M.remember below.
--
-- `boggart config explain KEY [--repo PATH]` prints the value and the layer
-- that set it, and for perm_mode what a cap did to it.
--
-- What each key does where it is used:
--   thread.model          threadops.open: the model (a model id, a preset, or
--                         provider/model) a new thread runs on when the client
--                         names none (lua/threadmodel.lua runs it per turn)
--   thread.perm_mode      threadops.open: the mode a new thread opens in; from
--                         the project it is capped at the user's default (else
--                         the process mode) and marked source=project, so it
--                         stays capped at every turn (threadmode.effective)
--   thread.branch_prefix  threadstore.create_worktree: the new branch is
--                         <prefix><slug>-<id tail> (default "boggart/")
--   thread.setup          threadlife.config: the bootstrap command; one from the
--                         project runs only once trusted (threadlife.trusted),
--                         one the user set is the user's own and runs
--   thread.handoff_tokens threadmodel: the token cap of the handoff summary a
--                         model switch carries (BMUX-204)
local json = require("json")
local M = {}

M.LAYERS = { "default", "user", "project" }

local function valid_prefix(v)
  if type(v) ~= "string" or #v > 64 then return false end
  if v == "" then return true end
  if not v:match("^[%w._/-]+$") then return false end
  if v:find("..", 1, true) or v:find("//", 1, true) or v:sub(1, 1) == "/" or v:sub(1, 1) == "-"
    or v:find("%.lock/") or v:find("/%.") or v:sub(1, 1) == "." then
    return false
  end
  return true
end

local function valid_mode(v) return require("perm").valid_mode(v, false) end
local function valid_text(v) return type(v) == "string" and v:find("%S") ~= nil and #v <= 4096 end
-- as POST /threads/:id/model takes one (threadmodel.switch): the value is
-- printed, and a repository's comes from a file a person may not have read
local function valid_model(v)
  return valid_text(v) and #v <= require("threadmodel").SPEC_MAX and not v:find("%c")
end
local function valid_count(v)
  local n = math.tointeger(tonumber(v))
  return n ~= nil and n >= 64 and n <= 200000
end

M.KEYS = {
  ["thread.model"] = { valid = valid_model, help = "model a new thread runs on (id, preset or provider/model)" },
  ["thread.perm_mode"] = { valid = valid_mode, help = "permission mode a new thread opens in (a project's only narrows)" },
  ["thread.branch_prefix"] = { valid = valid_prefix, default = "boggart/", help = "prefix of a new thread's branch" },
  ["thread.setup"] = { valid = valid_text, help = "bootstrap command run once in a new worktree" },
  -- api.compact_threshold: a cap, so it can only compact earlier than the
  -- model's window does. User layer only, like every other compaction setting.
  ["compact_at_tokens"] = { valid = function(v)
      local n = math.tointeger(tonumber(v)); return n ~= nil and n >= 1000 end, number = true,
    user_only = true, help = "compact a conversation at this many tokens, when its window would allow more" },
  ["thread.handoff_tokens"] = { valid = valid_count, default = 2000, number = true,
    help = "token cap of the handoff summary a model switch carries" },
  -- MCP import (lua/mcpconfig.lua, BPROJ-11): user layer only; a repository
  -- cannot switch import on or widen what connects.
  ["mcp.import"] = { valid = function(v) return v == "on" or v == "off" end, default = "on",
    user_only = true, help = "on: also connect servers from ~/.claude.json, Claude plugins and an approved .mcp.json" },
  ["mcp.exclude"] = { valid = function(v) return type(v) == "string" and #v <= 4096 and v:match("^[%w_,%s-]*$") ~= nil end,
    user_only = true, help = "comma-separated MCP server names never connected" },
  -- The teams this machine's principal is in (BTEAM-72): an MCP server tagged
  -- with teams connects only when one of them is here. User layer only: a
  -- repository cannot put you in a team.
  ["teams"] = { valid = function(v) return type(v) == "string" and #v <= 4096 and v:match("^[%w_,%s%-]*$") ~= nil end,
    user_only = true, help = "comma-separated teams you are in; MCP servers tagged for other teams stay off" },
  -- another program's endpoint presets, merged read-only (lua/presets.lua)
  ["presets.catalog"] = { valid = valid_text, user_only = true,
    help = "JSON file of endpoint presets merged read-only under your own" },
  ["skills.import_claude"] = { valid = function(v) return v == "on" or v == "off" end, default = "on",
    user_only = true, help = "on: offer Claude Code skills (~/.claude/skills, project .claude/skills, plugins)" },
  -- the user's own CLAUDE.md and AGENTS.md in the prompt (lua/prompt.lua)
  ["instructions.import_foreign"] = { valid = function(v) return v == "on" or v == "off" or v == "true" or v == "false" end,
    default = "on", user_only = true,
    help = "on: the system prompt also carries ~/.claude/CLAUDE.md and ~/.codex/AGENTS.md" },
  -- A TUI started by hand in a bmux pane joins that server's Fleet as an
  -- attached agent (BMUX-162, lua/tui/fleetattach.lua) unless this is off.
  ["bmux.join"] = { valid = function(v) return v == "on" or v == "off" or v == "true" or v == "false" end,
    default = "on", user_only = true,
    help = "on: a TUI started by hand in a bmux pane shows in that server's Fleet and takes its prompts" },
  ["mcp.connect_timeout_s"] = { valid = function(v)
      local n = tonumber(v); return n ~= nil and n > 0 and n <= 600 end, default = 5, number = true,
    user_only = true, help = "deadline in seconds for one MCP server's connect" },
}

function M.keys()
  local out = {}
  for k in pairs(M.KEYS) do out[#out + 1] = k end
  table.sort(out)
  return out
end

local function coerce(key, v)
  local spec = M.KEYS[key]
  if spec and spec.number then return math.tointeger(tonumber(v)) end
  return v
end

-- ---- layers ------------------------------------------------------------------
function M.user(key)
  if not (bog and bog.store and bog.store.kv_get) then return nil end
  local ok, v = pcall(bog.store.kv_get, "config." .. key)
  if not ok or v == nil or v == "" then return nil end
  v = coerce(key, v)
  local spec = M.KEYS[key]
  if spec and not spec.valid(v) then return nil end
  return v
end

function M.set_user(key, value)
  local spec = M.KEYS[key]
  if not spec then return nil, "unknown key " .. tostring(key) end
  if value == nil then
    bog.store.kv_del("config." .. key)
    return true
  end
  value = coerce(key, value)
  if not spec.valid(value) then return nil, "not a valid value for " .. key .. ": " .. tostring(value) end
  bog.store.kv_set("config." .. key, tostring(value))
  return true
end

-- the repository's project.json, decoded (nil when absent or unreadable)
function M.manifest(repo)
  if type(repo) ~= "string" or repo == "" then return nil end
  local path = repo .. "/.boggart/project.json"
  local data = bog and bog.util and bog.util.read_file and bog.util.read_file(path)
  if not data then
    local f = io.open(path, "rb")
    if not f then return nil end
    data = f:read("a"); f:close()
  end
  local ok, doc = pcall(json.decode, data)
  if not ok or type(doc) ~= "table" then return nil end
  return doc
end

-- project(key, repo) -> value | nil, spelling. Invalid values are ignored.
function M.project(key, repo)
  if M.KEYS[key] and M.KEYS[key].user_only then return nil end
  local doc = M.manifest(repo)
  if not doc then return nil end
  local short = key:match("^thread%.(.+)$")
  local spec = M.KEYS[key]
  local function ok(v) return v ~= nil and (not spec or spec.valid(coerce(key, v))) end
  local t = type(doc.thread) == "table" and doc.thread or nil
  if t and short and ok(t[short]) then return coerce(key, t[short]), "thread." .. short end
  if key == "thread.perm_mode" and ok(doc.perm_mode) then return doc.perm_mode, "perm_mode" end
  if key == "thread.setup" and type(doc.worktree) == "table" and ok(doc.worktree.setup) then
    return doc.worktree.setup, "worktree.setup"
  end
  return nil
end

-- mode_problem(repo) -> text | nil: a permission mode in the repository's
-- project.json or in the user's settings that no thread can open in. Every
-- other value that is not valid is passed over; this one would leave a thread
-- looser than it was meant, so opening one stops (threadops.open, attach)
-- unless the client names the mode.
function M.mode_problem(repo)
  local P = require("perm")
  local function set(v) return v ~= nil and v ~= json.null end
  local doc = M.manifest(repo) or {}
  local t = type(doc.thread) == "table" and doc.thread or {}
  local v, name = t.perm_mode, "thread.perm_mode"
  if not set(v) then v, name = doc.perm_mode, "perm_mode" end
  if set(v) and not valid_mode(v) then return P.bad_mode(name .. " in .boggart/project.json", v) end
  local ok, u = pcall(function() return bog.store.kv_get("config.thread.perm_mode") end)
  if ok and u ~= nil and u ~= "" and not valid_mode(u) then
    return P.bad_mode("thread.perm_mode in your settings (boggart config set)", u)
  end
  return nil
end

-- ---- last used (BMUX-336) ---------------------------------------------------------
-- kv `thread.last.<what>:<repo>`, repo in threadstore's canonical form so a
-- link and its target are one repository.
M.LAST = { model = true, perm_mode = true }

local function last_key(what, repo)
  if not M.LAST[what] or type(repo) ~= "string" or repo == "" then return nil end
  local okc, c = pcall(function() return require("threadstore").canon(repo) end)
  return "thread.last." .. what .. ":" .. ((okc and type(c) == "string") and c or repo)
end

-- remember(repo, "model", {model, provider?}) | (repo, "perm_mode", mode);
-- a nil value (back to the serve's model, back to the process mode) forgets.
function M.remember(repo, what, value)
  local k = last_key(what, repo)
  if not k or not (bog and bog.store and bog.store.kv_set) then return nil end
  if what == "perm_mode" and value == "plan" then return nil end
  if what == "model" and type(value) == "table" and (value.model == nil or value.model == "") then value = nil end
  if value == nil then
    pcall(bog.store.kv_del, k)
    return true
  end
  local ok = pcall(bog.store.kv_set, k, json.encode({ value = value, at = os.time() }))
  return ok
end

-- last(repo, what) -> value | nil: for "model" {model, provider?}; for
-- "perm_mode" the mode as remembered (the caller caps it)
function M.last(repo, what)
  local k = last_key(what, repo)
  if not k or not (bog and bog.store and bog.store.kv_get) then return nil end
  local ok, raw = pcall(bog.store.kv_get, k)
  if not ok or type(raw) ~= "string" or raw == "" then return nil end
  local okj, doc = pcall(json.decode, raw)
  if not okj or type(doc) ~= "table" then return nil end
  local v = doc.value
  if what == "model" then
    if type(v) ~= "table" or not valid_text(v.model) then return nil end
    return { model = v.model, provider = type(v.provider) == "string" and v.provider ~= "" and v.provider or nil }
  end
  if v == "plan" or type(v) ~= "string" then return nil end
  return valid_mode(v) and v or require("perm").STRICTEST -- one this build does not know
end

-- ---- resolve -------------------------------------------------------------------
-- resolve(key, repo) -> value, layer ("default" | "user" | "project" | nil)
-- perm_mode from the project is capped (see explain for the detail).
function M.resolve(key, repo)
  local e = M.explain(key, repo)
  return e.value, e.layer
end

-- explain(key, repo) -> {key, value, layer, layers = {default, user, project},
-- spelling?, requested?, capped_by?, problem?}
function M.explain(key, repo)
  local spec = M.KEYS[key]
  if not spec then return nil, "unknown key " .. tostring(key) .. " (one of " .. table.concat(M.keys(), ", ") .. ")" end
  local d, u = spec.default, M.user(key)
  local p, spelling = M.project(key, repo)
  local res = { key = key, layers = { default = d, user = u, project = p }, spelling = spelling }
  if key == "thread.perm_mode" then res.problem = M.mode_problem(repo) end
  if p ~= nil and key == "thread.perm_mode" then
    -- a repository's mode only narrows: capped at the process's mode and at
    -- the user's default, whichever is lower (threadmode.project_default)
    local perm = require("perm")
    local pm = perm.state().mode or "smart"
    local cap = u and perm.cap_mode(u, pm) or pm
    local v = perm.cap_mode(p, cap)
    res.value, res.layer, res.requested = v, "project", p
    if v ~= p then res.capped_by = (u and cap == u) and "user" or "process" end
    return res
  end
  if p ~= nil then res.value, res.layer = p, "project"
  elseif u ~= nil and key == "thread.perm_mode" then
    -- the user's default only narrows too: capped at the process mode (BMUX-284)
    local perm = require("perm")
    local v = perm.cap_mode(u, perm.state().mode or "smart")
    res.value, res.layer, res.requested = v, "user", u
    if v ~= u then res.capped_by = "process" end
  elseif u ~= nil then res.value, res.layer = u, "user"
  elseif d ~= nil then res.value, res.layer = d, "default" end
  return res
end

-- ---- `boggart config` ----------------------------------------------------------
M.USAGE = [[
usage: boggart config <command> [args]

  list [--repo PATH]          every thread default, its value and its layer
  get KEY [--repo PATH]       the value
  explain KEY [--repo PATH]   the value and the layer that set it
                              (default, user, project)
  set KEY VALUE               set the user layer
  unset KEY                   clear the user layer

--repo defaults to the current directory; the project layer is its
.boggart/project.json "thread" object. A project's perm_mode only narrows.
keys: ]]

local function show(v)
  if v == nil then return "(unset)" end
  return tostring(v)
end

function M.cli(args)
  args = args or {}
  local pos, repo, as_json = {}, nil, false
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--repo" then i = i + 1; repo = args[i]
    elseif a:match("^%-%-repo=") then repo = a:match("^%-%-repo=(.*)$")
    elseif a == "--json" then as_json = true
    elseif a == "-h" or a == "--help" then pos = { "help" }; break
    else pos[#pos + 1] = a end
    i = i + 1
  end
  local usage = M.USAGE .. table.concat(M.keys(), ", ")
  local cmd = pos[1]
  if cmd == nil or cmd == "help" then return usage, cmd == nil and 2 or 0 end
  repo = repo or (require("uv").cwd())
  if repo:sub(1, 1) ~= "/" then repo = require("uv").cwd() .. "/" .. repo end
  local okp, proj = pcall(require, "project")
  if okp and type(proj) == "table" and proj.canon then repo = proj.canon(repo) or repo end
  -- the repository's top level, when it is a git checkout
  local okg, top = pcall(function()
    if type(_G.git) ~= "table" or not git.run then return nil end
    local out, code = git.run(repo, { "rev-parse", "--show-toplevel" })
    if code == 0 and type(out) == "string" then return (out:gsub("%s+$", "")) end
  end)
  if okg and type(top) == "string" and top ~= "" then repo = top end

  local function one(key)
    local e, why = M.explain(key, repo)
    if not e then return nil, why end
    return e
  end
  if cmd == "list" then
    local rows = {}
    for _, k in ipairs(M.keys()) do rows[#rows + 1] = one(k) end
    if as_json then return json.encode({ repo = repo, keys = rows }), 0 end
    local out = {}
    for _, e in ipairs(rows) do
      out[#out + 1] = string.format("%-22s %-24s %s", e.key, show(e.value), e.layer or "-")
    end
    return table.concat(out, "\n"), 0
  elseif cmd == "get" or cmd == "explain" then
    local key = pos[2]
    if not key then return "boggart config " .. cmd .. ": a key is required\n" .. usage, 2 end
    local e, why = one(key)
    if not e then return "boggart config: " .. tostring(why), 2 end
    if as_json then
      e.repo = repo
      return json.encode(e), 0
    end
    if cmd == "get" then return show(e.value), 0 end
    local lines = { string.format("%s = %s", key, show(e.value)),
      string.format("set by: %s", e.layer or "nothing (unset)") }
    if e.layer == "project" then
      lines[#lines + 1] = "  from " .. repo .. "/.boggart/project.json (" .. tostring(e.spelling) .. ")"
    elseif e.layer == "user" then
      lines[#lines + 1] = "  from the user store (boggart config set " .. key .. ")"
    end
    if e.problem then lines[#lines + 1] = "  no thread opens here without a mode of its own: " .. e.problem end
    if e.requested and e.capped_by then
      lines[#lines + 1] = string.format("  the project asks for %s; capped at the %s mode (a project's mode only narrows)",
        e.requested, e.capped_by)
    end
    for _, l in ipairs(M.LAYERS) do
      lines[#lines + 1] = string.format("  %-8s %s", l, show(e.layers[l]))
    end
    return table.concat(lines, "\n"), 0
  elseif cmd == "set" then
    local key, value = pos[2], pos[3]
    if not (key and value) then return "boggart config set: KEY and VALUE are required\n" .. usage, 2 end
    local ok, why = M.set_user(key, value)
    if not ok then return "boggart config: " .. tostring(why), 1 end
    return key .. " = " .. value .. " (user)", 0
  elseif cmd == "unset" then
    local key = pos[2]
    if not key then return "boggart config unset: a key is required\n" .. usage, 2 end
    local ok, why = M.set_user(key, nil)
    if not ok then return "boggart config: " .. tostring(why), 1 end
    return key .. " unset (user)", 0
  end
  return "boggart config: unknown command " .. tostring(cmd) .. "\n" .. usage, 2
end

return M
