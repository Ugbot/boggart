-- tui/pasteattach.lua -- a large paste in the cTUI composer becomes a file
-- attachment chip (BMUX-219, the cTUI half of #6262).
--
-- A paste over INLINE_MAX bytes is not spliced into the composer: it is held
-- on st.attachments and drawn as a chip row above the composer
-- ("[paste-1.txt 42 KiB]"). Backspace in an empty composer drops the last
-- chip. On send the files are written under $BOGGART_HOME/attachments/tui
-- (0700, stamped safe names, never the project) and the prompt carries each
-- file's path and its text, built by lua/threadattach.lua exactly as a
-- thread prompt's attachments and the Studio composer's are. The transcript
-- and the prompt history keep the typed text and the chip names, not the
-- paste. Bmux's composer (lua/bmux/tuithreads.lua) and Studio's
-- (studio/data/core/agentview.lua) use the same 32 KiB line.
local M = {}

M.INLINE_MAX = 32768
M.HEADING = "[Attached files: pasted into the composer, stored outside the project]"

local function kib(n) return math.max(1, math.ceil(n / 1024)) .. " KiB" end
M.kib = kib

local function note(st, role, text)
  st.entries = st.entries or {}
  st.entries[#st.entries + 1] = { role = role, text = text }
  st.dirty = true
end

-- paste(st, text) -> true when the paste was taken as an attachment (or
-- refused as one); false when it is small enough to go in as text
function M.paste(st, text)
  text = text or ""
  if #text <= M.INLINE_MAX then return false end
  local A = require("threadattach")
  st.attachments = st.attachments or {}
  if #text > A.FILE_MAX then
    note(st, "error", "paste of " .. kib(#text) .. " is over the " .. kib(A.FILE_MAX)
      .. " attachment limit; not attached")
  elseif #st.attachments >= A.FILES_MAX then
    note(st, "error", "at most " .. A.FILES_MAX .. " attachments on one prompt; not attached")
  else
    st.paste_seq = (st.paste_seq or 0) + 1
    st.attachments[#st.attachments + 1] = { name = "paste-" .. st.paste_seq .. ".txt", data = text }
  end
  st.dirty = true
  return true
end

-- remove_last(st) -> the removed chip's name, or nil when there is none
function M.remove_last(st)
  local list = st.attachments
  if not list or #list == 0 then return nil end
  local a = table.remove(list)
  st.dirty = true
  return a.name
end

-- chip_text(st) -> the chip row's text, or nil with nothing attached
function M.chip_text(st)
  local list = st.attachments
  if not list or #list == 0 then return nil end
  local parts = {}
  for _, a in ipairs(list) do parts[#parts + 1] = "[" .. a.name .. " " .. kib(#a.data) .. "]" end
  return table.concat(parts, " ") .. "  (Backspace on an empty prompt removes the last)"
end

-- take(st, text) -> the prompt carrying the attachments, the line the
-- transcript and history keep | nil, why. Stores the files; the chips clear
-- once stored. With nothing attached both are `text`.
function M.take(st, text)
  local list = st.attachments or {}
  if #list == 0 then return text, text end
  if not tostring(text or ""):find("%S") then text = "See the attached paste." end
  local A = require("threadattach")
  local items = {}
  for _, a in ipairs(list) do items[#items + 1] = { name = A.safe_name(a.name), data = a.data } end
  local home = bog and bog.userdir
  if not home then return nil, "there is no data directory to keep the paste in" end
  -- these belong to no thread, so no archive purges them: age them out here
  pcall(A.prune, home .. "/attachments/tui", A.UNOWNED_KEEP_S)
  local stored, why = A.store_at(home .. "/attachments/tui", items, home .. "/attachments")
  if not stored then return nil, why end
  st.attachments = {}
  local names = {}
  for _, a in ipairs(stored) do names[#names + 1] = a.name .. " (" .. kib(a.bytes) .. ")" end
  return A.text(text, stored, nil, M.HEADING), text .. "\n[attached: " .. table.concat(names, ", ") .. "]"
end

return M
