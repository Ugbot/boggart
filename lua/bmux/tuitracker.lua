-- The tracker pane for native Bmux (BMUX-166): the serve's tracker, read-only.
-- Projects, a project's tickets (open ones, or every status), and one ticket
-- with its description, acceptance criteria, children and links. Every read is
-- one GET /tracker route (bmux.threadclient); nothing here writes. Starting a
-- thread from a ticket stays in Threads (T, then T).
local Client = require 'bmux.threadclient'
local View = require 'bmux.threadview'
local M = {}; local UI = {}; UI.__index = UI

local COLORS = { title = '93ddfa', text = 'e1e1e6', meta = '6b6b72', error = 'ff6b6b', ask = 'ffa94d',
  done = '8ce99a', file = 'ffd43b', sel = '1c2b36' }
local STATUS_COLOR = { done = '8ce99a', cancelled = '6b6b72', in_progress = '74c0fc', blocked = 'ff8787',
  in_review = 'ffa94d' }

local function label(tc, x, y, text, width, fg, bg, attrs)
  if width > 0 then tc.puts(x, y, sys.cell_take(text, width), fg or COLORS.text, bg, attrs) end
end
local function clean(s) return View.clean_text(tostring(s == nil and '' or s)) end
local function problem_text(why) return (why and (why.message or why.kind)) or 'request failed' end

function M.new(app)
  return setmetatable({ app = app, view = 'projects', projects = {}, tasks = {}, pindex = 1, tindex = 1,
    scroll = 0, open_only = true }, UI)
end

function UI:dirty() self.app.dirty = true end
function UI:note(text) self.message = text; self:dirty() end

function UI:start()
  if self.client or self.closed then return end
  local opts = self.app.opts
  local okc, client = pcall(Client.new, { socket = opts.socket, token = opts.token })
  if not okc then self:note('Tracker unavailable: ' .. tostring(client)); return end
  self.client = client
end

function UI:open()
  self.mode = 'tracker'; self.message = nil
  self.app.prefix = false; self.app.help = false
  self:start(); self.view = 'projects'; self:load_projects(); self:dirty()
end

