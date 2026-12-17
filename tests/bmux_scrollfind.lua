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
-- BMUX-289: rows move under a match as output arrives; n/N steps from where
-- the match is now, never from a shifted row
do
  local s1 = { scrollback = { rows = { row('one'), row('needle A'), row('two'), row('needle B') } },
    screen = { row('three'), row('$ ') } }
  local m1 = assert(Find.search(s1, 'needle', nil, -1))
  assert(m1.line == 4 and m1.text == 'needle B', 'newest: B on line 4')
  assert(Find.revalidate(s1, m1) == m1, 'an unmoved match stays as it is')
  -- two lines of output: a full history drops its two oldest rows, so B is now line 2
  local s2 = { scrollback = { rows = { row('needle A'), row('two'), row('needle B'), row('three') } },
    screen = { row('out 1'), row('$ ') } }
  -- the old line 4 now holds 'three'; stepping from it would skip A... from the wrong row
  local moved = assert(Find.revalidate(s2, m1))
  assert(moved.line == 3 and moved.text == 'needle B', 'the match is found where it moved: ' .. moved.line)
  local nxt = assert(Find.search(s2, 'needle', moved.line, -1))
  assert(nxt.line == 1 and nxt.text == 'needle A', 'n from the moved match lands on the next older match')
  -- without revalidation the step would have started from line 4 and landed on B again
  local wrong = Find.search(s2, 'needle', m1.line, -1)
  assert(wrong.text == 'needle B', 'the old line number points at a shifted row (what BMUX-289 fixes)')
  -- the match's row left the history entirely: nil, the caller starts over
  local s3 = { scrollback = { rows = { row('x'), row('y') } }, screen = { row('z'), row('$ ') } }
  assert(Find.revalidate(s3, m1) == nil, 'a match whose row is gone is not kept')
  assert(Find.revalidate(s3, nil) == nil and Find.revalidate(s3, { line = 1 }) == nil, 'no match, no text')
  -- a row with the same text nearest the old line wins (older first)
  local s4 = { scrollback = { rows = { row('needle B'), row('a'), row('needle B'), row('b'), row('c') } },
    screen = { row('needle B') } }
  local near = assert(Find.revalidate(s4, { line = 4, first = 1, last = 6, text = 'needle B' }))
  assert(near.line == 3, 'nearest identical row, older side first: ' .. near.line)
end
print('bmux_scrollfind: BMUX-289 revalidate before stepping; history order, case-insensitive plain search, n/N with wrap, cell spans, offsets pass')
return 0
