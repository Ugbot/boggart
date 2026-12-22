-- vim_docview.lua -- the studio code editor (DocView) on the shared modal
-- grammar, lua/vim.lua (docs/vim-unify.md P3, BMUX-331).
--
-- Two halves. First the DocView buffer adapter (studio/data/core/vimdoc.lua)
-- is driven by lua/vim.lua directly, the way the composers' adapters are:
-- motions, operators, registers, undo and multi-byte text over a real lite
-- Doc. Then the editor's own input path (core.vim's on_char / on_text_input /
-- escape, as tests/vim.lua drives it) is checked for what the shared grammar
-- now gives the editor: macros, marks and the jumplist, with a recorded
-- editor-only command (~) replaying through the editor's own grammar.
--
-- Headless: the same window-global stubs tests/vim.lua uses.
package.path = "studio/data/?.lua;studio/data/?/init.lua;" .. package.path
local t = 0
rawset(_G, "SCALE", 1); rawset(_G, "DATADIR", "studio/data")
rawset(_G, "USERDIR", os.tmpname() .. "_ud")
rawset(_G, "EXEDIR", "."); rawset(_G, "PLATFORM", "Mac OS X"); rawset(_G, "ARGS", {})
rawset(_G, "system", { get_time = function() t = t + 0.5; return t end,
                       set_clipboard = function() end, get_clipboard = function() return "" end,
                       absolute_path = function(p) return p end, window_has_focus = function() return true end })
rawset(_G, "renderer", { font = { load = function() return setmetatable({}, {__index=function() return function() return 1 end end}) end } })

local Doc = require "core.doc"
local DocView = require "core.docview"
local core = require "core"
local command = require "core.command"
require "core.commands.doc"
local vimm = require "core.vim"
local shared = require "vim"
vimm.enabled = true

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  ok(a == b, name .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")")
end

-- A fresh editor DocView over `text` (no trailing newline), normal mode,
-- caret at (line, col).
local function setup(text, line, col)
  local d = Doc()
  d:insert(1, 1, text)
  local dv = DocView(d)
  function dv:get_visible_line_range() return 1, #self.doc.lines end
  core.active_view = dv
  vimm.register, vimm.registers, vimm.active_reg = { text = "", linewise = false }, {}, nil
  d:set_selection(line or 1, col or 1)
  vimm.state(dv).mode = "normal"
  return dv, d
end
local function body(d) return (table.concat(d.lines):gsub("\n$", "")) end
local function caret(d) local l, c = d:get_selection(); return l, c end

