-- workerview.lua -- one worker in its own pane (BSTUD-98).
--
-- Fleet's detail pane shows one agent at a time, chosen by the roster
-- selection, so watching two workers means flicking between rows. A worker
-- pane pins one worker: its status and its live transcript, beside the
-- roster, for as long as the worker runs. When the worker ends the pane
-- closes itself; the finished record stays inspectable in Fleet's bounded
-- history, which is where a transcript after the fact belongs.
--
-- It reads the same records Fleet does (core.fleetagents' registry), so a
-- pane and the roster cannot disagree about a worker. Two kinds of record:
--
--   internal  a sub-agent of this window's own scheduler. lua/swarmfeed.lua
--             streams what it says into rec.lines, which the pane shows.
--   external  a worker of a Boggart TUI in a BMUX pane. Its transcript lives in
--             that process; the control channel reports only state and
--             activity, so the pane keeps a timeline of those, not text it
--             does not have.
--
-- Records are looked up by id on every update and never held across a
-- generation: a stale reference would keep showing a worker that was
-- replaced, which is the one thing a pinned pane must not do.
local core = require "core"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local feed = require "swarmfeed"

local WorkerView = View:extend()

local LOG_LINES = 400
local ended_external = { exited = true, failed = true, stopped = true }

local function registry() return require("core.fleetagents").registry end

function WorkerView:new(id)
  WorkerView.super.new(self)
  self.worker_id = id
  self.scrollable = true
  self.back = 0          -- lines scrolled back from the tail
  self.timeline = {}     -- external: state/activity transitions, oldest first
  local rec = registry():get(id)
  self.generation = rec and rec.generation
  self.label = rec and (rec.name or rec.kind) or tostring(id)
end

function WorkerView:get_name()
  local s = self:status()
  return "Worker " .. tostring(self.label) .. (s and not s.ended and " *" or "")
end

-- The record this pane follows, or nil once it is gone or replaced.
function WorkerView:record()
  local rec = registry():get(self.worker_id)
  if not rec then return nil end
  if self.generation and rec.generation ~= self.generation then return nil end
  return rec
end

-- One summary both draw and update read, so the closing decision and what
-- the person last saw come from the same facts.
function WorkerView:status(rec)
  rec = rec or self:record()
  if not rec then return { ended = true, state = "gone" } end
  if rec.fleet_origin == "external" then
    return { ended = ended_external[rec.state] or rec.retired == true,
             state = rec.state, external = true }
  end
  local fleet = package.loaded["core.swarmview"]
  local current = fleet and fleet.current and fleet.current()
  local word = current and current:state_of(rec) or feed.status_word(rec)
  -- An internal worker has ended when the scheduler has dropped its actor
  -- after having run it. feed.observe records exactly that (t_end).
  return { ended = rec.seen_sched == true and not rec.sched, state = word }
end

function WorkerView:note_transition(rec)
  local line = "[" .. tostring(rec.state) .. "] " .. tostring(rec.activity or "")
  if rec.error then line = line .. " (" .. tostring(rec.error) .. ")" end
  if line ~= self.timeline[#self.timeline] then
    self.timeline[#self.timeline + 1] = line
    while #self.timeline > LOG_LINES do table.remove(self.timeline, 1) end
  end
end

function WorkerView:lines(rec)
  if not rec then return {} end
  if rec.fleet_origin == "external" then return self.timeline end
  local out = {}
  for _, l in ipairs(rec.lines or {}) do out[#out + 1] = l end
  if rec.partial and rec.partial ~= "" then out[#out + 1] = rec.partial end
  return out
end

function WorkerView:close()
  if self.closed then return end
  local tree = core.root_view.root_node
  local node = tree:get_node_for_view(self)
  -- A pane in a stashed workspace is not in the live tree; it closes the next
  -- time that workspace is entered and this update runs again.
  if not node then return end
  self.closed = true
  node:close_view(self, tree)
  core.redraw = true
end

function WorkerView:update()
  local rec = self:record()
  -- Internal records are only refreshed by whoever calls feed.observe; Fleet
  -- does, but only while its view is in the live tree. The pane must see its
  -- own worker end with Fleet on another workspace, so it observes too. The
  -- store half is already limited to once a wall second inside observe.
  if rec and rec.fleet_origin ~= "external" then pcall(feed.observe, os.time()) end
  if rec and rec.fleet_origin == "external" then self:note_transition(rec) end
  local s = self:status(rec)
  if s.ended then
    -- Not here: this runs inside Node:update's walk of the tree, and closing
    -- consumes the node being walked.
    if not self.closing then
      self.closing = true
      core.root_view:defer_update(function() self.closing = nil; self:close() end)
    end
    return
  end
  local n = #self:lines(rec)
  if n ~= self.seen_lines then self.seen_lines = n; core.redraw = true end
  WorkerView.super.update(self)
end

function WorkerView:on_mouse_wheel(y)
  self.back = math.max(0, self.back + (y > 0 and 3 or -3))
  core.redraw = true
  return true
end

function WorkerView:header(rec, s)
  local out = {}
  if rec.fleet_origin == "external" then
    out[1] = string.format("%s  %s  %s", tostring(rec.name), tostring(rec.provider), tostring(s.state))
    out[2] = "session: " .. tostring(rec.session_id or "?") .. "  model: " .. tostring(rec.model or "?")
    local owner = rec.parent and registry():get(rec.parent)
    out[3] = "owning TUI: " .. tostring(owner and owner.short_id or rec.parent or "?")
      .. "  (transcript stays in that pane; this is its state timeline)"
  else
    out[1] = string.format("AGENT %s  %s  %s", tostring(rec.id), tostring(rec.kind or "agent"), tostring(s.state))
    out[2] = string.format("model: %s  %s out  %d tool call%s%s", tostring(rec.model or "?"),
      feed.human(rec.bytes or 0), rec.tools or 0, (rec.tools or 0) == 1 and "" or "s",
      rec.parent and ("  parent " .. tostring(rec.parent)) or "")
  end
  return out
end

-- The text the pane shows, as rows of at most `cols` cells: header, then the
-- transcript tail, `back` lines up from the end. Kept apart from draw so a
-- test reads what the person sees without scraping pixels.
function WorkerView:visible_rows(cols, rows)
  local rec = self:record()
  if not rec then return {} end
  local s = self:status(rec)
  local okf, fleet = pcall(require, "core.swarmview")
  if okf then s.state = fleet.state_word(s.state) end
  local out = {}
  for _, l in ipairs(self:header(rec, s)) do out[#out + 1] = { text = feed.clip(l, cols), header = true } end
  local body = math.max(1, rows - #out)
  local src = self:lines(rec)
  local wrapped = {}
  for _, line in ipairs(feed.tail(src, (body + self.back) * 2 + 4)) do
    for _, piece in ipairs(feed.wrap(line, cols)) do wrapped[#wrapped + 1] = piece end
  end
  if #wrapped == 0 then wrapped = { "(nothing yet)" } end
  local back = math.min(self.back, math.max(0, #wrapped - body))
  self.back = back
  local last = #wrapped - back
  for i = math.max(1, last - body + 1), last do out[#out + 1] = { text = wrapped[i] } end
  return out
end

function WorkerView:draw()
  self:draw_background(style.background)
  local font = style.code_font
  local lh = font:get_height() * config.line_height
  local voff = (lh - font:get_height()) / 2
  local charw = font:get_width("0")
  local x, y = self.position.x + style.padding.x, self.position.y + style.padding.y
  local cols = math.max(10, math.floor((self.size.x - style.padding.x * 2) / charw))
  local rows = math.max(2, math.floor((self.size.y - style.padding.y * 2) / lh))
  for i, row in ipairs(self:visible_rows(cols, rows)) do
    local colour = style.text
    if row.header then colour = i == 1 and style.accent or style.dim
    elseif row.text:sub(1, 2) == "> " then colour = style.keyword
    elseif row.text:sub(1, 2) == "* " then colour = style.dim end
    renderer.draw_text(font, row.text, x, y + voff, colour)
    y = y + lh
  end
end

-- Every worker pane in the live tree, by worker id.
local function open_panes()
  local out = {}
  for _, leaf in ipairs(core.root_view.root_node:get_leaves()) do
    for _, v in ipairs(leaf.views) do
      if v:is(WorkerView) and not v.closed then out[v.worker_id] = v end
    end
  end
  return out
end
WorkerView.open_panes = open_panes

-- Can `rec` have a pane? Only a worker that is still running: an ended one
-- would close again on its first update.
function WorkerView.can_open(rec)
  if not rec then return false end
  if rec.fleet_origin == "external" then return rec.worker == true and not WorkerView.status({}, rec).ended end
  return not WorkerView.status({}, rec).ended
end

-- Open (or focus) the pane for worker `id`. The first pane splits beside the
-- view the person is in -- Fleet, usually -- and later ones stack under the
-- newest worker pane, so several workers read as one column beside the roster
-- instead of halving the roster again each time. The keyboard stays where it
-- was: the pane is for watching, and Fleet's keys act on its selection.
function WorkerView.open(id)
  local rec = registry():get(id)
  if not WorkerView.can_open(rec) then return nil, "not a running worker" end
  local existing = open_panes()[id]
  local tree = core.root_view.root_node
  if existing then
    tree:get_node_for_view(existing):set_active_view(existing)
    return existing
  end
  local prev = core.active_view
  local view = WorkerView(id)
  local last = WorkerView.last_opened
  local base = last and not last.closed and tree:get_node_for_view(last)
  if base then
    base:split("down", view)
  else
    base = prev and tree:get_node_for_view(prev) or core.root_view:get_active_node()
    if not base or base.locked then base = core.root_view:get_primary_node() end
    base:split("right", view)
  end
  WorkerView.last_opened = view
  if prev and tree:get_node_for_view(prev) then core.set_active_view(prev) end
  pcall(function() tree:update_layout() end)
  core.redraw = true
  return view
end

return WorkerView
