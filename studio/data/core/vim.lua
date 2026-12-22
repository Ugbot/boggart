-- vim.lua -- neovim-style modal editing for the studio code editor.
--
-- The grammar is the shared one, lua/vim.lua (docs/vim-unify.md P3): every
-- normal, visual and visual-line key, counts, operators (d c y > <), motions,
-- text objects, "{reg} registers, search, macros, marks and the jumplist run
-- there, over a buffer adapter on lite's Doc (core/vimdoc.lua). This file
-- keeps only what the design leaves to the editor surface, wired in through
-- the adapter's hooks:
--
--   * dot-repeat (a:dot_repeat): the keys of the last change, replayed;
--   * multi-cursor: a change typed at the primary caret is replayed at the
--     others by the same machinery;
--   * visual-block (Ctrl-V, a:block_key): column delete / yank / change /
--     I / A, with the shared grammar's motions moving the block's corner;
--   * the ex line (:s, :d, :m, :t, ranges ...), reached through a:prompt and
--     a:ex, and the registers themselves (unnamed, a-z, the clipboard);
--   * the input plumbing: characters arrive through DocView:on_text_input
--     (wrapped below), so the real glyph reaches the grammar whatever the
--     keyboard layout; the few non-printable keys bound to destructive doc
--     commands get vim commands PREPENDED in the keymap, gated to non-insert
--     mode, so they fall through to their defaults while typing.
--
-- State lives on each real DocView (dv.vim: the mode, the block, extra
-- cursors). CommandView extends DocView but is deliberately excluded
-- (getmetatable ~= DocView) so ':' and '/' still type.

local core = require "core"
local config = require "core.config"
local command = require "core.command"
local keymap = require "core.keymap"
local translate = require "core.doc.translate"
local search = require "core.doc.search"
local DocView = require "core.docview"
local style = require "core.style"
local vimmode = require "vimmode"
local shared = require "vim"
local vimdoc = require "core.vimdoc"

local M = {}

-- One setting for every surface (lua/vimmode.lua): the DocView editor is modal
-- when vim is on or mandatory, plain when off. config.vim_mode is gone; the
-- event keeps M.enabled live when the mode is toggled from anywhere (the studio
-- command, the cTUI, :set vim).
M.enabled = vimmode.enabled()
if bog and bog.events and not M._vimmode_hook then
  M._vimmode_hook = true
  pcall(bog.events.on, "vimmode:changed", function(_, data)
    M.enabled = (data and data.mode or vimmode.mode()) ~= "off"
  end)
end
M.register = { text = "", linewise = false } -- the unnamed register
M.registers = {}                             -- named registers, keyed by a-z

-- Dot-repeat records the keystrokes of the last buffer-changing command and
-- replays them verbatim. A recording starts when a key arrives with the
-- grammar idle in normal mode and ends when it is idle again (or, for a
-- command that entered insert mode, on the Esc that leaves it). Whether it
-- changed anything is read off the doc's undo position, so no command has to
-- report it.
M.last_change_keys = nil
M.rec_active = false
M.rec = ""
M.rec_change_id = nil
M.replaying = false


-- ---- per-DocView state -----------------------------------------------------

-- Only genuine editor DocViews get modal state. CommandView (the ':'/'/' line)
-- extends DocView, so the metatable check keeps it modeless.
local function vstate(dv)
  if getmetatable(dv) ~= DocView then return nil end
  if not dv.vim then dv.vim = { mode = "normal" } end
  return dv.vim
end
M.state = vstate

-- The view's shared-grammar adapter (core/vimdoc.lua), created on first use.
local feed -- forward: replays a macro event through this file's input path
function M.adapter(dv)
  local a = vimdoc.get(dv, M)
  a.feed = a.feed or feed
  return a
end

-- Hand a key the grammar never sees (insert-mode text and editing keys,
-- Ctrl-V) to a live q{reg} recording. Not while dot-repeat replays its own
-- keys: those were recorded once already, as the ".".
local function macro_record(dv, ev)
  if M.replaying or not rawget(dv, "_vimdoc") then return end
  ev.type = "key"
  shared.record(dv._vimdoc, ev)
end

-- The modal spine (shell/modal.lua) asks every focused view whether it is a
-- text input right now. A DocView answers through vim: in normal mode it is a
-- viewport the spine's j/k should drive; in insert mode -- or with vim disabled,
-- a modeless editor -- it is a text field that owns every key.
function DocView:is_text_input()
  if M.enabled and M.state then
    local st = M.state(self)
    return not st or st.mode == "insert"
  end
  return true
end


-- ---- registers -------------------------------------------------------------

