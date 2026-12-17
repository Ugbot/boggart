-- tui/title.lua -- the cTUI's window/tab title (BMUX-223): prefixed with the
-- state a person would switch tabs for, "Needs approval" while a tool call
-- waits on them and "Working" while a turn runs. Pure; tui.lua sets it with
-- tc.title only when it changes.
local M = {}

M.BASE = "boggart"

-- text(st) -> the title for the cTUI state st ({pending, running, coord})
function M.text(st)
  st = type(st) == "table" and st or {}
  local base = M.BASE
  local sess = st.coord and st.coord.session
  local name = type(sess) == "table" and type(sess.title) == "string" and sess.title or nil
  if name and name ~= "" then base = base .. " - " .. name:gsub("[%z\1-\31\127]", " "):sub(1, 80) end
  if type(st.pending) == "table" and st.pending.decision == nil then return "Needs approval \u{00B7} " .. base end
  if st.running then return "Working \u{00B7} " .. base end
  return base
end

return M
