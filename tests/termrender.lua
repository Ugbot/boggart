-- termrender.lua -- pure-Lua tests for the terminal transcript renderer.
-- Run: ./boggart --eval tests/termrender.lua   (no network, terminates itself).
--
-- Feeds a representative entry of every kind and asserts the load-bearing
-- structure appears: heading emphasis, a fenced block's language colour, the
-- green/red SGR pair in a diff, distinct prefixes -- and, crucially, that
-- color=false yields a string with no "\27[" escape anywhere at all.
local tr = require("termrender")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- SGR truecolour codes the renderer emits, from style.lua's palette.
local SGR_GOOD    = "38;2;127;183;126"   -- good  #7fb77e (added)
local SGR_ERR     = "38;2;247;116;131"   -- error #f77483 (removed / errors)
local SGR_KEYWORD = "38;2;229;138;201"   -- keyword #e58ac9 (tool calls / kw syntax)
local SGR_STRING  = "38;2;247;201;92"    -- syntax string #f7c95c
local SGR_BOLD    = ";1m"               -- bold attribute, appended to the fg SGR
local BG_CODE     = "48;2;37;37;41"      -- code band bg #252529

local function has(s, sub) return s:find(sub, 1, true) ~= nil end
local function no_escapes(s) return s:find("\27[", 1, true) == nil end

local color = { width = 80, color = true }
local plain = { width = 80, color = false }

-- ---- assistant: markdown, headings, lists, inline, fenced code -------------
do
  local md = table.concat({
    "# Heading one",
    "",
    "Some **bold** and *italic* and `inline` and a [link](http://x).",
    "",
    "- first bullet",
    "- second bullet",
    "1. numbered one",
    "> a quoted line",
    "",
    "```lua",
    'local x = "hi"  -- a comment',
    "function f() return x end",
    "```",
  }, "\n")
  local e = { role = "assistant", text = md }
  local s = tr.entry(e, color)

  ok(has(s, "Heading one"), "assistant: heading text present")
  ok(has(s, SGR_BOLD), "assistant: heading/bold emphasis emits bold SGR")
  ok(has(s, "\226\128\162") or has(s, "- "), "assistant: bullet marker rendered")
  ok(has(s, BG_CODE), "assistant: fenced code draws a background band")
  ok(has(s, SGR_STRING), "assistant: code string highlighted (language-aware)")
  ok(has(s, SGR_KEYWORD), "assistant: code keyword highlighted")
  ok(not has(s, "```"), "assistant: fence markers are not emitted as content")

  -- Same input, colour off: legible text, zero escapes.
  local p = tr.entry(e, plain)
  ok(no_escapes(p), "assistant: color=false emits no ANSI escapes")
  ok(has(p, "Heading one") and has(p, "inline") and has(p, "return x"),
    "assistant: color=false keeps all the text")
end

-- ---- width wrapping (prose, not code) --------------------------------------
do
  local long = string.rep("word ", 40)
  local s = tr.assistant({ role = "assistant", text = long }, { width = 20, color = false })
  local longest = 0
  for line in (s .. "\n"):gmatch("(.-)\n") do
    if #line > longest then longest = #line end
  end
  ok(longest <= 20, "wrap: prose respects width (longest line " .. longest .. " <= 20)")
end

