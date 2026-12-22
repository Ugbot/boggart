-- tests/vim_core.lua -- the shared vim grammar (lua/vim.lua) driven through the
-- cTUI composer's real adapter (tui/vim.lua via tui/input.lua): macros, marks
-- and the jumplist (BMUX-326). Run with `./boggart --eval tests/vim_core.lua`.
local Input = require("tui.input")
local vim = require("vim")

local fails = 0
local function check(ok, msg)
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end

-- Keys as a string; <Esc>, <CR>, <S-CR>, <C-o>, <C-i>, <Tab>, <BS> are the
-- specials. <S-CR> is the composer's newline (a bare Enter sends).
local SPECIAL = {
  ["<Esc>"] = { key = "esc" }, ["<CR>"] = { key = "enter" }, ["<BS>"] = { key = "backspace" },
  ["<S-CR>"] = { key = "enter", shift = true },
  ["<C-o>"] = { key = "ctrl", char = "o" }, ["<C-i>"] = { key = "ctrl", char = "i" },
  ["<Tab>"] = { key = "tab" },
}
local function keys(box, s)
  local i = 1
  while i <= #s do
    local tok = s:match("^<[^>]+>", i)
    local ev
    if tok and SPECIAL[tok] then
      ev = { type = "key" }
      for k, v in pairs(SPECIAL[tok]) do ev[k] = v end
      i = i + #tok
    else
      ev = { type = "key", key = "char", char = s:sub(i, i) }
      i = i + 1
    end
    box:key(ev)
  end
end
-- A composer holding `text`, in normal mode with the caret on line 1 col 1.
local function setup(text)
  local box = Input.new{ vim = true }
  box:_set(text)
  keys(box, "<Esc>gg0")
  box._va._vp = nil -- start each case with no marks, jumps or macros
  return box
end
local function pos(box) return box.cy, box.cx end

-- ---- macros ------------------------------------------------------------------
do
  -- Record "append ! and go down a line", replay it on the next two lines.
  local box = setup("a\nb\nc\nd")
  keys(box, "qqA!<Esc>jq")
  check(box.line == "a!\nb\nc\nd", "recording runs the keys as typed: " .. box.line)
  check(vim.recording(box._va) == nil, "q stops the recording")
  keys(box, "@q")
  check(box.line == "a!\nb!\nc\nd", "@q replays insert-mode text too: " .. box.line)
  keys(box, "@@")
  check(box.line == "a!\nb!\nc!\nd", "@@ repeats the last macro: " .. box.line)
end
do
  local box = setup("x1\nx2\nx3\nx4\nx5")
  keys(box, "qaxjq")
  keys(box, "3@a")
  check(box.line == "1\n2\n3\n4\nx5", "a count replays the macro that many times: " .. box.line)
end
do
  -- Recording is visible to a mode chip while live, and survives Esc.
  local box = setup("abc")
  keys(box, "qw")
  check(vim.recording(box._va) == "w", "recording(): the register while live")
  keys(box, "i-<Esc>q")
  keys(box, "$@w")
  check(box.line == "-ab-c", "Esc inside a recording does not end it: " .. box.line)
end
do
  -- Shift-Enter and Backspace typed in insert mode replay as text edits.
  local box = setup("one")
  keys(box, "qeAxy<BS>z<S-CR>t<Esc>q")
  check(box.line == "onexz\nt", "recorded: " .. box.line)
  keys(box, "gg@e")
  check(box.line == "onexzxz\nt\nt", "replayed Backspace and Enter: " .. box.line)
