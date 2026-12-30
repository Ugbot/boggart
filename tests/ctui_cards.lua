-- tests/ctui_cards.lua -- the cTUI transcript as cards (BMUX-324):
--   * unit: a finished thinking card collapses to one line (the live one does
--     not), a long command output folds, Ctrl-T selects cards and Enter opens
--     or closes the selected one only, / searches with highlights, n/N step
--   * the real `boggart --tui` against a stand-in model that thinks first:
--     the thinking block shows collapsed, Ctrl-T + Enter expands that block,
--     /help's long output is folded, /find selects the matching card
if package.config:sub(1, 1) == '\\' then return 0 end
local Cards = require 'tui.cards'

-- ---- unit ----
local function render(e)
  local out = {}
  for line in (tostring(e.text) .. "\n"):gmatch("(.-)\n") do out[#out + 1] = { { text = line } } end
  return out
end
local function flat(lines)
  local out = {}
  for _, ln in ipairs(lines) do
    local t = {}
    for _, r in ipairs(ln) do t[#t + 1] = r.text end
    out[#out + 1] = table.concat(t)
  end
  return table.concat(out, "\n")
end
local long = {}
for i = 1, 20 do long[i] = "row " .. i end
local think = { role = "thinking", text = "plan A\nplan B\nplan C" }
local entries = { { role = "art", text = "ART" }, { role = "user", text = "hello" }, think,
  { role = "assistant", text = "the Answer is here" }, { role = "system", text = table.concat(long, "\n") } }
local st = {}
local text = flat(Cards.lines(st, entries, 80, render))
assert(text:find("\u{25B8} thinking \u{00B7} 3 lines", 1, true) and not text:find("plan B", 1, true), "finished thinking collapses: " .. text)
assert(text:find("row 6", 1, true) and not text:find("row 7", 1, true) and text:find("14 more lines", 1, true), "long output folds")
st.think = think
assert(flat(Cards.lines(st, entries, 80, render)):find("plan B", 1, true), "the live thinking card streams in full")
st.think = nil
local function key(k, ch) return Cards.key(st, entries, { type = "key", key = k, char = ch }) end
assert(not key("char", "x"), "keys pass through until Ctrl-T")
assert(key("ctrl", "t") and Cards.active(st) and st.cards.sel == 5, "Ctrl-T selects the newest card")
assert(key("enter") and entries[5].open, "Enter opens the selected card")
text = flat(Cards.lines(st, entries, 80, render))
assert(text:find("row 20", 1, true) and text:find("\u{258C} row 1", 1, true), "opened in full, with the selection bar")
key("char", "k"); key("char", "k"); assert(st.cards.sel == 3)
key("enter")
text = flat(Cards.lines(st, entries, 80, render))
assert(text:find("\u{25BE} thinking", 1, true) and text:find("plan B", 1, true), "this thinking card expanded")
assert(entries[5].open and not entries[4].open, "one card at a time")
key("enter"); assert(not flat(Cards.lines(st, entries, 80, render)):find("plan B", 1, true), "and collapses again")
key("char", "g"); assert(st.cards.sel == 2, "g: first card (the art is not a card)")
key("char", "/"); for ch in ("answer"):gmatch(".") do key("char", ch) end
assert(Cards.status(st):find("find: answer_", 1, true))
key("enter")
assert(st.cards.sel == 4 and Cards.status(st):find("1/1", 1, true), "Enter finds the card: " .. Cards.status(st))
local lines = Cards.lines(st, entries, 80, render)
local lit
for _, ln in ipairs(lines) do for _, r in ipairs(ln) do if r.text == "Answer" and r.bg then lit = true end end end
assert(lit, "the match is highlighted in place")
key("char", "n"); assert(st.cards.sel == 4, "n wraps to the only match")
key("char", "/"); for ch in ("plan"):gmatch(".") do key("char", ch) end; key("enter")
assert(st.cards.sel == 3 and think.open, "a match in a collapsed card opens it")
assert(not Cards.key(st, entries, { type = "key", key = "ctrl", char = "c" }), "Ctrl-C still interrupts")
key("esc"); assert(not Cards.active(st), "Escape leaves")
assert(not key("char", "j"), "and keys reach the composer again")
local starts
lines, starts = Cards.lines(st, entries, 80, render)
st.cards.sel, st.cards.follow = 2, true
assert(Cards.scroll(st, starts, #lines, 5) == #lines - 5, "selection scrolls to its card")

-- ---- the real cTUI ----
local uv = require 'uv'; local terminal = require 'terminal'; local json = require 'json'
local dir = assert(uv.fs_mkdtemp(sys.tmpdir()..'/t15-ctui-cards-XXXXXX'))
assert(uv.fs_mkdir(dir .. '/home', 448)); assert(uv.fs_mkdir(dir .. '/work', 448))
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local f = assert(io.open(dir .. '/script.json', 'w'))
f:write(json.encode({ { thinking = "first weigh it\nthen STEPTWO\nthen decide", text = "final ANSWER here" } }))
f:close()
local srv = io.popen(string.format('python3 %q %q 60 %q', uv.cwd() .. '/tests/fixtures/http/messages_server.py',
  dir .. '/requests.jsonl', dir .. '/script.json'), 'r')
local port = tonumber(srv:read('l'))
assert(port, 'stand-in model started')
local child
local function screen()
  local out = {}; local _, rows = child:geometry()
  for y = 1, rows do for _, c in ipairs(child:row(y).cells) do if c.width > 0 then out[#out + 1] = c.text end end; out[#out + 1] = '\n' end
  return table.concat(out)
end
local function await(check, label)
  local deadline = uv.hrtime() + 20e9
  repeat uv.run('nowait'); if child then child:events(); child:replies() end
    if check() then return end; uv.sleep(10) until uv.hrtime() > deadline
  error((label or 'deadline') .. '\n' .. screen())
end
local function has(s) return screen():find(s, 1, true) end
local ok, why = xpcall(function()
  child = assert(terminal.open{ cmd = uv.exepath(), args = { '--tui', '--model', 'claude-test-local' }, cwd = dir .. '/work',
    cols = 100, rows = 40, history = 0,
    env = { 'HOME=' .. dir .. '/home', 'BOGGART_HOME=' .. dir .. '/home/.boggart', 'TERM=xterm-256color',
      'ANTHROPIC_API_KEY=test-key', 'ANTHROPIC_BASE_URL=http://127.0.0.1:' .. port, 'PATH=' .. (os.getenv('PATH') or '') } })
  await(function() return has('Enter') or has('ctx') end, 'the cTUI is up')
  child:write('go\r')
  await(function() return has('final ANSWER here') and not has('working') end, 'the turn ends')
  await(function() return has('\u{25B8} thinking \u{00B7} 3 lines') and not has('STEPTWO') end, 'the thinking block is collapsed')
  child:write('\20')
  await(function() return has('cards:') end, 'Ctrl-T selects cards')
  child:write('k'); child:write('\r')
  await(function() return has('STEPTWO') and has('\u{25BE} thinking') end, 'Enter expands the thinking card')
  child:write('\27'); await(function() return not has('cards:') end, 'Escape leaves the cards')
  -- /help prints well over the fold as one system card
  child:write('/help\r')
  await(function() return has('more lines (Ctrl-T, Enter expands)') end, 'long command output is folded')
  child:write('/find ANSWER\r')
  await(function() return has('find: ANSWER 1/1') end, '/find selects the matching card')
  child:write('\27'); await(function() return not has('find: ANSWER') end)
end, debug.traceback)
if child then
  child:write('\4'); pcall(child.write, child, '/quit\r')
  local deadline = uv.hrtime() + 3e9
  while uv.hrtime() < deadline and not child:process_state().exited do uv.run('nowait'); uv.sleep(20) end
  child:close()
end
os.execute(string.format('curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1', port))
srv:close()
os.execute('rm -rf ' .. q(dir))
assert(ok, why)
print('ctui_cards: thinking collapse, per-card expand, folded output, transcript search pass')
return 0