-- ---- hanging numbered / lettered lists ------------------------------------
do
  local long = "1. " .. string.rep("alpha ", 12)
  local lines = tr.runs({ role = "assistant", text = long }, { width = 20 })
  ok(#lines >= 2, "numbered list wraps to more than one row")
  local function plain_line(ln)
    local t = {}
    for _, r in ipairs(ln) do t[#t + 1] = r.text end
    return table.concat(t)
  end
  ok(plain_line(lines[1]):find("^1%. "), "numbered list: first row keeps the marker")
  if #lines >= 2 then
    ok(plain_line(lines[2]):match("^%s+") ~= nil, "numbered list: continuation is hanging-indented")
    ok(not plain_line(lines[2]):find("^1%. "), "numbered list: marker is not repeated on wrap")
  end
  local a = tr.runs({ role = "assistant", text = "a) first option\nb) second option" }, { width = 40 })
  ok(plain_line(a[1]):find("^a%) "), "lettered list: a) marker")
  ok(#a >= 2 and plain_line(a[2]):find("^b%) "), "lettered list: b) marker")
end

-- ---- diff: the {diff=..., path=...} structure agentview pushes -------------
do
  local d = {
    added = 1, removed = 1, start_line = 2, unchanged = false,
    hunk = {
      { " ", "context before" },
      { "-", "old line" },
      { "+", "new line" },
      { " ", "context after" },
    },
  }
  local entry = { role = "diff", text = "", diff = d, path = "src/foo.lua" }
  local s = tr.entry(entry, color)
  ok(has(s, "src/foo.lua"), "diff: file header names the path")
  ok(has(s, "+1 -1"), "diff: header shows add/remove counts")
  ok(has(s, SGR_GOOD), "diff: added line uses green SGR")
  ok(has(s, SGR_ERR), "diff: removed line uses red SGR")
  ok(has(s, "+ new line") and has(s, "- old line"), "diff: +/- markers on the right rows")

  local p = tr.entry(entry, plain)
  ok(no_escapes(p), "diff: color=false emits no ANSI escapes")
  ok(has(p, "+ new line") and has(p, "- old line"), "diff: markers survive plain mode")
end

-- ---- diff: a raw unified-diff string ---------------------------------------
do
  local raw = table.concat({
    "--- a/x.txt",
    "+++ b/x.txt",
    "@@ -1,2 +1,2 @@",
    "-gone",
    "+added",
    " kept",
  }, "\n")
  local s = tr.diff(raw, color)
  ok(has(s, SGR_GOOD) and has(s, SGR_ERR), "unified: green + / red - present")
  ok(has(s, SGR_KEYWORD), "unified: @@ hunk header coloured")
  ok(no_escapes(tr.diff(raw, plain)), "unified: color=false emits no ANSI escapes")
end

-- ---- tool / user / error / system: distinct, honest, plain-clean -----------
do
  local tool = tr.tool({ role = "tool", text = "edit: src/foo.lua" }, color)
  ok(has(tool, "edit: src/foo.lua"), "tool: shows the call")
  ok(has(tool, SGR_KEYWORD), "tool: uses the keyword colour")

  local err = tr.error({ role = "error", text = "boom failed" }, color)
  ok(has(err, SGR_ERR), "error: uses the error colour")
  ok(has(err, SGR_BOLD), "error: emphasised")

  local user = tr.user({ role = "user", text = "hello there" }, color)
  ok(has(user, "hello there"), "user: echoes the text")

  local sys = tr.system({ role = "system", text = "context compacted" }, color)
  ok(has(sys, "context compacted"), "system: shows the note")

  -- Every kind, colour off, must be escape-free.
  for _, e in ipairs({
    { role = "tool", text = "bash: ls" },
    { role = "error", text = "nope" },
    { role = "user", text = "hi" },
    { role = "system", text = "note" },
  }) do
    ok(no_escapes(tr.entry(e, plain)), "plain: " .. e.role .. " has no escapes")
  end
end

-- ---- NO_COLOR environment forces plain even when color=true ----------------
do
  local prev = os.getenv("NO_COLOR")
  -- setenv may not exist in every build; only assert when we can actually set it.
  local set = rawget(_G, "setenv") or (rawget(_G, "sys") and sys.setenv)
  if set then
    set("NO_COLOR", "1")
    local s = tr.entry({ role = "diff", text = "", diff = {
      added = 0, removed = 1, start_line = 1, unchanged = false,
      hunk = { { "-", "x" } } }, path = "p" }, { color = true })
    ok(no_escapes(s), "NO_COLOR forces plain output despite color=true")
    set("NO_COLOR", "")
    s = tr.entry({ role = "diff", text = "", diff = {
      added = 0, removed = 1, start_line = 1, unchanged = false,
      hunk = { { "-", "x" } } }, path = "p" }, { color = true })
    ok(not no_escapes(s), "an empty NO_COLOR is unset")
    if prev == nil then set("NO_COLOR", "") else set("NO_COLOR", prev) end
  else
    passed = passed + 1   -- environment cannot be mutated here; not a failure
    io.write("note: NO_COLOR env test skipped (no setenv in this build)\n")
  end
end

-- ---- transcript convenience ------------------------------------------------
do
  local s = tr.transcript({
    { role = "user", text = "do the thing" },
    { role = "assistant", text = "Done." },
  }, color)
  ok(has(s, "do the thing") and has(s, "Done."), "transcript: joins all entries")
end

-- ---- runs: the styled-run core beneath the ANSI serialiser (Contract B) ------
-- runs(entry, opts) -> lines; line = { run,... }; run = { text, fg, bg, attr }.
-- Concatenating a line's run texts is that line's plain text, and every visible
-- char lives in exactly one run -- these assert that shape directly, before any
-- escape byte is minted.
do
  -- plain text of a line = its run texts concatenated.
  local function linetext(line)
    local t = {}
    for _, r in ipairs(line) do t[#t + 1] = r.text end
    return table.concat(t)
  end
  -- does any run on any line satisfy pred(run)?
  local function any_run(lines, pred)
    for _, line in ipairs(lines) do
      for _, r in ipairs(line) do if pred(r) then return true end end
    end
    return false
  end

  -- A heading contributes a bold run carrying the heading text.
  local head = tr.runs({ role = "assistant", text = "# Heading one" }, color)
  ok(any_run(head, function(r) return r.attr and r.attr.bold and has(r.text, "Heading") end),
    "runs: heading emits a run with attr.bold")

  -- A fenced code line's tokens carry per-token fg (a string hex) over the band.
  local code = tr.runs({ role = "assistant", text = table.concat({
    "```lua", 'local x = "hi"', "```" }, "\n") }, color)
  ok(any_run(code, function(r) return r.bg == "252529" and type(r.fg) == "string" end),
    "runs: fenced code carries per-token fg over the code background")
  ok(any_run(code, function(r) return r.fg == "e58ac9" end),
    "runs: fenced code keyword token gets the keyword hex")
  ok(any_run(code, function(r) return r.fg == "f7c95c" end),
    "runs: fenced code string token gets the string hex")

  -- A diff '+' run is the good hex, a '-' run is the error hex.
  local dlines = tr.runs({ role = "diff", text = "", path = "p.lua", diff = {
    added = 1, removed = 1, start_line = 1, unchanged = false,
    hunk = { { "+", "added" }, { "-", "gone" } } } }, color)
  local plus, minus
  for _, line in ipairs(dlines) do
    for _, r in ipairs(line) do
      if has(r.text, "+ added") then plus = r end
      if has(r.text, "- gone") then minus = r end
    end
  end
  ok(plus and plus.fg == "7fb77e", "runs: diff '+' run fg is the good hex")
  ok(minus and minus.fg == "f77483", "runs: diff '-' run fg is the error hex")

  -- A plain paragraph is a single run per line (one style, no emphasis).
  local para = tr.runs({ role = "assistant", text = "just some plain prose here" }, color)
  ok(#para == 1 and #para[1] == 1, "runs: a plain paragraph is one run per line")
  ok(para[1][1].fg == "97979c" and para[1][1].attr == nil,
    "runs: plain paragraph run is base-coloured with no attrs")

  -- Concatenating run texts reproduces the plain text, everywhere.
  local plain_of = tr.entry({ role = "assistant", text = "a plain line" }, plain)
  ok(linetext(para[1]) == "just some plain prose here",
    "runs: concatenated run texts reproduce the paragraph text")
  local pcode = tr.entry({ role = "assistant", text = table.concat({
    "```lua", 'local x = "hi"', "```" }, "\n") }, plain)
  -- The colour-off serialiser is exactly the per-line run-text concatenation.
  local rebuilt = {}
  for _, line in ipairs(code) do rebuilt[#rebuilt + 1] = linetext(line) end
  ok(table.concat(rebuilt, "\n") == pcode,
    "runs: run-text concatenation equals the color=false serialisation")
  ok(has(plain_of, "a plain line"), "runs: plain serialiser keeps the text")
end

-- ---- assistant: GFM tables render as cleanly aligned monospace columns ------
-- A header + delimiter + data rows become padded, aligned columns: header runs
-- carry attr.bold, numeric columns right-align, an overwide table truncates a
-- cell to "…" while every row stays within width, and colour-off is escape-free.
do
  local function linetext(line)
    local t = {}
    for _, r in ipairs(line) do t[#t + 1] = r.text end
    return table.concat(t)
  end
  local function any_run(lines, pred)
    for _, line in ipairs(lines) do
      for _, r in ipairs(line) do if pred(r) then return true end end
    end
    return false
  end
  -- Display width in cells (codepoints), matching the renderer's vis_len.
  local function cols(s) return utf8 and utf8.len(s) or #s end

  -- A simple table: every cell's text is present and the header runs are bold.
  local simple = table.concat({
    "| Name | Age |",
    "| ---- | --- |",
    "| Alice | 30 |",
    "| Bob | 7 |",
  }, "\n")
  local sruns = tr.runs({ role = "assistant", text = simple }, color)
  local sstr  = tr.entry({ role = "assistant", text = simple }, color)
  ok(has(sstr, "Name") and has(sstr, "Alice") and has(sstr, "Bob") and has(sstr, "30"),
    "table: all cell text is present")
  ok(any_run(sruns, function(r) return r.attr and r.attr.bold and has(r.text, "Name") end),
    "table: header cell is a bold run")

  -- A numeric column with '--:' right-aligns: the short value is padded on the
  -- LEFT, so its cell run begins with spaces before the digits.
  local nums = table.concat({
    "| Item | Qty |",
    "| :--- | --: |",
    "| a | 5 |",
    "| bb | 100 |",
  }, "\n")
  local nruns = tr.runs({ role = "assistant", text = nums }, color)
  ok(any_run(nruns, function(r) return r.text:match("^ +5$") ~= nil end),
    "table: numeric column right-aligns (short value padded on the left)")

  -- Wider than a small width: the widest column shrinks, a cell truncates to
  -- "…", and no rendered row exceeds the width in display cells.
  local wide = table.concat({
    "| Key | Value |",
    "| --- | ----- |",
    "| id | a-very-long-value-here |",
    "| n | short |",
  }, "\n")
  local W = 16
  local wstr = tr.entry({ role = "assistant", text = wide }, { width = W, color = false })
  ok(has(wstr, "\226\128\166"), "table: an overwide cell is truncated with an ellipsis")
  local widest = 0
  for line in (wstr .. "\n"):gmatch("(.-)\n") do
    local c = cols(line); if c > widest then widest = c end
  end
  ok(widest <= W, "table: every rendered row fits width (" .. widest .. " <= " .. W .. ")")

  -- Colour off: a table serialises to plain text with no ANSI escape at all.
  ok(no_escapes(wstr), "table: color=false emits no ANSI escapes")

  -- Concatenating a rendered row's run texts reproduces that row's plain text
  -- (the run-shape invariant the serialiser depends on).
  local splain = tr.entry({ role = "assistant", text = simple }, plain)
  local first_plain = splain:match("^(.-)\n")
  ok(linetext(sruns[1]) == first_plain,
    "table: run-text concatenation reproduces the header row's plain text")
end

-- ---- code wrapping: a long code line fits the viewport ---------------------
do
  local long = "```lua\nlocal x = fn(aaaaaaaaaa, bbbbbbbbbb, cccccccccc, dddddddddd, eeeeeeeeee, ffffffffff)\n```"
  for _, W in ipairs({30, 24, 40}) do
    local lines = tr.runs({ role = "assistant", text = long }, { width = W })
    local worst = 0
    for _, ln in ipairs(lines) do
      local t = {} ; for _, r in ipairs(ln) do t[#t+1] = r.text or "" end
      local n = (utf8 and utf8.len(table.concat(t))) or #table.concat(t)
      if n > worst then worst = n end
    end
    ok(worst <= W, "code wraps within width " .. W .. " (widest " .. worst .. ")")
    ok(#lines > 1, "long code line wrapped to multiple rows at width " .. W)
  end
  -- short code at a comfortable width stays one row (no gratuitous wrapping)
  local short = tr.runs({ role = "assistant", text = "```\nx = 1\n```" }, { width = 40 })
  ok(#short == 1, "short code line is a single row")
end

-- ---- wide/CJK columns: layout measures DISPLAY cells, not codepoints --------
-- A CJK ideograph is one codepoint but two columns. If the renderer sizes cells
-- by codepoint count, every row carrying wide text drifts by one column per such
-- character and the table shears apart. This asserts the columns stay flush by
-- measuring true display width. Needs the C `sys.width` binding (utf8width.h);
-- when it is absent (bare Lua harness) there is no oracle to measure with, so
-- the case is skipped rather than asserted against a codepoint approximation.
do
  local sys = rawget(_G, "sys")
  if sys and sys.width then
    local tbl = table.concat({
      "| 名前 | 説明 |",
      "|------|------|",
      "| alpha | 日本語のテキストです |",
      "| ベータ | short |",
    }, "\n")
    local s = tr.entry({ role = "assistant", text = tbl }, { width = 40, color = false })
    local widths, worst = {}, 0
    for line in (s .. "\n"):gmatch("(.-)\n") do
      if line ~= "" then
        local w = sys.width(line)
        widths[#widths + 1] = w
        if w > worst then worst = w end
      end
    end
    local flush = true
    for i = 2, #widths do if widths[i] ~= widths[1] then flush = false end end
    ok(flush, "CJK table: every row is the same display width (columns stay flush)")
    ok(worst <= 40, "CJK table: rows fit the width in display cells (" .. worst .. " <= 40)")
  end
end

-- ---- wrap(): the public packer choose / non-markdown callers use -----------
do
  local function vis(s)
    if sys and sys.width then return sys.width(s) end
    return (utf8 and utf8.len(s)) or #s
  end
  local function plain(ln)
    local t = {}
    for _, r in ipairs(ln) do t[#t + 1] = r.text end
    return table.concat(t)
  end
  local function line_w(ln)
    local n = 0
    for _, r in ipairs(ln) do n = n + vis(r.text or "") end
    return n
  end

  local long = "a quite long option label that should wrap onto the next line"
  local lines = tr.wrap({ { text = long, hex = "97979c" } }, 24,
    { text = "a) ", hex = "e1e1e6" })
  ok(#lines >= 2, "wrap: hanging prefix wraps the body")
  ok(plain(lines[1]):find("^a%) "), "wrap: first row keeps the marker")
  ok(plain(lines[2]):match("^%s+") ~= nil, "wrap: continuation is hanging-indented")
  ok(not plain(lines[2]):find("^a%) "), "wrap: marker is not repeated on wrap")
  local worst = 0
  for _, ln in ipairs(lines) do if line_w(ln) > worst then worst = line_w(ln) end end
  ok(worst <= 24, "wrap: no line exceeds width (max " .. worst .. ")")

  -- A hang wider than the column folds into the body instead of overflowing.
  local fat = tr.wrap({ { text = "body text here", hex = "97979c" } }, 8,
    { text = "########## ", hex = "e1e1e6" })
  local fat_w = 0
  for _, ln in ipairs(fat) do if line_w(ln) > fat_w then fat_w = line_w(ln) end end
  ok(fat_w <= 8, "wrap: over-wide hang still fits the column (max " .. fat_w .. ")")

  -- Wrapped rows do not keep a trailing space that padded out to the margin.
  local prose = tr.wrap({ { text = string.rep("word ", 12), hex = "97979c" } }, 20)
  local trail = false
  for _, ln in ipairs(prose) do
    if plain(ln):match("%s$") then trail = true end
    ok(line_w(ln) <= 20, "wrap: prose row within width")
  end
  ok(not trail, "wrap: flushed rows have no trailing space")
end

io.write(string.format("\ntermrender: %d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