-- `name` is the "{reg} the command named, nil for the unnamed register. An
-- upper-case name appends to its lower-case register, as in vim. Every write
-- also lands in the unnamed register and on the system clipboard, linewise
-- yanks included, so Cmd-V elsewhere pastes what was last yanked; the
-- linewise flag still governs how vim's p re-inserts it.
function M.set_register(text, linewise, name)
  local rec = { text = text, linewise = linewise }
  if name and name:match("^%u$") then
    local key = name:lower()
    local prev = M.registers[key]
    if prev then rec = { text = prev.text .. text, linewise = prev.linewise or linewise } end
    name = key
  end
  M.register = rec
  if name and name:match("^%l$") then M.registers[name] = rec end
  pcall(system.set_clipboard, rec.text)
end

-- An unset named register is empty; the unnamed one falls back to the
-- clipboard, so text copied in another app pastes with p.
function M.get_register(name)
  if name and name ~= '"' then
    local r = M.registers[name:lower()]
    if r then return r.text, r.linewise end
    return "", false
  end
  if M.register.text ~= "" then return M.register.text, M.register.linewise end
  local ok, clip = pcall(system.get_clipboard)
  return (ok and clip or ""), false
end


-- ---- modes -----------------------------------------------------------------

local function line_last_col(doc, i)
  local s = doc.lines[i]
  return #s - (s:sub(-1) == "\n" and 1 or 0)
end

local fan_to_cursors -- forward: multi-cursor, below

-- Leaving insert mode: replicate a block insert down the block, step the
-- caret back onto the last typed character (vim), and close a dot-repeat
-- recording -- the insert session ended, so the command that entered it,
-- the typed text and this Esc are the repeatable change.
local function leave_insert(dv)
  local v = dv.vim
  local binsert = v.binsert
  v.binsert = nil
  local doc = dv.doc
  if binsert and binsert.text ~= "" then
    for i = binsert.minl + 1, binsert.maxl do
      if binsert.col <= line_last_col(doc, i) + 1 then
        doc:insert(i, binsert.col, binsert.text)
      end
    end
  end
  local l, c = doc:get_selection()
  if c > 1 then doc:set_selection(translate.previous_char(doc, l, c)) end
  if not M.replaying and M.rec_active then
    M.rec = M.rec .. "\27"
    M.last_change_keys = M.rec
    M.rec_active = false
    if M.mc_snapshot then fan_to_cursors(dv) end
  end
end

