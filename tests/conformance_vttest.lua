-- vttest (Per Lindberg, Thomas E. Dickey) driven by a script against the
-- native core on a PTY. Opt-in: tools/conformance/fetch.sh DIR, then
-- BOGGART_CONFORMANCE_DIR=DIR.
--
-- vttest prints a page, says in words what it should look like, and waits for
-- RETURN; it leaves the judging to a person. tests/fixtures/vttest-screens.txt
-- holds the pages as judged against those words, and this suite compares.
-- BOGGART_CONFORMANCE_UPDATE=1 rewrites them: read the pages again.
if package.config:sub(1, 1) == '\\' then print 'conformance_vttest: skipped (no PTY host)'; os.exit(77) end
local host = dofile 'tools/conformance/host.lua'
local dir, root = host.checkout 'vttest'
if not dir then print('conformance_vttest: skipped (' .. root .. ')'); os.exit(77) end
local program = root .. '/vttest-build/vttest'
local built = io.open(program)
if not built then print('conformance_vttest: skipped (vttest is not built in ' .. root .. ')'); os.exit(77) end
built:close()
local FIXTURE = 'tests/fixtures/vttest-screens.txt'
local update = os.getenv 'BOGGART_CONFORMANCE_UPDATE' == '1'

-- One page: its text, then each run of cells with attributes, as
-- "~ROW FIRST-LAST ATTRS UNDERLINE". Blank rows at the end are dropped.
local function page(t)
  local out, runs = {}, {}
  for y, line in ipairs(host.lines(t)) do out[y] = '|' .. line end
  while out[#out] == '|' do out[#out] = nil end
  for y, row in ipairs(t:snapshot().screen) do
    local from, key
    for x = 1, #row.cells + 1 do
      local style = row.cells[x] and row.cells[x].style
      local k = style and (style.attrs ~= 0 or style.underline ~= 0) and ('%d %d'):format(style.attrs, style.underline) or nil
      if k ~= key then
        if key then runs[#runs + 1] = ('~%d %d-%d %s'):format(y, from, x - 1, key) end
        from, key = x, k
      end
    end
  end
  return table.concat(out, '\n') .. (#runs > 0 and '\n' .. table.concat(runs, '\n') or '')
end

-- vttest waits right after a prompt, so the cursor standing there means the
-- page is complete. The prompt just answered still qualifies until something
-- new is printed; the terminal's own echo of a key moves the cursor.
local function prompt(session, text)
  return function(_, t)
    if t:process_state().bytes_read <= session.answered then return false end
    local state = t:snapshot().state
    local line = host.lines(t)[state.row] or ''
    return (line .. (' '):rep(80)):sub(1, state.col - 1):find(text) ~= nil
  end
end
local PAGE, MENU = 'Push <RETURN>$', 'Enter choice number %(0 %- %d+%): *$'
local function answer(session, keys)
  session.answered = session.terminal:process_state().bytes_read + #keys + 1
  session:send(keys .. '\r')
end
local function vttest(script)
  host.run { cmd = program, args = { '24x80.80' }, env = { 'TERM=xterm', 'PATH=/usr/bin:/bin' }, limit_ms = 1800000,
    script = function(session) session.answered = 0; script(session) end }
end

local pages, order = {}, {}
local function pages_of(name, choice, count)
  vttest(function(session)
    session:wait(prompt(session, MENU))
    answer(session, choice)
    for i = 1, count do
      session:wait(prompt(session, PAGE))
      local key = name .. ' ' .. i
      pages[key] = page(session.terminal); order[#order + 1] = key
      answer(session, '')
    end
  end)
end
pages_of('cursor movements', '1', 6)
pages_of('screen features', '2', 15)
pages_of('insert and delete', '8', 7)

if update then
  local out = { '# vttest pages at the pinned version, as the native core shows them. The text',
    '# is vttest\'s, copyright 1996-2025 Thomas E. Dickey, under its MIT-style licence.' }
  for _, key in ipairs(order) do out[#out + 1] = '== ' .. key .. '\n' .. pages[key] end
  local w = assert(io.open(FIXTURE, 'wb'))
  w:write(table.concat(out, '\n'), '\n'); w:close()
  print(('conformance_vttest: recorded %d pages in %s'):format(#order, FIXTURE))
else
  local want, key = {}, nil
  for line in io.lines(FIXTURE) do
    if line:sub(1, 3) == '== ' then key = line:sub(4); want[key] = {}
    elseif key then table.insert(want[key], line) end
  end
  local problems = {}
  for _, k in ipairs(order) do
    local expected = want[k] and table.concat(want[k], '\n')
    if expected ~= pages[k] then
      problems[#problems + 1] = k .. ', expected:\n' .. tostring(expected) .. '\ngot:\n' .. pages[k]
    end
    want[k] = nil
  end
  for k in pairs(want) do problems[#problems + 1] = k .. ': recorded but not shown' end
  if #problems > 0 then error('vttest pages differ:\n' .. table.concat(problems, '\n'), 0) end
end

-- The report pages show the bytes that came back and vttest's verdict. It
-- reads them with 100 ms sleeps, so on a busy machine a page can miss a good
-- answer: ask again, and fail only on a page that never gets it.
local ATTEMPTS = 25
local function report(name, choices, wanted)
  vttest(function(session)
    session:wait(prompt(session, MENU))
    for i = 1, #choices - 1 do answer(session, choices[i]); session:wait(prompt(session, MENU)) end
    local text
    for _ = 1, ATTEMPTS do
      answer(session, choices[#choices])
      session:wait(prompt(session, PAGE))
      text = host.text(session.terminal)
      local all = true
      for _, w in ipairs(wanted) do all = all and text:find(w, 1, true) ~= nil end
      if all then return end
      answer(session, '')
      session:wait(prompt(session, MENU))
    end
    error(name .. ' never showed ' .. table.concat(wanted, ' and ') .. '; last page:\n' .. text, 0)
  end)
end
report('DSR', { '6', '3' }, { '<27> [ 0 n  -- means "TERMINAL OK"', '<27> [ 5 ; 1 R  -- OK' })
report('DA', { '6', '4' }, { '<27> [ ? 6 2 ; 4 ; 2 2 c  VT200 family' })
report('DA2', { '6', '5' }, { '<27> [ > 0 ; 1 ; 0 c' })
report('DECRQSS SGR', { '11', '2', '5', '3', '6', '3' }, { 'ok (valid request)' })
report('DECRQSS DECSTBM', { '11', '2', '5', '3', '6', '9' }, { 'ok (valid request)' })
print(('conformance_vttest: %d pages and 5 reports passed'):format(#order))
