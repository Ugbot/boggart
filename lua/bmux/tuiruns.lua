-- The Runs view for native Bmux (BBONE-174): the serve's code-mode runs, the
-- live ones and those it still remembers, over GET /runs (lua/mcpcode.lua).
-- A list with each run's status, caller, time against its budget and intent;
-- one run with the head of its program and its output, as far as it has got;
-- and x, which asks and then stops it. While the view is open it is read again
-- every M.POLL_MS, so nothing here has to be reloaded by hand.
local Client = require 'bmux.threadclient'
local View = require 'bmux.threadview'
local M = {}; local UI = {}; UI.__index = UI

M.POLL_MS = 1000
M.PAGE = 65536          -- output bytes per request; Space at the end asks for the next
M.OUTPUT_MAX = 1024 * 1024

local COLORS = { title = '93ddfa', text = 'e1e1e6', meta = '6b6b72', error = 'ff6b6b', ask = 'ffa94d', sel = '1c2b36' }
local STATUS_COLOR = { running = '74c0fc', done = '8ce99a', failed = 'ff8787', timeout = 'ffa94d', cancelled = '6b6b72' }

local function label(tc, x, y, text, width, fg, bg, attrs)
  if width > 0 then tc.puts(x, y, sys.cell_take(text, width), fg or COLORS.text, bg, attrs) end
end
-- a JSON null decodes to a sentinel table: only text and numbers are shown
local function clean(s)
  if type(s) ~= 'string' and type(s) ~= 'number' then return '' end
  return View.clean_text(tostring(s))
end
local function problem_text(why) return (why and (why.message or why.kind)) or 'request failed' end
local function seconds(ms)
  ms = tonumber(ms) or 0
  return ms < 9950 and string.format('%.1fs', ms / 1000) or string.format('%ds', math.floor(ms / 1000 + 0.5))
end

function M.new(app)
  return setmetatable({ app = app, view = 'list', runs = {}, index = 1, scroll = 0 }, UI)
end

function UI:dirty() self.app.dirty = true end

function UI:start()
  if self.client or self.closed then return end
  local opts = self.app.opts
  local okc, client = pcall(Client.new, { socket = opts.socket, token = opts.token })
  if not okc then self.error = tostring(client); self:dirty(); return end
  self.client = client
end

function UI:open()
  self.mode = 'runs'; self.view = 'list'; self.message = nil
  self.app.prefix = false; self.app.help = false
  self:start(); self:load()
  if not self.timer then
    local uv = require 'uv'
    self.timer = uv.new_timer()
    self.timer:start(M.POLL_MS, M.POLL_MS, function() self:load() end)
    self.timer:unref()
  end
  self:dirty()
end

function UI:leave()
  self.mode = nil
  if self.timer then self.timer:stop(); self.timer:close(); self.timer = nil end
end

-- The selection is a run, not a place in the list: new runs come in on top.
function UI:selected() return self.runs[self.index] end