-- The adapter reports every mode change here, whoever made it (the grammar's
-- i / c / Esc, this file's Ctrl-V).
function M.mode_changed(dv, old, new)
  local v = dv.vim
  if new ~= "vblock" then v.block = nil end
  if new == "insert" and old ~= "insert" then dv.blink_timer = 0 end
  if old == "insert" and new ~= "insert" then leave_insert(dv) end
end

function M.enter_insert(dv)
  vstate(dv)
  M.adapter(dv):set_mode("insert")
end

function M.to_normal(dv)
  vstate(dv)
  local a = M.adapter(dv)
  shared.reset(a)
  if a._vs then a._vs.anchor = nil end
  a:set_mode("normal")
  a:clear_selection()
end


-- ---- visual-block mode (Ctrl-V) --------------------------------------------
-- Block corners are Doc (byte) columns: al/ac the anchor, cl/cc the caret,
-- which the adapter moves when the grammar runs a motion in this mode.

local function block_bounds(v)
  local b = v.block
  return math.min(b.al, b.cl), math.max(b.al, b.cl),
         math.min(b.ac, b.cc), math.max(b.ac, b.cc)
end
M.block_bounds = block_bounds

function M.start_vblock(dv)
  local v = vstate(dv)
  local a = M.adapter(dv)
  shared.reset(a)
  local l, c = dv.doc:get_selection()
  a:set_mode("vblock")
  v.block = { al = l, ac = c, cl = l, cc = c }
  dv.doc:set_selection(l, c)
end

local function toggle_vblock(dv)
  local v = vstate(dv)
  if v.mode == "vblock" then M.to_normal(dv) else M.start_vblock(dv) end
end

-- Enter insert at `col` on the top line of a block; the typed text is
-- replicated to lines minl+1..maxl on escape (block I / A / c).
function M.begin_block_insert(dv, minl, maxl, col)
  local v = vstate(dv)
  dv.doc:set_selection(minl, col)
  M.enter_insert(dv)
  v.binsert = { minl = minl, maxl = maxl, col = col, text = "" }
end

local function block_operate(dv, op)
  local v = dv.vim
  local doc = dv.doc
  local minl, maxl, minc, maxc = block_bounds(v)
  local a = M.adapter(dv)
  local reg = a._vs and a._vs.reg

  if op == "y" then
    local parts = {}
    for i = minl, maxl do
      local last = line_last_col(doc, i)
      local s, e = math.min(minc, last + 1), math.min(maxc, last)
      parts[#parts + 1] = (e >= s) and doc.lines[i]:sub(s, e) or ""
    end
    M.set_register(table.concat(parts, "\n"), false, reg)
    doc:set_selection(minl, minc)
    M.to_normal(dv)
    return
  end

  a:begin_undo()
  for i = maxl, minl, -1 do
    local last = line_last_col(doc, i)
    local s, e = math.min(minc, last + 1), math.min(maxc + 1, last + 1)
    if e > s then doc:remove(i, s, i, e) end
  end
  a:end_undo()
  doc:set_selection(minl, minc)
  if op == "c" then
    M.begin_block_insert(dv, minl, maxl, minc)
  else
    M.to_normal(dv)
  end
end

-- A key in visual-block mode, offered before the shared grammar sees it
-- (a:block_key). Returns true if consumed; false lets the grammar run it,
-- which for a motion moves the block's caret corner.
function M.block_action(dv, ch)
  local v = dv.vim
  if ch == "v" or ch == "V" then M.to_normal(dv); return true end
  if ch == "o" then
    local b = v.block
    b.al, b.ac, b.cl, b.cc = b.cl, b.cc, b.al, b.ac
    dv.doc:set_selection(b.cl, b.cc)
    return true
  end
  if ch == "d" or ch == "x" then block_operate(dv, "d"); return true end
  if ch == "y" then block_operate(dv, "y"); return true end
  if ch == "c" or ch == "s" then block_operate(dv, "c"); return true end
  if ch == "I" then
    local minl, maxl, minc = block_bounds(v)
    M.begin_block_insert(dv, minl, maxl, minc)
    return true
  end
  if ch == "A" then
    local minl, maxl, _, maxc = block_bounds(v)
    M.begin_block_insert(dv, minl, maxl, maxc + 1)
    return true
  end
  return false
end


-- ---- multi-cursor (additive; Doc stays single-selection) -------------------
--
-- Extra carets live in dv.vim.cursors as {line, col}. A buffer-changing command
-- is typed once at the primary caret; on completion it is REPLAYED at every
-- other cursor via the dot-repeat machinery (bottom-to-top so edits never
-- invalidate a not-yet-visited cursor's position). This reuses one code path
-- for "repeat the last change" and "apply the change at N cursors".

M.mc_snapshot = nil   -- cursor positions captured when a change begins
M.mc_active = nil     -- the primary position the change is performed at

-- Add the next occurrence of the word under the caret as a new cursor.
function M.add_cursor_next(dv)
  local v = vstate(dv)
  local doc = dv.doc
  if not v.cursors or #v.cursors == 0 then
    -- seed with the word under the caret
    local l, c = doc:get_selection()
    local s = doc.lines[l]
    local function isw(ch)
      return ch ~= "" and ch ~= "\n" and not config.non_word_chars:find(ch, nil, true)
    end
    local a, b = c, c
    while a > 1 and isw(s:sub(a - 1, a - 1)) do a = a - 1 end
    while b <= #s and isw(s:sub(b, b)) do b = b + 1 end
    v.mc_word = s:sub(a, b - 1)
    if v.mc_word == "" then return end
    v.cursors = { { l, a } }
    doc:set_selection(l, a)
  end
  local last = v.cursors[#v.cursors]
  local nl, nc = search.find(doc, last[1], last[2] + 1, v.mc_word, { wrap = true })
  if not nl then return end
  for _, cur in ipairs(v.cursors) do
    if cur[1] == nl and cur[2] == nc then return end -- full circle
  end
  v.cursors[#v.cursors + 1] = { nl, nc }
  doc:set_selection(nl, nc)
end

function M.clear_cursors(dv)
  local v = rawget(dv, "vim")
  if v then v.cursors, v.mc_word = nil, nil end
end

-- Find-all -> multi-cursor: a caret at every occurrence of `word` (or the
-- word under the caret). Cursors carry their spawn column (cur[3]) as the
-- preferred column: a fan onto a shorter line clamps for that line only.
function M.add_cursor_all(dv, word)
  local v = vstate(dv)
  local doc = dv.doc
  if not word or word == "" then
    local l, c = doc:get_selection()
    local s = doc.lines[l]
    local function isw(ch)
      return ch ~= "" and ch ~= "\n" and not config.non_word_chars:find(ch, nil, true)
    end
    local a, b = c, c
    while a > 1 and isw(s:sub(a - 1, a - 1)) do a = a - 1 end
    while b <= #s and isw(s:sub(b, b)) do b = b + 1 end
    word = s:sub(a, b - 1)
  end
  if word == "" then return 0 end
  v.mc_word = word
  local cursors, seen = {}, {}
  local l, c = 1, 1
  while true do
    local nl, nc = search.find(doc, l, c, word, {})
    if not nl then break end
    local key = nl * 1e7 + nc
    if seen[key] then break end
    seen[key] = true
    cursors[#cursors + 1] = { nl, nc, nc }
    l, c = nl, nc + 1
  end
  if #cursors == 0 then return 0 end
  v.cursors = cursors
  doc:set_selection(cursors[#cursors][1], cursors[#cursors][2])
  return #cursors
end

-- Replay M.last_change_keys once at the current primary caret, each key the
-- way the real input path routes it: escape leaves insert, typed text lands
-- in insert, everything else drives the grammar.
local function replay_change(dv)
  local seq = M.last_change_keys
  if not seq then return end
  for i = 1, #seq do
    local ch = seq:sub(i, i)
    if ch == "\27" then M.escape(dv)
    elseif dv.vim and dv.vim.mode == "insert" then dv.doc:text_input(ch)
    else M.on_char(dv, ch) end
  end
end

-- After a change committed at M.mc_active, apply it at the other cursors.
fan_to_cursors = function(dv)
  local snap = M.mc_snapshot
  M.mc_snapshot = nil
  if not snap or not M.mc_active then return end
  local doc = dv.doc
  local others = {}
  for _, cur in ipairs(snap) do
    if not (cur[1] == M.mc_active[1] and cur[2] == M.mc_active[2]) then
      others[#others + 1] = cur
    end
  end
  table.sort(others, function(a, b)
    if a[1] ~= b[1] then return a[1] > b[1] end
    return a[2] > b[2]
  end)
  local was_replaying = M.replaying
  M.replaying = true
  local updated = {}
  for _, cur in ipairs(others) do
    -- cur[3] is the preferred column; a clamp lasts one fan, not forever.
    local want = cur[3] or cur[2]
    doc:set_selection(cur[1], math.min(want, line_last_col(doc, cur[1]) + 1))
    replay_change(dv)
    local nl, nc = doc:get_selection()
    updated[#updated + 1] = { nl, nc, cur[3] or nc }
  end
  M.replaying = was_replaying
  -- keep the cursor set for further edits
  local pl, pc = doc:get_selection()
  updated[#updated + 1] = { pl, pc, pc }
  dv.vim.cursors = updated
end
M.fan_to_cursors = fan_to_cursors


-- ---- input: every key goes to the shared grammar ---------------------------

-- Keys that never start a repeatable change: "." itself, undo, and the macro
-- keys (a macro is replayed with @, not with ".").
local NO_REPEAT = { ["."] = true, u = true, q = true, ["@"] = true }

local function grammar_idle(dv)
  return dv.vim.mode == "normal" and not shared.pending(M.adapter(dv))
end

-- Fed one input character at a time from DocView:on_text_input while in a
-- non-insert mode. The shared grammar dispatches it (and records it into a
-- live macro); this wraps that with the dot-repeat recording.
function M.on_char(dv, ch)
  local v = vstate(dv)
  if not v then return end
  local a = M.adapter(dv)
  if not M.replaying then
    if not M.rec_active and grammar_idle(dv) and not NO_REPEAT[ch] then
      M.rec_active, M.rec = true, ""
      M.rec_change_id = dv.doc:get_change_id()
      -- If extra cursors are live, snapshot them so the change can be fanned
      -- out once it completes (the change itself runs at the primary caret).
      if v.cursors and #v.cursors > 1 then
        M.mc_snapshot = v.cursors
        M.mc_active = { dv.doc:get_selection() }
      else
        M.mc_snapshot = nil
      end
    end
    if M.rec_active then M.rec = M.rec .. ch end
  end
  shared.key(a, { type = "key", key = "char", char = ch }, M.replaying)
end

-- The grammar finished a command in normal mode (a:on_command_done). Keep
-- the recording if the doc changed under it; a motion or a yank is dropped.
function M.command_done(dv)
  if M.replaying or not M.rec_active then return end
  M.rec_active = false
  if dv.doc:get_change_id() ~= M.rec_change_id then
    M.last_change_keys = M.rec
    if M.mc_snapshot then fan_to_cursors(dv) end
  else
    M.mc_snapshot = nil
  end
end

-- Replay the last change's keystrokes, `count` times (a:dot_repeat).
function M.dot_repeat(dv, count)
  if not M.last_change_keys then return end
  local was = M.replaying
  M.replaying = true
  for _ = 1, count or 1 do replay_change(dv) end
  M.replaying = was
end

function M.escape(dv)
  local v = vstate(dv)
  if not v then return end
  local a = M.adapter(dv)
  local handled = shared.key(a, { type = "key", key = "esc" }, M.replaying)
  -- An Esc that cancelled a half-typed command ("d<Esc>") ends its
  -- recording too, or the dropped keys would prefix the next change.
  if v.mode == "normal" then M.command_done(dv) end
  if not handled then
    -- Idle Esc in normal mode: drop extra cursors and any selection.
    if v.cursors then M.clear_cursors(dv) end
    a:clear_selection()
  end
end

-- The ":" / "/" / "?" line is the studio's command view (a:prompt); what is
-- typed there goes back to the grammar, whose ex line asks this file first
-- (a:ex -> M.run_ex). No command view (a headless test): nothing opens.
function M.prompt(dv, kind)
  if not core.command_view then return end
  local label = (kind == "fwd") and "/" or (kind == "bwd") and "?" or ""
  core.command_view:enter(label, function(text)
    shared.prompt_done(M.adapter(dv), kind, text)
  end)
end

-- Search entry points for callers outside the keyboard path; n N * # are the
-- grammar's own.
function M.do_search(dv, text, reverse)
  vstate(dv)
  shared.search(M.adapter(dv), text, reverse and -1 or 1)
end
function M.search_next(dv, opposite)
  vstate(dv)
  shared.command(M.adapter(dv), opposite and "N" or "n")
end
function M.search_word(dv, reverse)
  vstate(dv)
  shared.command(M.adapter(dv), reverse and "#" or "*")
end


-- ---- ex helpers: whole lines on the Doc ------------------------------------

local function remove_lines(doc, minl, maxl)
  minl, maxl = math.max(1, minl), math.min(#doc.lines, maxl)
  if maxl < #doc.lines then
    doc:remove(minl, 1, maxl + 1, 1)
  else
    local sl = minl > 1 and minl - 1 or 1
    local sc = minl > 1 and math.huge or 1
    doc:remove(sl, sc, maxl, math.huge)
  end
end

local function linewise_text(doc, minl, maxl)
  local t = {}
  for i = math.max(1, minl), math.min(#doc.lines, maxl) do t[#t + 1] = doc.lines[i] end
  local s = table.concat(t)
  if s:sub(-1) ~= "\n" then s = s .. "\n" end -- last line has no trailing \n
  return s
end


-- ---- ex commands (:) -------------------------------------------------------

-- Pure parser: split an ex command line into a range, a command word, a bang,
-- an argument, and (for :s) the parsed substitution. Takes no editor state, so
-- it is directly unit-testable; addresses are resolved against the doc later.
--
-- Returns { range, cmd, bang, arg, sub } where:
--   range = nil | { whole = true } | { a = <addr> } | { a = <addr>, b = <addr> }
--   addr  = a line number, "." (current), or "$" (last)
--   sub   = { pattern, replacement, flags } for :s, else nil
function M.parse_ex(str)
  str = str:gsub("^:", ""):gsub("^%s+", "")
  local pos = 1
  local function peek() return str:sub(pos, pos) end
  local function read_addr()
    local c = peek()
    if c == "." then pos = pos + 1; return "." end
    if c == "$" then pos = pos + 1; return "$" end
    local num = str:match("^%d+", pos)
    if num then pos = pos + #num; return tonumber(num) end
    return nil
  end

  local range
  if peek() == "%" then
    pos = pos + 1
    range = { whole = true }
  else
    local a = read_addr()
    if a ~= nil then
      if peek() == "," or peek() == ";" then
        pos = pos + 1
        range = { a = a, b = read_addr() or "." }
      else
        range = { a = a }
      end
    end
  end

  local rest = str:sub(pos):gsub("^%s+", "")
  local cmd = rest:match("^%a+")
  if not cmd then
    -- a bare address (":10", ":%") with no command means "go there".
    return { range = range, cmd = range and "goto" or "" }
  end

  local after = rest:sub(#cmd + 1)
  local bang = false
  if after:sub(1, 1) == "!" then bang = true; after = after:sub(2) end

  local sub
  if cmd == "s" or cmd == "substitute" then
    local delim = after:sub(1, 1)
    if delim ~= "" and not delim:match("[%w%s]") then
      local rec = {}
      for part in (after:sub(2) .. delim):gmatch("(.-)" .. "%" .. delim) do
        rec[#rec + 1] = part
      end
      sub = { pattern = rec[1] or "", replacement = rec[2] or "",
              flags = (rec[3] or ""):gsub("%s+$", "") }
    end
  end

  return { range = range, cmd = cmd, bang = bang,
           arg = after:gsub("^%s+", ""), sub = sub }
end

-- Substitute `pattern`->`replacement` (Lua patterns) across lines l1..l2.
local function ex_substitute(dv, l1, l2, sub)
  local doc = dv.doc
  local all = sub.flags:find("g") ~= nil
  local last
  for i = l1, l2 do
    local ln = doc.lines[i]
    local has_nl = ln:sub(-1) == "\n"
    local bodytext = has_nl and ln:sub(1, -2) or ln
    local ok, newbody = pcall(function()
      return all and (bodytext:gsub(sub.pattern, sub.replacement))
                  or (bodytext:gsub(sub.pattern, sub.replacement, 1))
    end)
    if not ok then core.error("bad pattern: %s", sub.pattern); return end
    if newbody ~= bodytext then
      doc:remove(i, 1, i, #bodytext + 1)
      if newbody ~= "" then doc:insert(i, 1, newbody) end
      last = i
    end
  end
  if last then doc:set_selection(last, 1) end
end

-- Resolve `arg` (a trailing address for :m / :t) to a line number.
local function resolve_arg_addr(doc, cur, arg)
  arg = arg:gsub("%s+", "")
  if arg == "." then return cur end
  if arg == "$" then return #doc.lines end
  if arg == "0" then return 0 end
  local n = tonumber(arg)
  return n
end

function M.run_ex(dv, str)
  local p = M.parse_ex(str)
  local doc = dv.doc
  local cur = doc:get_selection()

  local function resolve(addr)
    if addr == "." then return cur end
    if addr == "$" then return #doc.lines end
    if type(addr) == "number" then return addr end
    return cur
  end

  local l1, l2
  if p.range then
    if p.range.whole then l1, l2 = 1, #doc.lines
    elseif p.range.b ~= nil then l1, l2 = resolve(p.range.a), resolve(p.range.b)
    else l1 = resolve(p.range.a); l2 = l1 end
    if l1 > l2 then l1, l2 = l2, l1 end
    l1 = math.max(1, math.min(l1, #doc.lines))
    l2 = math.max(1, math.min(l2, #doc.lines))
  end

  local cmd = p.cmd
  if cmd == "" then
    return
  elseif cmd == "goto" then
    shared.push_jump(M.adapter(dv))
    doc:set_selection(l2, 1); pcall(dv.scroll_to_line, dv, l2, true)
  elseif cmd == "w" or cmd == "write" then
    command.perform("doc:save")
  elseif cmd == "q" or cmd == "quit" then
    command.perform("root:close")
  elseif cmd == "wq" or cmd == "x" or cmd == "xit" then
    command.perform("doc:save"); command.perform("root:close")
  elseif cmd == "d" or cmd == "delete" then
    l1, l2 = l1 or cur, l2 or cur
    M.set_register(linewise_text(doc, l1, l2), true)
    remove_lines(doc, l1, l2)
    local nl = math.min(l1, #doc.lines)
    doc:set_selection(nl, 1)
  elseif cmd == "y" or cmd == "yank" then
    l1, l2 = l1 or cur, l2 or cur
    M.set_register(linewise_text(doc, l1, l2), true)
  elseif cmd == "s" or cmd == "substitute" then
    if p.sub then ex_substitute(dv, l1 or cur, l2 or cur, p.sub)
    else core.error("bad :substitute") end
  elseif cmd == "m" or cmd == "move" or cmd == "t" or cmd == "co" or cmd == "copy" then
    l1, l2 = l1 or cur, l2 or cur
    local dest = resolve_arg_addr(doc, cur, p.arg)
    if not dest then core.error("bad destination"); return end
    local text = linewise_text(doc, l1, l2)
    local moving = (cmd == "m" or cmd == "move")
    if moving then remove_lines(doc, l1, l2); if dest > l2 then dest = dest - (l2 - l1 + 1) end end
    if dest <= 0 then doc:insert(1, 1, text)
    else doc:insert(dest, math.huge, "\n" .. text:gsub("\n$", "")) end
  elseif cmd == "noh" or cmd == "nohlsearch" then
    -- Nothing to clear: the editor does not highlight search matches.
  elseif cmd == "set" then
    if p.arg == "vim" then vimmode.set("on")
    elseif p.arg == "novim" then vimmode.set("off") end
  else
    core.error("not an editor command: %s", cmd)
  end
end
-- ---- integration hooks (caret shape + status chip) -------------------------

-- Consumed by docview.lua: "block" in normal/visual, "bar" in insert, nil when
-- vim is off (the editor draws its usual blinking bar).
function core.vim_caret(dv)
  if not M.enabled then return nil end
  if getmetatable(dv) ~= DocView then return nil end
  local v = vstate(dv)
  if not v then return nil end
  return v.mode == "insert" and "bar" or "block"
end

local MODE_LABEL = { normal = "NORMAL", insert = "INSERT", visual = "VISUAL",
                     vline = "V-LINE", vblock = "V-BLOCK" }

-- Consumed by statusview.lua: a small item list spliced onto the left group.
function core.vim_status(dv)
  if not M.enabled then return nil end
  if getmetatable(dv) ~= DocView then return nil end
  local v = vstate(dv)
  if not v then return nil end
  local a = rawget(dv, "_vimdoc")
  local pend = a and shared.pending_keys(a) or ""
  local items = { style.accent, style.font, MODE_LABEL[v.mode] or v.mode:upper() }
  if v.cursors and #v.cursors > 1 then
    items[#items + 1] = style.dim
    items[#items + 1] = " " .. #v.cursors .. " cursors"
  end
  if pend ~= "" then items[#items + 1] = style.dim; items[#items + 1] = " " .. pend end
  local rec = a and shared.recording(a)
  if rec then items[#items + 1] = style.accent; items[#items + 1] = " recording @" .. rec end
  return items
end

-- Consumed by docview.lua draw_line_body: draw the block-selection column and
-- any extra multi-cursor carets that fall on line `idx`.
function core.vim_overlay(dv, idx, x, y)
  if not M.enabled then return end
  if getmetatable(dv) ~= DocView then return end
  local v = rawget(dv, "vim")
  if not v then return end
  local lh = dv:get_line_height()
  if v.mode == "vblock" and v.block then
    local minl, maxl, minc, maxc = M.block_bounds(v)
    if idx >= minl and idx <= maxl then
      local x1 = x + dv:get_col_x_offset(idx, minc)
      local x2 = x + dv:get_col_x_offset(idx, maxc + 1)
      renderer.draw_rect(x1, y, math.max(x2 - x1, 2), lh, style.selection)
    end
  end
  if v.cursors then
    for _, cur in ipairs(v.cursors) do
      if cur[1] == idx then
        local x1 = x + dv:get_col_x_offset(idx, cur[2])
        renderer.draw_rect(x1, y, style.caret_width * 2, lh, style.caret)
      end
    end
  end
end


-- ---- input plumbing: wrap DocView:on_text_input ----------------------------

local orig_on_text_input = DocView.on_text_input
function DocView:on_text_input(text)
  if M.enabled then
    local v = vstate(self)
    if v and v.mode ~= "insert" then
      M.on_char(self, text)
      return
    end
    -- typing in insert mode: into a live macro recording...
    if v then macro_record(self, { key = "char", char = text }) end
    -- ...any active dot-repeat recording...
    if v and M.rec_active and not M.replaying then
      M.rec = M.rec .. text
    end
    -- ...and into a block-insert accumulator, to replicate on escape.
    if v and v.binsert and not M.replaying then
      v.binsert.text = v.binsert.text .. text
    end
  end
  orig_on_text_input(self, text)
end


-- ---- commands + keymap -----------------------------------------------------

-- vim is active on a real editor DocView (any mode).
local function editing()
  if not M.enabled then return false end
  local av = core.active_view
  if getmetatable(av) ~= DocView then return false end
  return vstate(av) ~= nil
end

-- ...and specifically not in insert mode -- so the destructive doc bindings
-- fall through to their defaults while typing.
local function editing_cmd()
  return editing() and core.active_view.vim.mode ~= "insert"
end

command.add(editing, {
  ["vim:normal-mode"] = function() M.escape(core.active_view) end,
})

-- Backspace, Delete and Enter in normal mode are vim's h, x and + (a count
-- or a pending operator applies to them as to the letters).
command.add(editing_cmd, {
  ["vim:backspace"] = function() M.on_char(core.active_view, "h") end,
  ["vim:delete"] = function() M.on_char(core.active_view, "x") end,
  ["vim:return"] = function() M.on_char(core.active_view, "+") end,
  ["vim:tab"] = function() end,
  ["vim:shift-tab"] = function() end,
  -- Ctrl-R and the jumplist are the grammar's; it records these keys itself.
  ["vim:redo"] = function()
    shared.key(M.adapter(core.active_view), { type = "key", key = "ctrl", char = "r" })
  end,
  ["vim:jump-older"] = function()
    shared.key(M.adapter(core.active_view), { type = "key", key = "ctrl", char = "o" })
  end,
  ["vim:jump-newer"] = function()
    shared.key(M.adapter(core.active_view), { type = "key", key = "ctrl", char = "i" })
  end,
  ["vim:half-page-down"] = function()
    local dv = core.active_view; local doc = dv.doc
    local min, max = dv:get_visible_line_range()
    local half = math.max(1, math.floor((max - min) / 2))
    local l, c = doc:get_selection()
    doc:set_selection(math.min(l + half, #doc.lines), c)
  end,
  ["vim:half-page-up"] = function()
    local dv = core.active_view; local doc = dv.doc
    local min, max = dv:get_visible_line_range()
    local half = math.max(1, math.floor((max - min) / 2))
    local l, c = doc:get_selection()
    doc:set_selection(math.max(l - half, 1), c)
  end,
  ["vim:visual-block"] = function()
    local dv = core.active_view
    macro_record(dv, { key = "ctrl", char = "v" })
    toggle_vblock(dv)
  end,
  ["vim:add-cursor-next-match"] = function() M.add_cursor_next(core.active_view) end,
  ["vim:add-cursors-all-matches"] = function()
    local n = M.add_cursor_all(core.active_view)
    core.log(n > 0 and (n .. " cursors") or "no matches")
  end,
  ["vim:clear-cursors"] = function() M.clear_cursors(core.active_view) end,
})

-- Insert-mode Backspace / Delete / Enter / Tab run lite's own doc commands and
-- never reach on_text_input, so a live recording would miss them. These sit in
-- front only while recording in insert mode: note the key, then do exactly
-- what the default binding does.
local INSERT_DOC_CMD = { backspace = "doc:backspace", delete = "doc:delete",
                         enter = "doc:newline", tab = "doc:indent" }
local function recording_insert()
  if not editing() then return false end
  local dv = core.active_view
  local a = rawget(dv, "_vimdoc")
  return dv.vim.mode == "insert" and a ~= nil and shared.recording(a) ~= nil
end
local rec_cmds = {}
for key, cmd in pairs(INSERT_DOC_CMD) do
  rec_cmds["vim:record-" .. key] = function()
    macro_record(core.active_view, { key = key })
    command.perform(cmd)
  end
end
command.add(recording_insert, rec_cmds)

-- Macro replay (the shared grammar's a:feed): each recorded key goes back
-- through the path the keyboard took, so it means on replay what it meant
-- when typed -- insert-mode text through on_text_input (and so into a block
-- insert), Ctrl-V to this file, the rest to the grammar.
feed = function(a, ev)
  local dv = a.dv
  local v = vstate(dv)
  if not v then return end
  if ev.key == "char" then
    if v.mode == "insert" then dv:on_text_input(ev.char) else M.on_char(dv, ev.char) end
  elseif ev.key == "esc" or ev.key == "escape" then
    M.escape(dv)
  elseif ev.key == "ctrl" then
    if (ev.char or ""):lower() == "v" then
      if v.mode ~= "insert" then toggle_vblock(dv) end
    else
      shared.key(a, ev)
    end
  elseif v.mode == "insert" and INSERT_DOC_CMD[ev.key] then
    command.perform(INSERT_DOC_CMD[ev.key])
  end
end

-- The non-vim entry aliases into the same machinery: the replay engine is
-- the multi-cursor engine, so spawning cursors turns vim on and says so.
command.add("core.docview", {
  ["doc:cursors-at-all-matches"] = function()
    local dv = core.active_view
    if not M.enabled then
      vimmode.set("on")
      M.enabled = true
      vstate(dv).mode = "normal"
      core.log("multi-cursor uses the vim engine; vim mode enabled")
    end
    local n = M.add_cursor_all(dv)
    core.log(n > 0 and (n .. " cursors; edit once, it fans to all") or "no matches")
  end,
})

-- Toggle is always available (predicate is unconditional) so vim can be turned
-- on at runtime without a restart.
command.add(nil, {
  ["vim:toggle"] = function()
    vimmode.set(vimmode.enabled() and "off" or "on")
    M.enabled = vimmode.enabled()
    if M.enabled and getmetatable(core.active_view) == DocView then
      vstate(core.active_view).mode = "normal"
    end
    core.log("vim mode %s", M.enabled and "enabled" or "disabled")
  end,
})

-- Prepend the modal bindings for keys that would otherwise run a destructive or
-- unwanted doc command in normal mode. Because keymap.add prepends and
-- command.perform skips a command whose predicate fails, each of these falls
-- through to its original binding when vim is off or we're in insert mode.
keymap.add { ["alt+shift+m"] = "doc:cursors-at-all-matches" }

keymap.add {
  ["escape"] = "vim:normal-mode",
  ["backspace"] = "vim:backspace",
  ["shift+backspace"] = "vim:backspace",
  ["delete"] = "vim:delete",
  ["shift+delete"] = "vim:delete",
  ["return"] = "vim:return",
  ["keypad enter"] = "vim:return",
  ["tab"] = "vim:tab",
  ["shift+tab"] = "vim:shift-tab",
  ["ctrl+r"] = "vim:redo",
  ["ctrl+d"] = "vim:half-page-down",
  ["ctrl+u"] = "vim:half-page-up",
  ["ctrl+v"] = "vim:visual-block",
  ["ctrl+n"] = "vim:add-cursor-next-match",
  ["ctrl+o"] = "vim:jump-older",
  ["ctrl+i"] = "vim:jump-newer",
}

keymap.add {
  ["backspace"] = "vim:record-backspace",
  ["shift+backspace"] = "vim:record-backspace",
  ["delete"] = "vim:record-delete",
  ["return"] = "vim:record-enter",
  ["keypad enter"] = "vim:record-enter",
  ["tab"] = "vim:record-tab",
}


return M
