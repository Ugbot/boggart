-- inboxview.lua -- every pending approval across agents, in one Studio tab
-- (BMUX-164). The cTUI has had this inbox since e4ac329; Studio only showed
-- one agent's ask in that agent's Fleet row, so an ask from an agent nobody
-- had selected sat unseen until its deadline.
--
-- Two sources, one list, oldest first:
--   * the joined serve's inbox, GET /approvals: its thread turns, its Fleet
--     agents (structured Claude Code rows included, BMUX-334) and asks parked
--     before a restart; answered with POST /approvals/:id
--   * Studio's own swarm gate (bog.approvals, shell/agent/approval.lua): the
--     local sub-agents' parked asks, answered through the same gate the Fleet
--     row buttons use
--
-- The selected item's detail shows why it asks and the hunk it would write.
-- Allow and Deny answer one call. Always is offered only where the item
-- lists it, and asks first: on the serve it allows that tool for every
-- thread of the serve, which is wider than the call on screen. Open goes to
-- the item's thread, or its agent's Fleet row. Nothing blocks a frame: the
-- serve is read by callbacks and re-read every few seconds while the tab is
-- open, and after each decision.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local widgets = require "core.widgets"
local store = require "core.threadstore"
local TV = require "bmux.threadview"

local InboxView = View:extend()

InboxView.MAX_DETAIL = 400   -- diff rows drawn for one item; the inbox shows a hunk, not a file

function InboxView:new()
  InboxView.super.new(self)
  self.scrollable = true
  self.hits = {}
  self.serve = {}        -- the last GET /approvals answer
  self.stamp = nil       -- when it came back
  self.selected_id = nil
  self:load()
end

function InboxView:get_name()
  local n = #self:items()
  return n > 0 and ("Inbox (" .. n .. ")") or "Inbox"
end

function InboxView:note(text, bad)
  self.message = { text = store.clean(text), bad = bad }
  core.redraw = true
end

-- ---- the items -----------------------------------------------------------------
-- The local swarm gate's asks in the inbox's item shape.
function InboxView.local_items(approvals)
  local out = {}
  local ok, list = pcall(function() return approvals and approvals.list and approvals.list() or {} end)
  for _, rec in ipairs(ok and list or {}) do
    if type(rec) == "table" and rec.agent_id ~= nil and rec.decision == nil then
      out[#out + 1] = {
        id = "studio:" .. tostring(rec.agent_id), source = "studio", agent_id = rec.agent_id,
        tool = rec.name, summary = rec.summary, created = rec.ts,
        -- "always" here is the gate's own: this one sub-agent, for its life
        decisions = rec.claim and { "allow", "deny" } or { "allow", "deny", "always" }, gate = rec,
      }
    end
  end
  return out
end

