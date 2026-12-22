-- tests/termtheme.lua -- terminal light/dark detection and palette adaptation
-- (lua/termtheme.lua, docs/tui-quality.md 10.4), the --plain switch (10.7)
-- and composer brace matching (8.7). BMUX-327.
-- Run with `./boggart --eval tests/termtheme.lua`.
local termtheme = require("termtheme")
local util = require("util")

local fails = 0
local function check(ok, msg)
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function env(t) return function(k) return t[k] end end

-- ---- detection ---------------------------------------------------------------
check(termtheme.background(env{}) == "dark", "no hint: dark, what the palettes were written for")
check(termtheme.background(env{ COLORFGBG = "15;0" }) == "dark", "COLORFGBG bg 0 is dark")
check(termtheme.background(env{ COLORFGBG = "0;15" }) == "light", "COLORFGBG bg 15 is light")
check(termtheme.background(env{ COLORFGBG = "0;7" }) == "light", "COLORFGBG bg 7 is light")
check(termtheme.background(env{ COLORFGBG = "7;8" }) == "dark", "COLORFGBG bg 8 (dark grey) is dark")
check(termtheme.background(env{ COLORFGBG = "0;default;15" }) == "light", "rxvt's three-field form")
check(termtheme.background(env{ COLORFGBG = "junk" }) == "dark", "an unreadable COLORFGBG is ignored")
local bg, src = termtheme.background(env{ COLORFGBG = "0;15", BOGGART_BACKGROUND = "dark" })
check(bg == "dark" and src == "BOGGART_BACKGROUND", "the override beats COLORFGBG")
check(termtheme.background(env{ BOGGART_BACKGROUND = "LIGHT" }) == "light", "override is case-blind")
termtheme.set_background("light")
check(termtheme.background(env{ BOGGART_BACKGROUND = "dark" }) == "light", "set_background beats the environment")
termtheme.set_background(nil)

-- ---- adaptation ----------------------------------------------------------------
local PAL = { text = "97979c", accent = "e1e1e6", warn = "ffa94d", link = "93ddfa",
              dim = "525257", band = "252529" }
local ROLES = { dim = "dim", band = "bg" }
local dark = termtheme.adapt(PAL, ROLES, "dark")
for k, v in pairs(PAL) do check(dark[k] == v, "dark leaves " .. k .. " alone") end
local light = termtheme.adapt(PAL, ROLES, "light")
for _, k in ipairs({ "text", "accent", "warn", "link" }) do
  local c = termtheme.contrast(light[k], "ffffff")
  check(c >= termtheme.MIN_CONTRAST, k .. " is legible on white (" .. string.format("%.2f", c) .. ")")
  check(termtheme.contrast(PAL[k], "ffffff") < termtheme.MIN_CONTRAST,
    k .. " was not legible on white before (so the test means something)")
end
check(termtheme.contrast(light.dim, "ffffff") >= termtheme.DIM_CONTRAST, "dim reaches the dim floor")
check(light.band == "dadad6", "a dark band inverts to a light one: " .. light.band)
check(termtheme.fg_for_light("101010") == "101010", "an already dark colour is unchanged")

-- termrender's palette follows the background it loads under.
local function load_termrender()
  package.loaded.termrender = nil
  return require("termrender")
