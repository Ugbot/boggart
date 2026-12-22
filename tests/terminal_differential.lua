-- BMUX-23: differential replay against the pinned Ghostty VT oracle.
-- tools/ghostty/capture_differential.py fed each stream to libghostty-vt and
-- stored the final grid; here the native core gets the same chunks and must
-- produce the same cells, cursor, modes and scrollback.
local terminal = require 'terminal'
local json = require 'json'

local path = os.getenv('BOGGART_DIFFERENTIAL_FIXTURE') or 'tests/fixtures/ghostty-differential.json'
-- Live fuzz runs pass STRICT: fresh streams have no recorded divergences.
local strict = os.getenv('BOGGART_DIFFERENTIAL_STRICT') == '1'
local f = assert(io.open(path, 'rb'))
local fixture = json.decode(f:read('a')); f:close()
assert(fixture.schema == 1 and fixture.grapheme_mode == true and fixture.history_limit == 2000,
  'unexpected differential fixture header')
if not os.getenv('BOGGART_DIFFERENTIAL_FIXTURE') then
  -- The corpus generator and its capture travel together: an edited generator
  -- with an old capture would test streams nobody ran through the oracle.
  local g = assert(io.open('tools/ghostty/differential_cases.py', 'rb'))
  local generator = g:read('a'); g:close()
  assert(require('hash_c').sha256(generator) == fixture.cases_sha256,
    'tools/ghostty/differential_cases.py changed; recapture with tools/ghostty/capture_differential.py')
end

-- The ratchet: every divergence the native core still has, keyed by case and
-- holding the first differing path and values. A case may only diverge in
-- exactly the recorded way; a new or changed divergence fails, and so does a
-- recorded one that now matches, so the file can only shrink as fixes land.
-- BOGGART_DIFFERENTIAL_UPDATE=1 rewrites it from the current core; review the
-- diff, which should only ever remove lines.
local known_path = 'tests/fixtures/ghostty-differential-known.json'
local update = os.getenv('BOGGART_DIFFERENTIAL_UPDATE') == '1'
local KNOWN = {}
if not strict and not update then
  local kf = assert(io.open(known_path, 'rb'))
  local recorded = json.decode(kf:read('a')); kf:close()
  assert(recorded.fixture_cases_sha256 == fixture.cases_sha256,
    'divergence record predates the corpus; recapture, then rerun with BOGGART_DIFFERENTIAL_UPDATE=1')
  KNOWN = recorded.divergences
end

local function compact_rows(input)
  local out = {}
  for y, row in ipairs(input) do
    local cells = { row.wrapped }
    for _, c in ipairs(row.cells) do
      local cps, uri = {}, {}
      for _, cp in utf8.codes(c.text) do cps[#cps + 1] = cp end
      if c.link then for i = 1, #c.link.uri do uri[i] = c.link.uri:byte(i) end end
      local head, protected = c.flags & 4 ~= 0, c.flags & 2 ~= 0
      local s = c.style
      if #cps == 0 and c.width == 1 and not head and not protected and s.fg == 0 and s.bg == 0
          and s.underline == 0 and s.attrs == 0 and #uri == 0 then
        cells[#cells + 1] = 0
      else
        cells[#cells + 1] = { cps, c.width, head and 1 or 0, protected and 1 or 0,
          s.fg, s.bg, s.underline, s.attrs, uri }
      end
    end
    while #cells > 1 and cells[#cells] == 0 do cells[#cells] = nil end
    out[y] = cells
  end
  return out
end

local function native(case)
  local t <close> = terminal.new(case.columns, case.rows, fixture.history_limit)
  for _, hex in ipairs(case.feeds) do
    t:feed((hex:gsub('..', function(pair) return string.char(tonumber(pair, 16)) end)))
  end
  local s = t:snapshot(true)
  return { cols = s.cols, rows = s.rows, x = s.state.col - 1, y = s.state.row - 1,
    pending_wrap = s.state.pending_wrap, alternate = s.state.alternate,
    screen = compact_rows(s.screen), scrollback = compact_rows(s.scrollback) }
end

local function show(v)
  if type(v) ~= 'table' then return tostring(v) end
  local parts = {}
  for i = 1, #v do parts[i] = show(v[i]) end
  return '[' .. table.concat(parts, ',') .. ']'
end

-- Returns the first differing path, naming the row and column for cells.
local function diff(actual, expected, where)
  if type(actual) ~= type(expected) then
    return where .. ': expected ' .. show(expected) .. ', got ' .. show(actual)
  end
  if type(expected) ~= 'table' then
    if actual ~= expected then return where .. ': expected ' .. show(expected) .. ', got ' .. show(actual) end
    return nil
  end
  local n = math.max(#actual, #expected)
  -- Sorted keys: the recorded first difference must not depend on hash order.
  local keys = {}
  for k in pairs(expected) do if type(k) ~= 'number' then keys[#keys + 1] = k end end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local d = diff(actual[k], expected[k], where .. '.' .. k); if d then return d end
  end
  for i = 1, n do
    local d = diff(actual[i], expected[i], where .. '[' .. i .. ']'); if d then return d end
  end
  return nil
end

local counts, failures, fixed, current = {}, {}, {}, {}
local names = {}
for _, case in ipairs(fixture.cases) do
  counts[case.family] = (counts[case.family] or 0) + 1
  names[case.name] = true
  local ok, result = pcall(native, case)
  local divergence
  if ok then divergence = diff(result, case.expected, case.name)
  else divergence = case.name .. ': ' .. tostring(result) end
  if divergence then current[case.name] = divergence end
  local known = KNOWN[case.name]
  if divergence and divergence ~= known then
    failures[#failures + 1] = divergence .. (known and ('\n    (recorded: ' .. known .. ')') or '')
  elseif known and not divergence then
    fixed[#fixed + 1] = case.name
  end
end

if update then
  local keys = {}
  for name in pairs(current) do keys[#keys + 1] = name end
  table.sort(keys)
  local lines = {}
  for i, name in ipairs(keys) do
    lines[i] = '    ' .. json.encode(name) .. ': ' .. json.encode(current[name])
  end
  local out = assert(io.open(known_path, 'wb'))
  out:write('{\n  "schema": 1,\n  "fixture_cases_sha256": ', json.encode(fixture.cases_sha256),
    ',\n  "divergences": {\n', table.concat(lines, ',\n'), '\n  }\n}\n')
  out:close()
  print(('recorded %d divergence(s) in %s'):format(#keys, known_path))
  return
end

for name in pairs(KNOWN) do
  assert(names[name], 'recorded divergence names no corpus case: ' .. name)
end
local problems = {}
if #failures > 0 then
  problems[#problems + 1] = ('%d case(s) diverge from libghostty-vt in an unrecorded way:\n  %s')
    :format(#failures, table.concat(failures, '\n  '))
end
if #fixed > 0 then
  table.sort(fixed)
  problems[#problems + 1] = 'now match the oracle; rerun with BOGGART_DIFFERENTIAL_UPDATE=1 to drop: '
    .. table.concat(fixed, ', ')
end
if #problems > 0 then error(table.concat(problems, '\n')) end
local known_count = 0
for _ in pairs(KNOWN) do known_count = known_count + 1 end
local parts = {}
for family, n in pairs(counts) do parts[#parts + 1] = family .. ' ' .. n end
table.sort(parts)
print(('Ghostty differential: %s; %d recorded divergence(s)'):format(table.concat(parts, ', '), known_count))
