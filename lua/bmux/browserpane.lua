-- The browser pane (BMUX-49): an address bar, back/forward/reload, find and
-- devtools over one named browser session, as state and lines of text.
--
-- Nothing here knows what draws it or which engine is behind it. The pane asks
-- for the browser verbs (lua/browser.lua) through `send` and offers its rows
-- through :lines(); the page itself is shown as its accessibility snapshot,
-- the same text an agent on the session reads, so the two can be compared.
--
--   local p = M.new{ session=, url=, send=function(action, args, callback), changed= }
--     callback(why|nil, result): why = {message=, code=}
--   p:load()              show the session if it is running (never starts one)
--   p:moved(revision)     somebody else changed the page: it is read again the next
--                         time it is drawn, so a pane nobody sees asks for nothing
--   p:gone()              the session ended
--   p:go(text)            open what was typed in the address bar
--   p:input(event)        a key or paste event from the terminal front end
--   p:click(x, y)         a click at a cell of the last :lines()
--   p:lines(w, h)         { {text=, kind=}... }, at most h rows of at most w cells
--   p:status()            one word or two for the pane's title
--
-- With pictures=true the front end draws the page itself (Studio): the address,
-- history, find and devtools work as they do here, the page's text is not read,
-- and p:look() takes the place of p:lines(). p:show_text(on) changes over.
local Address = require 'bmux.browseraddress'
local json = require 'json'
local M = {}
local Pane = {}; Pane.__index = Pane

local function clean(s)
  return (tostring(s == nil and '' or s):gsub('[%z\1-\31\127]', ' '):gsub('\194[\128-\159]', ' '))
end

-- Refs are numbered per reader: this pane's own letters keep its reads from
-- renumbering the elements an agent on the same session is about to click.
local function ref_prefix()
  return (assert(require('uv').random(6)):gsub('.', function(c) return string.char(97 + c:byte() % 26) end))
end

function M.new(opts)
  assert(Address.session(opts.session), 'browser session required')
  assert(type(opts.send) == 'function', 'browser transport required')
  return setmetatable({ session = opts.session, home = opts.url, url = opts.url, send = opts.send,
    changed = opts.changed or function() end, refs = opts.refs or ref_prefix(), pictures = opts.pictures == true,
    state = 'new', turn = 0, items = {}, scroll = 0, shown = {} }, Pane)
end

-- ---- reading the page ----------------------------------------------------------

-- One snapshot line: `- role "name" [props] [ref=x1]: "value"`. The name is the
-- page's own text and may itself say [ref=...], so it is stepped over rather
-- than searched.
local function parse_line(line)
  local indent, rest = line:match('^(%s*)%- (.*)$')
  if not indent then return { text = clean(line) } end
  local text = rest:match('^text: (".*")$')
  if text then
    local ok, value = pcall(json.decode, text)
    return { text = indent .. clean(ok and value or text), role = 'text' }
  end
  local role = rest:match('^[%w_-]+')
  if not role then return { text = indent .. clean(rest) } end
  local at = #role + 1
  if rest:sub(at, at + 1) == ' "' then
    at = at + 2
    while at <= #rest and rest:sub(at, at) ~= '"' do at = at + (rest:sub(at, at) == '\\' and 2 or 1) end
    at = at + 1
  end
  local head, props = rest:sub(1, at - 1), rest:sub(at)
  local ref
  props = props:gsub(' %[ref=(%l+%d+)%]', function(r) ref = r; return '' end, 1)
  return { text = indent .. clean(head .. props), role = role, ref = ref, head = clean(head),
    control = ref ~= nil and require('browser').INTERACTIVE[role] == true }
end
M._parse_line = parse_line

