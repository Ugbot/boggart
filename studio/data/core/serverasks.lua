-- serverasks.lua -- what an MCP server asks the person at the studio: whether
-- it may have a model call (sampling), and forms to fill in (elicitation).
--
-- lua/mcphost.lua calls M.confirm and M.elicit from whatever coroutine is
-- answering the server. Each puts its question in the queue and parks there; the
-- agent panel shows the first one, a model call as its approval bar and a form
-- as a card in the transcript, and the answer lets the coroutine go on. One
-- question is on screen at a time, whoever asked.
--
-- A server picks the moment it asks, so a question never takes the keyboard by
-- appearing: a "y" or Enter meant for the composer would answer it. It is
-- answered by clicking, or from the keyboard once "agent:answer-server" (or a
-- click on a field) has handed the keyboard over.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local widgets = require "core.widgets"
local form = require "mcpform"
local perm = require "perm"

local M = { queue = {} }
M.MAX = 32          -- questions waiting; further ones are declined
M.KEY = "ctrl+shift+y"

local function live() return core.studio and core.studio.view or nil end

-- The question is moot: its server dropped it by going away, the turn it
-- belonged to was cancelled, or nobody answered in the time any ask is given.
local function gone(ask)
  local c = ask.conn
  if c and (bog.mcphost.conns[ask.server] ~= c or not c:alive()) then return true end
  if ask.actor and not require("sched").alive(ask.actor) then return true end
  return perm.clock() >= ask.deadline
end

local function drop(ask)
  for i, a in ipairs(M.queue) do if a == ask then table.remove(M.queue, i); return end end
end