-- merge(serve_items, local_items) -> one list, oldest first
function InboxView.merge(serve, locals)
  local out = {}
  for _, it in ipairs(serve or {}) do
    if type(it) == "table" and type(it.id) == "string" then out[#out + 1] = it end
  end
  for _, it in ipairs(locals or {}) do out[#out + 1] = it end
  table.sort(out, function(a, b)
    local ca, cb = tonumber(a.created) or 0, tonumber(b.created) or 0
    if ca ~= cb then return ca < cb end
    return tostring(a.id) < tostring(b.id)
  end)
  return out
end

function InboxView:items()
  return InboxView.merge(self.serve, InboxView.local_items(bog and bog.approvals))
end

function InboxView:selected_item(items)
  items = items or self:items()
  for _, it in ipairs(items) do if it.id == self.selected_id then return it end end
  return items[1]
end

-- whose ask it is, in the words the cTUI uses
function InboxView.who(item)
  -- a JSON null decodes to a sentinel table, never a name
  local function s(v) return (type(v) == "string" or type(v) == "number") and store.clean(v) or nil end
  if item.source == "studio" then return "local agent " .. (s(item.agent_id) or "?") end
  if type(item.child_thread_id) == "string" then
    return "child " .. (s(item.agent) or s(item.child_thread_id)) .. " of thread " .. (s(item.thread_id) or "?")
  end
  if type(item.thread_id) == "string" then return "thread " .. s(item.thread_id) end
  if type(item.agent_id) == "string" then return "agent " .. (s(item.agent) or s(item.agent_id)) end
  return s(item.source) or "?"
end

function InboxView.offers(item, decision)
  if type(item.decisions) ~= "table" or #item.decisions == 0 then return decision ~= "always" end
  for _, d in ipairs(item.decisions) do if d == decision then return true end end
  return false
end

-- detail_lines(item) -> { {kind, text} }: why, what the call is (its server
-- account, project, run, arguments and program), the path, then the hunk with
-- its +/- marks, cleaned of control bytes. kind: meta, file, add, del, ctx.
function InboxView.detail_lines(item)
  local out = {}
  if not item then return out end
  local function add(kind, text) out[#out + 1] = { kind, TV.clean_text(tostring(text or "")) } end
  add("meta", InboxView.who(item) .. " asks to run " .. tostring(item.tool or "?"))
  if type(item.summary) == "string" and item.summary ~= "" then add("meta", item.summary) end
  if type(item.why) == "string" and item.why ~= "" then add("meta", "why: " .. item.why) end
  if item.orphaned == true then add("meta", "parked before a restart: approving runs it once in the thread's worktree") end
  for _, text in ipairs(TV.call_lines(item)) do add("meta", text) end
  local diff = type(item.diff) == "table" and item.diff or nil
  if diff and type(diff.path) == "string" then add("file", diff.path) end
  for i, row in ipairs(diff and type(diff.hunk) == "table" and diff.hunk or {}) do
    if i > InboxView.MAX_DETAIL then add("meta", "...") break end
    local k = type(row) == "table" and tostring(row[1] or " ") or " "
    local text = type(row) == "table" and row[2] or row
    add(k == "+" and "add" or k == "-" and "del" or "ctx", (k == " " and "  " or k .. " ") .. tostring(text or ""))
  end
  return out
end

-- ---- reads and decisions -----------------------------------------------------------
function InboxView:load(after)
  local c = store.client()
  if not c then
    self.serve, self.error = {}, nil
    self:settle_link()
    if after then after() end
    return
  end
  if self.loading then self.again = true; return end
  self.loading = true
  c:inbox(function(why, value)
    self.loading = false
    self.stamp = system.get_time()
    if why then self.error = store.problem(why)
    else
      self.error = nil
      self.serve = type(value) == "table" and type(value.approvals) == "table" and value.approvals or {}
    end
    core.redraw = true
    if self.again then self.again = false; self:load() else self:settle_link() end
    if after then after(why) end
  end)
end

-- The ask a link named, once a fresh list is here: selected and scrolled to,
-- or said to be gone. A question's link opens the thread that asks.
function InboxView:settle_link()
  local id = self.wanted
  if not id then return end
  self.wanted = nil
  for _, it in ipairs(self:items()) do
    if it.id == id then self.selected_id, self.reveal = id, id; core.redraw = true; return end
  end
  local c = store.client()
  if not c then self:note("Join a bmux server (Bmux workspace) to see that ask", true); return end
  if self.error then return end
  if id:sub(1, 2) ~= "q:" then self:note("That ask no longer waits on this server", true); return end
  c:open_questions(function(why, value)
    if why then self:note("Questions: " .. store.problem(why), true); return end
    for _, q in ipairs(type(value) == "table" and type(value.questions) == "table" and value.questions or {}) do
      if q.id == id and type(q.thread_id) == "string" then require("core.threadsview").open(q.thread_id); return end
    end
    self:note("That question no longer waits on this server", true)
  end)
end

local DONE = { allow = "Allowed ", deny = "Denied ", always = "Always allowed " }

function InboxView:decide(item, decision)
  if not InboxView.offers(item, decision) then
    self:note("This approval takes: " .. table.concat(item.decisions or {}, ", "), true); return
  end
  local function done(why)
    if why then self:note("Approval refused: " .. store.problem(why), true)
    else self:note(DONE[decision] .. store.clean(item.tool or "") .. " for " .. InboxView.who(item)) end
    self:load()
  end
  if item.source == "studio" then
    local a = bog and bog.approvals
    if not (a and a.decide) then done({ message = "the local approval gate is not running" }); return end
    local ok, why = a.decide(item.agent_id, decision == "deny" and "reject" or decision == "always" and "always" or "approve")
    if ok and why then self:note("Answer sent; an approval provider decides"); self:load(); return end
    done(why and { message = why } or nil)
    return
  end
  local c = store.client()
  if not c then done({ message = "Join a bmux server (Bmux workspace) to answer its approvals" }); return end
  c:decide_inbox(item.id, decision, done)
end

-- Always widens past the call on screen, so it asks first.
function InboxView:always(item)
  local wide = item.source == "studio" and ("every call from " .. InboxView.who(item) .. " for the rest of its run")
    or ("every " .. store.clean(item.tool or "?") .. " call inside the workspace, in every thread of this serve")
  self.confirm = { text = "Allow " .. wide .. "?", yes = function() self:decide(item, "always") end }
  core.redraw = true
end

function InboxView:answer(ok)
  local c = self.confirm
  self.confirm = nil
  if ok and c and c.yes then c.yes() end
  core.redraw = true
end

-- Open: the item's thread, or its agent's Fleet row.
function InboxView:open_item(item)
  if type(item.thread_id) == "string" then
    -- a child's ask opens the child's thread when the list has it
    local child = type(item.child_thread_id) == "string" and store.find(item.child_thread_id) and item.child_thread_id
    require("core.threadsview").open(child or item.thread_id)
    return true
  end
  if item.agent_id ~= nil then
    local SV = require("core.swarmview")
    local v = SV.open()
    for _, rec in ipairs(v:records()) do
      if rec.remote_id == item.agent_id or rec.id == item.agent_id then v.selected = rec.id; core.redraw = true; return true end
    end
  end
  self:note("That approval has no thread or agent row to open", true)
  return false
end

function InboxView:update()
  store.tick()
  -- asks come and go with the turns: re-read while the tab is open
  if not self.loading and (self.stamp == nil or system.get_time() - self.stamp > store.POLL) then self:load() end
  InboxView.super.update(self)
end

-- ---- drawing ----------------------------------------------------------------
local KIND_COLOR = { add = "good", del = "error", file = "accent", meta = "dim", ctx = "text" }

function InboxView:draw()
  self:draw_background(style.background)
  self.hits = {}
  local font, code = style.font, style.code_font
  local lh = code:get_height() * config.line_height
  local pad, vpad = style.padding.x, style.padding.y
  local _, oy = self:get_content_offset()
  local x0 = self.position.x + pad
  local right = self.position.x + self.size.x - pad
  local y = self.position.y + vpad
  local function push(hits) for _, h in ipairs(hits) do self.hits[#self.hits + 1] = h end end

  local items = self:items()
  local sel = self:selected_item(items)
  self.selected_id = sel and sel.id or nil
  local hits, bottom = widgets.wrap_row(font, {
    { label = "Refresh", action = function() self:load() end },
  }, x0, y, self.mouse, right)
  push(hits)
  common.draw_text(font, style.dim, #items == 1 and "1 pending" or (#items .. " pending"), "right", x0, y, right - x0, bottom - y)
  y = bottom + vpad

  if self.confirm then
    renderer.draw_rect(self.position.x, y, self.size.x, lh * 2 + vpad * 2, style.background2)
    common.draw_text(font, style.warn or style.accent, self.confirm.text, "left", x0, y + vpad / 2, right - x0, lh)
    push(widgets.row(font, {
      { label = "Yes", tone = style.error, action = function() self:answer(true) end },
      { label = "No", action = function() self:answer(false) end } }, x0, y + lh + vpad / 2, self.mouse, right))
    y = y + lh * 2 + vpad * 2.5
  end
  if self.message then
    common.draw_text(font, self.message.bad and style.error or style.dim, self.message.text, "left", x0, y, right - x0, lh)
    y = y + lh
  end
  if self.error then
    common.draw_text(font, style.error, "Inbox: " .. self.error, "left", x0, y, right - x0, lh); y = y + lh
  end
  renderer.draw_rect(self.position.x, y, self.size.x, 1, style.divider)
  y = y + vpad
  local head = y - self.position.y
  self.content_top = y

  core.push_clip_rect(self.position.x, y, self.size.x, math.max(0, self.position.y + self.size.y - y))
  local ry = oy + head
  if #items == 0 then
    common.draw_text(code, style.dim, store.client() and "Nothing needs you." or
      "Nothing needs you here. Join a bmux server (Bmux workspace) to see its approvals too.", "left", x0, ry, right - x0, lh)
    ry = ry + lh
  end
  local bh = widgets.height(font)
  for _, it in ipairs(items) do
    local item = it
    local buttons = {
      { label = "Allow", ask = item.id, action = function() self:decide(item, "allow") end },
      { label = "Deny", ask = item.id, tone = style.error, action = function() self:decide(item, "deny") end },
    }
    if InboxView.offers(item, "always") then
      buttons[#buttons + 1] = { label = "Always", ask = item.id, action = function() self:always(item) end }
    end
    buttons[#buttons + 1] = { label = "Open", ask = item.id, action = function() self:open_item(item) end }
    local bw = 0
    for _, b in ipairs(buttons) do bw = bw + widgets.width(font, b.label) end
    bw = bw + style.padding.x * #buttons
    local is_sel = sel and item.id == sel.id
    if is_sel then renderer.draw_rect(x0, ry, right - x0, bh, style.selection) end
    if self.reveal == item.id then
      self.reveal = nil
      if ry + bh > self.position.y + self.size.y or ry < y then self.scroll.to.y = math.max(0, ry - oy - head) end
    end
    local text = ("[" .. tostring(item.source or "?") .. "] " .. tostring(item.tool or "?") .. " "
      .. tostring(item.summary or "") .. "  " .. InboxView.who(item)):gsub("%s+", " ")
    common.draw_text(code, style.text, TV.clean_text(text), "left", x0, ry, math.max(0, right - x0 - bw), bh)
    if ry + bh > y then
      local id = item.id
      self.hits[#self.hits + 1] = { x = x0, y = ry, w = math.max(0, right - x0 - bw), h = bh,
        item = { label = "item", ask = id, action = function() self.selected_id = id; core.redraw = true end } }
      push(widgets.row(font, buttons, right - bw, ry, self.mouse, right))
    end
    ry = ry + bh + vpad / 2
  end

  -- the selected item's detail: why, and the hunk it would write
  self.detail_shown = InboxView.detail_lines(sel)
  if sel then
    renderer.draw_rect(x0, ry, right - x0, 1, style.divider)
    ry = ry + vpad
    for _, l in ipairs(self.detail_shown) do
      common.draw_text(code, style[KIND_COLOR[l[1]] or "text"] or style.text, l[2], "left", x0, ry, right - x0, lh)
      ry = ry + lh
    end
  end
  core.pop_clip_rect()
  self.scroll_h = ry - oy + vpad
end

function InboxView:get_scrollable_size() return self.scroll_h or self.size.y end

function InboxView:on_mouse_moved(x, y, dx, dy)
  InboxView.super.on_mouse_moved(self, x, y, dx, dy)
  self.mouse = { x = x, y = y }
  core.redraw = true
end

function InboxView:on_mouse_pressed(button, x, y, clicks)
  if InboxView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  core.set_active_view(self)
  local item = widgets.hit(self.hits, x, y)
  if item and item.action then item.action() end
  core.redraw = true
  return true
end

-- the singleton, opened as a tab like Threads
function InboxView.open()
  local v = InboxView.instance
  if v then
    local node = core.root_view.root_node:get_node_for_view(v)
    if node then node:set_active_view(v) else core.root_view:get_primary_node():add_view(v) end
  else
    v = InboxView()
    InboxView.instance = v
    core.root_view:get_primary_node():add_view(v)
  end
  core.set_active_view(v)
  v:load()
  return v
end

-- open_link("bmux://inbox/<id>"): the Inbox, on that item. Following a link
-- never answers one (lua/inboxlink.lua).
function InboxView.open_link(text)
  local link, why = require("inboxlink").parse(text)
  if not link then core.error("%s", why); return nil end
  local v = InboxView.instance or InboxView.open()
  v.wanted = link.id
  return InboxView.open()
end

function InboxView:try_close(do_close)
  if InboxView.instance == self then InboxView.instance = nil end
  return InboxView.super.try_close(self, do_close)
end

local command = require "core.command"
command.add(nil, {
  ["inbox:open"] = function() InboxView.open() end,
})

return InboxView