function UI:load()
  if not (self.client and self.mode) then return end
  if self.view == 'run' then return self:load_run() end
  if self.loading then return end
  self.loading = true
  self.client:runs(self.running_only and 'running' or nil, function(why, value)
    self.loading = false
    if self.closed then return end
    if why then self.error = problem_text(why)
    else
      self.error = nil; self.loaded = true
      local keep = self:selected()
      self.runs = type(value) == 'table' and type(value.runs) == 'table' and value.runs or {}
      for i, r in ipairs(self.runs) do if keep and r.run_id == keep.run_id then self.index = i end end
      self.index = math.max(1, math.min(self.index, #self.runs))
    end
    self:dirty()
  end)
end

-- One run. Its first page is read again while it runs; what it answers when it
-- ends may be longer than a page, and more() appends the rest on request.
function UI:load_run(cursor)
  local id = self.run_id
  if not (self.client and id) or self.reading then return end
  if not cursor and self.run and self.run.status ~= 'running' then return end
  self.reading = true
  self.client:run(id, cursor, M.PAGE, function(why, value)
    self.reading = false
    if self.closed then return end
    if self.run_id ~= id then return self:load() end
    local run = type(value) == 'table' and type(value.run) == 'table' and value.run or nil
    if why or not run then self.error = problem_text(why)
    else
      self.error = nil
      local text = type(run.output) == 'string' and run.output or ''
      self.output = cursor and self.output .. text or text
      self.run, self.next_cursor = run, type(run.next_cursor) == 'string' and run.next_cursor or nil
      self.lines = nil
    end
    self:dirty()
  end)
end

function UI:open_run(id)
  self.view = 'run'; self.run_id = id; self.run = nil; self.output = ''; self.lines = nil
  self.next_cursor = nil; self.scroll = 0; self.follow = true
  self:load_run()
end

function UI:cancel(id)
  self.app:confirm('Cancel run ' .. clean(id) .. '? Its program stops where it is.', function()
    self.client:run_cancel(id, function(why, value)
      if self.closed then return end
      if why then self.message = 'Cancel failed: ' .. problem_text(why)
      else
        self.message = value and value.cancelled == true and 'Cancelled ' .. clean(id) or clean(id) .. ' had already ended'
      end
      self:load(); self:dirty()
    end)
  end)
end

-- The open run as lines: who asked for it and why, how it stands, the head of
-- its program, its output.
function UI:run_lines()
  if self.lines then return self.lines end
  local r = self.run
  local out = {}
  self.lines = out
  if not r then return out end
  local function add(text, color) out[#out + 1] = { text = clean(text), color = color } end
  local function block(text, color)
    for l in (text .. '\n'):gmatch('([^\n]*)\n') do add('  ' .. l, color) end
  end
  local by = type(r.cancelled_by) == 'table' and r.cancelled_by or nil
  add('status  ' .. clean(r.status) .. '  ' .. seconds(r.elapsed_ms) .. ' of ' .. seconds(r.run_timeout_ms)
    .. '  ' .. clean(r.calls) .. ' tool call(s)' .. ((tonumber(r.refused) or 0) > 0 and ', ' .. clean(r.refused) .. ' refused' or ''),
    STATUS_COLOR[r.status])
  if type(r.error) == 'table' then add('error   ' .. clean(r.error.kind) .. ': ' .. clean(r.error.message), by and COLORS.meta or COLORS.error) end
  add('caller  ' .. clean(r.caller) .. (type(r.caller_token) == 'string' and '  (' .. r.caller_token .. ')' or ''))
  add('task    ' .. clean(r.task_id), COLORS.meta)
  add('intent  ' .. clean(r.intent))
  if type(r.goal) == 'string' then add('goal    ' .. r.goal) end
  add('')
  add('Program (its first lines)', COLORS.title)
  block(type(r.program_head) == 'string' and r.program_head or '', COLORS.meta)
  add('')
  add('Output (' .. clean(r.output_bytes) .. ' bytes' .. (r.status == 'running' and ' so far' or '')
    .. (r.preview == true and ', a read-only token is shown the first ' .. #self.output or '') .. ')', COLORS.title)
  if self.output ~= '' then block(self.output) end
  if self.next_cursor then add('(more: Space at the end)', COLORS.ask) end
  return out
end

function UI:input(e)
  if e.type ~= 'key' then return end
  self.message = nil
  if e.key == 'esc' or e.char == 'q' then
    if self.view == 'run' then self.view = 'list'; self.run_id = nil; self:load()
    else self:leave() end
    self:dirty(); return
  end
  if e.char == 'Y' then
    -- a task's runs share one record, so this is what all of them called
    local r = self.view == 'run' and self.run or self.view == 'list' and self:selected() or nil
    if r and type(r.log_run_id) == 'string' then self.app.trace:open('task ' .. clean(r.task_id), { run = r.log_run_id }) end
    return
  end
  local up, down = e.key == 'up' or e.char == 'k', e.key == 'down' or e.char == 'j'
  if self.view == 'list' then
    local r = self:selected()
    if up then self.index = math.max(1, self.index - 1)
    elseif down then self.index = math.max(1, math.min(#self.runs, self.index + 1))
    elseif e.char == 'o' then
      self.running_only = not self.running_only; self.runs = {}; self.index = 1; self.loaded = false; self:load()
    elseif e.key == 'enter' and r then self:open_run(r.run_id)
    elseif e.char == 'x' and r then
      if r.status == 'running' then self:cancel(r.run_id) else self.message = clean(r.run_id) .. ' has ended' end
    end
  else
    local page = math.max(1, (self.height or 10) - 3)
    if up then self.scroll = self.scroll - 1
    elseif down then self.scroll = self.scroll + 1
    elseif e.key == 'pageup' then self.scroll = self.scroll - page
    elseif e.key == 'pagedown' or e.char == ' ' then
      if self.follow and self.next_cursor and #self.output < M.OUTPUT_MAX then self:load_run(self.next_cursor) end
      self.scroll = self.scroll + page
    elseif e.char == 'x' then
      if self.run and self.run.status ~= 'running' then self.message = clean(self.run_id) .. ' has ended' else self:cancel(self.run_id) end
    end
    local last = math.max(0, #self:run_lines() - page)
    self.scroll = math.max(0, math.min(self.scroll, last))
    self.follow = self.scroll == last
  end
  self:dirty()
end

function UI:draw(tc, w, h)
  tc.clear()
  if w < 1 or h < 1 then return end
  self.height = h
  local list = self.view == 'list'
  label(tc, 0, 0, ' Bmux | Runs | ' .. (list and (self.running_only and 'running' or 'all') or clean(self.run_id)), w,
    COLORS.title, nil, { bold = true })
  label(tc, 0, h - 1, self.message or self.error and ('Runs unavailable: ' .. clean(self.error))
    or list and 'j/k select | Enter output | Y trace | x cancel | o running/all | q close'
    or 'j/k scroll | Space page | Y trace | x cancel | q runs', w, self.error and COLORS.error or COLORS.ask)
  if h < 4 then return end
  local listh = h - 3
  if list then
    if #self.runs == 0 then
      label(tc, 0, 2, not self.loaded and (self.error and '' or 'Loading...')
        or (self.running_only and 'No running code-mode runs.' or 'No code-mode runs on this server.'), w, COLORS.meta)
      return
    end
    local first = math.max(1, self.index - listh + 1)
    for i = first, math.min(#self.runs, first + listh - 1) do
      local r, sel = self.runs[i], i == self.index
      local text = (sel and '>' or ' ') .. string.format('%-9s %12s  %-20s %-18s %s', clean(r.status),
        seconds(r.elapsed_ms) .. '/' .. seconds(r.run_timeout_ms), clean(r.caller), clean(r.run_id), clean(r.intent))
      label(tc, 0, 1 + i - first, text, w, STATUS_COLOR[r.status], sel and COLORS.sel or nil, sel and { bold = true } or nil)
    end
    return
  end
  if not self.run then label(tc, 0, 2, self.error and '' or 'Loading...', w, COLORS.meta); return end
  local lines = self:run_lines()
  local last = math.max(0, #lines - listh)
  -- at the end it stays at the end while the output grows
  self.scroll = self.follow and last or math.min(self.scroll, last)
  for i = 1, listh do
    local l = lines[self.scroll + i]
    if not l then break end
    label(tc, 0, i, l.text, w, l.color)
  end
end

function UI:close()
  if self.closed then return end
  self:leave()
  self.closed = true
  if self.client then self.client:close() end
end

return M