-- Park the running coroutine until ask.decision is set. false: it cannot wait
-- here, or there is nowhere to show the question.
local function wait_for(ask)
  if not coroutine.isyieldable() or not live() or #M.queue >= M.MAX then return false end
  ask.conn = bog.mcphost.conns[ask.server]
  ask.actor = require("sched").current()
  ask.deadline = perm.clock() + perm.approval_timeout()
  ask.server_ask = true
  M.queue[#M.queue + 1] = ask
  core.redraw = true
  while ask.decision == nil do
    -- here as well as in the panel's own update, which stops while it is closed
    M.sync(live())
    if ask.decision == nil then coroutine.yield("approve") end
  end
  drop(ask)
  core.redraw = true
  return true
end

function M.confirm(server, _, rec)
  rec.server = server
  return wait_for(rec) and rec.decision == "approve"
end

local function start_value(f)
  if f.kind == "choices" then
    local set = {}
    for _, v in ipairs(f.default or {}) do set[v] = true end
    return set
  elseif f.kind == "choice" or f.kind == "boolean" then return f.default end
  return form.shown(f, f.default)
end

function M.elicit(server, f)
  local ask = { server = server, form = f, values = {}, wrong = {}, at = 1, cursor = 1,
    summary = server .. " asks for input: " .. f.message }
  for _, x in ipairs(f.fields) do ask.values[x.key] = start_value(x) end
  if not wait_for(ask) then return "decline" end
  return ask.decision == "accept" and ask.content or ask.decision
end

function M.install()
  local ui = bog and bog.mcphost and bog.mcphost.ui
  if ui then ui.confirm, ui.elicit = M.confirm, M.elicit end
end

-- What the live panel shows is the first question still worth asking. The turn's own approvals come first, and the end of a turn
-- clears view.pending whoever it belonged to, so this puts it back.
function M.sync(view)
  if view ~= live() then
    if view.pending and view.pending.server_ask then view.pending = nil end
    view.server_form = nil
    return
  end
  for i = #M.queue, 1, -1 do
    local ask = M.queue[i]
    if ask.decision == nil and gone(ask) then
      ask.decision = ask.form and "cancel" or "expired"
      perm.settle(ask) -- the coroutine that would may be gone too
    end
    if ask.decision ~= nil then table.remove(M.queue, i) end
  end
  local first = M.queue[1]
  if view.pending and view.pending.server_ask and view.pending ~= first then
    view.pending = nil
    view:clear_announce()
  end
  local shown = first and first.form and first or nil
  if view.server_form ~= shown then
    if view.server_form then view:clear_announce() end
    view.server_form = shown
    -- brought into view for somebody following the conversation, not for
    -- somebody who has scrolled up to read
    if shown then shown.reveal = view.scroll.to.y >= (view.content_height or 0) - view.size.y - style.padding.y * 4 end
  end
  if first and not first.form and not view.pending then view.pending = first end
  if first and not first.announced and (shown or view.pending == first) then
    first.announced = true
    -- all of what the model would be sent, above the bar that asks about it
    if first.detail then view:push("system", first.server .. " would send the model:\n" .. first.detail) end
    view:announce_pending(first)
  end
end

-- The question on screen here, if it is a server's.
function M.current(view)
  if view.server_form then return view.server_form end
  return view.pending and view.pending.server_ask and view.pending or nil
end

-- Hand the keyboard to the question on screen, or back to the composer.
function M.toggle_keys(view)
  local ask = M.current(view)
  if not ask then return false end
  ask.keys = not ask.keys
  ask.reveal = true
  core.redraw = true
  return true
end

function M.blur(view)
  local ask = M.current(view)
  if ask then ask.keys = false end
end

local function answer(ask, decision)
  if ask.decision ~= nil then return end
  if decision == "accept" then
    local values = {}
    for _, f in ipairs(ask.form.fields) do
      local v = ask.values[f.key]
      if f.kind == "choices" then
        local list = {}
        for _, o in ipairs(f.options) do if v[o.value] then list[#list + 1] = o.value end end
        v = list
      end
      values[f.key] = v
    end
    local content, wrong = form.content(ask.form, values)
    ask.wrong = wrong or {}
    if not content then
      for i, f in ipairs(ask.form.fields) do
        if ask.wrong[f.key] then ask.at, ask.cursor, ask.keys, ask.reveal = i, 1, true, true; break end
      end
      core.redraw = true
      return
    end
    ask.content = content
  end
  ask.decision = decision
  core.redraw = true
end

local function focus(ask, i)
  local n = #ask.form.fields
  if n == 0 then return end
  ask.at, ask.cursor, ask.keys, ask.reveal = (i - 1) % n + 1, 1, true, true
  core.redraw = true
end

local function typed(f) return f and not f.options and f.kind ~= "boolean" end

local function choose(ask, f, value)
  if f.kind == "choices" then ask.values[f.key][value] = not ask.values[f.key][value] or nil
  else ask.values[f.key] = value end
  ask.wrong[f.key] = nil
  core.redraw = true
end

-- Left and right: along the choices of a list, or from one answer to the next.
local function step(ask, f, dir)
  if f.kind == "choices" then
    ask.cursor = (ask.cursor - 1 + dir) % #f.options + 1
  elseif f.kind == "choice" then
    local at = dir > 0 and 0 or 1
    for i, o in ipairs(f.options) do if o.value == ask.values[f.key] then at = i end end
    choose(ask, f, f.options[(at - 1 + dir) % #f.options + 1].value)
  else
    choose(ask, f, ask.values[f.key] ~= true)
  end
  core.redraw = true
end

local function insert(ask, f, text)
  local v = ask.values[f.key] .. text:gsub("[%c\127]+", " ")
  if utf8.len(v) and #v <= form.MAX_VALUE then ask.values[f.key] = v end
  ask.wrong[f.key] = nil
  core.redraw = true
end

-- A key while a form has the keyboard. nil: it does not have it. false: the key
-- is text, which arrives through on_text. Every other key is the form's, so
-- none of them edits the draft underneath.
function M.on_key(view, key)
  local ask = view.server_form
  if not (ask and ask.keys and ask.decision == nil) then return nil end
  local f = ask.form.fields[ask.at]
  if key == "escape" then answer(ask, "cancel")
  elseif key == "return" or key == "keypad enter" then answer(ask, "accept")
  elseif key == "tab" or key == "down" then focus(ask, ask.at + 1)
  elseif key == "shift+tab" or key == "up" then focus(ask, ask.at - 1)
  elseif not f then return true
  elseif key == "ctrl+v" or key == "cmd+v" then
    if typed(f) then insert(ask, f, ((system.get_clipboard() or ""):gsub("%s+$", ""))) end
  elseif typed(f) then
    if key == "backspace" then
      local v = ask.values[f.key]
      ask.values[f.key] = v:sub(1, (utf8.offset(v, -1) or 1) - 1)
      ask.wrong[f.key] = nil
      core.redraw = true
    elseif not key:match("^ctrl%+") and not key:match("^cmd%+") then
      return false
    end
  elseif key == "left" then step(ask, f, -1)
  elseif key == "right" then step(ask, f, 1)
  elseif key == "space" then
    if f.kind == "choices" then choose(ask, f, f.options[ask.cursor].value) else step(ask, f, 1) end
  end
  return true
end

function M.on_text(view, text)
  local ask = view.server_form
  if not (ask and ask.keys and ask.decision == nil) then return false end
  local f = ask.form.fields[ask.at]
  if typed(f) then insert(ask, f, text) end
  return true
end

local function fit(text, cols)
  if sys.cell_width(text) <= cols then return text end
  return (sys.cell_take(text, cols - 3)) .. "..."
end

-- The card: the server's name, what it says, each field, and the three ways to
-- answer. `wrap(text, colour)` -> rows of tokens is the panel's own wrapping.
-- Returns the height it took.
function M.draw(view, x, y, w, cols, font, top, bottom, wrap)
  local ask = view.server_form
  local lh = font:get_height() * config.line_height
  local voff = (lh - font:get_height()) / 2
  local pad, vpad = style.padding.x, style.padding.y
  local bh = widgets.height(font)
  local rows, h = {}, vpad * 2
  local function add(height, draw)
    rows[#rows + 1] = { h = height, draw = draw }
    h = h + height
  end
  local function say(text, colour)
    for line in (text .. "\n"):gmatch("(.-)\n") do
      for _, row in ipairs(wrap(line, colour)) do
        add(lh, function(ry)
          local tx = x
          for _, t in ipairs(row) do tx = renderer.draw_grid(font, t[2], tx, ry + voff, t[1]) end
        end)
      end
    end
  end
  local function hit(rect, label, action)
    if rect.y >= top and rect.y + rect.h <= bottom then
      rect.item = { label = "server:" .. label, action = action }
      view.hits[#view.hits + 1] = rect
    end
  end
  -- buttons that wrap, laid out once for their height and drawn later
  local function buttons(items, cursor)
    local laid, below = widgets.wrap_layout(font, items, x, 0, x + w)
    add(below + vpad / 2, function(ry)
      for i, r in ipairs(laid) do
        local it = r.item
        local rect = { x = r.x, y = ry + r.y, w = r.w, h = r.h }
        widgets.button(font, it.label, rect.x, rect.y, { w = rect.w, active = it.active,
          hover = view.mouse and view.mouse.x and widgets.inside(rect, view.mouse.x, view.mouse.y) })
        if i == cursor then renderer.draw_rect(rect.x, rect.y + rect.h - 2, rect.w, 2, style.caret or style.text) end
        hit(rect, it.id, it.action)
      end
    end)
  end

  say(ask.server .. " asks for input", style.accent)
  say(ask.form.message, style.text)
  for i, f in ipairs(ask.form.fields) do
    local here = ask.keys and ask.at == i
    add(vpad / 2, function(ry) if here then ask.top_y = ry end end)
    say(f.label .. (f.required and "" or " (optional)"), here and style.accent or style.text)
    if f.help then say(f.help, style.dim) end
    if typed(f) then
      add(lh, function(ry)
        local rect = { x = x, y = ry, w = w, h = lh }
        renderer.draw_rect(x, ry, w, lh, style.background)
        renderer.draw_rect(x, ry + lh - 1, w, 1, here and style.accent or style.divider)
        local v = ask.values[f.key]
        local over = sys.cell_width(v) - (cols - 1)
        if over > 0 then v = v:sub(#(sys.cell_take(v, over)) + 1) end
        local ex = renderer.draw_grid(font, v, x, ry + voff, style.text)
        if here then renderer.draw_rect(ex, ry, math.max(1, style.caret_width or 2), lh, style.caret or style.text) end
        hit(rect, "field:" .. f.key, function() focus(ask, i) end)
      end)
    else
      local items = {}
      local list = f.options or { { value = true, label = "Yes" }, { value = false, label = "No" } }
      for k, o in ipairs(list) do
        local on = ask.values[f.key] == o.value
        if f.kind == "choices" then on = ask.values[f.key][o.value] == true end
        items[k] = { label = fit(o.label, cols - 4), id = "choice:" .. f.key .. ":" .. k, active = on,
          action = function() focus(ask, i); ask.cursor = k; choose(ask, f, o.value) end }
      end
      buttons(items, here and f.kind == "choices" and ask.cursor or nil)
    end
    if ask.wrong[f.key] then say("This wants " .. ask.wrong[f.key] .. ".", style.error or style.accent) end
  end
  add(vpad, function() end)
  buttons({
    { label = #ask.form.fields > 0 and "Send" or "Accept", id = "accept", action = function() answer(ask, "accept") end },
    { label = "Decline", id = "decline", action = function() answer(ask, "decline") end },
    { label = "Cancel", id = "cancel", action = function() answer(ask, "cancel") end },
  })
  say(ask.keys and "Tab: next field, Enter: send, Escape: cancel, " .. M.KEY .. ": back to the message box"
    or M.KEY .. " to answer from the keyboard", style.dim)

  renderer.draw_rect(x - pad / 2, y, w + pad, h, style.selection)
  renderer.draw_rect(x - pad / 2, y, math.max(2, pad / 3), h, style.accent)
  ask.top_y, ask.card_y = nil, y
  local ry = y + vpad
  for _, r in ipairs(rows) do
    r.draw(ry)
    ry = ry + r.h
  end
  -- bring the card, or the field the keyboard just moved to, into the
  -- transcript's band: whole when it fits, else from its top
  if ask.reveal then
    ask.reveal = nil
    local from = ask.top_y or y
    local to = ask.top_y and from + lh * 4 or y + h
    if from < top or to > bottom then
      local by = (to - from > bottom - top or from < top) and from - top or to - bottom
      view.scroll.to.y = math.max(0, view.scroll.y + by)
      core.redraw = true
    end
  end
  return h
end

return M
