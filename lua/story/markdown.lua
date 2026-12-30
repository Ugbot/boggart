-- story/markdown.lua -- a chapter's Markdown as blocks and runs, for the
-- formats a book is exported to (story/export.lua).
--
-- It reads what manuscripts use, and what it does not know stays in the text
-- as typed: headings, scene breaks, block quotes, list items, code fences,
-- emphasis, strike-through, code, links, hard line breaks, entities and
-- footnotes (`[^1]` with `[^1]: ...`, and `^[inline]`). HTML comments and a
-- YAML header are the author's working notes: gone. Pictures are left out and
-- counted.
--
--   block = { t = "h", level =, runs = } | { t = "p", runs = } | { t = "break" }
--         | { t = "quote", blocks = } | { t = "item", runs = } | { t = "pre", lines = }
--   run   = { text =, b =, i =, s =, code =, href = } | { br = true } | { note = "id" }
local sb = require("story.book")
local M = {}

-- ---- characters ---------------------------------------------------------------------------------------------
-- Text any XML 1.0 document may hold: valid UTF-8, no control characters but
-- tab and line feed. Bytes that are not UTF-8 become U+FFFD.
function M.clean(s)
  s = tostring(s or ""):gsub("^\u{FEFF}", ""):gsub("\r\n?", "\n")
  if not utf8.len(s) then
    local out, at = {}, 1
    while at <= #s do
      local ok, bad = utf8.len(s, at)
      if ok then out[#out + 1] = s:sub(at); break end
      out[#out + 1] = s:sub(at, bad - 1) .. "\u{FFFD}"
      at = bad + 1
    end
    s = table.concat(out)
  end
  return (s:gsub("[\0-\8\11\12\14-\31\127]", ""):gsub("\u{FFFE}", ""):gsub("\u{FFFF}", ""))
end

local ENTITY = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = "\u{A0}", mdash = "\u{2014}",
  ndash = "\u{2013}", hellip = "\u{2026}", lsquo = "\u{2018}", rsquo = "\u{2019}", ldquo = "\u{201C}",
  rdquo = "\u{201D}", laquo = "\u{AB}", raquo = "\u{BB}", shy = "\u{AD}", copy = "\u{A9}", eacute = "\u{E9}" }

-- "&mdash;", "&#8212;" or "&#x2014;" -> the character, or nil
local function entity(name)
  if ENTITY[name] then return ENTITY[name] end
  local n = name:match("^#(%d+)$") or name:match("^#[xX](%x+)$") and ("0x" .. name:match("^#[xX](%x+)$"))
  n = n and #n <= 8 and math.tointeger(tonumber(n))
  if n and n >= 32 and n <= 0x10FFFF and not (n >= 0xD800 and n <= 0xDFFF) then return M.clean(utf8.char(n)) end
end

-- Punctuation and space around a delimiter decide whether it opens or closes.
local PUNCT = {}
for _, c in utf8.codes("\u{2018}\u{2019}\u{201C}\u{201D}\u{201E}\u{AB}\u{BB}\u{2039}\u{203A}\u{2013}\u{2014}\u{2026}\u{A1}\u{BF}") do
  PUNCT[utf8.char(c)] = true
end
local function kind(ch)
  if ch == "" or ch:match("^%s") or ch == "\u{A0}" then return "space" end
  if ch:match("^%p") or PUNCT[ch] then return "punct" end
  return "word"
end
local CHAR_BEFORE, CHAR_AT = "[\0-\127\194-\244][\128-\191]*$", "^[\0-\127\194-\244][\128-\191]*"

-- ---- runs ------------------------------------------------------------------------------------------------------
-- Pair the delimiters as CommonMark does: each closer with the nearest opener
-- of its kind, two marks at a time where both have two. What finds no partner
-- is text.
local function pair(toks)
  for c = 1, #toks do
    local cl = toks[c]
    while cl.ch and cl.close and cl.n > 0 do
      local o
      for k = c - 1, 1, -1 do
        local op = toks[k]
        if op.ch == cl.ch and op.open and op.n > 0 and not op.dead
            and not ((op.close or cl.open) and (op.was + cl.was) % 3 == 0 and not (op.was % 3 == 0 and cl.was % 3 == 0)) then
          o = k
          break
        end
      end
      if not o then break end
      local op = toks[o]
      local use = cl.ch == "~" and 2 or (op.n >= 2 and cl.n >= 2) and 2 or 1
      local mark = cl.ch == "~" and "s" or use == 2 and "b" or "i"
      op.n, cl.n = op.n - use, cl.n - use
      op.on = op.on or {}; op.on[#op.on + 1] = mark
      cl.off = cl.off or {}; cl.off[#cl.off + 1] = mark
      for k = o + 1, c - 1 do if toks[k].ch then toks[k].dead = true end end
    end
  end
end

-- env, all optional: notes = { id = true } (the footnotes there are), and what
-- the text is found to hold: used = { id = true }, lost = ids without a note,
-- inline = the texts of ^[notes], images and tags = how many
function M.inline(text, env)
  env = env or {}
  -- line ends: a hard break is \1 from here (clean() let no other through)
  text = text:gsub("  +\n", "\1"):gsub("\\\n", "\1"):gsub(" ?\n", " ")
  local toks, buf = {}, {}
  local function flush()
    if #buf > 0 then toks[#toks + 1] = { text = table.concat(buf) }; buf = {} end
  end
  local function add(t) flush(); toks[#toks + 1] = t end
  local i, n = 1, #text
  while i <= n do
    local from = text:find("[\\`%[%^!<&%*_~\1]", i)
    if not from then buf[#buf + 1] = text:sub(i); break end
    if from > i then buf[#buf + 1] = text:sub(i, from - 1); i = from end
    local c = text:sub(i, i)
    local nx = i + 1
    if c == "\\" and text:find("^[%p]", nx) then buf[#buf + 1] = text:sub(nx, nx); i = i + 2
    elseif c == "\\" then buf[#buf + 1] = c; i = nx
    elseif c == "\1" then add{ br = true }; i = nx
    elseif c == "`" then
      local ticks = text:match("^`+", i)
      local at, stop = i + #ticks, nil
      while true do
        local s, e = text:find("`+", at)
        if not s then break end
        if e - s + 1 == #ticks then stop = s; break end
        at = e + 1
      end
      if stop then
        add{ code = true, text = (text:sub(i + #ticks, stop - 1):gsub("\1", " "):gsub("^ (.*%S.*) $", "%1")) }
        i = stop + #ticks
      else buf[#buf + 1] = ticks; i = i + #ticks end
    elseif c == "&" then
      local name = text:match("^&(#?%w+);", i)
      local ch = name and entity(name)
      buf[#buf + 1] = ch or "&"
      i = ch and i + #name + 2 or nx
    elseif c == "<" then
      local br = text:match("^<[bB][rR]%s*/?> ?", i)
      local url = text:match("^<(%a[%w+.-]*:[^%s<>]+)>", i)
      if br then add{ br = true }; i = i + #br
      elseif url then add{ runs = { { text = url } }, href = url }; i = i + #url + 2
      else
        if text:find("^</?%a[^<>\n]*>", i) then env.tags = (env.tags or 0) + 1 end
        buf[#buf + 1] = "<"; i = nx
      end
    elseif c == "!" then
      local pic = text:match("^!%b[]%b()", i)
      if pic then env.images = (env.images or 0) + 1; i = i + #pic else buf[#buf + 1] = "!"; i = nx end
    elseif c == "^" then
      local note = env.inline and text:match("^%^(%b[])", i)
      if note and note:find("%S", 2) and #note > 2 then
        env.inline[#env.inline + 1] = note:sub(2, -2)
        add{ note = "^" .. #env.inline }
        i = i + #note + 1
      else buf[#buf + 1] = "^"; i = nx end
    elseif c == "[" then
      local id = text:match("^%[%^([^%]%s]+)%]", i)
      local label, dest = text:match("^(%b[])(%b())", i)
      if id then
        if env.notes and env.notes[id:lower()] then
          add{ note = id:lower() }
          if env.used then env.used[id:lower()] = true end
        else
          if env.lost then env.lost[#env.lost + 1] = id end
          buf[#buf + 1] = "[^" .. id .. "]"
        end
        i = i + #id + 3
      elseif label then
        local href = dest:sub(2, -2):gsub("^%s+", ""):match("^<([^<>]*)>") or dest:sub(2, -2):match("^%s*(%S*)")
        add{ runs = M.inline(label:sub(2, -2), env), href = href }
        i = i + #label + #dest
      else buf[#buf + 1] = "["; i = nx end
    else
      -- a run of * or _ or ~: may open, may close, by what stands on each side
      local run = text:match("^%" .. c .. "+", i)
      if c == "~" and #run ~= 2 then buf[#buf + 1] = run
      else
        local a = kind(i > 1 and text:sub(math.max(1, i - 4), i - 1):match(CHAR_BEFORE) or "")
        local z = kind(text:sub(i + #run, i + #run + 3):match(CHAR_AT) or "")
        local left = z ~= "space" and (z ~= "punct" or a ~= "word")
        local right = a ~= "space" and (a ~= "punct" or z ~= "word")
        local open, close = left, right
        if c == "_" then
          open = left and (not right or a == "punct")
          close = right and (not left or z == "punct")
        end
        add{ ch = c, n = #run, was = #run, open = open, close = close }
      end
      i = i + #run
    end
  end
  flush()
  pair(toks)

  local out, on = {}, { b = 0, i = 0, s = 0 }
  local function put(r)
    r.b, r.i, r.s = r.b or on.b > 0 or nil, r.i or on.i > 0 or nil, r.s or on.s > 0 or nil
    local p = out[#out]
    if r.text and p and p.text and p.b == r.b and p.i == r.i and p.s == r.s and p.code == r.code and p.href == r.href then
      p.text = p.text .. r.text
    else out[#out + 1] = r end
  end
  for _, t in ipairs(toks) do
    if t.ch then
      for _, m in ipairs(t.off or {}) do on[m] = on[m] - 1 end
      if t.n > 0 then put{ text = t.ch:rep(t.n) } end
      for _, m in ipairs(t.on or {}) do on[m] = on[m] + 1 end
    elseif t.runs then
      for _, r in ipairs(t.runs) do r.href = r.href or t.href; put(r) end
    else put(t) end
  end
  return out
end

-- The words of some runs, without their marks.
function M.plain(runs)
  local out = {}
  for _, r in ipairs(runs or {}) do out[#out + 1] = r.text or (r.br and " ") or nil end
  return (table.concat(out):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

-- ---- working notes, and footnotes ---------------------------------------------------------------------------------
-- A YAML header: "---", lines that start with `key:`, "---". Anything else that
-- opens with "---" opens with a scene break.
local function drop_header(text)
  if not text:find("^%-%-%-[ \t]*\n") then return text end
  local at, first = text:find("\n", 1, true) + 1, true
  while at <= #text do
    local _, e, l = text:find("^([^\n]*)\n?", at)
    if l:find("^%-%-%-%s*$") or l:find("^%.%.%.%s*$") then return first and text or text:sub(e + 1) end
    if not l:find("%S") or (first and not l:find("^[%w_%-]+%s*:")) then return text end
    at, first = e + 1, false
  end
  return text
end

-- The header, and HTML comments (the paragraph anchors are comments too).
-- -> text, was a comment left open?
function M.strip(text)
  text = drop_header(text):gsub("[ \t]*<!%-%-.-%-%->", "")
  return text, text:find("<!--", 1, true) ~= nil
end

local function lines_of(text)
  local out = {}
  for l in (text .. "\n"):gmatch("(.-)\n") do out[#out + 1] = l end
  return out
end

-- Lift the footnote definitions out. -> text without them, { id = text }
function M.lift_notes(text)
  local rest, notes, cur, gap = {}, {}, nil, 0
  for _, l in ipairs(lines_of(text)) do
    local id, body = l:match("^ ? ? ?%[%^([^%]%s]+)%]:%s*(.*)$")
    if id then
      cur, gap = { body }, 0
      notes[id:lower()] = cur
    elseif cur and not l:match("%S") then gap = gap + 1
    elseif cur and (gap == 0 or l:match("^    ") or l:match("^\t")) then
      -- a line of the note, or after a blank one a further paragraph of it
      if gap > 0 then cur[#cur + 1] = "" end
      cur[#cur + 1] = (l:gsub("^%s+", ""))
      gap = 0
    else
      if cur then rest[#rest + 1] = "" end
      cur = nil
      rest[#rest + 1] = l
    end
  end
  for k, v in pairs(notes) do notes[k] = table.concat(v, "\n") end
  return table.concat(rest, "\n"), notes
end

-- ---- blocks ---------------------------------------------------------------------------------------------------------
-- A line of dialogue that opens with a dash, straight after another that has
-- ended, is a new speaker, also without a blank line between them.
local function new_speaker(para, line)
  local function dash(s) return s:match("^\u{2014}%s*%S") or s:match("^\u{2013}%s*%S") end
  if not dash(line) or not dash(para[1]) then return false end
  local last = para[#para]:gsub("%s+$", "")
  for _, e in ipairs{ ".", "!", "?", "\u{2026}", "\u{201D}", "\u{BB}", '"' } do
    if last:sub(-#e) == e then return true end
  end
  return false
end

function M.blocks(text, env)
  local out, para = {}, nil
  local lines = lines_of(text)
  local as_item
  local function close()
    if para then
      out[#out + 1] = { t = as_item and "item" or "p", runs = M.inline((table.concat(para, "\n"):gsub("%s+$", "")), env) }
      if #out[#out].runs == 0 then out[#out] = nil end
    end
    para, as_item = nil, nil
  end
  local k = 1
  while k <= #lines do
    local l = lines[k]
    local level, title = l:match("^ ? ? ?(#+)[ \t]+(.-)[ \t]*$")
    local fence = l:match("^ ? ? ?(```+)[^`]*$")
    if not l:match("%S") then close()
    elseif sb.is_break(l) then close(); out[#out + 1] = { t = "break" }
    elseif level and #level <= 6 then
      close()
      title = title:gsub("[ \t]+#+$", "")
      out[#out + 1] = { t = "h", level = #level, runs = M.inline(title, env) }
    elseif fence then
      close()
      local body = {}
      k = k + 1
      while k <= #lines and not lines[k]:match("^ ? ? ?" .. fence .. "`*%s*$") do body[#body + 1] = lines[k]; k = k + 1 end
      out[#out + 1] = { t = "pre", lines = body }
    elseif l:match("^ ? ? ?>") then
      close()
      local body = {}
      while k <= #lines and lines[k]:match("%S") and (lines[k]:match("^ ? ? ?>") or not sb.is_break(lines[k])) do
        body[#body + 1] = (lines[k]:gsub("^ ? ? ?> ?", "", 1))
        k = k + 1
      end
      k = k - 1
      out[#out + 1] = { t = "quote", blocks = M.blocks(table.concat(body, "\n"), env) }
    else
      local bullet, rest = l:match("^%s*([%-%*%+])%s+(%S.*)$")
      local num, nrest = l:match("^%s*(%d%d?[%.%)])%s+(%S.*)$")
      if bullet and (not para or as_item) then close(); as_item = true; para = { "\u{2022} " .. rest }
      elseif num and (not para or as_item) then close(); as_item = true; para = { num .. " " .. nrest }
      else
        l = l:gsub("^%s+", "")
        if para and not as_item and new_speaker(para, l) then close() end
        para = para or {}
        para[#para + 1] = l
      end
    end
    k = k + 1
  end
  close()
  return out
end

return M
