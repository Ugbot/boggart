-- A PTY host for terminal conformance programs (BMUX-23).
--
-- The program under test runs on a real pseudo-terminal whose other end is the
-- native core, as in the app: its output is parsed in C and the core's own
-- answers (DA, DSR, DECRQSS, DECRQM, XTWINOPS, DECRQCRA) go back to it as
-- input. The host adds the two things a renderer or a person would supply: a
-- cell size, and scripted keys.
--
--   local host = dofile 'tools/conformance/host.lua'
--   local r = host.run { cmd = 'vttest', script = function(t) ... end }
local terminal = require 'terminal'
local uv = require 'uv'
local M = {}

-- XTCHECKSUM bits: do not negate the sum, leave attributes out, count blanks,
-- count cells never written as blanks. One cell's checksum is then its
-- character, which is how esctest reads the screen.
M.CHECKSUM_CHARACTER = 1 | 2 | 4 | 8

-- The screen as lines of text, trailing blanks dropped.
function M.lines(t)
  local out = {}
  for y, row in ipairs(t:snapshot().screen) do
    local cells = {}
    for _, cell in ipairs(row.cells) do
      if cell.width > 0 then cells[#cells + 1] = cell.text ~= '' and cell.text or ' ' end
    end
    out[y] = (table.concat(cells):gsub(' +$', ''))
  end
  return out
end
function M.text(t) return table.concat(M.lines(t), '\n') end

-- Run opts.cmd until it exits, or until opts.script returns (the program is
-- then hung up). opts.script(session) runs as a coroutine and drives it:
--   session:wait(what)  until the screen contains the plain string, or
--                       what(text, terminal) is true; returns the screen text
--   session:send(bytes) types
-- opts.limit_ms is a bound on a hang, not an expected time: under load a
-- program may take any time short of it. Exceeding it raises with the screen.
function M.run(opts)
  local t, err = terminal.open {
    cmd = opts.cmd, args = opts.args, cwd = opts.cwd, env = opts.env,
    cols = opts.cols or 80, rows = opts.rows or 24, history = opts.history or 0,
  }
  if not t then return nil, err end
  t:cell_size(10, 20)
  t:checksum_policy(true, opts.checksum or M.CHECKSUM_CHARACTER)
  local expired = false
  local limit = uv.new_timer()
  limit:start(opts.limit_ms or 600000, 0, function() expired = true end)
  local session, waiting = { terminal = t }, nil
  function session:wait(what)
    waiting = what
    return coroutine.yield()
  end
  function session:send(bytes) assert(t:write(bytes)) end
  local co = opts.script and coroutine.create(opts.script)
  local function resume(...)
    waiting = nil
    local ok, why = coroutine.resume(co, ...)
    if not ok then error(why .. '\n' .. debug.traceback(co), 0) end
    if coroutine.status(co) == 'dead' then co = nil end
  end
  local ok, why = pcall(function()
    if co then resume(session) end
    local seen, driven = nil, co ~= nil
    while true do
      local p = t:process_state()
      if p.error then error('PTY failed: ' .. tostring(p.error), 0) end
      if co and p.revision ~= seen then
        seen = p.revision
        local text = M.text(t)
        local hit
        if type(waiting) == 'function' then hit = waiting(text, t) else hit = text:find(waiting, 1, true) end
        if hit then resume(text); seen = nil end
      end
      if driven and not co then break end
      if p.exited and p.eof then
        if co then error('program exited while the script waited for: ' .. tostring(waiting), 0) end
        break
      end
      if expired then error('no progress within the hang limit, waiting for: ' .. tostring(waiting), 0) end
      uv.run('once')
    end
  end)
  limit:stop(); limit:close()
  local result = { state = t:process_state(), lines = M.lines(t) }
  t:close(); uv.run('nowait')
  if not ok then
    error(tostring(why) .. '\nscreen:\n' .. table.concat(result.lines, '\n'), 0)
  end
  return result
end

-- The directory of a program fetch.sh checked out, or nil and why not. A
-- checkout at another commit does not count: the recorded results are the
-- pinned version's.
function M.checkout(name)
  local root = os.getenv 'BOGGART_CONFORMANCE_DIR'
  if not root or root == '' then return nil, 'BOGGART_CONFORMANCE_DIR is not set (tools/conformance/fetch.sh)' end
  local pin
  for line in io.lines 'tools/conformance/pins.txt' do
    local n, commit = line:match '^(%w+) (%x+) '
    if n == name then pin = commit end
  end
  assert(pin, name .. ' has no pin')
  local head = io.open(root .. '/' .. name .. '/.git/HEAD')
  if not head then return nil, 'no ' .. name .. ' checkout in ' .. root end
  local commit = head:read 'l'
  head:close()
  if commit ~= pin then return nil, name .. ' is at ' .. tostring(commit) .. ', not the pin ' .. pin end
  return root .. '/' .. name, root
end
return M
