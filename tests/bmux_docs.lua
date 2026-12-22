-- tests/bmux_docs.lua -- the bmux docs neither call landed work "remaining"
-- nor hide the limits that are really there (BMUX-114).
--
-- The terminal and bmux docs were written slice by slice, each ending with
-- "X remains BMUX-N". When BMUX-N landed nobody went back, so readers were told
-- the cTUI, attachments and restore did not exist. The opposite drift hurt too:
-- real limits (attributes the cTUI cannot draw, inline images that stop at the
-- local pane) were written nowhere. This suite checks both directions, and
-- every limit claim is paired with the code fact that makes it true, so the
-- check fails if either the doc or the code moves.
--
-- Run from the source root: boggart --eval tests/bmux_docs.lua
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

assert(read("CMakeLists.txt"), "run from the source root")

-- Tickets that have landed (tracker status done). Docs may cite them as the
-- origin of a feature; they may not say the work is still to come. Keep this
-- list to closed tickets only: an open ticket can rightly be "remaining".
local DONE = {}
for _, n in ipairs({ 4, 9, 10, 13, 14, 15, 16, 17, 18, 19, 20, 21, 24, 26, 27,
  30, 31, 32, 33, 34, 35, 40, 46, 47, 53, 54, 179, 320, 321, 322, 323 }) do
  DONE[n] = true
end
for n = 60, 113 do DONE[n] = true end

-- Words that put the cited ticket's work in the future.
local FUTURE = { "remain", "pending", "still open", "keep bmux", "follow in",
  "belongs to bmux", "not yet", "later work", "subsequent work", "future" }

-- Top-level docs only: docs/benchmarks, docs/handoffs and the plans under
-- docs/superpowers are dated records and are allowed to describe their day.
local files = { "README.md" }
for _, name in ipairs(sys.listdir("docs") or {}) do
  if name:match("%.md$") then files[#files + 1] = "docs/" .. name end
end
ok(#files > 20, "the docs were found (" .. #files .. " files)")

-- Split a doc into sentences, joining wrapped lines, so a claim broken across
-- a line ("... remains\nBMUX-21.") is still one sentence. Fenced code is left
-- out: it is commands, not claims.
local function sentences(text)
  local out, para = {}, {}
  local fenced = false
  local function flush()
    local p = table.concat(para, " ")
    para = {}
    for s in (p .. " "):gmatch("(.-[%.;:!?])%s") do out[#out + 1] = s end
    local tail = p:match("[%.;:!?]%s+([^%.;:!?]+)$") or (not p:find("[%.;:!?]") and p)
    if tail and tail ~= "" then out[#out + 1] = tail end
  end
  for line in (text .. "\n"):gmatch("(.-)\n") do
    if line:match("^%s*```") then fenced = not fenced; flush()
    elseif fenced then -- skip
    elseif line:match("^%s*$") or line:match("^#") or line:match("^%s*|") then
      flush()
      if line:match("^%s*|") then out[#out + 1] = line end
    else para[#para + 1] = line end
  end
  flush()
  return out
end

local stale = 0
for _, path in ipairs(files) do
  for _, s in ipairs(sentences(read(path) or "")) do
    local lower = s:lower()
    for n in s:gmatch("BMUX%-(%d+)") do
      if DONE[tonumber(n)] then
        for _, w in ipairs(FUTURE) do
          if lower:find(w, 1, true) then
            stale = stale + 1
            ok(false, path .. " calls landed BMUX-" .. n .. " '" .. w .. "': " .. s)
            break
          end
        end
      end
    end
  end
end
ok(stale == 0, "no doc puts a landed bmux ticket in the future")

-- The audit's exact phrases (criterion: grep returns nothing).
for _, path in ipairs(files) do
  local text = read(path) or ""
  ok(not text:find("remains? BMUX%-3[1-5]"), path .. " has no 'remain(s) BMUX-31..35'")
  ok(not text:find("required by BMUX%-31", 1), path .. " has no 'required by BMUX-31'")
end

---------------------------------------------------------------------------
-- Limits that are real, each tied to the code that makes it so.
---------------------------------------------------------------------------
local ctui = read("docs/bmux-ctui.md") or ""
local termctl = read("src/termctl.h") or ""
local canvas = read("lua/bmux/canvas.lua") or ""
local sgr = read("src/bterm_sgr.c") or ""

-- The grid keeps overline, blink and styled/coloured underlines, but termctl's
-- cell has six attribute bits and the canvas maps every underline style to the
-- one plain bit, so a cTUI pane cannot draw them.
ok(sgr:find("LP_OVERLINE", 1, true) and sgr:find("LP_BLINK", 1, true),
  "code: the terminal core keeps overline and blink")
ok(not termctl:find("TC_OVERLINE", 1, true) and not termctl:find("TC_BLINK", 1, true),
  "code: termctl has no overline or blink attribute")
ok(canvas:find("UNDERLINE_MASK~=0 then attr=attr|4", 1, true),
  "code: the cTUI canvas folds every underline style into one plain underline")
for _, word in ipairs({ "overline", "blink", "curly", "underline colour" }) do
  ok(ctui:lower():find(word, 1, true), "bmux-ctui.md names the dropped attribute: " .. word)
end

-- Inline images (kitty, sixel, iTerm2) reach Studio panes, attached ones too
-- (BMUX-330: the attachment stream carries them); the cTUI canvas has no
-- image path.
local tview = read("studio/data/core/terminalview.lua") or ""
ok(tview:find("if not t or not t.images then return end", 1, true)
  and not tview:find("if self.remote or not t or not t.images", 1, true),
  "code: Studio draws images on an attached (remote) pane too")
ok(not canvas:find("images", 1, true), "code: the cTUI canvas never reads images")
ok(ctui:find("Inline images", 1, true) and ctui:lower():find("not drawn", 1, true),
  "bmux-ctui.md says inline images are not drawn in the cTUI")
local image = read("docs/bmux-terminal-image.md") or ""
ok(image:lower():find("not inline graphics", 1, true),
  "bmux-terminal-image.md says its 'image' is a cell replica, not inline graphics")
local core = read("docs/terminal-core.md") or ""
ok(core:find("Attached panes get images over the attachment stream", 1, true),
  "terminal-core.md says attached panes get images")

-- Manual agents: both Studio panes and server panes get the pane context.
local manual = read("docs/bmux-manual-agents.md") or ""
ok(read("lua/bmux/panes.lua") and manual:find("## In a server pane", 1, true),
  "bmux-manual-agents.md documents server panes, which lua/bmux/panes.lua serves")

-- ssh and agent teams are built and documented with their limits.
local readme = read("README.md") or ""
ok(readme:find("docs/bmux-ssh.md", 1, true) and read("docs/bmux-ssh.md"),
  "README links the ssh workspace doc")
-- the team panel streams the worker's transcript tail (BMUX-57): the doc
-- says so and the TUI side that sends it exists
ok(ctui:find("then the end of its\ntranscript", 1, true) and (read("lua/tui/fleetworkers.lua") or ""):find("function M.tail", 1, true),
  "bmux-ctui.md describes the agent-team transcript tail, which lua/tui/fleetworkers.lua sends")

io.write(string.format("bmux_docs: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
