-- threadcmds.lua -- project commands for a thread (BMUX-53).
--
-- A repository declares commands in .boggart/project.json:
--
--   { "commands": [ { "name": "test", "run": "make test" },
--                   { "name": "dev",  "run": "npm run dev" } ] }
--
-- They are repository content, so they are read from the thread's SOURCE
-- checkout (not its worktree, which the agent edits) and a command runs only
--   1. once a person trusted that exact command text for that repository (the
--      trust gate: a changed command is untrusted again), and
--   2. when perm allows it as a bash command (deny refuses, ask needs the
--      person's confirm), and never in a thread in chat or plan mode.
-- It runs in a server terminal in the thread's worktree (lua/threadterm.lua),
-- so a person sees it and can stop it.
local M = {}

M.MAX = 50

local function digest(s)
  local okh, h = pcall(require, "hash_c")
  if okh and type(h) == "table" and h.sha256 then return h.sha256(s) end
  return tostring(#s) .. ":" .. s
end
local function canon(repo)
  local ok, ts = pcall(require, "threadstore")
  return ok and ts.canon and ts.canon(repo) or repo
end
-- a name never holds a newline (see commands), so the key is unambiguous
local function trust_key(repo, name) return "threads.command_trust:" .. canon(repo) .. "\n" .. name end

-- commands(repo) -> {{name, run}}, problems
function M.commands(repo)
  local doc = require("threadconfig").manifest(repo)
  local list = type(doc) == "table" and doc.commands
  local out, problems, seen = {}, {}, {}
  if list == nil then return out, problems end
  if type(list) ~= "table" then return out, { "commands must be a list" } end
  for i, c in ipairs(list) do
    if #out >= M.MAX then problems[#problems + 1] = "only the first " .. M.MAX .. " commands are used"; break end
    local name, run = type(c) == "table" and c.name, type(c) == "table" and c.run
    if type(name) ~= "string" or not name:match("^[%w][%w ._:/%-]*$") or #name > 64 then
      problems[#problems + 1] = "command " .. i .. ": a name is letters, digits, space, . _ : / - (at most 64)"
    elseif type(run) ~= "string" or run == "" or #run > 4096 or run:find("%z") then
      problems[#problems + 1] = "command " .. name .. ": run must be a command line (at most 4096 bytes)"
    elseif seen[name] then
      problems[#problems + 1] = "command " .. name .. " is named twice; the first is used"
    else
      seen[name] = true
      out[#out + 1] = { name = name, run = run }
    end
  end
  return out, problems
end

function M.trusted(repo, name, run)
  local ok, v = pcall(bog.store.kv_get, trust_key(repo, name))
  return ok and v ~= nil and v == digest(run)
end
function M.trust(repo, name, run) return bog.store.kv_set(trust_key(repo, name), digest(run)) end

-- list(row) -> {commands = {{name, run, trusted}}, problems}
function M.list(row)
  local cmds, problems = M.commands(row.repo)
  for _, c in ipairs(cmds) do c.trusted = M.trusted(row.repo, c.name, c.run) end
  return { commands = cmds, problems = problems }
end

-- run(row, name, {trust, run, confirm, cols, rows}) -> {terminal, command} | nil, code, why, extra
-- opts.run is the text the person was shown: trust needs it, and a command that
-- reads differently now is not the one they said yes to (BMUX-304).
function M.run(row, name, opts)
  opts = opts or {}
  local cmd
  for _, c in ipairs((M.commands(row.repo))) do if c.name == name then cmd = c end end
  if not cmd then return nil, "not_found", "the repository declares no command " .. tostring(name) end
  local mode = require("threadmode").effective(row)
  if mode == "chat" or mode == "plan" then
    return nil, "forbidden", "thread " .. row.id .. " is in " .. mode .. " mode: no commands run"
  end
  if opts.run ~= nil and opts.run ~= cmd.run then
    return nil, "changed", "the repository's command " .. cmd.name .. " changed since it was shown",
      { command = { name = cmd.name, run = cmd.run } }
  end
  if not M.trusted(row.repo, cmd.name, cmd.run) then
    if opts.trust == true and opts.run == nil then
      return nil, "bad_request", "`trust` needs `run`, the command text that was shown"
    end
    if opts.trust ~= true then
      return nil, "untrusted", "the repository's command " .. cmd.name .. " is not trusted: confirm its text to run it",
        { command = { name = cmd.name, run = cmd.run } }
    end
  end
  local okg, gcode, gwhy = require("threadops").gate(cmd.run, opts.confirm == true)
  if not okg then return nil, gcode, gwhy, { command = { name = cmd.name, run = cmd.run } } end
  -- trust is recorded only once perm let it through, so a refused call
  -- leaves no standing trust behind
  if not M.trusted(row.repo, cmd.name, cmd.run) then M.trust(row.repo, cmd.name, cmd.run) end
  local st, code, why = require("threadterm").open(row, { cols = opts.cols, rows = opts.rows, command = cmd.run })
  if not st then return nil, code, why end
  pcall(bog.events.emit, "thread:command_run", { thread_id = row.id, name = cmd.name, terminal_id = st.id })
  return { terminal = st, command = { name = cmd.name, run = cmd.run } }
end

return M