-- ---- half one: lua/vim.lua straight onto the adapter ---------------------------
-- Keys as a string; <Esc> and <C-x> are the specials.
local function skeys(a, s)
  local i = 1
  while i <= #s do
    local ev
    local tok = s:match("^<[^>]+>", i)
    if tok == "<Esc>" then ev = { type = "key", key = "esc" }
    elseif tok and tok:match("^<C%-.>$") then ev = { type = "key", key = "ctrl", char = tok:sub(4, 4) }
    else tok = nil; ev = { type = "key", key = "char", char = s:sub(i, i) } end
    i = i + (tok and #tok or 1)
    shared.key(a, ev)
  end
end

do
  local dv, d = setup("foo bar\nbaz")
  local a = vimm.adapter(dv)
  skeys(a, "dw")
  eq(body(d), "bar\nbaz", "shared dw over a Doc")
  skeys(a, "u")
  eq(body(d), "foo bar\nbaz", "u undoes dw")
  skeys(a, "<C-r>")
  eq(body(d), "bar\nbaz", "Ctrl-R redoes it")
end
do
  -- dd is a remove plus a caret move; however slow the clock, u takes back
  -- the whole command and only that command.
  local dv, d = setup("one\ntwo\nthree")
  local a = vimm.adapter(dv)
  skeys(a, "xjdd")
  eq(body(d), "ne\nthree", "x then dd")
  skeys(a, "u")
  eq(body(d), "ne\ntwo\nthree", "one u undoes exactly the dd")
  skeys(a, "u")
  eq(body(d), "one\ntwo\nthree", "a second u undoes the x")
end
do
  -- Columns are characters to the grammar and bytes to Doc.
  local dv, d = setup("h\u{e9}llo w\u{f6}rld")
  local a = vimm.adapter(dv)
  skeys(a, "lx")
  eq(body(d), "hllo w\u{f6}rld", "x deletes the whole two-byte character")
  skeys(a, "$")
  local l, c = caret(d)
  eq(c, #"hllo w\u{f6}rl" + 1, "$ lands on the last character, not inside one")
  skeys(a, "Fwd$")
  eq(body(d), "hllo ", "F finds back across a multi-byte character, d$ takes the rest")
end
do
  local dv, d = setup("alpha\nbeta\ngamma")
  local a = vimm.adapter(dv)
  skeys(a, "yyjp")
  eq(body(d), "alpha\nbeta\nalpha\ngamma", "yy p is linewise, below")
  ok(vimm.register.linewise and vimm.register.text:find("alpha", 1, true) ~= nil,
     "the yank lands in the editor's own register")
  skeys(a, "Gdd")
  eq(body(d), "alpha\nbeta\nalpha", "dd on the last line takes its line break with it")
  skeys(a, "ggVjd")
  eq(body(d), "alpha", "V j d deletes the visual lines")
end
do
  local dv, d = setup("x = f(a, b)")
  local a = vimm.adapter(dv)
  skeys(a, "fai")
  skeys(a, "<Esc>")
  skeys(a, "di(")
  eq(body(d), "x = f()", "di( over a Doc")
end

-- ---- half two: the editor's input path --------------------------------------------
-- Routed per mode, the way the keyboard reaches core.vim (tests/vim.lua's keys).
local function keys(dv, s)
  local i = 1
  while i <= #s do
    local tok = s:match("^<[^>]+>", i)
    if tok == "<Esc>" then vimm.escape(dv)
    elseif tok == "<C-o>" then command.perform("vim:jump-older")
    elseif tok == "<C-i>" then command.perform("vim:jump-newer")
    elseif tok == "<BS>" then command.perform("vim:record-backspace")
    else
      tok = nil
      local ch = s:sub(i, i)
      if dv.vim and dv.vim.mode == "insert" then dv:on_text_input(ch) else vimm.on_char(dv, ch) end
    end
    i = i + (tok and #tok or 1)
  end
end

do
  local dv, d = setup("a\nb\nc\nd")
  keys(dv, "qqA!<Esc>jq")
  eq(body(d), "a!\nb\nc\nd", "recording runs the keys as typed")
  eq(shared.recording(vimm.adapter(dv)), nil, "q ends the recording")
  keys(dv, "@q")
  eq(body(d), "a!\nb!\nc\nd", "@q replays insert-mode text and Esc")
  keys(dv, "@@")
  eq(body(d), "a!\nb!\nc!\nd", "@@ repeats the last macro")
end
do
  -- >> is the editor's own command, not the shared grammar's: the macro must
  -- replay it through the editor, as typed.
  local dv, d = setup("ab\ncd\nef")
  keys(dv, "qw>>j0q")
  local indented = body(d):match("^(%s+)ab\n")
  ok(indented ~= nil, ">> ran while recording: " .. body(d))
  keys(dv, "@w")
  eq(body(d), indented .. "ab\n" .. indented .. "cd\nef", "a recorded editor-only command replays")
end
do
  -- X Y S ~ J come from the shared grammar now, through the editor's own
  -- input path: counts, named registers, dot-repeat and macros still apply.
  local dv, d = setup("Hello world", 1, 6)
  vimm.state(dv).mode = "normal"
  keys(dv, "2X")
  eq(body(d), "Hel world", "2X in the editor")
  keys(dv, "0~~")
  eq(body(d), "hEl world", "~ swaps case and steps on")
  keys(dv, ".")
  eq(body(d), "hEL world", "dot-repeat repeats a shared ~")
  keys(dv, "u")
  eq(body(d), "hEl world", "u undoes it alone")
end
do
  local dv, d = setup("a\n  b\nc\nd")
  keys(dv, "3J")
  eq(body(d), "a b c\nd", "3J joins three lines")
  eq(select(2, caret(d)), 4, "the caret is on the last join")
  keys(dv, "u")
  eq(body(d), "a\n  b\nc\nd", "one u undoes 3J")
end
do
  local dv, d = setup("one\ntwo\nthree")
  keys(dv, "\"a2Y")
  eq(vimm.registers.a and vimm.registers.a.text, "one\ntwo\n", "\"a2Y yanks two lines into a")
  keys(dv, "G\"ap")
  eq(body(d), "one\ntwo\nthree\none\ntwo", "and \"ap puts them back")
end
do
  local dv, d = setup("  old\nkeep")
  keys(dv, "Snew<Esc>")
  eq(body(d), "  new\nkeep", "S keeps the indent and types the new line")
  keys(dv, "j.")
  eq(body(d), "  new\nnew", "dot-repeat replays S with its text")
end
do
  local dv, d = setup("ab\ncd\nef\ngh")
  keys(dv, "qjJjq")
  eq(body(d), "ab cd\nef\ngh", "J ran while recording")
  keys(dv, "@j")
  eq(body(d), "ab cd\nef gh", "a recorded J replays through the editor")
end
do
  local dv, d = setup("x1\nx2\nx3\nx4")
  keys(dv, "qaxj0q")
  keys(dv, "2@a")
  eq(body(d), "1\n2\n3\nx4", "a count before @ replays that many times")
end
do
  local dv, d = setup("one\ntwo")
  keys(dv, "qeAxy<BS>z<Esc>q")
  eq(body(d), "onexz\ntwo", "Backspace in insert mode while recording")
  keys(dv, "j@e")
  eq(body(d), "onexz\ntwoxz", "the recorded Backspace replays")
end
do
  local dv, d = setup("abc")
  keys(dv, "qr")
  local chip = core.vim_status(dv)
  local text = ""
  for _, it in ipairs(chip) do if type(it) == "string" then text = text .. it end end
  ok(text:find("recording @r", 1, true) ~= nil, "the status chip shows the live recording: " .. text)
  keys(dv, "q")
end
do
  -- marks
  local dv, d = setup("one\n  two\nthree")
  keys(dv, "j0llmaG")
  eq((caret(d)), 3, "G went to the last line")
  keys(dv, "'a")
  local l, c = caret(d)
  eq(l, 2, "'a returns to the marked line")
  eq(c, 3, "'a lands on its first non-blank")
  keys(dv, "gg`a")
  l, c = caret(d)
  eq(l * 10 + c, 2 * 10 + 3, "`a returns to the exact column")
  keys(dv, "x")
  eq(body(d), "one\n  wo\nthree", "after a mark jump the editor's grammar edits as usual")
end
do
  -- the jumplist: the editor's own G and gg land on it
  local dv, d = setup("a\nb\nc\nd\ne")
  keys(dv, "G")
  eq((caret(d)), 5, "G")
  keys(dv, "<C-o>")
  eq((caret(d)), 1, "Ctrl-O goes back to before G")
  keys(dv, "<C-i>")
  eq((caret(d)), 5, "Ctrl-I comes forward again")
  keys(dv, "gg''")
  eq((caret(d)), 5, "'' returns to before the last jump")
end
do
  -- the editor's own commands are untouched by the routing
  local dv, d = setup("hello world")
  keys(dv, "dw")
  eq(body(d), "world", "dw still runs")
  keys(dv, ".")
  eq(body(d), "", "dot-repeat still runs")
end

io.write(string.format("vim_docview: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
