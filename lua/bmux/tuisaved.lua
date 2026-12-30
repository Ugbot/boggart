-- The saved-tools pane for native Bmux (BBONE-180): the tools agents wrote and
-- kept, over GET /tools/saved (lua/savedtools.lua). The private ones (session,
-- project, global) are listed first and the shared ones below them. Enter opens
-- a tool: its revisions, newest first, and what the selected one changed.
-- P asks to publish a private tool. That writes nothing: the exact source
-- waits in the approval inbox, and I goes there.
local Client = require 'bmux.threadclient'
local View = require 'bmux.threadview'
local M = {}; local UI = {}; UI.__index = UI

M.POLL_MS = 1000        -- while a publish asked for here is not settled

local COLORS = { title = '93ddfa', text = 'e1e1e6', meta = '6b6b72', error = 'ff6b6b', ask = 'ffa94d', sel = '1c2b36',
  ['+'] = '8ce99a', ['-'] = 'ff8787', [' '] = 'a0a0a8' }

local function label(tc, x, y, text, width, fg, bg, attrs)
  if width > 0 then tc.puts(x, y, sys.cell_take(text, width), fg or COLORS.text, bg, attrs) end
end
local function clean(s)
  if type(s) ~= 'string' and type(s) ~= 'number' then return '' end
  return View.clean_text(tostring(s))
end
local function problem_text(why) return clean(why and (why.message or why.kind)) end
local function list_of(v) return type(v) == 'table' and v or {} end

function M.new(app)
  return setmetatable({ app = app, view = 'list', rows = {}, reviews = {}, index = 1, scroll = 0 }, UI)
end

function UI:dirty() self.app.dirty = true end
function UI:note(text) self.message = text; self:dirty() end

function UI:open()
  self.mode = 'saved'; self.view = 'list'; self.message = nil
  self.app.prefix = false; self.app.help = false
  if not self.client and not self.closed then
    local opts = self.app.opts
    local okc, client = pcall(Client.new, { socket = opts.socket, token = opts.token })
    if okc then self.client = client else self.error = clean(client) end
  end
  self:load(); self:dirty()
end

function UI:leave()
  self.mode = nil
  if self.timer then self.timer:stop(); self.timer:close(); self.timer = nil end
end

function UI:selected() return self.rows[self.index] end

-- A publish that waits, or runs its cases, is looked at again until it ends.
function UI:poll()
  local open
  for _, r in ipairs(self.reviews) do if r.state == 'waiting' or r.state == 'publishing' then open = true end end
  if open and self.mode and not self.timer then
    self.timer = require('uv').new_timer()
    self.timer:start(M.POLL_MS, M.POLL_MS, function() self:load() end)
    self.timer:unref()
  elseif not open and self.timer then
    self.timer:stop(); self.timer:close(); self.timer = nil
  end
end

