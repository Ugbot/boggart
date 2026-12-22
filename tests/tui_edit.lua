-- tests/tui_edit.lua -- the cTUI scratch/file editor (lua/tui/edit.lua,
-- docs/tui-vim.md phase 5), driven headlessly: open a real file, edit it with
-- the shared vim grammar's motions and operators, :w it, and read the bytes
-- back off disk. No tty, no model call. Exits non-zero on any failure.
local Edit = require("tui.edit")

local fails = 0
local function check(ok, msg)
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end

local dir = (os.getenv("BOGGART_HOME") or os.getenv("TMPDIR") or "/tmp") .. "/tui_edit"
os.execute("mkdir -p '" .. dir .. "'")
local function path(n) return dir .. "/" .. n end
local function write(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
local function read(p)
  local f = io.open(p, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
os.remove(path("new.txt")); os.remove(path("scratch.txt")); os.remove(path("copy.txt"))

local function ev(k, c) return { type = "key", key = k, char = c } end
-- Type a string of keys: one char event each; "\27" is Esc, "\n" is Enter.
local function keys(ed, s)
  local act
  for _, cp in utf8.codes(s) do
    local c = utf8.char(cp)
    if c == "\27" then act = ed:key(ev("esc"))
    elseif c == "\n" then act = ed:key(ev("enter"))
    else act = ed:key(ev("char", c)) end
  end
  return act
end

-- ---- open, edit with vim motions, :w writes to disk --------------------------
do
  local p = path("a.txt")
  write(p, "alpha beta\ngamma\n")
  local ed = assert(Edit.open(p))
  check(ed.edit_mode == "normal", "a file opens in normal mode")
  check(#ed.lines == 2 and ed.lines[1] == "alpha beta", "file lines loaded")
  check(ed.msg:find("2L, 17B", 1, true), "open reports lines and bytes: " .. tostring(ed.msg))
  keys(ed, "dw")
  check(ed.lines[1] == "beta", "dw deletes a word: " .. ed.lines[1])
  keys(ed, "jA delta\27")
  check(ed.lines[2] == "gamma delta", "A appends in insert mode: " .. ed.lines[2])
  check(ed:dirty(), "edits mark the buffer modified")
  check(read(p) == "alpha beta\ngamma\n", "nothing written before :w")
  local act = keys(ed, ":w\n")
  check(act == nil, ":w does not close the editor")
  check(read(p) == "beta\ngamma delta\n", ":w writes the buffer to disk: " .. tostring(read(p)))
  check(not ed:dirty(), ":w clears the modified flag")
  check(ed.msg:find("written", 1, true), ":w reports the write: " .. tostring(ed.msg))
  -- :{N} still reaches the shared grammar through the ex hook
  keys(ed, ":1\n")
  check(ed.cy == 1, ":1 jumps to line 1")
  check(keys(ed, ":q\n") == "close", ":q on a clean buffer closes")
end

-- ---- :q refuses unsaved edits, :q! forces, :wq saves and closes ---------------
do
  local p = path("b.txt")
  write(p, "one\n")
  local ed = assert(Edit.open(p))
  keys(ed, "x")
  check(ed.lines[1] == "ne", "x deletes a character")
  check(keys(ed, ":q\n") == nil, ":q with unsaved edits does not close")
  check(ed.msg:find("E37", 1, true), ":q explains the refusal: " .. tostring(ed.msg))
  check(ed:key(ev("ctrl", "q")) == nil, "Ctrl-Q is :q here, refused while dirty")
  check(read(p) == "one\n", "refused :q wrote nothing")
  check(keys(ed, ":q!\n") == "close", ":q! closes without saving")
  check(read(p) == "one\n", ":q! leaves the file alone")

  ed = assert(Edit.open(p))
  keys(ed, "ccuno\27")
  check(keys(ed, ":wq\n") == "close", ":wq closes")
  check(read(p) == "uno\n", ":wq saved first: " .. tostring(read(p)))
end

-- ---- insert mode: Enter is a newline, Backspace joins, u undoes the session ---
do
  local p = path("c.txt")
  write(p, "hello world\n")
  local ed = assert(Edit.open(p))
  keys(ed, "wi")
  check(ed.edit_mode == "insert", "i enters insert")
  ed:key(ev("enter"))
  check(#ed.lines == 2 and ed.lines[1] == "hello " and ed.lines[2] == "world",
    "Enter splits the line in insert mode, it never sends")
  ed:key(ev("backspace"))
  check(#ed.lines == 1 and ed.lines[1] == "hello world", "Backspace at column 1 joins the lines")
  keys(ed, "big \27")
  check(ed.lines[1] == "hello big world", "typed text lands at the caret: " .. ed.lines[1])
  keys(ed, "u")
  check(ed.lines[1] == "hello world", "u undoes the whole insert session: " .. ed.lines[1])
  ed:key(ev("ctrl", "s"))
  check(read(p) == "hello world\n", "Ctrl-S saves")
end

-- ---- new files, scratch buffers, line endings ---------------------------------
do
  local ed = assert(Edit.open(path("new.txt")))
  check(ed.msg:find("[New]", 1, true), "a missing file opens as [New]")
  check(read(path("new.txt")) == nil, "opening does not create the file")
  keys(ed, "ifresh\27")
  keys(ed, ":x\n")
  check(read(path("new.txt")) == "fresh\n", ":x creates the file")

  local sc = assert(Edit.open(nil))
  keys(sc, "inotes\27")
  keys(sc, ":w\n")
  check(sc.msg:find("E32", 1, true), ":w on a scratch buffer asks for a name: " .. tostring(sc.msg))
  keys(sc, ":w " .. path("scratch.txt") .. "\n")
  check(read(path("scratch.txt")) == "notes\n", ":w PATH saves a scratch buffer")
  check(sc.path == path("scratch.txt") and not sc:dirty(), "the scratch buffer adopts its path")
  keys(sc, ":w " .. path("copy.txt") .. "\n")
  check(read(path("copy.txt")) == "notes\n" and sc.path == path("scratch.txt"),
    ":w OTHER writes a copy and keeps the buffer's own file")

  local p = path("crlf.txt")
  write(p, "a\r\nb")
  ed = assert(Edit.open(p))
  check(ed.lines[1] == "a" and ed.lines[2] == "b", "CRLF lines load without stray CRs")
  keys(ed, "ix\27:w\n")
  check(read(p) == "xa\r\nb", "CRLF and a missing final newline survive a save: " .. tostring(read(p)))

  local e = assert(Edit.open(path("empty.txt")))
  keys(e, ":w\n")
  check(read(path("empty.txt")) == "", "an empty buffer saves as an empty file")

  write(path("bin.dat"), "a\0b")
  local nb, err = Edit.open(path("bin.dat"))
  check(nb == nil and tostring(err):find("binary"), "binary files are refused")
end

-- ---- the yank register is shared with the composer ----------------------------
do
  local p = path("d.txt")
  write(p, "shared\n")
  local ed = assert(Edit.open(p))
  keys(ed, "yy")
  local Input = require("tui.input")
  local box = Input.new({ vim = true })
  box.edit_mode = "normal"
  box:key(ev("char", "p"))
  check(box.line:find("shared", 1, true), "a line yanked in the editor pastes in the composer: " .. box.line)
end

-- ---- view: gutter, status row, ex prompt, caret ------------------------------
do
  local p = path("e.txt")
  write(p, "x\ty\nsecond\n")
  local ed = assert(Edit.open(p))
  local v = ed:view(40, 6)
  check(#v.rows == 6, "view fills the box: " .. #v.rows)
  check(v.rows[1][2].text == "x   y", "tabs expand to the next stop: [" .. v.rows[1][2].text .. "]")
  check(v.rows[3][1].text == "~", "past the end shows ~")
  local status = ""
  for _, r in ipairs(v.rows[5]) do status = status .. r.text end
  check(status:find("e.txt", 1, true) and status:find("NORMAL", 1, true), "status row names the file and mode")
  check(not status:find("[+]", 1, true), "a clean buffer has no [+]")
  check(v.cursor.x == 2 and v.cursor.y == 0 and v.cursor.ch == "x", "caret sits after the gutter")
  keys(ed, "jx")
  v = ed:view(40, 6)
  status = ""
  for _, r in ipairs(v.rows[5]) do status = status .. r.text end
  check(status:find("[+]", 1, true), "a modified buffer shows [+]")
  v = ed:view(24, 6)
  status = ""
  for _, r in ipairs(v.rows[5]) do status = status .. r.text end
  check(status:find("NORMAL", 1, true) and utf8.len(status) <= 24,
    "a long path gives way so the mode still shows: [" .. status .. "]")
  keys(ed, ":wq")
  v = ed:view(40, 6)
  check(v.rows[6][1].text == ":wq" and v.cursor.y == 5, "the ex line renders on the last row")
  ed:key(ev("esc"))
end

if fails == 0 then
  io.write("ok  tui_edit: all assertions passed\n")
else
  io.write(string.format("FAILED: %d assertion(s)\n", fails))
  os.exit(1)
end
