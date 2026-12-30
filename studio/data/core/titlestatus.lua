-- titlestatus.lua -- the Studio window title's state prefix (BMUX-223, the
-- Studio half of #6270): "Needs approval" while a turn or a thread waits on
-- a person, "Working" while one runs, nothing otherwise. The cTUI's tab title
-- (lua/tui/title.lua) says the same words.
--
-- Read when the frame redraws (core/init.lua), from state already in memory:
-- the agent panels (an open tool ask, a busy turn) and, while Studio is joined
-- to a serve, the thread rows the sidebar keeps polled (core/threadstore.lua:
-- pending approvals and questions, a running turn). Nothing here asks a server.
local M = {}

M.PREFIX = {
  approval = "Needs approval \u{00B7} ",
  working = "Working \u{00B7} ",
}

-- agent panels register themselves (weak: a closed panel drops out)
M.views = setmetatable({}, { __mode = "k" })
function M.track(view) M.views[view] = true end

local function count(n) return type(n) == "number" and n > 0 end

-- state(views, rows) -> "approval" | "working" | nil. views: agent panels
-- ({pending, busy}); rows: thread rows shaped by bmux/threadview.lua.
function M.state(views, rows)
  local working = false
  for _, v in ipairs(views or {}) do
    if type(v.pending) == "table" and v.pending.decision == nil then return "approval" end
    if v.server_form then return "approval" end -- a form an MCP server asks to have filled in
    if v.busy then working = true end
  end
  for _, r in ipairs(rows or {}) do
    if type(r) == "table" then
      if count(r.pending) or count(r.questions) then return "approval" end
      if r.turn == "running" then working = true end
    end
  end
  return working and "working" or nil
end

-- title(base, state) -> the window title
function M.title(base, state) return (M.PREFIX[state] or "") .. base end

-- current() -> the state of this Studio
function M.current()
  local views = {}
  for v in pairs(M.views) do views[#views + 1] = v end
  local rows
  local store = package.loaded["core.threadstore"]
  if store and store._client then rows = store.rows end
  return M.state(views, rows)
end

return M