end
local function hexes_in(lines)
  local seen = {}
  for _, ln in ipairs(lines) do
    for _, r in ipairs(ln) do if r.fg then seen[#seen + 1] = r.fg end end
  end
  return seen
end
local entry = { role = "assistant", text = "# Title\n\nsome `code` and a [link](http://x)" }
termtheme.set_background("light")
local tr = load_termrender()
local worst = math.huge
for _, hex in ipairs(hexes_in(tr.runs(entry, { width = 60 }))) do
  worst = math.min(worst, termtheme.contrast(hex, "ffffff"))
end
check(worst >= termtheme.DIM_CONTRAST, "termrender on light: every fg readable on white ("
  .. string.format("%.2f", worst) .. ")")
termtheme.set_background(nil)
tr = load_termrender()
local saw_accent = false
for _, hex in ipairs(hexes_in(tr.runs(entry, { width = 60 }))) do
  if hex == "e1e1e6" then saw_accent = true end
end
check(saw_accent, "termrender on dark keeps the studio accent")

-- ---- --plain -------------------------------------------------------------------
check(util.plain(env{}) == false, "plain is off by default")
check(util.plain(env{ BOGGART_PLAIN = "1" }) == true, "BOGGART_PLAIN=1 turns it on")
check(util.plain(env{ BOGGART_PLAIN = "0" }) == false, "BOGGART_PLAIN=0 does not")

-- The real flag, end to end: a child boggart run with --plain sees NO_COLOR
-- and BOGGART_PLAIN, and --no-color only NO_COLOR. ctest runs suites from the
-- source root, where the build puts the binary.
local S = os.tmpname()
local f = io.open(S, "w")
f:write('io.write(tostring(os.getenv("NO_COLOR")), " ", tostring(os.getenv("BOGGART_PLAIN")), "\\n")\n')
f:close()
local function run(flag)
  local p = io.popen("env -u NO_COLOR -u BOGGART_PLAIN ./boggart " .. flag .. " --eval " .. S .. " 2>/dev/null")
  local out = p:read("a"); p:close()
  return (out:match("([^\n]*)\n?$") or out)
end
local okexec = io.open("./boggart", "rb")
if okexec then
  okexec:close()
  local o = run("--plain")
  check(o:find("1 1", 1, true) ~= nil, "--plain sets NO_COLOR and BOGGART_PLAIN: " .. o)
  o = run("--no-color")
  check(o:find("1 nil", 1, true) ~= nil, "--no-color sets NO_COLOR only: " .. o)
  o = run("")
  check(o:find("nil nil", 1, true) ~= nil, "neither flag: neither set: " .. o)
end
os.remove(S)

-- ---- brace matching in the composer ------------------------------------------
local Input = require("tui.input")
local function braced(box)
  local out = {}
  for _, c in ipairs(box:_cells()) do if c.brace then out[#out + 1] = c.ch end end
  return table.concat(out)
end
do
  local box = Input.new()
  box:_set("f(a[b]c)")          -- caret at the end, just past ")"
  check(braced(box) == "()", "the bracket behind the caret and its partner: " .. braced(box))
  box.cursor = 3                -- on "["
  check(braced(box) == "[]", "the bracket under the caret: " .. braced(box))
  box.cursor = 1                -- on "(" (cell 2 starts at cp 1)
  check(braced(box) == "()", "an opening bracket finds its closer")
  box.cursor = 2                -- on "a": just past "(" though
  check(braced(box) == "()", "just past an opener counts")
  box:_set("x y")
  check(braced(box) == "", "no bracket near the caret: nothing marked")
  box:_set("(unclosed")
  box.cursor = 0
  check(braced(box) == "", "an unbalanced bracket marks nothing")
  box:_set("{\n  a\n}")
  check(braced(box) == "{}", "matching crosses newlines")
  -- The marked cells render with attributes (and a band when colour is on).
  box:_set("(x)")
  local runs = box:runs(80)
  local hl = 0
  for _, r in ipairs(runs) do
    if r.attr and r.attr.bold and r.attr.underline then hl = hl + #r.text end
  end
  check(hl == 2, "two bracket cells render bold+underline: " .. hl)
  local body = {}
  for i = 2, #runs do body[#body + 1] = runs[i].text end
  check(table.concat(body) == "(x)", "runs still join to the line")
end

if fails == 0 then
  io.write("ok  termtheme: all assertions passed\n")
else
  io.write(string.format("FAILED: %d assertion(s)\n", fails))
  os.exit(1)
end
