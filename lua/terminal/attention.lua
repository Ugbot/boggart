-- Per-pane attention for terminal panes (BMUX-42): which panes rang a bell or
-- posted an OSC 9/777 notification while the person was looking elsewhere,
-- as a list of notifications with read/unread state. Studio draws it as a
-- ring on the pane, a highlighted tab and a notification panel.
--
-- Pure state, no UI: a pane is any value the caller uses to name it, held
-- weakly so a closed pane's notifications drop out on their own.
local M = {}
local A = {}; A.__index = A

-- new{limit=, clock=} -> attention. limit caps the kept history (oldest go
-- first); clock returns seconds and is injectable for tests.
function M.new(opts)
  opts = opts or {}
  return setmetatable({ items = {}, seq = 0, limit = opts.limit or 200, clock = opts.clock or os.time }, A)
end

local function live(item) return item.ref.pane ~= nil end

-- raise(pane, {kind='bell'|'notification', title=, body=}) -> the new item
function A:raise(pane, fields)
  assert(pane ~= nil, 'attention needs a pane')
  fields = fields or {}
  self.seq = self.seq + 1
  local item = { id = self.seq, kind = fields.kind or 'bell', title = fields.title, body = fields.body,
    at = self.clock(), read = false, ref = setmetatable({ pane = pane }, { __mode = 'v' }) }
  self.items[#self.items + 1] = item
  while #self.items > self.limit do table.remove(self.items, 1) end
  return item
end

function A:pane(item) return item and item.ref.pane end

-- list() -> notifications of panes still open, newest first
function A:list()
  local out, kept = {}, {}
  for _, item in ipairs(self.items) do if live(item) then kept[#kept + 1] = item end end
  self.items = kept
  for i = #kept, 1, -1 do out[#out + 1] = kept[i] end
  return out
end

-- unread(pane) -> count of unread notifications for pane, or for all panes
function A:unread(pane)
  local n = 0
  for _, item in ipairs(self.items) do
    if not item.read and live(item) and (pane == nil or item.ref.pane == pane) then n = n + 1 end
  end
  return n
end

-- mark_read(pane) -> how many items it marked; the person looked at the pane
function A:mark_read(pane)
  local n = 0
  for _, item in ipairs(self.items) do
    if not item.read and item.ref.pane == pane then item.read = true; n = n + 1 end
  end
  return n
end

function A:mark_all_read()
  local n = 0
  for _, item in ipairs(self.items) do if not item.read then item.read = true; n = n + 1 end end
  return n
end

-- toggle(id) -> the item's new read state, or nil for an unknown id
function A:toggle(id)
  for _, item in ipairs(self.items) do
    if item.id == id then item.read = not item.read; return item.read end
  end
end

-- latest_unread() -> the newest unread item whose pane is still open
function A:latest_unread()
  for i = #self.items, 1, -1 do
    local item = self.items[i]
    if not item.read and live(item) then return item end
  end
end

return M
