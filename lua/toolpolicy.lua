-- toolpolicy.lua -- the persisted per-tool policy table: Allow / Ask / Block,
-- keyed by (scope, provider, tool).
--
-- The mode answers "how much should it ask?" for every tool at once, and the
-- runtime tool_policy holds the "always" a person gave during one session.
-- Neither lasts: a person who wants "never run this MCP server's delete tool,
-- in any session" or "read-only GitHub tools run without asking in this
-- project" had to say it again after every restart. This table is where those
-- standing choices live. perm.lua consults it after a session's own grants
-- (see perm.explicit_entry), so it changes no decision until someone writes
-- an entry.
--
-- An entry:
--   scope    "global" (every project) or a project name (lua/project.lua)
--   provider who serves the tool: "builtin", "mcp:<server>", "skill:<skill>",
--            "plugin" (lua/zplugin.lua), or "*" for any provider
--   tool     the tool's name within its provider (for mcp__github__create_issue
--            that is create_issue; a plugin's tool has its whole name,
--            plugin__<plugin>__<tool>), a glob over it, or "*" for every tool
--            the provider serves
--   verdict  "allow" | "ask" | "block"
--
-- Resolution for one tool name: the current project's entries are read first,
-- and only when none matches are the global ones read, so a project can open
-- what is blocked elsewhere or close what is open elsewhere. Within a scope the
-- most specific match wins: a named provider beats "*", an exact tool name
-- beats a glob, and a glob with more literal characters beats one with fewer.
-- Two equally specific matches give the stricter verdict.
--
-- It is stored as JSON in the kv store under config.*, which the model cannot
-- write without a person's yes (perm.writes_config), so the table cannot be
-- used by the model to widen its own reach.
local M = {}

M.KEY = "config.perm.tool_table"
M.GLOBAL = "global"

-- The verdicts the table speaks, and the perm verdict each stands for. Block
-- is perm's deny under the name the editors show; "deny" is accepted on input
-- so a table written against perm's words still loads.
M.VERDICTS = { allow = "allow", ask = "ask", block = "deny", deny = "deny" }
local RANK = { allow = 1, ask = 2, deny = 3 }

local function kv()
  local store = type(bog) == "table" and bog.store
  if not (store and store.kv_get and store.kv_set) then return nil end
  if store.is_open and not store.is_open() then return nil end
  return store
end

-- provider_of(name) -> provider, short name. MCP and skill tools carry their
-- provider in the name (mcp__<server>__<tool>, skill__<skill>__<tool>);
-- everything else is served by boggart itself.
function M.provider_of(name)
  if type(name) ~= "string" then return nil, nil end
  local server, rest = name:match("^mcp__(.-)__(.+)$")
  if server and server ~= "" then return "mcp:" .. server, rest end
  local skill, srest = name:match("^skill__(.-)__(.+)$")
  if skill and skill ~= "" then return "skill:" .. skill, srest end
  -- not Boggart's own: a yes to every builtin tool is none to a plugin's
  if name:find("^plugin__") then return "plugin", name end
  return "builtin", name
end

-- normalize(entry) -> entry with canonical fields, or nil + why.
function M.normalize(e)
  if type(e) ~= "table" then return nil, "an entry is a table" end
  local scope = e.scope == nil and M.GLOBAL or e.scope
  local provider = e.provider == nil and "*" or e.provider
  local tool, verdict = e.tool, e.verdict
  if type(scope) ~= "string" or scope == "" then return nil, "scope must be 'global' or a project name" end
  if type(provider) ~= "string" or provider == "" then return nil, "provider must be a string" end
  -- an entry for a plugin's tool from when those counted as builtin
  if provider == "builtin" and type(tool) == "string" and tool:find("^plugin__") then provider = "plugin" end
  if provider ~= "*" and provider ~= "builtin" and provider ~= "plugin"
     and not provider:match("^mcp:.+") and not provider:match("^skill:.+") then
    return nil, "provider must be builtin, plugin, mcp:<server>, skill:<skill> or *"
  end
  if type(tool) ~= "string" or tool == "" then return nil, "tool must be a name or a glob" end
  verdict = type(verdict) == "string" and verdict:lower() or verdict
  if not M.VERDICTS[verdict] then return nil, "verdict must be allow, ask or block" end
  if verdict == "deny" then verdict = "block" end
  return { scope = scope, provider = provider, tool = tool, verdict = verdict }
