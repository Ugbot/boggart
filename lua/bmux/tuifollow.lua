-- The read-along pane for native Bmux (BTEAM-32): Ctrl-B F, paste a #follow
-- link or pick a share this machine already follows, and read the session as
-- its messages are saved and its turn is written. The connection and the text
-- are lua/readalong.lua's; no key here sends anything to the session.
local Read = require 'readalong'
local Input = require 'tui.input'
local M = {}; local UI = {}; UI.__index = UI

local COLORS = { title = '93ddfa', text = 'e1e1e6', dim = '6b6b72', error = 'ff6b6b', ask = 'ffa94d',
  user = 'ffd43b', assistant = '8ce99a', live = 'b8c4ce', sel = '1c2b36' }

local function label(tc, x, y, text, width, fg, bg, attrs)
  if width > 0 then tc.puts(x, y, sys.cell_take(text, width), fg or COLORS.text, bg, attrs) end
end

function M.new(app)
  local self = setmetatable({ app = app, index = 0, back = 0, page = 10 }, UI)
  self.reader = Read.new{ on_change = function() self:dirty() end }
  return self
end

function UI:dirty() self.app.dirty = true end

-- the link prompt; a share is only held while it is being read
function UI:open()
  self.mode = 'pick'; self.back = 0
  self.app.prefix = false; self.app.help = false
  self.box = Input.new{ completion = false }
  self.follows = Read.follows(); self.index = 0
  self:dirty()
end

function UI:start(target)
  self.mode = 'read'; self.back = 0
  self.reader:open(target)
  self:dirty()
end

function UI:input(e)
  if self.mode == 'pick' then
    if e.type == 'paste' then
      if #e.text + #self.box.line <= 4096 then self.box:paste(e.text) end
    elseif e.type == 'key' then
      if e.key == 'esc' or e.key == 'ctrl' and e.char == 'c' then self.mode = nil
      elseif e.key == 'up' then self.index = math.max(0, self.index - 1)
      elseif e.key == 'down' then self.index = math.min(#self.follows, self.index + 1)
      elseif e.key == 'enter' then
        local f = self.follows[self.index]
        if f then self:start(f.share) elseif self.box.line:find('%S') then self:start(self.box.line) end
      elseif e.key ~= 'tab' and not (e.key == 'ctrl' and (e.char == 'g' or e.char == 'r'))
        and #(e.char or '') + #self.box.line <= 4096 then self.index = 0; self.box:key(e) end
    end
    return self:dirty()
  end
  if e.type ~= 'key' then return end
  if e.key == 'esc' or e.char == 'q' then self.reader:close(); self:open(); return end
  if e.key == 'up' or e.char == 'k' then self.back = self.back + 1
  elseif e.key == 'down' or e.char == 'j' then self.back = self.back - 1
  elseif e.key == 'pageup' then self.back = self.back + self.page
  elseif e.key == 'pagedown' or e.char == ' ' then self.back = self.back - self.page
  elseif e.char == 'G' or e.key == 'end' then self.back = 0 end
  self.back = math.max(0, self.back)
  self:dirty()
end

function UI:draw(tc, w, h)
  tc.clear()
  if w < 1 or h < 1 then return end
  if self.mode == 'pick' then
    label(tc, 0, 0, ' Bmux | Read along', w, COLORS.title, nil, { bold = true })
    label(tc, 0, h - 1, 'Enter opens | Up/Down a share already followed | Escape closes', w, COLORS.ask)
    if h < 5 then return end
    label(tc, 0, 2, 'Follow link: ' .. self.box.line .. (self.index == 0 and '_' or ''), w, COLORS.text)
    for i = 1, math.min(#self.follows, h - 5) do
      local f, sel = self.follows[i], i == self.index
      label(tc, 0, 3 + i, (sel and '> ' or '  ') .. f.share .. '  session ' .. f.session_id .. '  ' .. f.url, w,
        sel and COLORS.title or COLORS.text, sel and COLORS.sel or nil)
    end
    return
  end
  local r = self.reader
  label(tc, 0, 0, ' Bmux | Read along | ' .. r:headline(), w, COLORS.title, nil, { bold = true })
  label(tc, 0, h - 1, (self.back > 0 and '(' .. self.back .. ' lines below) ' or '')
    .. 'j/k scroll | Space page | G newest | q back', w, (r.status == 'ended' or r.status == 'error') and COLORS.error or COLORS.ask)
  if h < 4 then return end
  local rows, listh = r:rows(w), h - 2
  self.page = listh
  -- scrolled up, the lines on screen stay put while new ones arrive below
  if self.back > 0 and self.total and self.width == w and #rows > self.total then self.back = self.back + #rows - self.total end
  self.total, self.width = #rows, w
  self.back = math.min(self.back, math.max(0, #rows - listh))
  local first = math.max(1, #rows - listh - self.back + 1)
  for i = first, math.min(#rows, first + listh - 1) do label(tc, 0, 1 + i - first, rows[i].text, w, COLORS[rows[i].kind]) end
end

function UI:close()
  if self.closed then return end
  self.closed = true
  self.reader:close()
end

return M
