-- The goals pane for native Bmux (BSWARM-15): stored goals, and one goal as
-- its workers, what they need from a person and their review evidence. The
-- selection is the goal's own (bmux.goalpane over /goals/:id/nav), so moving
-- here moves it in Studio and in the REPL's /goal nav as well.
local Client = require 'bmux.threadclient'
local View = require 'bmux.threadview'
local Pane = require 'bmux.goalpane'
local M = {}; local UI = {}; UI.__index = UI

local COLORS = { title = '93ddfa', text = 'e1e1e6', meta = '6b6b72', error = 'ff6b6b', ask = 'ffa94d',
  done = '8ce99a', sel = '1c2b36', back = 'b197fc' }
local KIND_COLOR = { goal = '93ddfa', worker = 'e1e1e6', attention = 'ffa94d', evidence = '8ce99a' }

local function label(tc, x, y, text, width, fg, bg, attrs)
  if width > 0 then tc.puts(x, y, sys.cell_take(text, width), fg or COLORS.text, bg, attrs) end
end
local function clean(s) return View.clean_text(tostring(s == nil and '' or s)) end

function M.new(app)
  local self = setmetatable({ app = app, view = 'goals', gindex = 1, first = 1 }, UI)
  self.pane = Pane.new{ surface = 'bmux', on_change = function() self:dirty() end }
  return self
end

function UI:dirty() self.app.dirty = true end

function UI:start()
  if self.pane.client or self.closed then return end
  local opts = self.app.opts
  local okc, client = pcall(Client.new, { socket = opts.socket, token = opts.token })
  if not okc then self.message = 'Goals unavailable: ' .. tostring(client); self:dirty(); return end
  self.pane.client = client
end

function UI:open()
  self.mode = 'goals'; self.message = nil
  self.app.prefix = false; self.app.help = false
  self:start(); self:start_poll(); self.view = 'goals'; self.pane:load_goals(); self:dirty()
end

function UI:open_goal(id)
  self.view = 'nav'; self.first = 1
  self.pane:open(id)
end

-- Enter on a row: an attention item or a worker opens its thread in Threads,
-- where the ask is answered and the diff read.
function UI:enter_row()
  local r = self.pane:selected()
  if not (r and r.thread_id) then return end
  local th = self.app.threads
  if th and th.open then
    self.mode = nil
    th:open()
    th.selected_id = r.thread_id   -- Threads keeps its selection by id
  end
end

function UI:input(e)
  if e.type == 'mouse' then
    if e.button & 3 ~= 0 then return end   -- a release or a drag, not a press
    if type(e.my) ~= 'number' then return end
    -- the inverse of draw(): nav row i is drawn at y = i - first + 1, goal i at y = i
    if self.view == 'nav' then self.pane:click(e.my - 1 + self.first)
    elseif self.pane.goals[e.my] then self.gindex = e.my; self:dirty() end
    return
  end
  if e.type ~= 'key' then return end
  if e.key == 'esc' or e.char == 'q' then
    if self.view == 'nav' then self.view = 'goals'; self.pane.goal_id = nil; self.pane:load_goals()
    else self.mode = nil end
    self.message = nil; self:dirty(); return
  end
  if self.view == 'goals' then
    local up, down = e.key == 'up' or e.char == 'k', e.key == 'down' or e.char == 'j'
    if up then self.gindex = math.max(1, self.gindex - 1)
    elseif down then self.gindex = math.min(math.max(1, #self.pane.goals), self.gindex + 1)
    elseif e.char == 'R' then self.pane:load_goals()
    elseif e.key == 'enter' and self.pane.goals[self.gindex] then self:open_goal(self.pane.goals[self.gindex].id) end
  else
    if e.key == 'enter' then self:enter_row()
    else self.pane:key(e.char or e.key) end
  end
  self:dirty()
end

function UI:tick(now) if self.mode and self.view == 'nav' then self.pane:tick(now) end end

-- A move made in Studio or the REPL shows up here without a key press: the
-- open goal is re-read every goalpane.POLL seconds.
function UI:start_poll()
  if self.timer or self.closed then return end
  local okuv, uv = pcall(require, 'uv')
  if not (okuv and uv.new_timer) then return end
  self.timer = uv.new_timer()
  self.timer:start(1000, 1000, function() self:tick(uv.hrtime() / 1e9) end)
  if self.timer.unref then self.timer:unref() end
end

function UI:draw(tc, w, h)
  tc.clear()
  if w < 1 or h < 1 then return end
  local nav = self.pane.nav
  local where = self.view == 'goals' and 'Goals' or ('goal ' .. clean(self.pane.goal_id))
  label(tc, 0, 0, ' Bmux | ' .. where, w, COLORS.title, nil, { bold = true })
  local help = self.view == 'goals' and 'j/k select | Enter open | R reload | q close'
    or 'j/k move | click select | a next input needed | b back to review | Enter open thread | q goals'
  label(tc, 0, h - 1, self.message or self.pane.error or help, w, self.pane.error and COLORS.error or COLORS.ask)
  if h < 4 then return end
  local listh = math.max(1, h - 2)
  if self.view == 'goals' then
    local goals = self.pane.goals
    if #goals == 0 then label(tc, 0, 2, 'No stored goals (/until <task> starts one).', w, COLORS.meta); return end
    for i = 1, math.min(#goals, listh) do
      local g, sel = goals[i], i == self.gindex
      label(tc, 0, i, (sel and '>' or ' ') .. string.format('%s  %-12s %3s turn(s)  %s', clean(g.id), clean(g.status),
        clean(g.turns), clean(g.title)), w, sel and COLORS.title or COLORS.text, sel and COLORS.sel or nil)
    end
    return
  end
  if not nav then label(tc, 0, 2, 'Loading...', w, COLORS.meta); return end
  local rows = nav.rows or {}
  local idx = 1
  for i, r in ipairs(rows) do if r.key == nav.selected then idx = i end end
  -- keep the shared selection in view, whoever moved it
  if idx < self.first then self.first = idx elseif idx >= self.first + listh then self.first = idx - listh + 1 end
  for i = self.first, math.min(#rows, self.first + listh - 1) do
    local r = rows[i]
    local sel, back = r.key == nav.selected, r.key == nav.return_to
    local mark = sel and '>' or (back and '<' or ' ')
    label(tc, 0, 1 + i - self.first, mark .. string.rep('  ', tonumber(r.depth) or 0) .. clean(r.text), w,
      sel and COLORS.title or (back and COLORS.back or KIND_COLOR[r.kind] or COLORS.text), sel and COLORS.sel or nil,
      sel and { bold = true } or nil)
  end
end

function UI:close()
  if self.closed then return end
  self.closed = true
  if self.timer then pcall(function() self.timer:stop(); self.timer:close() end); self.timer = nil end
  if self.pane.client then self.pane.client:close() end
end

return M