function UI:load_projects()
  if not self.client then return end
  self.loading = true; self.error = nil
  self.client:tracker_projects(function(why, value)
    if self.closed then return end
    self.loading = false
    if why then self.error = problem_text(why); self.projects = {}
    else
      self.projects = type(value) == 'table' and type(value.projects) == 'table' and value.projects or {}
      self.pindex = math.max(1, math.min(self.pindex, #self.projects))
    end
    self:dirty()
  end)
end

function UI:load_tasks()
  local p = self.projects[self.pindex]
  if not (self.client and p) then return end
  self.loading = true; self.error = nil
  self.client:tracker_tasks(p.key, self.open_only and 'open' or nil, function(why, value)
    if self.closed then return end
    self.loading = false
    if why then self.error = problem_text(why); self.tasks = {}
    else
      self.tasks = type(value) == 'table' and type(value.tasks) == 'table' and value.tasks or {}
      self.tindex = math.max(1, math.min(self.tindex, #self.tasks))
    end
    self:dirty()
  end)
end

function UI:load_task(key)
  if not self.client then return end
  self.loading = true; self.error = nil; self.task = nil; self.scroll = 0
  self.client:tracker_task(key, function(why, value)
    if self.closed then return end
    self.loading = false
    if why then self.error = problem_text(why)
    else self.task = type(value) == 'table' and value.task or nil end
    self:dirty()
  end)
end

-- the ticket as lines: header, description, criteria, children, links
function UI:task_lines(w)
  local t = self.task
  if not t then return {} end
  local out = {}
  local function add(text, color) out[#out + 1] = { text = text, color = color } end
  local function wrap(text, color, indent)
    indent = indent or ''
    for para in (tostring(text) .. '\n'):gmatch('([^\n]*)\n') do
      local line = indent
      for word in para:gmatch('%S+') do
        if #line + #word + 1 > math.max(20, w) and line ~= indent then add(line, color); line = indent end
        line = line .. (line == indent and '' or ' ') .. word
      end
      add(line, color)
    end
  end
  add(clean(t.key) .. '  ' .. clean(t.kind) .. '  ' .. clean(t.status) .. '  P' .. clean(t.priority), STATUS_COLOR[t.status] or COLORS.title)
  wrap(clean(t.title), COLORS.text)
  if type(t.parent) == 'string' then add('parent ' .. clean(t.parent), COLORS.meta) end
  -- a JSON null decodes to a sentinel table: only a real issue has a number
  if type(t.issue) == 'table' and t.issue.number ~= nil then add('issue #' .. clean(t.issue.number) .. ' ' .. clean(t.issue.url), COLORS.meta) end
  if type(t.tags) == 'table' and #t.tags > 0 then
    local tags = {}; for _, g in ipairs(t.tags) do tags[#tags + 1] = clean(g) end
    add('tags ' .. table.concat(tags, ', '), COLORS.meta)
  end
  add('')
  if type(t.description) == 'string' and t.description ~= '' then wrap(clean(t.description), COLORS.text); add('') end
  local crit = type(t.criteria) == 'table' and t.criteria or {}
  add('Acceptance criteria (' .. #crit .. ')', COLORS.file)
  for _, c in ipairs(crit) do
    local mark = c.last_result == 'pass' and '[x]' or c.last_result == 'fail' and '[!]' or '[ ]'
    wrap(mark .. ' ' .. clean(c.text) .. ((c.test_ref or '') ~= '' and ('  (' .. clean(c.test_ref) .. ')') or ''),
      c.last_result == 'pass' and COLORS.done or c.last_result == 'fail' and COLORS.error or COLORS.text, '  ')
  end
  local kids = type(t.children) == 'table' and t.children or {}
  if #kids > 0 then
    add(''); add('Children (' .. #kids .. ')', COLORS.file)
    for _, k in ipairs(kids) do
      add('  ' .. clean(k.key) .. '  ' .. clean(k.status) .. '  ' .. clean(k.title), STATUS_COLOR[k.status] or COLORS.text)
    end
  end
  local deps = type(t.depends_on) == 'table' and t.depends_on or {}
  if #deps > 0 then
    local d = {}; for _, k in ipairs(deps) do d[#d + 1] = clean(k) end
    add(''); add('Depends on ' .. table.concat(d, ', '), COLORS.meta)
  end
  local commits = type(t.commits) == 'table' and t.commits or {}
  if #commits > 0 then
    add(''); add('Commits (' .. #commits .. ')', COLORS.file)
    for _, c in ipairs(commits) do add('  ' .. clean(c.hash):sub(1, 10) .. ' ' .. clean(c.message), COLORS.meta) end
  end
  return out
end

function UI:input(e)
  if e.type ~= 'key' then return end
  if e.key == 'esc' or e.char == 'q' then
    if self.view == 'task' then self.view = 'tasks'
    elseif self.view == 'tasks' then self.view = 'projects'
    else self.mode = nil end
    self.message = nil; self:dirty(); return
  end
  local up, down = e.key == 'up' or e.char == 'k', e.key == 'down' or e.char == 'j'
  if self.view == 'projects' then
    if up then self.pindex = math.max(1, self.pindex - 1)
    elseif down then self.pindex = math.min(math.max(1, #self.projects), self.pindex + 1)
    elseif e.char == 'R' then self:load_projects()
    elseif e.key == 'enter' and self.projects[self.pindex] then
      self.view = 'tasks'; self.tindex = 1; self.tasks = {}; self:load_tasks()
    end
  elseif self.view == 'tasks' then
    if up then self.tindex = math.max(1, self.tindex - 1)
    elseif down then self.tindex = math.min(math.max(1, #self.tasks), self.tindex + 1)
    elseif e.char == 'R' then self:load_tasks()
    elseif e.char == 'o' then
      self.open_only = not self.open_only; self.tindex = 1
      self:note(self.open_only and 'Open tickets' or 'Every status'); self:load_tasks()
    elseif e.key == 'enter' and self.tasks[self.tindex] then
      self.view = 'task'; self:load_task(self.tasks[self.tindex].key)
    end
  elseif self.view == 'task' then
    if up then self.scroll = math.max(0, self.scroll - 1)
    elseif down then self.scroll = self.scroll + 1
    elseif e.key == 'pageup' then self.scroll = math.max(0, self.scroll - 10)
    elseif e.key == 'pagedown' or e.char == ' ' then self.scroll = self.scroll + 10
    elseif e.char == 'R' and self.task then self:load_task(self.task.key) end
  end
  self:dirty()
end

function UI:draw(tc, w, h)
  tc.clear()
  if w < 1 or h < 1 then return end
  local p = self.projects[self.pindex]
  local where = self.view == 'projects' and 'Projects'
    or self.view == 'tasks' and ((p and clean(p.key) or '?') .. (self.open_only and ' | open' or ' | all'))
    or ((self.task and clean(self.task.key)) or '...')
  label(tc, 0, 0, ' Bmux | Tracker | ' .. where, w, COLORS.title, nil, { bold = true })
  local help = self.view == 'projects' and 'j/k select | Enter tickets | R reload | q close'
    or self.view == 'tasks' and 'j/k select | Enter ticket | o open/all | R reload | q projects'
    or 'j/k scroll | Space page | R reload | q tickets'
  label(tc, 0, h - 1, self.message or help, w, COLORS.ask)
  if h < 4 then return end
  if self.loading then label(tc, 0, 2, 'Loading...', w, COLORS.meta); return end
  if self.error then label(tc, 0, 2, 'Tracker unavailable: ' .. self.error, w, COLORS.error); return end
  local listh = math.max(1, h - 3)
  if self.view == 'projects' then
    if #self.projects == 0 then label(tc, 0, 2, 'No tracker projects on this server.', w, COLORS.meta); return end
    local first = math.max(1, self.pindex - listh + 1)
    for i = first, math.min(#self.projects, first + listh - 1) do
      local r, sel = self.projects[i], i == self.pindex
      local text = (sel and '>' or ' ') .. string.format('%-10s %4s open  next %-10s %s', clean(r.key),
        clean(r.open), clean(r.next_key), clean(r.name))
      label(tc, 0, 1 + i - first, text, w, sel and COLORS.title or COLORS.text, sel and COLORS.sel or nil, sel and { bold = true } or nil)
    end
  elseif self.view == 'tasks' then
    if #self.tasks == 0 then label(tc, 0, 2, 'No ' .. (self.open_only and 'open ' or '') .. 'tickets.', w, COLORS.meta); return end
    local first = math.max(1, self.tindex - listh + 1)
    for i = first, math.min(#self.tasks, first + listh - 1) do
      local t, sel = self.tasks[i], i == self.tindex
      local text = (sel and '>' or ' ') .. string.format('%-10s %-11s %-7s %s', clean(t.key), clean(t.status),
        clean(t.kind), clean(t.title))
      label(tc, 0, 1 + i - first, text, w, sel and COLORS.title or (STATUS_COLOR[t.status] or COLORS.text),
        sel and COLORS.sel or nil, sel and { bold = true } or nil)
    end
  else
    local lines = self:task_lines(w)
    self.scroll = math.min(self.scroll, math.max(0, #lines - listh))
    for i = 1, listh do
      local l = lines[self.scroll + i]
      if not l then break end
      label(tc, 0, i, l.text, w, l.color or COLORS.text)
    end
  end
end

function UI:close()
  if self.closed then return end
  self.closed = true
  if self.client then self.client:close() end
end

return M