function UI:load()
  if not (self.client and self.mode) or self.loading then return end
  self.loading = true
  self.client:saved_tools(function(why, value)
    self.loading = false
    if self.closed then return end
    if why then self.error = problem_text(why)
    else
      self.error = nil; self.loaded = true
      local keep, rows = self:selected(), {}
      value = list_of(value)
      for _, part in ipairs { 'private', 'shared' } do
        for _, t in ipairs(list_of(value[part])) do t.part = part; rows[#rows + 1] = t end
      end
      self.rows, self.reviews = rows, list_of(value.reviews)
      for i, t in ipairs(rows) do if keep and t.name == keep.name and t.scope == keep.scope then self.index = i end end
      self.index = math.max(1, math.min(self.index, #rows))
      self:poll()
    end
    self:dirty()
  end)
end

-- the last publish asked for this tool, whatever became of it
function UI:review_of(tool)
  for _, r in ipairs(self.reviews) do if tool and r.name == tool.name then return r end end
end

function UI:open_tool(tool)
  self.view, self.tool, self.detail, self.diff, self.rindex, self.scroll = 'tool', tool, nil, nil, 1, 0
  self.client:saved_tool(tool.scope, tool.name, function(why, value)
    if self.closed or self.tool ~= tool then return end
    if why then self:note('Revisions: ' .. problem_text(why)); return end
    self.detail = list_of(value); self:load_diff(); self:dirty()
  end)
end

function UI:load_diff()
  local tool, rev = self.tool, list_of(self.detail and self.detail.revisions)[self.rindex]
  self.diff, self.scroll = nil, 0
  if not rev then return end
  self.client:saved_diff(tool.scope, tool.name, rev.id, function(why, value)
    local now = list_of(self.detail and self.detail.revisions)[self.rindex]
    if self.closed or self.tool ~= tool or now ~= rev then return end
    if why then self:note('Diff: ' .. problem_text(why)); return end
    self.diff = list_of(value); self:dirty()
  end)
end

-- Ask to publish: a test run's arguments first, since the publish gate wants
-- one passing case or a record of calls that worked.
function UI:publish(tool)
  if tool.part ~= 'private' then self:note(clean(tool.name) .. ' is shared already'); return end
  local json = require 'json'
  self.client:saved_tool(tool.scope, tool.name, function(why, value)
    if self.closed then return end
    if why then self:note('Publish: ' .. problem_text(why)); return end
    value = list_of(value)
    local sample = list_of(value.sample_args)
    self.app:ask('Publish ' .. clean(tool.name) .. ': arguments for one test run (JSON), or none', json.encode(sample), function(text)
      local cases
      if text ~= 'none' then
        local okj, args = pcall(json.decode, text)
        if not okj or type(args) ~= 'table' then self:note('Those arguments are not a JSON object; nothing was asked'); return end
        cases = { { args = args } }
      end
      -- the revision on screen: one saved since then is refused, not published unseen
      self.client:saved_publish(tool.scope, tool.name, { expected_revision = tool.revision, cases = cases,
        shared_revision = type(value.shared_revision) == 'string' and value.shared_revision or nil }, function(bad, answer)
        if self.closed then return end
        if bad then self:note('Publish: ' .. problem_text(bad))
        else
          self.asked = list_of(list_of(answer).review).id
          self:note('The source of ' .. clean(tool.name) .. ' waits in the inbox: I opens it')
        end
        self:load()
      end)
    end)
  end)
end

function UI:input(e)
  if e.type ~= 'key' then return end
  self.message = nil
  local tool = self.view == 'tool' and self.tool or self:selected()
  if e.key == 'esc' or e.char == 'q' then
    if self.view == 'tool' then self.view = 'list'; self.tool = nil; self:load() else self:leave() end
    self:dirty(); return
  end
  local up, down = e.key == 'up' or e.char == 'k', e.key == 'down' or e.char == 'j'
  if e.char == 'P' and tool and self.client then self:publish(tool)
  elseif e.char == 'I' then
    local r = self:review_of(tool)
    self:leave()
    self.app.threads:open_ask(r and r.state == 'waiting' and r.id or nil)
  elseif e.char == 'R' then self:load(); if self.view == 'tool' then self:open_tool(self.tool) end
  elseif self.view == 'list' then
    if up then self.index = math.max(1, self.index - 1)
    elseif down then self.index = math.max(1, math.min(#self.rows, self.index + 1))
    elseif e.key == 'enter' and tool and self.client then self:open_tool(tool) end
  else
    local page = math.max(1, self.diff_rows or 10)
    local revs = list_of(self.detail and self.detail.revisions)
    if (up and self.rindex > 1) or (down and self.rindex < #revs) then
      self.rindex = self.rindex + (up and -1 or 1); self:load_diff()
    elseif e.key == 'pagedown' or e.char == ' ' then self.scroll = self.scroll + page
    elseif e.key == 'pageup' then self.scroll = self.scroll - page end
    self.scroll = math.max(0, math.min(self.scroll, #list_of(self.diff and self.diff.hunk) - page))
  end
  self:dirty()
end

local STATE = { waiting = 'waits in the inbox', publishing = 'being published', published = 'published', refused = 'not published' }

function UI:draw(tc, w, h)
  tc.clear()
  if w < 1 or h < 1 then return end
  local list = self.view == 'list'
  label(tc, 0, 0, ' Bmux | Saved tools' .. (list and '' or ' | ' .. clean(self.tool.scope) .. ' ' .. clean(self.tool.name)), w,
    COLORS.title, nil, { bold = true })
  label(tc, 0, h - 1, self.message or self.error and ('Saved tools unavailable: ' .. self.error)
    or (list and 'j/k select | Enter revisions | P publish | I inbox | R refresh | q close'
      or 'j/k revision | Space/PageUp diff | P publish | I inbox | q list'), w, self.error and COLORS.error or COLORS.ask)
  if h < 5 then return end
  if list then
    if #self.rows == 0 then
      label(tc, 0, 2, self.loaded and 'No agent has saved a tool here.' or self.error and '' or 'Loading...', w, COLORS.meta)
      return
    end
    local lines, at, part = {}, 1, nil
    for i, t in ipairs(self.rows) do
      if t.part ~= part then
        part = t.part
        lines[#lines + 1] = { text = part == 'private' and 'Private: only your own sessions load these' or 'Shared: every session that loads the shared folder', color = COLORS.title }
      end
      if i == self.index then at = #lines + 1 end
      local r = self:review_of(t)
      lines[#lines + 1] = { sel = i == self.index, color = COLORS.text, text = (i == self.index and '>' or ' ')
        .. string.format('%-8s %-28s %-12s %s', clean(t.scope), clean(t.name), clean(t.revision), clean(t.description))
        .. (t.in_use == false and '  (another scope\'s copy is in use)' or '')
        .. (r and '  [' .. (STATE[r.state] or clean(r.state)) .. ']' or '') }
    end
    local rows = h - 2
    local first = math.max(1, at - rows + 1)
    for i = first, math.min(#lines, first + rows - 1) do
      local l = lines[i]
      label(tc, 0, 1 + i - first, l.text, w, l.color, l.sel and COLORS.sel or nil, l.sel and { bold = true } or nil)
    end
    return
  end
  local y, revs = 1, list_of(self.detail and self.detail.revisions)
  local r = self:review_of(self.tool)
  if r then
    label(tc, 0, y, 'publish of ' .. clean(r.revision) .. ': ' .. (STATE[r.state] or clean(r.state))
      .. (type(r.result) == 'string' and '. ' .. clean(r.result) or ''), w, r.state == 'refused' and COLORS.error or COLORS.ask)
    y = y + 1
  end
  if not self.detail then label(tc, 0, y, 'Loading...', w, COLORS.meta); return end
  local room = math.max(1, math.min(#revs, (h - 4) // 3))
  local first = math.max(1, self.rindex - room + 1)
  for i = first, math.min(#revs, first + room - 1) do
    local v, sel = revs[i], i == self.rindex
    label(tc, 0, y, (sel and '>' or ' ') .. string.format('%4s  %-12s  %s%s', clean(v.seq), clean(v.id),
      tonumber(v.time) and os.date('%Y-%m-%d %H:%M', math.floor(tonumber(v.time))) or '                ', v.current == true and '  live' or ''),
      w, sel and COLORS.title or COLORS.text, sel and COLORS.sel or nil, sel and { bold = true } or nil)
    y = y + 1
  end
  local d = self.diff
  label(tc, 0, y, not d and 'Loading the diff...' or (type(d.from) == 'string' and clean(d.from) .. ' to ' or 'the first revision, ')
    .. clean(d.to) .. ': +' .. clean(d.added) .. ' -' .. clean(d.removed) .. (d.truncated == true and ' (cut)' or ''), w, COLORS.meta)
  y = y + 1
  self.diff_rows = math.max(1, h - 1 - y)
  for i = 1, h - 1 - y do
    local row = list_of(d and d.hunk)[self.scroll + i]
    if not row then break end
    label(tc, 0, y, clean(row[1]) .. ' ' .. clean(row[2]), w, COLORS[row[1]] or COLORS.text); y = y + 1
  end
end

function UI:close()
  if self.closed then return end
  self:leave(); self.closed = true
  if self.client then self.client:close() end
end

return M
