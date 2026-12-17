-- BMUX-27 (find half): search a pane's replicated history in the cTUI.
local Find = require 'bmux.scrollfind'
local function row(text)
  local cells = {}
  for _, ch in utf8.codes(text) do cells[#cells + 1] = { text = utf8.char(ch), width = 1 } end
  return { cells = cells }
end
local function wide(a, b) -- a wide cluster takes two cells: the second is width 0
  return { cells = { { text = a, width = 2 }, { text = '', width = 0 }, { text = b, width = 1 } } }
end
local snap = { scrollback = { rows = { row('alpha one'), row('beta'), row('ALPHA two'), wide('界', 'x') } },
  screen = { row('gamma'), row('alpha three'), row('$ ') } }
local lines, count = Find.lines(snap)
assert(#lines == 7 and count == 4, 'history then screen')
local m = assert(Find.search(snap, 'alpha', nil, -1))
assert(m.line == 6 and m.first == 1 and m.last == 5, 'newest match first, going up')
m = assert(Find.search(snap, 'alpha', m.line, -1))
assert(m.line == 3, 'next older match is case-insensitive')
m = assert(Find.search(snap, 'alpha', m.line, -1))
assert(m.line == 1, 'oldest')
m = assert(Find.search(snap, 'alpha', m.line, -1))
assert(m.line == 6, 'wraps to the newest')
m = assert(Find.search(snap, 'alpha', 6, 1))
assert(m.line == 1, 'N walks newer and wraps')
m = assert(Find.search(snap, 'two', nil, -1))
assert(m.line == 3 and m.first == 7 and m.last == 9, 'match cells inside a row')
m = assert(Find.search(snap, 'x', nil, -1))
assert(m.line == 4 and m.first == 3 and m.last == 3, 'a wide cluster counts as its cells')
assert(Find.search(snap, 'nothing', nil, -1) == nil, 'no match')
assert(Find.search(snap, '', nil, -1) == nil and Find.search({}, 'a') == nil, 'empty needle or snapshot')
assert(Find.search(snap, '.', nil, -1) == nil, 'plain text, not a pattern')
-- offsets: the match shows in the pane, the live screen needs none
assert(Find.offset_for(snap, 6, 3) == 0, 'a match on the screen needs no scroll')
local off = Find.offset_for(snap, 1, 3)
assert(off == 4, 'the oldest line scrolls the whole history back: ' .. off)
local top = count + 1 - Find.offset_for(snap, 3, 3)
assert(top <= 3 and 3 <= top + 2, 'the match lies in the visible rows')
print('bmux_scrollfind: history order, case-insensitive plain search, n/N with wrap, cell spans, offsets pass')
return 0
