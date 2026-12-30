-- readalongview.lua -- a session someone shared, in a Studio tab (BTEAM-32):
-- what was said, then the turn as it is written. Read-only.
--
-- "Team: Read Along" asks for the #follow link, or a share this machine
-- already follows (suggested as you type). The connection and the text are
-- lua/readalong.lua's, the same as bmux's Ctrl-B F pane; closing the tab ends
-- the stream.
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local Read = require "readalong"

local ReadAlongView = View:extend()

function ReadAlongView:new(target)
  ReadAlongView.super.new(self)
  self.scrollable = true
  self.reader = Read.new { on_change = function() core.redraw = true end }
  self.reader:open(target)
end

function ReadAlongView:get_name()
  local t = self.reader.title
  return "Read along" .. (t and t ~= "" and (": " .. t:sub(1, 40)) or "")
end

function ReadAlongView:line_height() return style.code_font:get_height() * config.line_height end

function ReadAlongView:rows()
  local cell = style.code_font:get_width("m")
  return self.reader:rows((self.size.x - style.padding.x * 2) / cell)
end

function ReadAlongView:get_scrollable_size()
  return (#self:rows() + 1) * self:line_height() + style.padding.y * 2
end

function ReadAlongView:update()
  -- at the bottom it stays at the bottom, as the text grows
  local most = math.max(0, self:get_scrollable_size() - self.size.y)
  if self.most and self.scroll.to.y >= self.most - 1 then self.scroll.to.y = most end
  self.most = most
  ReadAlongView.super.update(self)
end

local COLOR = { user = "accent", assistant = "good", dim = "dim", live = "dim", text = "text" }

function ReadAlongView:draw()
  self:draw_background(style.background)
  local code, lh = style.code_font, self:line_height()
  local x = self.position.x + style.padding.x
  local w = self.size.x - style.padding.x * 2
  local _, oy = self:get_content_offset()
  local y0 = oy + style.padding.y
  local bad = self.reader.status == "ended" or self.reader.status == "error"
  common.draw_text(style.font, bad and style.error or style.dim, self.reader:headline(), "left", x, y0, w, lh)
  local rows = self:rows()
  -- only what is on screen
  local first = math.max(1, math.floor((self.position.y - y0) / lh))
  local last = math.min(#rows, first + math.ceil(self.size.y / lh) + 1)
  for i = first, last do
    local r = rows[i]
    common.draw_text(code, style[COLOR[r.kind] or "text"] or style.text, r.text, "left", x, y0 + i * lh, w, lh)
  end
end

function ReadAlongView:try_close(do_close)
  self.reader:close()
  return ReadAlongView.super.try_close(self, do_close)
end

function ReadAlongView.open(target)
  local v = ReadAlongView(target)
  core.root_view:get_primary_node():add_view(v)
  core.set_active_view(v)
  return v
end

command.add(nil, {
  ["team:read-along"] = function()
    core.command_view:enter("Follow link, or a share", function(text, item)
      local target = item and item.share or text
      if target:find("%S") then ReadAlongView.open(target) end
    end, function(text)
      local out = {}
      for _, f in ipairs(Read.follows()) do
        if f.share:find(text, 1, true) then out[#out + 1] = { text = f.share, info = "session " .. f.session_id .. "  " .. f.url, share = f.share } end
      end
      return out
    end)
  end,
})

return ReadAlongView
