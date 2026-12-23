-- learning/cli.lua -- `boggart learning`: the owner's view of learned
-- workflows from a shell (BRAIN-36).
--
--   boggart learning [list]                       every workflow, mode, verdict
--   boggart learning show <id> [--json]           versions, cost table, examples, pinned runs
--   boggart learning source <id> [--version V]    source with step lines marked
--     ... --at NAME|LINE                        only that function, step or call
--   boggart learning outline <id> [--version V]  functions, steps and calls, by line
--   boggart learning compare <id> <a> <b>         line diff with both versions' costs
--   boggart learning mode <id> auto|review|off
--   boggart learning disable <id> <version> [reason...]
--   boggart learning rollback <id> [version]
--   --project P (default: the session registry, "session")
--
-- Everything renders from learning/inspect.lua, the model the Library and the
-- /learning control routes use, so the three cannot disagree on a status or a
-- cost. Actions are registry methods with their own CAS, mode and authority
-- checks; nothing here writes SQLite. A refusal is exit 1 with the registry's
-- code, never a quiet success.
local M = {}
local I = require("learning.inspect")
local json = require("json")

M.USAGE = table.concat({
  "usage: boggart learning [list]",
  "       boggart learning show <id> [--json]",
  "       boggart learning source <id> [--version V] [--at NAME|LINE]",
  "       boggart learning outline <id> [--version V] [--json]",
  "       boggart learning compare <id> <a> <b>",
  "       boggart learning mode <id> auto|review|off",
  "       boggart learning disable <id> <version> [reason...]",
  "       boggart learning rollback <id> [version]",
  "options: --project P (default session)",
}, "\n")

local function parse(argv)
  local args, flags, i = {}, {}, 1
  while i <= #argv do
    local a = argv[i]
    if a == "--json" then flags.json = true
    elseif a == "--project" or a == "--version" or a == "--at" then flags[a:sub(3)] = argv[i + 1]; i = i + 1
    elseif a:match("^%-%-project=") or a:match("^%-%-version=") or a:match("^%-%-at=") then
      local k, v = a:match("^%-%-(%w+)=(.*)$"); flags[k] = v
    elseif a == "-h" or a == "--help" then flags.help = true
    else args[#args + 1] = a end
    i = i + 1
  end
  return args, flags
end

-- The registry for a project: one this process already has open (a serve, a
-- test), else the stored one opened with the session's own validation.
local function registry_for(project, db)
  local r = I.find(project)
  if r then return r end
  db = db or (type(bog) == "table" and bog.db)
  if not db then return nil, "no database open" end
  local okr, opened, why = pcall(require("learning.runtime").open_registry, db, project)
  if not okr then return nil, tostring(opened) end
  if not opened then return nil, why and why.code or "registry unavailable" end
  return opened
end

local function refusal(why)
  if type(why) == "table" then return why.code or json.encode(why) end
  return tostring(why or "refused")
end

local function render_list(rows)
  if #rows == 0 then return "no learned workflows" end
  local out = { string.format("%-14s %-24s %-7s %-7s %-20s %s", "project", "workflow", "mode", "active", "status", "total") }
  for _, w in ipairs(rows) do
    out[#out + 1] = string.format("%-14s %-24s %-7s %-7s %-20s %s %s", w.project, w.id, w.mode or "?",
      tostring(w.active or "none"), w.verdict or "?", I.num(w.total_cost), w.unit or "")
  end
  return table.concat(out, "\n")
end

local function render_outline(src)
  if src.outline_error then return "outline unavailable: " .. refusal(src.outline_error) end
  local out = {}
  for _, it in ipairs(src.outline) do
    out[#out + 1] = string.format("%4d  %s%-8s %s", it.line, ("  "):rep(it.depth), it.kind, it.name)
  end
  return #out > 0 and table.concat(out, "\n") or "no functions, steps or calls"
end

-- `only`: an outline item; just its lines are printed, with their real numbers.
local function render_source(src, only)
  local marks = {}
  for _, st in ipairs(src.steps or {}) do marks[st.line] = st end
  local out, n = {}, 0
  for line in (tostring(src.source or "") .. "\n"):gmatch("(.-)\n") do
    n = n + 1
    local m = marks[n]
    if not only or (n >= only.line and n <= only.end_line) then out[#out + 1] = string.format("%4d %s %s", n, m and (m.kind == "call" and "C" or "S") or " ", line) end
  end
  return table.concat(out, "\n")
end

-- main(argv[, db]) -> text, exit code
function M.main(argv, db)
  local args, flags = parse(argv or {})
  local verb = args[1] or "list"
  if flags.help or verb == "help" then return M.USAGE, 0 end
  if verb == "list" then
    if flags.project then registry_for(flags.project, db) else registry_for("session", db) end
    local rows = I.list()
    if flags.json then return json.encode({ workflows = rows }), 0 end
    return render_list(rows), 0
  end
  local id = args[2]
  if not id then return M.USAGE, 2 end
  local r, why = registry_for(flags.project or "session", db)
  if not r then return "learning: " .. tostring(why), 1 end
  local known = false
  for _, w in ipairs(r:ids() or {}) do if w == id then known = true end end
  if not known then return string.format("learning: no workflow %s in project %s", id, r.project), 1 end
  local okc, out, code = pcall(function()
    if verb == "show" then
      local s = I.summary(r, id)
      return flags.json and json.encode(s) or I.render(s), 0
    elseif verb == "source" or verb == "outline" then
      local version = flags.version or (r:head(id) or {}).version
      if not version or version == "" then return "learning: " .. id .. " has no active version; pass --version", 1 end
      local src = I.source(r, id, version)
      if verb == "outline" then
        if flags.json then src.source = nil; return json.encode(src), 0 end
        return render_outline(src), src.outline_error and 1 or 0
      end
      local only
      if flags.at then
        local why
        only, why = I.locate(src.outline, flags.at)
        if not only then return "learning: " .. (why.message or why.code), 1 end
      end
      if flags.json then src.at = only; return json.encode(src), 0 end
      return render_source(src, only), 0
    elseif verb == "compare" then
      if not args[3] or not args[4] then return M.USAGE, 2 end
      local d = I.compare(r, id, args[3], args[4])
      return json.encode(d), 0
    elseif verb == "mode" then
      local v, w = I.set_mode(r, id, args[3])
      if not v then return "learning: mode refused: " .. refusal(w), 1 end
      return string.format("%s/%s mode=%s", r.project, id, tostring(r:mode(id))), 0
    elseif verb == "disable" then
      if not args[3] then return M.USAGE, 2 end
      local reason = #args > 3 and table.concat(args, " ", 4) or nil
      local v, w = I.disable(r, id, args[3], reason)
      if not v then return "learning: disable refused: " .. refusal(w), 1 end
      return string.format("%s/%s v%s disabled", r.project, id, args[3]), 0
    elseif verb == "rollback" then
      local v, w = I.rollback(r, id, args[3])
      if not v then return "learning: rollback refused: " .. refusal(w), 1 end
      local h = r:head(id) or {}
      return string.format("%s/%s rolled back: active=v%s generation=%s", r.project, id,
        tostring(h.version), tostring(h.generation)), 0
    end
    return M.USAGE, 2
  end)
  if not okc then return "learning: " .. refusal(out), 1 end
  return out, code
end

return M