end

local function key_of(e) return e.scope .. "\0" .. e.provider .. "\0" .. e.tool end

local function sort_entries(list)
  table.sort(list, function(a, b)
    if a.scope ~= b.scope then
      if a.scope == M.GLOBAL then return true end
      if b.scope == M.GLOBAL then return false end
      return a.scope < b.scope
    end
    if a.provider ~= b.provider then return a.provider < b.provider end
    return a.tool < b.tool
  end)
  return list
end

-- decode(raw) -> a clean entry list. An entry that does not validate is
-- dropped and counted rather than failing the whole table: one bad line in a
-- hand-edited value must not turn every other standing choice off.
function M.decode(raw)
  if type(raw) ~= "string" or raw:match("^%s*$") then return {}, 0 end
  local ok, t = pcall(require("json").decode, raw)
  if not ok or type(t) ~= "table" then return {}, 1 end
  local list = type(t.entries) == "table" and t.entries or t
  local out, seen, bad = {}, {}, 0
  for _, e in ipairs(list) do
    local n = M.normalize(e)
    if n then
      local k = key_of(n)
      if seen[k] then out[seen[k]] = n else out[#out + 1] = n; seen[k] = #out end
    else
      bad = bad + 1
    end
  end
  return sort_entries(out), bad
end

-- The table is read on every permission decision, so the decoded form is
-- kept and the stored value is looked at again at most once a second: a
-- change made in another process (the studio while the TUI runs) is picked up
-- within that second, and a listing that asks about hundreds of tools does not
-- decode JSON hundreds of times.
local cache = { raw = nil, entries = {}, checked = nil }

function M.entries()
  local store = kv()
  if not store then return cache.entries end
  local now = os.time()
  if cache.checked ~= now then
    cache.checked = now
    local ok, raw = pcall(store.kv_get, M.KEY)
    raw = ok and raw or nil
    if raw ~= cache.raw then
      cache.raw = raw
      cache.entries = (M.decode(raw))
    end
  end
  return cache.entries
end

-- Drop the cached copy (tests, and a caller that wrote the kv value itself).
function M.invalidate() cache.raw, cache.entries, cache.checked = nil, {}, nil end

local function encode(list)
  return require("json").encode({ version = 1, entries = sort_entries(list) })
end

-- write(work) -> true | nil, why, changed. The one way the table is written:
-- work(entries) gets the stored entries and returns the new list, or nil, why
-- and whether the reason is a changed table. The write goes through only if
-- the table is still the one that was read, and is worked out again if it is
-- not, so an entry another process adds meanwhile is never saved over.
local function write(work)
  local store = kv()
  if not store then return nil, "no store open: the policy table cannot be saved" end
  for _ = 1, 10 do
    local okg, raw = pcall(store.kv_get, M.KEY)
    if not okg then return nil, tostring(raw) end
    local list, why, changed = work((M.decode(raw)))
    if not list then return nil, why, changed end
    local new = encode(list)
    local ok, won = pcall(store.kv_compare_set, M.KEY, raw, new)
    if not ok then return nil, tostring(won) end
    if won then
      cache.raw, cache.entries, cache.checked = new, list, os.time()
      return true
    end
  end
  return nil, "the policy table kept changing; try again", true
end

-- entries with each of `rules` (canonical; clear = true removes) applied, and
-- how many of them named an entry that was there.
local function apply(entries, rules)
  local out, at, found = {}, {}, 0
  for _, e in ipairs(entries) do out[#out + 1] = e; at[key_of(e)] = #out end
  for _, e in ipairs(rules) do
    local k = key_of(e)
    local entry = not e.clear
      and { scope = e.scope, provider = e.provider, tool = e.tool, verdict = e.verdict } or false
    if at[k] then
      if out[at[k]] then found = found + 1 end
      out[at[k]] = entry
    elseif entry then out[#out + 1] = entry; at[k] = #out end
  end
  local kept = {}
  for _, e in ipairs(out) do if e then kept[#kept + 1] = e end end
  return kept, found
end

-- list() -> a copy of every entry, global first, then by project.
function M.list()
  local out = {}
  for i, e in ipairs(M.entries()) do
    out[i] = { scope = e.scope, provider = e.provider, tool = e.tool, verdict = e.verdict }
  end
  return out
end

-- set{scope, provider, tool, verdict} -> entry | nil, why. A verdict of nil,
-- "default" or "clear" removes the entry, so the tool follows the mode again.
function M.set(e)
  if type(e) ~= "table" then return nil, "an entry is a table" end
  local clear = e.verdict == nil or e.verdict == "default" or e.verdict == "clear"
  local n, why = M.normalize(clear and {
    scope = e.scope, provider = e.provider, tool = e.tool, verdict = "ask" } or e)
  if not n then return nil, why end
  n.clear = clear or nil
  local found
  local ok, err = write(function(entries)
    local list, hits = apply(entries, { n })
    found = hits > 0
    return list
  end)
  if not ok then return nil, err end
  if clear then return { scope = n.scope, provider = n.provider, tool = n.tool, verdict = nil }, found end
  return n
end

-- normalize_list(list) -> canonical entries, one per key | nil, why.
local function normalize_list(list)
  if type(list) ~= "table" then return nil, "entries must be a list" end
  local out, seen = {}, {}
  for i, e in ipairs(list) do
    local n, why = M.normalize(e)
    if not n then return nil, string.format("entry %d: %s", i, why) end
    local k = key_of(n)
    if seen[k] then out[seen[k]] = n else out[#out + 1] = n; seen[k] = #out end
  end
  return out
end

-- replace(list[, was]) -> true | nil, why, changed: the whole table at once
-- (PUT /permissions/tools). Every entry must validate, or nothing is written.
-- was: the entries the new list was worked out from; if the stored table is
-- no longer that one, nothing is written and changed is true. Without it the
-- list stands, whatever was there.
function M.replace(list, was)
  local out, why = normalize_list(list)
  if not out then return nil, why end
  local base
  if was ~= nil then
    base, why = normalize_list(was)
    if not base then return nil, "was: " .. why end
    base = encode(base)
  end
  return write(function(entries)
    if base and encode(entries) ~= base then
      return nil, "the policy table changed since it was read; read it again", true
    end
    return out
  end)
end

-- ---- a batch of rules from a program (BBONE-144) --------------------------------

M.UPDATE_MAX = 100            -- rules one policy.update may carry
M.FIELD_MAX = 256             -- bytes in a rule's scope, provider or tool

local function clears(v) return v == nil or v == "default" or v == "clear" end

-- batch(rules) -> the rules in canonical form (clear = true for one that
-- removes its entry), or nil and why. The whole batch is judged before any
-- of it is written, and the approval ask is written from the same form.
local function batch(rules)
  if type(rules) ~= "table" or #rules < 1 or #rules > M.UPDATE_MAX then
    return nil, "policy.update takes a list of 1 to " .. M.UPDATE_MAX .. " rules"
  end
  for k in pairs(rules) do
    if math.type(k) ~= "integer" or k < 1 or k > #rules then
      return nil, "policy.update takes a plain list of rules"
    end
  end
  local out = {}
  for i, e in ipairs(rules) do
    if type(e) ~= "table" then return nil, "rule " .. i .. ": a rule is a table" end
    local clear = clears(e.verdict)
    local n, why = M.normalize(clear
      and { scope = e.scope, provider = e.provider, tool = e.tool, verdict = "ask" } or e)
    if not n then return nil, string.format("rule %d: %s", i, why) end
    for _, f in ipairs({ "scope", "provider", "tool" }) do
      if #n[f] > M.FIELD_MAX or n[f]:find("%c") then
        return nil, string.format("rule %d: %s is too long or holds a control character", i, f)
      end
    end
    n.clear = clear or nil
    out[i] = n
  end
  return out
end

-- describe_update(rules) -> what a person approving it reads: every rule,
-- none cut, the ones that open something first.
function M.describe_update(rules)
  local list, why = batch(rules)
  if not list then return why end
  local order, lines = { allow = 1, ask = 3, block = 4 }, {}
  local function rank(e) return e.clear and 2 or order[e.verdict] end
  for i, e in ipairs(list) do e.at = i end
  table.sort(list, function(a, b)
    if rank(a) ~= rank(b) then return rank(a) < rank(b) end
    return a.at < b.at
  end)
  for i, e in ipairs(list) do
    lines[i] = string.format("%s %s/%s (%s)", e.clear and "clear" or e.verdict, e.provider, e.tool, e.scope)
  end
  return string.format("%d rule%s: %s", #list, #list == 1 and "" or "s", table.concat(lines, "; "))
end

-- update(rules) -> {applied, entries} | nil, why. Each rule sets one entry,
-- or removes it with the verdict default. All of them or none: the batch is
-- validated first and written as one value, compared against the one it was
-- worked out from, so an edit made meanwhile in another process is kept.
function M.update(rules)
  local list, why = batch(rules)
  if not list then return nil, why end
  local ok, err = write(function(entries) return (apply(entries, list)) end)
  if not ok then return nil, err end
  return { applied = #list, entries = M.list() }
end

-- ---- resolution ----------------------------------------------------------

local function literal_len(s) return #(s:gsub("[%*%?]", "")) end
local function tool_matches(pat, short)
  if pat == short or pat == "*" then return true end
  if not pat:find("[%*%?]") then return false end
  return require("perm").glob(pat, short, false)
end
-- specificity of a matching entry: named provider, then exact tool, then the
-- literal length of the tool pattern
local function score(e, short)
  return (e.provider ~= "*" and 1 or 0) * 1e6 + (e.tool == short and 1 or 0) * 1e5 + literal_len(e.tool)
end

-- (an ask or a block for builtin tools closes a plugin's as well, as it did
-- when they counted as builtin; an allow does not open them)
local function covers(e, provider)
  return e.provider == "*" or e.provider == provider
    or (provider == "plugin" and e.provider == "builtin" and e.verdict ~= "allow")
end

local function best_in(entries, scope, provider, short)
  local best, best_score
  for _, e in ipairs(entries) do
    if e.scope == scope and covers(e, provider) and tool_matches(e.tool, short) then
      local s = score(e, short)
      if not best or s > best_score
        or (s == best_score and RANK[M.VERDICTS[e.verdict]] > RANK[M.VERDICTS[best.verdict]]) then
        best, best_score = e, s
      end
    end
  end
  return best
end

-- restricts(project) -> true when an entry that applies here asks or blocks
function M.restricts(project)
  if project == nil then
    local okp, P = pcall(require, "project")
    project = okp and P.current() or M.GLOBAL
  end
  for _, e in ipairs(M.entries()) do
    if e.verdict ~= "allow" and (e.scope == M.GLOBAL or e.scope == project) then return true end
  end
  return false
end

-- lookup(name[, project[, entries]]) -> perm verdict ("allow"|"ask"|"deny")
-- and the entry that gave it, or nil when the table says nothing about name.
function M.lookup(name, project, entries)
  if type(name) ~= "string" or name == "" then return nil end
  -- The control plane's routes are admitted under names like
  -- control:GET:/fleet. They answer to the client's token and scope, not to
  -- this table: a "*/*" block meant for the model's tools must not lock the
  -- operator out of the console that would undo it.
  if name:sub(1, 8) == "control:" then return nil end
  entries = entries or M.entries()
  if #entries == 0 then return nil end
  if project == nil then
    local okp, P = pcall(require, "project")
    project = okp and P.current() or M.GLOBAL
  end
  local provider, short = M.provider_of(name)
  local e
  if project and project ~= M.GLOBAL then e = best_in(entries, project, provider, short) end
  e = e or best_in(entries, M.GLOBAL, provider, short)
  if not e then return nil end
  return M.VERDICTS[e.verdict], e
end

-- ---- the editor's command language (TUI /toolpolicy, CLI) -----------------

M.USAGE = table.concat({
  "usage: /toolpolicy                                 list the table",
  "       /toolpolicy [project] allow|ask|block <[provider/]tool>",
  "       /toolpolicy [project] clear <[provider/]tool>",
  "       /toolpolicy check <tool name>               what the table says for a tool",
  "  provider: builtin | plugin | mcp:<server> | skill:<skill> | * (default *)",
  "  tool: a name, a glob (delete_*) or * ; 'project' scopes the entry to the current project",
}, "\n")

-- parse_target("mcp:github/create_*") -> provider, tool. A bare name that
-- carries its provider (mcp__github__create_issue) is split the same way, so
-- a name copied from a tool listing means that one tool.
function M.parse_target(s)
  if type(s) ~= "string" or s == "" then return nil, nil end
  local provider, tool = s:match("^([^/]+)/(.+)$")
  if provider then return provider, tool end
  if s:match("^mcp__") or s:match("^skill__") then
    local p, t = M.provider_of(s)
    return p, t
  end
  return "*", s
end

function M.render(list)
  list = list or M.list()
  if #list == 0 then return "tool policy table: empty (every tool follows the mode)" end
  local lines = { "tool policy table:" }
  for _, e in ipairs(list) do
    lines[#lines + 1] = string.format("  %-14s %-6s %s/%s", e.scope, e.verdict, e.provider, e.tool)
  end
  return table.concat(lines, "\n")
end

function M.command(rest)
  rest = tostring(rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if rest == "" or rest == "list" then return M.render() end
  local words = {}
  for w in rest:gmatch("%S+") do words[#words + 1] = w end
  local scope = M.GLOBAL
  if words[1] == "project" or words[1] == "global" then
    if words[1] == "project" then
      local okp, P = pcall(require, "project")
      scope = okp and P.current() or M.GLOBAL
      if scope == M.GLOBAL then return "no project is current: the entry would be global; say /toolpolicy global ..." end
    end
    table.remove(words, 1)
  end
  local verb, target = words[1], words[2]
  if verb == "check" then
    if not target then return M.USAGE end
    local v, e = M.lookup(target)
    if not v then return target .. ": not in the table (follows the mode)" end
    return string.format("%s: %s (from %s %s/%s)", target, e.verdict, e.scope, e.provider, e.tool)
  end
  if not (verb and target) or not (M.VERDICTS[verb] or verb == "clear") then return M.USAGE end
  local provider, tool = M.parse_target(target)
  local e, why = M.set({ scope = scope, provider = provider, tool = tool, verdict = verb ~= "clear" and verb or nil })
  if not e then return "toolpolicy: " .. tostring(why) end
  if verb == "clear" then
    return why and string.format("cleared %s %s/%s", scope, provider, tool)
      or string.format("no entry for %s %s/%s", scope, provider, tool)
  end
  return string.format("%s %s/%s: %s", e.scope, e.provider, e.tool, e.verdict)
end

return M
