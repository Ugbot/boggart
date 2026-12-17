-- threadterm.lua -- a terminal per thread (BMUX-203).
--
-- POST /threads/:id/terminals opens a server-owned terminal (the serve's
-- terminal registry, lua/terminal/registry.lua) whose shell starts in the
-- thread's worktree; GET /threads/:id lists it; archiving or removing the
-- thread closes its idle terminals. The terminal is an ordinary server
-- terminal: bmux, Studio and curl attach to it by id, and it carries the pane
-- context of BMUX-179 (lua/bmux/panes.lua), so `boggart ctl` and `boggart
-- thread` work inside it.
--
-- The cwd is never the client's: it is the thread row's worktree, resolved
-- to its real path, and a managed thread's worktree must lie under
-- $BOGGART_HOME/worktrees (the same boundary DELETE /threads/:id keeps,
-- threadstore.inside_worktrees). A path that moved outside it, or no longer
-- exists, is refused. What the human then types in the shell is theirs, as
-- in any terminal; the agent's own tools stay under the thread's perm state.
--
-- Bindings live in memory, as the terminals do: a serve restart ends both.
local uv = require "uv"
local M = {}

M.MAX_PER_THREAD = 4          -- live terminals one thread may hold
local ENDED = { archived = true, removed = true, landed = true }
M.ENDED = ENDED

local bound = {}              -- thread id -> { terminal id, ... } (open order)

local function TS() return require("threadstore") end
local function control() return require("control") end

local function registry()
  local C = control()
  return C.terminals
end

-- The terminals of thread `tid` still in the registry, as status tables.
-- Entries the registry evicted are dropped from the binding.
function M.list(tid)
  local reg = registry()
  local ids = bound[tid]
  if not reg or not ids then return {} end
  local out, keep = {}, {}
  for _, id in ipairs(ids) do
    local entry = reg.entries[id]
    if entry then
      keep[#keep + 1] = id
      local st = reg:status(entry)
      out[#out + 1] = { id = st.id, generation = st.generation, state = st.state, closed = st.closed,
        pid = st.pid, cols = st.cols, rows = st.rows, cwd = st.cwd, busy = M.busy(entry) }
    end
  end
  bound[tid] = #keep > 0 and keep or nil
  return out
end

-- Is something other than the shell in the terminal's foreground? A shell at
-- its prompt is the foreground process group itself; a running command (an
-- editor, a build, a dev server) owns it instead. Unknown counts as busy, so
-- a terminal is only closed when it is known to be idle.
function M.busy(entry)
  if entry.closed or not entry.term then return false end
  local reg = registry()
  local st = reg and reg:status(entry)
  if not st or st.process_exited then return false end
  local ok, group = pcall(entry.term.foreground_group, entry.term)
  if not ok or type(group) ~= "number" then return true end
  return group ~= st.pid
end

-- The thread's worktree as a real path inside the boundary, or nil, code, why.
local function worktree(row)
  if type(row.cwd) ~= "string" or row.cwd == "" then return nil, "conflict", "thread has no worktree" end
  local real = uv.fs_realpath(row.cwd)
  local st = real and uv.fs_stat(real)
  if not st or st.type ~= "directory" then return nil, "conflict", "the thread's worktree is gone" end
  local managed = row.managed == true or row.managed == 1
  if managed and not TS().inside_worktrees(real) then
    return nil, "forbidden", "the worktree is not under " .. TS().worktrees_root()
  end
  return real
end

-- open(row, {cols, rows}) -> status | nil, code, why
function M.open(row, opts)
  opts = opts or {}
  local reg = registry()
  if not reg then return nil, "unavailable", "this serve has no terminal host" end
  if ENDED[row.state] then return nil, "conflict", "thread " .. row.id .. " is " .. row.state end
  local live = 0
  for _, t in ipairs(M.list(row.id)) do if not t.closed and t.state == "alive" then live = live + 1 end end
  if live >= M.MAX_PER_THREAD then
    return nil, "conflict", "thread " .. row.id .. " already has " .. live .. " terminals"
  end
  local cwd, code, why = worktree(row)
  if not cwd then return nil, code, why end
  local function int(v, lo, hi, d)
    if v == nil then return d end
    if math.type(v) ~= "integer" or v < lo or v > hi then return false end
    return v
  end
  local cols, rows = int(opts.cols, 2, 1000, 120), int(opts.rows, 2, 500, 32)
  if not cols or not rows then return nil, "bad_request", "cols and rows must be integers (2..1000, 2..500)" end
  -- a project command (BMUX-53, lua/threadcmds.lua) runs as `sh -c`; the
  -- caller has already been through the trust gate and perm
  local spec = { cwd = cwd, cols = cols, rows = rows, history = 2000, env = { "BOGGART_THREAD_ID=" .. row.id } }
  if type(opts.command) == "string" then spec.cmd, spec.args = "/bin/sh", { "-c", opts.command } end
  local st, err = reg:open(spec)
  if not st then return nil, "unavailable", err and err.message or "terminal open failed" end
  if st.state == "failed" then return nil, "unavailable", tostring(st.error or "terminal failed to start") end
  bound[row.id] = bound[row.id] or {}
  table.insert(bound[row.id], st.id)
  pcall(bog.events.emit, "thread:terminal_opened", { thread_id = row.id, terminal_id = st.id })
  return st
end

-- Close the thread's idle terminals; busy ones stay (and are reported).
-- -> { closed = {ids}, kept = {ids} }
function M.close_idle(tid)
  local reg = registry()
  local out = { closed = {}, kept = {} }
  if not reg or not bound[tid] then return out end
  for _, id in ipairs(bound[tid]) do
    local entry = reg.entries[id]
    if entry and not entry.closed then
      if M.busy(entry) then out.kept[#out.kept + 1] = id
      else
        local okc, res = pcall(reg.close, reg, id, entry.generation)
        local bucket = (okc and res) and out.closed or out.kept
        bucket[#bucket + 1] = id
      end
    end
  end
  if #out.closed > 0 or #out.kept > 0 then
    pcall(bog.events.emit, "thread:terminals_closed", { thread_id = tid, closed = out.closed, kept = out.kept })
  end
  return out
end

-- The thread ended (archived, removed, landed): close its idle terminals.
function M.ended(tid)
  if not bound[tid] then return nil end
  return M.close_idle(tid)
end

function M.has(tid) return bound[tid] ~= nil end
function M.reset() bound = {} end


-- The thread a terminal was opened for, or nil.
function M.thread_of(terminal_id)
  if terminal_id == nil then return nil end
  for tid, ids in pairs(bound) do
    for _, id in ipairs(ids) do if id == terminal_id then return tid end end
  end
  return nil
end
M._bound = bound -- tests

-- A foreign agent in one of a thread's terminals reported the end of a turn
-- (its Stop hook through `ctl notify`): checkpoint it as the thread's next
-- turn (BMUX-153). -> result | nil, code, why
function M.provider_stop(terminal_id, provider, session_id)
  local tid = M.thread_of(terminal_id)
  if not tid then return nil, "not_found", "the terminal belongs to no thread" end
  return require("threadops").foreign_stop(tid, provider, session_id)
end

return M
