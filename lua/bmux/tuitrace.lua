-- The trace view for native Bmux (BBONE-181): the tool calls the server has
-- recorded (lua/invocation_log.lua, GET /trace), as a tree of what called
-- what. It opens over the view it was asked from, on that row's calls (a
-- thread, a session, a code-mode task) or on every call: `Y` in Threads, the
-- inbox, Fleet and Runs, Ctrl-B Y. Enter shows one call with its arguments and
-- result, which the server redacts.
local Client = require 'bmux.threadclient'
local View = require 'bmux.threadview'
local json = require 'json'
local M = {}; local UI = {}; UI.__index = UI

M.POLL_MS = 2000

local COLORS = { title = '93ddfa', text = 'e1e1e6', meta = '6b6b72', error = 'ff6b6b', ask = 'ffa94d', sel = '1c2b36' }

local function label(tc, x, y, text, width, fg, bg, attrs)
  if width > 0 then tc.puts(x, y, sys.cell_take(text, width), fg or COLORS.text, bg, attrs) end
end
-- a JSON null decodes to a sentinel table: only text and numbers are shown
local function clean(s)
  if type(s) ~= 'string' and type(s) ~= 'number' then return '' end
  return View.clean_text(tostring(s))
end
local function problem_text(why) return (why and (why.message or why.kind)) or 'request failed' end
local function took(ms)
  ms = tonumber(ms) or 0
  return ms < 1000 and string.format('%dms', math.floor(ms + 0.5)) or string.format('%.1fs', ms / 1000)
end

function M.new(app) return setmetatable({ app = app, calls = {}, index = 1, scroll = 0, filter = {} }, UI) end

function UI:dirty() self.app.dirty = true end

-- open(title, on): on = {thread=}, {session=}, {run=} or {} for every call.
function UI:open(title, on)
  self.mode = 'trace'; self.title = title; self.on = on
  self.calls = {}; self.index = 1; self.filter = {}; self.before = nil; self.next = nil
  self.call = nil; self.call_id = nil; self.message = nil; self.error = nil; self.loaded = false
  self.app.prefix = false; self.app.help = false
  if not self.client and not self.closed then
    local ok, client = pcall(Client.new, { socket = self.app.opts.socket, token = self.app.opts.token })
    if ok then self.client = client else self.error = tostring(client) end
  end
  self:load()
  if not self.timer then
    local uv = require 'uv'
    self.timer = uv.new_timer()
    self.timer:start(M.POLL_MS, M.POLL_MS, function() self:poll() end)
    self.timer:unref()
  end
  self:dirty()
end

function UI:leave()
  self.mode = nil
  if self.timer then self.timer:stop(); self.timer:close(); self.timer = nil end
end

-- Read the newest page again: a finished call does not change, nor does an
-- older page. Not while an answer is still out: asking again drops it, and
-- from a server slower than POLL_MS none would ever be shown.
function UI:poll()
  if not self.call_id and not self.before and not self.waiting then self:load() end
end

