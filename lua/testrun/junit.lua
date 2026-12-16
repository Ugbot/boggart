-- testrun/junit.lua -- read a JUnit XML report for an adapter (docs/testrun.md, "Adapters").
--
--   local cases, err = junit.read(xml)
--
-- A report is accepted only when it is well formed: one root element,
-- <testsuites> or <testsuite>; every tag closed and nested properly; attribute
-- values quoted; no DOCTYPE (nothing is ever expanded); no bare '<' in text.
-- Anything else (a truncated file, a crash message, an empty file) is an error
-- with a reason, never "no failures". The testcases themselves are read by
-- tracker_file.parse_junit, the same reader the tracker uses for criteria, and
-- the two must agree on how many testcases there are.
local tracker_file = require("tracker_file")

local M = {}

-- Bytes of report read at most. A larger report is an error, not a partial read.
M.MAX_BYTES = 64 * 1024 * 1024

local NAME = "^[%a_:][%w_:%.%-]*"

-- Check one start or end tag at xml[s] == '<'. Returns the index after it, the
-- tag name, and "open" | "close" | "empty"; or nil, reason.
local function scan_tag(xml, s)
  local i = s + 1
  local closing = xml:sub(i, i) == "/"
  if closing then i = i + 1 end
  local name = xml:match(NAME, i)
  if not name then return nil, string.format("byte %d: '<' does not start a tag", s) end
  i = i + #name
  if closing then
    local j = xml:match("^%s*()>", i)
    if not j then return nil, string.format("byte %d: end tag </%s> is not closed", s, name) end
    return j + 1, name, "close"
  end
  while true do
    local ws = xml:match("^%s*()", i)
    local c = xml:sub(ws, ws)
    if c == ">" then return ws + 1, name, "open" end
    if c == "/" then
      if xml:sub(ws + 1, ws + 1) ~= ">" then return nil, string.format("byte %d: bad '/' in <%s>", ws, name) end
      return ws + 2, name, "empty"
    end
    if c == "" then return nil, string.format("byte %d: <%s> is not closed", s, name) end
    if ws == i then return nil, string.format("byte %d: attributes of <%s> must be separated by space", ws, name) end
    local aname = xml:match(NAME, ws)
    if not aname then return nil, string.format("byte %d: bad attribute in <%s>", ws, name) end
    local q = xml:match("^%s*=%s*()['\"]", ws + #aname)
    if not q then return nil, string.format("byte %d: attribute %s of <%s> has no quoted value", ws, aname, name) end
    local quote = xml:sub(q, q)
    local close = xml:find(quote, q + 1, true)
    if not close then return nil, string.format("byte %d: attribute %s of <%s> is not closed", q, aname, name) end
    if xml:find("<", q + 1, true) and xml:find("<", q + 1, true) < close then
      return nil, string.format("byte %d: '<' inside attribute %s of <%s>", q, aname, name)
    end
    i = close + 1
  end
end

-- check(xml) -> number of <testcase> elements | nil, reason
function M.check(xml)
  if type(xml) ~= "string" then return nil, "no report" end
  if #xml > M.MAX_BYTES then return nil, string.format("report is %d bytes, over the %d byte limit", #xml, M.MAX_BYTES) end
  if not xml:find("%S") then return nil, "report is empty" end
  local i = 1
  if xml:sub(1, 3) == "\239\187\191" then i = 4 end   -- UTF-8 byte order mark
  local stack, roots, cases = {}, 0, 0
  local n = #xml
  while i <= n do
    local lt = xml:find("<", i, true)
    local text = xml:sub(i, (lt or n + 1) - 1)
    if #stack == 0 and text:find("%S") then
      return nil, string.format("byte %d: text outside the root element", i)
    end
    if not lt then break end
    if xml:sub(lt, lt + 3) == "<!--" then
      local e = xml:find("-->", lt + 4, true)
      if not e then return nil, string.format("byte %d: comment is not closed", lt) end
      i = e + 3
    elseif xml:sub(lt, lt + 8) == "<![CDATA[" then
      if #stack == 0 then return nil, string.format("byte %d: CDATA outside the root element", lt) end
      local e = xml:find("]]>", lt + 9, true)
      if not e then return nil, string.format("byte %d: CDATA section is not closed", lt) end
      i = e + 3
    elseif xml:sub(lt, lt + 1) == "<?" then
      local e = xml:find("?>", lt + 2, true)
      if not e then return nil, string.format("byte %d: processing instruction is not closed", lt) end
      i = e + 2
    elseif xml:sub(lt, lt + 1) == "<!" then
      return nil, string.format("byte %d: DOCTYPE and other declarations are not accepted", lt)
    else
      local after, name, kind = scan_tag(xml, lt)
      if not after then return nil, name end
      if kind == "close" then
        local top = stack[#stack]
        if top ~= name then
          return nil, string.format("byte %d: </%s> closes <%s>", lt, name, tostring(top or "nothing"))
        end
        stack[#stack] = nil
      else
        if #stack == 0 then
          roots = roots + 1
          if roots > 1 then return nil, string.format("byte %d: a second root element <%s>", lt, name) end
          if name ~= "testsuites" and name ~= "testsuite" then
            return nil, string.format("root element is <%s>, not <testsuites> or <testsuite>", name)
          end
        end
        if name == "testcase" then cases = cases + 1 end
        if kind == "open" then stack[#stack + 1] = name end
      end
      i = after
    end
  end
  if #stack > 0 then return nil, string.format("report ends inside <%s> (truncated?)", stack[#stack]) end
  if roots == 0 then return nil, "report has no root element" end
  return cases
end

-- read(xml) -> cases | nil, reason
-- cases are tracker_file.parse_junit's records (classname, name, time, status,
-- failure, error, skipped, skip_type, skip_message, reruns, ...).
function M.read(xml)
  local n, err = M.check(xml)
  if not n then return nil, "malformed JUnit: " .. err end
  local cases = tracker_file.parse_junit(xml)
  if #cases ~= n then
    return nil, string.format("malformed JUnit: %d <testcase> elements but %d read", n, #cases)
  end
  return cases
end

-- Milliseconds from a time="seconds" attribute, rounded; nil when absent.
function M.ms(seconds)
  if type(seconds) ~= "number" or seconds ~= seconds or seconds < 0 then return nil end
  return math.floor(seconds * 1000 + 0.5)
end

return M