local function parse_snapshot(text)
  local items, n = {}, 0
  for line in (tostring(text or '') .. '\n'):gmatch('([^\n]*)\n') do
    n = n + 1
    -- the first two lines are the page and its title, shown in the bar
    if n > 2 and line ~= '' then items[#items + 1] = parse_line(line) end
  end
  return items
end

-- Every action supersedes the one before it: an answer to a page the person
-- has already left must not replace what they are looking at.
function Pane:_begin(state)
  self.turn = self.turn + 1
  self.state, self.error = state, nil
  self.changed()
end
function Pane:_ask(action, args, done)
  local turn = self.turn
  self.send(action, args or {}, function(why, result)
    if self.closed or turn ~= self.turn then return end
    done(why, type(result) == 'table' and result or {})
    self.changed()
  end)
end
function Pane:_fail(why)
  if why.code == 'not_found' then
    self.state, self.items, self.log, self.revision, self.heard = 'off', {}, nil, 0, 0
    self.title = nil
    self.can_back, self.can_forward, self.selected, self.match = nil
    return
  end
  self.error = clean(why.message or 'the browser did not answer')
  self.state = (#self.items > 0 or self.pictures and self.title) and 'ready' or 'failed'
end

-- Still the same line of the page, whatever its value says now?
local function same(a, b) return a and b and a.role == b.role and (a.head or a.text) == (b.head or b.text) end

-- quiet: the page is read again because somebody else changed it. What is on
-- screen stays until the answer is there, and stays usable: the new read numbers
-- its elements with other letters, so a click meanwhile means the one it shows.
function Pane:_read(quiet)
  local function fail(why)
    -- an answer to nobody's question is no news to the person, except the end of it
    if quiet and why.code ~= 'not_found' then self.revision = self.heard else self:_fail(why) end
  end
  if quiet then self.quiet = self.turn end
  self:_ask('info', nil, function(why, at)
    if why then self.quiet = nil; fail(why); return end
    self.can_back, self.can_forward = at.can_back == true, at.can_forward == true
    if self.pictures then
      self.quiet, self.items, self.selected, self.match = nil, {}, nil, nil
      self.revision = math.max(self.revision or 0, tonumber(at.revision) or self.heard or 0)
      self.url, self.title, self.state = clean(at.url), clean(at.title), 'ready'
      if self.devtools then self:_read_log() end
      return
    end
    local refs = quiet and self.shown_refs == self.refs and self.refs .. 'x' or self.refs
    self:_ask('snapshot', { refs = refs, follow = true }, function(why2, page)
      self.quiet = nil
      if why2 then fail(why2); return end
      self.shown_refs = refs
      self.revision = math.max(self.revision or 0, tonumber(page.revision) or 0)
      local url = clean(page.url)
      if url ~= self.url then self.scroll = 0 end
      self.url, self.title = url, clean(page.title)
      local was, found = self.items[self.selected or 0], self.items[self.match or 0]
      self.items = parse_snapshot(page.snapshot)
      -- both point into the rows just replaced; a control still in its place
      -- (its value may have changed) stays the selected one
      local now = self.items[self.selected or 0]
      if quiet then
        if not (now and now.control and same(was, now)) then self.selected = nil end
        if not same(found, self.items[self.match or 0]) then self.match = nil end
      else
        if not (was and now and now.control and now.role == was.role
          and now.ref:match('%d+$') == was.ref:match('%d+$')) then self.selected = nil end
        self.match = nil
      end
      self.state = 'ready'
      if self.devtools then self:_read_log() end
    end)
  end)
end
function Pane:_read_log()
  local kind = self.devtools
  self:_ask(kind, nil, function(why, r)
    if why then self:_fail(why); return end
    if self.devtools ~= kind then return end
    self.log = {}
    for line in (tostring(r.text or '') .. '\n'):gmatch('([^\n]*)\n') do self.log[#self.log + 1] = clean(line) end
  end)
end

function Pane:load() self:_begin('loading'); self:_read() end

function Pane:moved(revision)
  self.heard = math.max(self.heard or 0, revision)
  if self.heard > (self.revision or 0) then self.changed() end
end
function Pane:gone()
  self.heard = 0
  -- an action on its way brings its own answer
  if self.state == 'loading' or self.state == 'off' then return end
  self:_begin('off'); self:_fail{ code = 'not_found' }
end
function Pane:_catch_up()
  if self.closed or self.edit or self.quiet == self.turn or (self.heard or 0) <= (self.revision or 0) then return end
  if self.state == 'off' then self:load()
  elseif self.state == 'ready' or self.state == 'failed' then self:_read(true) end
end

Pane.look = Pane._catch_up
function Pane:show_text(on)
  if self.pictures == not on then return end
  self.pictures = not on
  if self.state == 'ready' or self.state == 'loading' then self:load() end
end

function Pane:_act(action, args)
  self:_begin('loading')
  self:_ask(action, args, function(why)
    if why then self:_fail(why) else self:_read() end
  end)
end

function Pane:go(text)
  local url, why = Address.parse(text)
  if not url then self.error = clean(why); self.changed(); return nil, why end
  self.home = url
  self:_act('navigate', { url = url })
  return url
end
function Pane:step(action)
  if self.state == 'off' then self.error = 'The browser is not running'
  elseif action == 'back' and not self.can_back then self.error = 'Nothing to go back to'
  elseif action == 'forward' and not self.can_forward then self.error = 'Nothing to go forward to'
  else self:_act(action); return end
  self.changed()
end

-- page -> console -> network -> page
function Pane:toggle_devtools()
  self.devtools = self.devtools == nil and 'console' or self.devtools == 'console' and 'network' or nil
  self.log = nil
  -- while a page is on its way its own read fetches the log
  if self.devtools and self.state == 'ready' then self:_read_log() end
  self.changed()
end

-- ---- the page's controls ---------------------------------------------------------

local FIELD = { textbox = true, searchbox = true, combobox = true, spinbutton = true }

function Pane:select(step)
  local n = #self.items
  local at = self.selected or (step > 0 and 0 or n + 1)
  for _ = 1, n do
    at = (at - 1 + step) % n + 1
    if self.items[at].control then self.selected = at; self.reveal = at; return end
  end
  self.error = 'No links, buttons or fields on this page'
end
function Pane:activate(index)
  local item = self.items[index or 0]
  if not (item and item.control) or self.state == 'loading' then return end
  self.selected = index
  if FIELD[item.role] then self.edit = { kind = 'fill', text = '', ref = item.ref }
  else self:_act('click', { ref = item.ref }) end
end

-- step: 1 for the next match, -1 for the previous one
-- In the page itself the browser finds it, marks it and scrolls to it.
local FIND = 'window.find(%s, false, %s, true)'
function Pane:find(step)
  if self.pictures then
    if (self.needle or '') == '' or self.state ~= 'ready' then return end
    self:_ask('eval', { js = FIND:format(json.encode(self.needle), step < 0) }, function(why, r)
      if why then self:_fail(why) elseif r.value ~= true then self.error = 'Not found: ' .. clean(self.needle) end
    end)
    return
  end
  local needle, n = (self.needle or ''):lower(), #self.items
  if needle == '' or n == 0 then return end
  local at = self.match or (step > 0 and 0 or n + 1)
  for _ = 1, n do
    at = (at - 1 + step) % n + 1
    if self.items[at].text:lower():find(needle, 1, true) then self.match = at; self.reveal = at; return end
  end
  self.match = nil; self.error = 'Not found: ' .. clean(self.needle)
end

-- ---- input ---------------------------------------------------------------------

function Pane:_submit()
  local e = self.edit
  if e.kind == 'address' then
    -- a refused address stays in the bar to be corrected
    if self:go(e.text) then self.edit = nil end
    return
  end
  self.edit = nil
  if e.kind == 'find' then self.needle, self.match = e.text, nil; self:find(1)
  else self:_act('fill', { ref = e.ref, text = e.text }) end
end
function Pane:_type(text)
  -- a pasted address often brings its line ending along
  text = text:gsub('[\r\n]+$', ''):gsub('[%z\1-\31\127]', ' ')
  local e = self.edit
  if #e.text + #text <= Address.MAX then e.text = e.text .. text else self.error = 'That is too long' end
end

function Pane:open_address() self.error = nil; self.edit = { kind = 'address', text = self.url or self.home or '' } end

function Pane:input(e)
  if self.closed then return end
  self.changed()
  if self.edit then
    if e.type == 'paste' then self.error = nil; self:_type(e.text or ''); return end
    if e.type ~= 'key' then return end
    self.error = nil
    if e.key == 'esc' then self.edit = nil
    elseif e.key == 'enter' then self:_submit()
    elseif e.key == 'backspace' then self.edit.text = self.edit.text:gsub('[%z\1-\127\194-\244][\128-\191]*$', '')
    -- the address starts as the current one: Ctrl-U clears it, as in a shell
    elseif e.key == 'ctrl' and e.char == 'u' then self.edit.text = ''
    elseif e.key == 'char' and e.char then self:_type(e.char) end
    return
  end
  if e.type ~= 'key' then return end
  self.error = nil
  local key = e.key == 'char' and e.char or e.key
  local page = math.max(1, (self.page_rows or 10) - 1)
  if key == 'o' then self:open_address()
  elseif key == 'b' then self:step('back')
  elseif key == 'f' then self:step('forward')
  elseif key == 'r' then self:step('reload')
  elseif key == 'u' then self:load()
  elseif key == 'd' then self:toggle_devtools()
  elseif key == '/' then self.edit = { kind = 'find', text = '' }
  elseif key == 'n' then self:find(1)
  elseif key == 'N' then self:find(-1)
  elseif key == 'tab' then self:select(e.shift and -1 or 1)
  elseif key == 'enter' then
    if self.state == 'off' or self.state == 'failed' then
      if self.home then self:go(self.home) else self:open_address() end
    else self:activate(self.selected) end
  elseif key == 's' then if self.state == 'ready' then self:_act('press', { key = 'Enter' }) end
  elseif key == 'j' or key == 'down' then self.scroll = self.scroll + 1
  elseif key == 'k' or key == 'up' then self.scroll = self.scroll - 1
  elseif key == 'pagedown' or key == ' ' then self.scroll = self.scroll + page
  elseif key == 'pageup' then self.scroll = self.scroll - page
  elseif key == 'g' then self.scroll = 0
  elseif key == 'G' then self.scroll = math.huge end
end

function Pane:wheel(step) self.scroll = self.scroll + step; self.changed() end

-- The three buttons :lines() paints at the head of the bar.
function Pane:click(x, y)
  if y == 0 then
    self.error = nil
    if x < 3 then self:step('back') elseif x < 6 then self:step('forward')
    elseif x < 9 then self:step('reload') elseif not self.edit then self:open_address() end
  elseif self.shown[y] then self.error = nil; self:activate(self.shown[y]) end
  self.changed()
end

-- ---- drawing -------------------------------------------------------------------

function Pane:status()
  return ({ new = 'browser', loading = 'loading', ready = 'browser', off = 'not running', failed = 'failed' })[self.state]
end

local function wrap(text, w)
  local out = {}
  repeat
    local part = sys.cell_take(text, w)
    -- a character wider than the pane: nothing of this line can be shown
    if part == '' then break end
    out[#out + 1] = part; text = text:sub(#part + 1)
  until text == ''
  if #out == 0 then out[1] = '' end
  return out
end

function Pane:_wrapped(w)
  local c = self.wrapped
  if not c or c.items ~= self.items or c.w ~= w then
    c = { items = self.items, w = w, rows = {}, first = {} }
    for i, item in ipairs(self.items) do
      c.first[i] = #c.rows + 1
      for _, part in ipairs(wrap(item.text, w)) do c.rows[#c.rows + 1] = { text = part, item = i } end
    end
    self.wrapped = c
  end
  return c
end

local HINT = 'o address  b back  f forward  r reload  Tab/Enter controls  / find  d devtools  u re-read'

function Pane:lines(w, h)
  local out = {}
  self.shown = {}
  if w < 1 or h < 1 then return out end
  self:_catch_up()
  local function add(text, kind) out[#out + 1] = { text = sys.cell_take(text, w), kind = kind } end
  local e = self.edit
  if e and e.kind == 'address' then
    -- keep the end being typed in view
    local text = e.text
    while sys.width(text) > math.max(1, w - 10) and text ~= '' do text = text:gsub('^[%z\1-\127\194-\244][\128-\191]*', '', 1) end
    add('         ' .. text .. '_', 'edit')
  else
    add((self.can_back and '[<]' or ' < ') .. (self.can_forward and '[>]' or ' > ') .. '[R]'
      .. (self.state == 'loading' and '~' or ' ') .. (self.url or self.home or 'no address: press o'), 'bar')
  end
  if h < 2 then return out end
  local foot = 1
  local body = h - 1 - foot
  local tools = self.devtools and body >= 6 and math.max(3, body // 3) or 0
  local rows = body - tools
  self.page_rows = rows
  if self.state == 'off' or #self.items == 0 then
    local note = {}
    if self.state == 'off' then
      note[1] = 'Browser session ' .. self.session .. ' is not running.'
      note[2] = self.home and 'Enter opens ' .. self.home or 'Press o and type an address.'
    elseif self.state == 'failed' then note[1] = 'The page did not open.'; note[2] = 'Enter tries again; o types another address.'
    else note[1] = self.state == 'loading' and 'Loading...' or '' end
    for i = 1, math.max(0, rows) do add(note[i] or '', 'note') end
  else
    local c = self:_wrapped(w)
    if self.reveal then
      local at = c.first[self.reveal] or 1
      if at <= self.scroll or at > self.scroll + rows then self.scroll = at - 1 - rows // 3 end
      self.reveal = nil
    end
    self.scroll = math.max(0, math.min(self.scroll, #c.rows - rows))
    for i = 1, math.max(0, rows) do
      local row = c.rows[self.scroll + i]
      local item = row and self.items[row.item]
      if item and item.control then self.shown[#out] = row.item end
      add(row and row.text or '', row and (row.item == self.selected and 'selected' or row.item == self.match and 'match')
        or item and item.control and 'control' or 'text')
    end
  end
  if tools > 0 then
    local log = self.log or {}
    add('-- ' .. self.devtools .. ' -- (d: ' .. (self.devtools == 'console' and 'network' or 'close') .. ')', 'bar')
    local from = math.max(0, #log - (tools - 1))
    for i = 1, tools - 1 do add(log[from + i] or (i == 1 and not self.log and 'Reading...' or ''), 'log') end
  end
  if e and e.kind ~= 'address' then
    add((e.kind == 'find' and 'Find: ' or 'Fill: ') .. e.text .. '_  (Enter, Escape cancels)', 'edit')
  elseif self.error then add(self.error, 'error')
  elseif e then add('Enter opens  Ctrl-U clears  Escape cancels', 'hint')
  else add(self.selected and 'Enter uses it  Tab next  s presses Enter in the page' or HINT, 'hint') end
  return out
end

function Pane:close() self.closed = true; self.turn = self.turn + 1 end

return M