function UI:load()
  if not (self.client and self.mode) then return end
  local query = {}
  for k, v in pairs(self.on) do query[k] = v end
  for k, v in pairs(self.filter) do query[k] = v end
  query.before = self.before
  self.asked = (self.asked or 0) + 1
  local asked = self.asked
  self.waiting = true
  self.client:trace(query, function(why, value)
    -- the answer to an earlier question (another row, another filter) is dropped
    if self.closed or asked ~= self.asked then return end
    self.waiting = false
    if why then self.error = problem_text(why)
    else
      self.error = nil; self.loaded = true
      local keep = self.calls[self.index]
      self.calls = type(value) == 'table' and type(value.calls) == 'table' and value.calls or {}
      self.next = type(value) == 'table' and type(value.next) == 'string' and value.next or nil
      for i, c in ipairs(self.calls) do if keep and c.invocation_id == keep.invocation_id then self.index = i end end
      self.index = math.max(1, math.min(self.index, #self.calls))
    end
    self:dirty()
  end)
end

function UI:again() self.before = nil; self.calls = {}; self.index = 1; self.loaded = false; self:load(); self:dirty() end

function UI:open_call(id)
  self.call_id = id; self.call = nil; self.scroll = 0; self.lines = nil
  self.client:trace_call(id, function(why, value)
    if self.closed or self.call_id ~= id then return end
    if why then self.error = problem_text(why)
    else self.error = nil; self.call = type(value) == 'table' and type(value.call) == 'table' and value.call or nil end
    self:dirty()
  end)
end

-- the open call as lines of at most w cells: a long value is wrapped, not cut
function UI:call_lines(w)
  if self.lines and self.lines.w == w then return self.lines end
  local c, out = self.call, { w = w }
  self.lines = out
  local function add(text, color)
    text = clean(text)
    repeat
      local part = sys.cell_take(text, w)
      if part == '' then part = text end
      out[#out + 1] = { text = part, color = color }
      text = text:sub(#part + 1)
    until text == ''
  end
  local function value(title, v, bytes)
    add('')
    add(title .. ' (' .. clean(bytes) .. ' bytes' .. (c.preview == true and ', a read-only token is shown the first 2 KB' or '') .. ')', COLORS.title)
    if v == nil or v == json.null then add('  none recorded', COLORS.meta); return end
    if type(v) == 'table' and v.evidence_marker == nil then
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = k end
      table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
      for _, k in ipairs(keys) do
        local x = v[k]
        x = type(x) == 'string' and x or json.encode(x)
        add('  ' .. tostring(k) .. ':', COLORS.meta)
        for l in (x .. '\n'):gmatch('([^\n]*)\n') do add('    ' .. l) end
      end
      return
    end
    local text = type(v) == 'string' and v or json.encode(v)
    for l in (text .. '\n'):gmatch('([^\n]*)\n') do add('  ' .. l) end
  end
  add('status  ' .. clean(c.status) .. (type(c.error_code) == 'string' and '  ' .. c.error_code or '') .. '  ' .. took(c.duration_ms)
    .. (type(c.started_at) == 'number' and '  ' .. os.date('%Y-%m-%d %H:%M:%S', math.floor(c.started_at)) or ''),
    c.status ~= 'succeeded' and COLORS.error or nil)
  add('path    ' .. clean(c.call_path))
  add('caller  ' .. clean(c.caller))
  value('Arguments', c.args, c.args_bytes)
  value('Result', c.result, c.result_bytes)
  return out
end

function UI:ask_filter(title, field)
  self.app:ask(title, self.filter[field] or '', function(text) self.filter[field] = text; self:again() end)
end

function UI:input(e)
  if e.type ~= 'key' then return end
  self.message = nil
  self:dirty()
  local up, down = e.key == 'up' or e.char == 'k', e.key == 'down' or e.char == 'j'
  if self.call_id then
    local page = math.max(1, (self.height or 10) - 3)
    if e.key == 'esc' or e.char == 'q' then self.call_id = nil; self.call = nil; self.error = nil
    elseif up then self.scroll = self.scroll - 1
    elseif down then self.scroll = self.scroll + 1
    elseif e.key == 'pageup' then self.scroll = self.scroll - page
    elseif e.key == 'pagedown' or e.char == ' ' then self.scroll = self.scroll + page end
    return
  end
  local c = self.calls[self.index]
  if e.key == 'esc' or e.char == 'q' then self:leave()
  elseif up then self.index = math.max(1, self.index - 1)
  elseif down then self.index = math.max(1, math.min(#self.calls, self.index + 1))
  elseif e.key == 'enter' and c and type(c.invocation_id) == 'string' then self:open_call(c.invocation_id)
  elseif e.char == 'f' then self.filter.status = not self.filter.status and 'failed' or nil; self:again()
  elseif e.char == '/' then self:ask_filter('Only calls of this tool', 'name')
  elseif e.char == 'c' then self:ask_filter('Only calls by this caller', 'caller')
  elseif e.char == 'u' then self.filter = {}; self:again()
  elseif e.char == 'R' then self:again()
  elseif e.char == 'o' then
    if self.next then self.before = self.next; self.index = 1; self.calls = {}; self.loaded = false; self:load()
    else self.message = 'No older calls' end
  end
end

function UI:draw(tc, w, h)
  tc.clear()
  if w < 1 or h < 1 then return end
  self.height = h
  local f = self.filter
  label(tc, 0, 0, ' Bmux | Trace | ' .. (self.call_id and clean(self.call and self.call.name) or clean(self.title)
    .. (f.name and ' | tool ' .. clean(f.name) or '') .. (f.caller and ' | caller ' .. clean(f.caller) or '')
    .. (f.status and ' | failed only' or '') .. (self.before and ' | older' or '')), w, COLORS.title, nil, { bold = true })
  label(tc, 0, h - 1, self.message or self.error and ('Trace unavailable: ' .. clean(self.error))
    or self.call_id and 'j/k scroll | Space page | q calls'
    or 'j/k select | Enter values | f failed | / tool | c caller | u all | o older | R newest | q close', w,
    self.error and COLORS.error or COLORS.ask)
  if h < 4 then return end
  local listh = h - 3
  if self.call_id then
    if not self.call then label(tc, 0, 2, self.error and '' or 'Loading...', w, COLORS.meta); return end
    local lines = self:call_lines(w)
    self.scroll = math.max(0, math.min(self.scroll, #lines - listh))
    for i = 1, listh do
      local l = lines[self.scroll + i]
      if not l then break end
      label(tc, 0, i, l.text, w, l.color)
    end
    return
  end
  if #self.calls == 0 then
    label(tc, 0, 2, not self.loaded and (self.error and '' or 'Loading...')
      or self.next and 'None among the calls looked at; o looks further back.' or 'No recorded calls.', w, COLORS.meta)
    return
  end
  local first = math.max(1, self.index - listh + 1)
  for i = first, math.min(#self.calls, first + listh - 1) do
    local c, sel = self.calls[i], i == self.index
    local bad = c.status ~= 'succeeded'
    -- a call listed without the one that made it says where it was made
    local where = c.depth == 0 and c.call_path ~= c.name and '  (' .. clean(c.call_path) .. ')' or ''
    label(tc, 0, 1 + i - first, (sel and '>' or ' ') .. string.format('%-9s %7s  %s%s%s%s  %s', clean(c.status), took(c.duration_ms),
      string.rep('  ', math.min(tonumber(c.depth) or 0, 20)), clean(c.name), where,
      type(c.error_code) == 'string' and '  ' .. clean(c.error_code) or '', clean(c.caller)), w,
      bad and COLORS.error or nil, sel and COLORS.sel or nil, sel and { bold = true } or nil)
  end
end

function UI:close()
  if self.closed then return end
  self:leave()
  self.closed = true
  if self.client then self.client:close() end
end

return M