end
do
  -- A macro that calls itself stops at the depth bound instead of crashing.
  local box = setup(string.rep("a", 60))
  keys(box, "qrx@rq") -- r is "x then @r": infinitely recursive
  local ok = pcall(keys, box, "@r")
  check(ok, "a self-calling macro does not overflow")
  check(#box.line > 0 and #box.line < 59, "and it still ran some steps: " .. #box.line)
end
do
  -- An unset register is a no-op.
  local box = setup("abc")
  keys(box, "@z")
  check(box.line == "abc", "@ on an empty register changes nothing")
end

-- ---- marks -------------------------------------------------------------------
do
  local box = setup("first\n  second\nthird\nfourth")
  keys(box, "jllma") -- mark a at line 2 col 3
  keys(box, "G")
  keys(box, "'a")
  local y, x = pos(box)
  check(y == 2 and x == 3, "'a jumps to the mark's line, first non-blank: " .. y .. "," .. x)
  keys(box, "0G`a")
  y, x = pos(box)
  check(y == 2 and x == 3, "`a jumps to the exact column")
  keys(box, "llmb0`b")
  y, x = pos(box)
  check(y == 2 and x == 5, "`b exact: " .. y .. "," .. x)
end
do
  local box = setup("one\ntwo\nthree\nfour")
  keys(box, "jmaGd'a")
  check(box.line == "one", "d'a deletes linewise to the mark: " .. box.line)
end
do
  local box = setup("hello world")
  keys(box, "wmb0d`b")
  check(box.line == "world", "d`b deletes charwise to the mark: " .. box.line)
end
do
  local box = setup("l1\nl2\nl3\nl4")
  keys(box, "jG''")
  local y = pos(box)
  check(y == 2, "'' returns to where the last jump left from: " .. y)
  keys(box, "''")
  y = pos(box)
  check(y == 4, "'' again goes back: " .. y)
  keys(box, "'q")
  check(pos(box) == 4, "an unset mark does not move the caret")
end

-- ---- jumplist ------------------------------------------------------------------
do
  local box = setup("1\n2\n3\n4\n5\n6\n7\n8")
  keys(box, "3G") -- jump 1 -> 3
  keys(box, "6G") -- jump 3 -> 6
  keys(box, "j")  -- not a jump: 7
  keys(box, "<C-o>")
  check(pos(box) == 3, "Ctrl-O goes back to before the last jump: " .. pos(box))
  keys(box, "<C-o>")
  check(pos(box) == 1, "Ctrl-O again: " .. pos(box))
  keys(box, "<C-o>")
  check(pos(box) == 1, "Ctrl-O at the oldest entry stays put")
  keys(box, "<C-i>")
  check(pos(box) == 3, "Ctrl-I goes forward: " .. pos(box))
  keys(box, "<Tab>")
  check(pos(box) == 7, "Tab (Ctrl-I as terminals send it) goes forward to the head: " .. pos(box))
  keys(box, "<C-i>")
  check(pos(box) == 7, "Ctrl-I at the head stays put")
end
do
  -- Searches and gg are jumps; a new jump from the middle drops forward entries.
  local box = setup("alpha\nbeta\ngamma\ndelta")
  keys(box, "/gamma<CR>")
  check(pos(box) == 3, "search lands on gamma")
  keys(box, "gg")
  keys(box, "<C-o>")
  check(pos(box) == 3, "Ctrl-O undoes gg: " .. pos(box))
  keys(box, "<C-o>")
  check(pos(box) == 1, "and then the search: " .. pos(box))
  keys(box, "G") -- new jump from the middle
  keys(box, "<C-i>")
  check(pos(box) == 4, "Ctrl-I after a fresh jump has nowhere to go: " .. pos(box))
end
do
  -- With no forward jump, Tab is the surface's (completion), not the grammar's.
  local box = setup("abc")
  local handled = vim.key(box._va, { type = "key", key = "tab" })
  check(not handled, "Tab falls through when there is nothing newer")
end
do
  -- After a send, marks and jumps are gone (the text they pointed into went
  -- with the message); macros stay.
  local box = setup("a\nb\nc")
  keys(box, "qmxqjmaG")
  vim.after_submit(box._va)
  box:_set("xyz"); keys(box, "<Esc>0")
  keys(box, "'a<C-o>")
  check(pos(box) == 1, "marks and jumps cleared on submit")
  keys(box, "@m")
  check(box.line == "yz", "macros survive a submit: " .. box.line)
end

-- ---- Unicode word classes (BMUX-332) ------------------------------------------
-- w/b/e/dw compare vim's classes (sys.word_class), not ASCII ones: accented
-- letters are word characters, scripts without spaces and emoji are words of
-- their own kind, and only real punctuation splits a word.
do
  local box = setup("café über")
  keys(box, "dw")
  check(box.line == "über", "an accented letter is part of its word: " .. box.line)
end
do
  local box = setup("Straße naïve")
  keys(box, "dw")
  check(box.line == "naïve", "ß and ï are word characters too: " .. box.line)
end
do
  local box = setup("日本語テキスト abc")
  keys(box, "dw")
  check(box.line == "テキスト abc", "kanji and katakana are different words: " .. box.line)
  keys(box, "dw")
  check(box.line == "abc", "then the katakana run and its space: " .. box.line)
end
do
  local box = setup("go🙂🙂 x")
  keys(box, "dw")
  check(box.line == "🙂🙂 x", "emoji are a class of their own: " .. box.line)
end
do
  local box = setup("naïve—test")
  keys(box, "dw")
  check(box.line == "—test", "an em dash is punctuation: " .. box.line)
  keys(box, "dW")
  check(box.line == "", "W still runs to the next blank: " .. box.line)
end
do
  local box = setup("x\u{3000}y")
  keys(box, "dw")
  check(box.line == "y", "the ideographic space is blank: " .. box.line)
end

-- ---- editor commands in the shared grammar (BMUX-331) --------------------------
-- X Y S ~ J moved from the studio editor's own grammar into lua/vim.lua, so
-- every surface has them.
do
  local box = setup("abcdef")
  keys(box, "$X")
  check(box.line == "abcdf", "X deletes the character before the caret: " .. box.line)
  keys(box, "2X")
  check(box.line == "abf", "2X deletes two: " .. box.line)
  keys(box, "0X")
  check(box.line == "abf", "X at column 1 does nothing: " .. box.line)
  keys(box, "u")
  check(box.line == "abcdf", "u undoes 2X in one step: " .. box.line)
end
do
  local box = setup("one\ntwo\nthree")
  keys(box, "2Yjjp")
  check(box.line == "one\ntwo\nthree\none\ntwo", "2Y yanks two lines linewise: " .. box.line)
end
do
  local box = setup("  keep\nold\nalso")
  keys(box, "S")
  check(vim.recording(box._va) == nil and box._va:mode() == "insert", "S starts insert")
  keys(box, "new<Esc>")
  check(box.line == "  new\nold\nalso", "S changes the line and keeps its indent: " .. box.line)
end
do
  local box = setup("Hello, World")
  keys(box, "~")
  check(box.line == "hello, World", "~ swaps one character: " .. box.line)
  check(select(2, pos(box)) == 2, "and steps past it")
  keys(box, "20~")
  check(box.line == "hELLO, wORLD", "a count stops at the end of the line: " .. box.line)
  keys(box, "u")
  check(box.line == "hello, World", "u undoes 20~: " .. box.line)
end
do
  local box = setup("a\n   b\n\n)c\nd")
  keys(box, "J")
  check(box.line == "a b\n\n)c\nd", "J drops the next line's indent and adds a space: " .. box.line)
  check(select(2, pos(box)) == 2, "the caret sits on the join: " .. tostring(select(2, pos(box))))
  keys(box, "3J")
  check(box.line == "a b)c\nd", "no space before an empty line or a ')': " .. box.line)
  keys(box, "u")
  check(box.line == "a b\n\n)c\nd", "u undoes 3J at once: " .. box.line)
  keys(box, "GJ")
  check(box.line == "a b\n\n)c\nd", "J on the last line does nothing: " .. box.line)
end
do
  local box = setup("ab\ncd\nef")
  keys(box, "qqJjq")
  keys(box, "u@q")
  check(box.line == "ab cd\nef", "J records into a macro: " .. box.line)
end

-- ---- > <, %, + -, visual o ~ p, "{reg} (BMUX-331) ----------------------------
do
  local box = setup("a\nb\n\nc")
  keys(box, "3>>")
  check(box.line == "\ta\n\tb\n\nc", "3>> shifts three lines by a tab, not the blank one: " .. box.line)
  keys(box, "j<<")
  check(box.line == "\ta\nb\n\nc", "<< takes the indent off: " .. box.line)
  keys(box, "u")
  check(box.line == "\ta\n\tb\n\nc", "u undoes << in one step: " .. box.line)
  keys(box, "gg>G")
  check(box.line == "\t\ta\n\t\tb\n\n\tc", ">G shifts to the end: " .. box.line)
end
do
  local box = setup("f(a, (b))  x")
  keys(box, "%")
  check(select(2, pos(box)) == 9, "% jumps to the matching bracket: " .. select(2, pos(box)))
  keys(box, "%")
  check(select(2, pos(box)) == 2, "and back")
  keys(box, "0d%")
  check(box.line == "  x", "d% takes the caret through the matching bracket: " .. box.line)
  keys(box, "u<C-o>")
  check(select(2, pos(box)) == 9, "% is a jump Ctrl-O returns over")
end
do
  local box = setup("one\n  two\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten")
  keys(box, "+")
  check(select(1, pos(box)) == 2 and select(2, pos(box)) == 3, "+ goes to the next line's first non-blank")
  keys(box, "50%")
  check(select(1, pos(box)) == 5, "50% goes halfway down: " .. select(1, pos(box)))
  keys(box, "d-")
  check(box.line == "one\n  two\nthree\nsix\nseven\neight\nnine\nten", "d- is linewise: " .. box.line)
end
do
  local box = setup("abcdef")
  keys(box, "lvllo")
  check(select(2, pos(box)) == 2, "visual o moves the caret to the other end")
  keys(box, "hd")
  check(box.line == "ef", "and the selection grows from there: " .. box.line)
end
do
  local box = setup("Hello\nWorld")
  keys(box, "lvj~")
  check(box.line == "HELLO\nwOrld", "visual ~ swaps the case of the selection: " .. box.line)
  keys(box, "u")
  check(box.line == "Hello\nWorld", "in one undo step: " .. box.line)
  keys(box, "ggVj~")
  check(box.line == "hELLO\nwORLD", "V ~ swaps whole lines: " .. box.line)
end
do
  local box = setup("one two three")
  keys(box, "yiwwviwp")
  check(box.line == "one one three", "visual p replaces the selection: " .. box.line)
  keys(box, "wviwp")
  check(box.line == "one one two", "and the replaced text is the next register: " .. box.line)
end
do
  -- A one-register surface takes "a as the unnamed register.
  local box = setup("ab")
  keys(box, '"ax"ap')
  check(box.line == "ba", '"a with one register: ' .. box.line)
end

if fails == 0 then
  io.write("ok  vim_core: all assertions passed\n")
else
  io.write(string.format("FAILED: %d assertion(s)\n", fails))
  os.exit(1)
end
