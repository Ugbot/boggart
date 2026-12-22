-- composermd.lua -- Markdown highlighting for the chat composer (BSTUD-99).
--
-- What goes into the composer is Markdown: the transcript renders the reply
-- that way and the model reads the prompt that way. Highlighting the draft
-- shows, before sending, that a code fence is still open or a ** never
-- closed. Only colour changes: every byte stays where it was typed, so the
-- caret, selection and wrap arithmetic (all in bytes and cells) are untouched.
--
--   runs(lines) -> per line, {{from, to, kind}} covering every byte in order
--
-- kinds: text, marker (the punctuation of markup), heading, quote, list,
-- code, fence, bold, italic, link, math.
local texmath = require "texmath"

local M = {}

local function paint(kinds, a, b, kind)
  for i = a, b do kinds[i] = kind end
end

-- an inline span opened by `open` and closed by `close` (literal), whose body
-- does not start or end with a space; marks the delimiters as markers
local function delimited(line, kinds, open, close, kind)
  local i = 1
  while true do
    local a = line:find(open, i, true)
    if not a then return end
    local body = a + #open
    local b = line:find(close, body, true)
    if not b then return end
    local inner = line:sub(body, b - 1)
    if inner ~= "" and not inner:match("^%s") and not inner:match("%s$")
       and kinds[a] == "text" and kinds[b] == "text" then
      paint(kinds, a, body - 1, "marker")
      paint(kinds, body, b - 1, kind)
      paint(kinds, b, b + #close - 1, "marker")
      i = b + #close
    else
      i = a + #open
    end
  end
end

local function inline(line, kinds, from)
  -- code first: nothing inside backticks is markup
  local i = from
  while true do
    local a, ticks = line:match("()(`+)", i)
    if not a then break end
    local b = line:find(ticks, a + #ticks, true)
    if not b then break end
    paint(kinds, a, a + #ticks - 1, "marker")
    paint(kinds, a + #ticks, b - 1, "code")
    paint(kinds, b, b + #ticks - 1, "marker")
    i = b + #ticks
  end
  for _, sp in ipairs(texmath.spans(line)) do
    if sp.s >= from and kinds[sp.s] == "text" and kinds[sp.e] == "text" then
      paint(kinds, sp.s, sp.e, "math")
    end
  end
  delimited(line, kinds, "**", "**", "bold")
  delimited(line, kinds, "__", "__", "bold")
  delimited(line, kinds, "*", "*", "italic")
  -- [text](url): the brackets and the url are markup, the text the link
  local j = from
  while true do
    local a, t1, t2, u2 = line:match("()%[()[^%]]*()%]%([^)%s]*%)()", j)
    if not a then break end
    if kinds[a] == "text" then
      paint(kinds, a, a, "marker")
      paint(kinds, t1, t2 - 1, "link")
      paint(kinds, t2, u2 - 1, "marker")
    end
    j = u2
  end
end

local function compress(kinds, n)
  local out = {}
  local i = 1
  while i <= n do
    local k, j = kinds[i], i
    while j < n and kinds[j + 1] == k do j = j + 1 end
    out[#out + 1] = { from = i, to = j, kind = k }
    i = j + 1
  end
  return out
end

function M.runs(lines)
  local out = {}
  local fence_len, in_math = 0, false
  for li, line in ipairs(lines) do
    local n = #line
    local kinds = {}
    for i = 1, n do kinds[i] = "text" end
    local fence = line:match("^%s*(```+)")
    local delim = (fence_len == 0) and texmath.block_delim(line) or nil
    if fence_len > 0 then
      if fence and #fence >= fence_len then fence_len = 0; paint(kinds, 1, n, "fence")
      else paint(kinds, 1, n, "code") end
    elseif fence then
      fence_len = #fence
      paint(kinds, 1, n, "fence")
    elseif in_math then
      paint(kinds, 1, n, "math")
      if delim == "toggle" or delim == "close" then in_math = false end
    elseif delim == "toggle" or delim == "open" then
      in_math = true
      paint(kinds, 1, n, "math")
    elseif delim == "oneline" then
      paint(kinds, 1, n, "math")
    else
      local from = 1
      local hashes = line:match("^(#+)%s")
      local quote = line:match("^(%s*>%s?)")
      local bullet = line:match("^(%s*[-*+]%s)") or line:match("^(%s*%d+[.)]%s)")
      if hashes then
        paint(kinds, 1, #hashes, "marker")
        paint(kinds, #hashes + 1, n, "heading")
        from = n + 1
      elseif quote then
        paint(kinds, 1, #quote, "marker")
        from = #quote + 1
        paint(kinds, from, n, "quote")
      elseif bullet then
        paint(kinds, 1, #bullet, "list")
        from = #bullet + 1
      end
      if from <= n then
        -- quoted text keeps its own colour under inline markup
        local base = kinds[from]
        if base == "quote" then for i = from, n do kinds[i] = "text" end end
        inline(line, kinds, from)
        if base == "quote" then
          for i = from, n do if kinds[i] == "text" then kinds[i] = "quote" end end
        end
      end
    end
    out[li] = compress(kinds, n)
  end
  return out
end

return M
