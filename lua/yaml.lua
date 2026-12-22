-- yaml.lua -- read a YAML document into Lua tables, the way json.decode does.
--
-- Most published OpenAPI documents are YAML (lua/apiimport.lua imports them),
-- so this reads the part of YAML 1.2 those documents are written in:
--
--   block mappings and sequences (a sequence may sit at its key's indent,
--   "- key: v" starts a mapping inside an item), plain, single- and
--   double-quoted scalars over several lines, literal | and folded > block
--   scalars with chomping (-/+) and an indentation digit, flow [..] and {..}
--   collections over several lines, comments, anchors (&a), aliases (*a) and
--   the merge key (<<), tags (!!str keeps a scalar a string; others are
--   ignored), and the first document of a stream (---, ...).
--
-- Not read: complex keys (? key), multi-document streams past the first,
-- custom tag resolution. Those are rare in API descriptions, and an error
-- names the line rather than guessing.
--
-- Values come out as JSON would have them, so a caller need not care which
-- format it was given: mapping keys are always strings ("200:" is the key
-- "200", as JSON writes it), null is json.null, scalars resolve by the YAML
-- 1.2 core schema (true/false, integers incl. 0x/0o, floats, .inf, .nan; yes/no
-- and on/off stay strings -- the 1.1 readings turned country codes and
-- enum values into booleans).
--
--   decode(text) -> value | nil, "line N: why"
local json = require("json")
local M = {}
local NULL = json.null

local function fail(line, msg) error({ yaml = true, msg = "line " .. tostring(line) .. ": " .. msg }, 0) end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- ---- scalars ------------------------------------------------------------------------

local function resolve_plain(s)
  if s == "" or s == "~" or s == "null" or s == "Null" or s == "NULL" then return NULL end
  if s == "true" or s == "True" or s == "TRUE" then return true end
  if s == "false" or s == "False" or s == "FALSE" then return false end
  if s:match("^[-+]?%d+$") then return math.tointeger(tonumber(s)) or tonumber(s) end
  if s:match("^0x%x+$") then return math.tointeger(tonumber(s:sub(3), 16)) end
  if s:match("^0o[0-7]+$") then return math.tointeger(tonumber(s:sub(3), 8)) end
  if s:match("^[-+]?%.%d+$") or s:match("^[-+]?%d+%.%d*$")
     or s:match("^[-+]?%d+%.?%d*[eE][-+]?%d+$") or s:match("^[-+]?%.%d+[eE][-+]?%d+$") then
    return tonumber(s)
  end
  local l = s:lower()
  if l == ".inf" or l == "+.inf" then return math.huge end
  if l == "-.inf" then return -math.huge end
  if l == ".nan" then return 0 / 0 end
  return s
end
M.resolve_plain = resolve_plain

local ESC = { ["0"] = "\0", a = "\a", b = "\b", t = "\t", ["\t"] = "\t", n = "\n", v = "\v", f = "\f",
  r = "\r", e = "\27", [" "] = " ", ['"'] = '"', ["/"] = "/", ["\\"] = "\\",
  N = "\u{85}", _ = "\u{A0}", L = "\u{2028}", P = "\u{2029}" }

local function unescape_double(s, line)
  local out, j = {}, 1
  while true do
    local p = s:find("\\", j, true)
    if not p then out[#out + 1] = s:sub(j); break end
    out[#out + 1] = s:sub(j, p - 1)
    local c = s:sub(p + 1, p + 1)
    local len = (c == "x" and 2) or (c == "u" and 4) or (c == "U" and 8)
    if len then
      local h = s:sub(p + 2, p + 1 + len)
      if #h ~= len or not h:match("^%x+$") then fail(line, "a bad \\" .. c .. " escape") end
      out[#out + 1] = utf8.char(tonumber(h, 16))
      j = p + 2 + len
    else
      local v = ESC[c]
      if not v then fail(line, "unknown escape \\" .. c .. " in a double-quoted string") end
      out[#out + 1] = v
      j = p + 2
    end
  end
  return table.concat(out)
end

-- Fold the line breaks of a quoted scalar: a break between two lines is one
-- space, a run of k empty lines is k newlines; whitespace at the break goes.
local function fold_quoted(raw, double)
  if not raw:find("\n", 1, true) then return raw end
  local parts = {}
  for seg in (raw .. "\n"):gmatch("(.-)\n") do parts[#parts + 1] = seg end
  local out, empties = {}, 0
  for k, seg in ipairs(parts) do
    local s = seg
    if k > 1 then s = s:gsub("^[ \t]+", "") end
    if k < #parts then
      -- an escaped line break joins with nothing; keep the text before it
      local esc = double and s:match("^(.-)\\$")
      if esc and not esc:match("\\$") then
        out[#out + 1] = { text = esc, join = "" }
        goto continue
      end
      s = s:gsub("[ \t]+$", "")
    end
    if s == "" and k > 1 and k < #parts then
      empties = empties + 1
    else
      out[#out + 1] = { text = s, breaks = empties }
      empties = 0
    end
    ::continue::
  end
  local buf = {}
  for k, p in ipairs(out) do
    if k > 1 then
      local prev = out[k - 1]
      if prev.join then buf[#buf + 1] = ""
      elseif (p.breaks or 0) > 0 then buf[#buf + 1] = string.rep("\n", p.breaks)
      else buf[#buf + 1] = " " end
    end
    buf[#buf + 1] = p.text
  end
  return table.concat(buf)
end

-- ---- the parser ---------------------------------------------------------------------

function M.decode(text)
  if type(text) ~= "string" then return nil, "yaml.decode: not a string" end
  text = text:gsub("^\239\187\191", ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  local L = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do L[#L + 1] = line end
  local n = #L
  local i = 1
  local anchors = {}

  -- the stream's head: directives and the first ---
  while i <= n do
    local s = L[i]
    if s:match("^%%") or s:match("^%s*$") or s:match("^%s*#") then i = i + 1
    elseif s:match("^%-%-%-%s*$") or s:match("^%-%-%-%s+#") then i = i + 1; break
    else break end
  end
  -- the first document ends at the next marker
  for k = i, n do
    if L[k]:match("^%-%-%-%s*$") or L[k]:match("^%-%-%-%s") or L[k]:match("^%.%.%.%s*$") then n = k - 1; break end
  end

  local function indent_of(k)
    local s = L[k]
    local sp = s:match("^( *)")
    local nxt = s:sub(#sp + 1, #sp + 1)
    if nxt == "\t" and s:sub(#sp + 1):match("^%s*[^%s#]") then fail(k, "a tab in indentation") end
    return #sp
  end
  local function is_blank(k)
    local s = L[k]
    return s:match("^%s*$") ~= nil or s:match("^%s*#") ~= nil
  end
  local function skip_blank()
    while i <= n and is_blank(i) do i = i + 1 end
  end
  -- Is the rest of line k from column c nothing but space and a comment?
  local function rest_empty(k, c)
    local r = L[k]:sub(c)
    return r:match("^%s*$") ~= nil or r:match("^%s+#") ~= nil or r:match("^#") ~= nil
  end
  -- A plain scalar's text: up to a " #" comment, trimmed.
  local function plain_text(s)
    local p = s:find("%s#")
    if p then s = s:sub(1, p - 1) end
    return trim(s)
  end

  -- A mapping key starting at column c of line k -> key, column after the ':'.
  local function find_key(k, c)
    local s = L[k]
    local ch = s:sub(c, c)
    if ch == '"' or ch == "'" then
      local j = c + 1
      while j <= #s do
        local d = s:sub(j, j)
        if ch == '"' and d == "\\" then j = j + 2
        elseif d == ch then
          if ch == "'" and s:sub(j + 1, j + 1) == "'" then j = j + 2 else break end
        else j = j + 1 end
      end
      if j > #s then return nil end
      local after = s:sub(j + 1):match("^%s*():")
      if not after then return nil end
      local colon = j + after
      local nx = s:sub(colon + 1, colon + 1)
      if nx ~= "" and not nx:match("%s") then return nil end
      local raw = s:sub(c + 1, j - 1)
      local key = ch == '"' and unescape_double(raw, k) or raw:gsub("''", "'")
      return key, colon + 1
    end
    if ch == "" or ch:match("[%[%]{}|>#,%%@`]") or ch == "-" and s:sub(c + 1, c + 1):match("^%s?$") then return nil end
    if ch == "?" and s:sub(c + 1, c + 1):match("^%s?$") then fail(k, "complex keys (?) are not supported") end
    local j = c
    while j <= #s do
      local d = s:sub(j, j)
      if d == "#" and j > c and s:sub(j - 1, j - 1):match("%s") then return nil end
      if d == ":" then
        local nx = s:sub(j + 1, j + 1)
        if nx == "" or nx:match("%s") then
          local key = trim(s:sub(c, j - 1))
          if key == "" then return nil end
          return key, j + 1
        end
      end
      j = j + 1
    end
    return nil
  end

  local parse_node_at, parse_value

  -- the value after "key:" or "- " that has nothing on its own line: the
  -- block below it, or null
  local function nested(parent_col, allow_same_indent_seq)
    skip_blank()
    if i > n then return NULL end
    local ind = indent_of(i)
    if ind > parent_col then return parse_node_at(i, ind + 1, parent_col) end
    if allow_same_indent_seq and ind == parent_col and L[i]:sub(ind + 1):match("^%-%s") or
       allow_same_indent_seq and ind == parent_col and L[i]:sub(ind + 1) == "-" then
      return parse_node_at(i, ind + 1, parent_col - 1)
    end
    return NULL
  end

  local function block_seq(col)
    local out = {}
    local first = true
    while true do
      if not first then
        skip_blank()
        if i > n then break end
        local ind = indent_of(i)
        if ind ~= col - 1 then
          if ind > col - 1 then fail(i, "bad indentation in a sequence") end
          break
        end
        if not (L[i]:sub(col):match("^%-%s") or L[i]:sub(col) == "-") then break end
      end
      first = false
      local k = i
      local s = L[k]
      local c2 = s:find("[^ ]", col + 1)
      if not c2 or rest_empty(k, col + 1) then
        i = k + 1
        out[#out + 1] = nested(col - 1, false)
      else
        out[#out + 1] = parse_node_at(k, c2, col - 1)
      end
    end
    return out
  end

  local function apply_merges(map, merges)
    for _, m in ipairs(merges) do
      local list = (type(m) == "table" and #m > 0) and m or { m }
      for _, src in ipairs(list) do
        if type(src) == "table" then
          for k, v in pairs(src) do if map[k] == nil then map[k] = v end end
        end
      end
    end
  end

  local function block_map(col)
    local out, merges = {}, {}
    local first = true
    while true do
      if not first then
        skip_blank()
        if i > n then break end
        local ind = indent_of(i)
        if ind ~= col - 1 then
          if ind > col - 1 then fail(i, "bad indentation in a mapping") end
          break
        end
        if L[i]:sub(col):match("^%-%s") or L[i]:sub(col) == "-" then break end
      end
      first = false
      local k = i
      local key, vcol = find_key(k, col)
      if not key then fail(k, "expected 'key: value'") end
      local value
      local c3 = L[k]:find("[^ ]", vcol)
      if not c3 or rest_empty(k, vcol) then
        i = k + 1
        value = nested(col - 1, true)
      else
        value = parse_value(k, c3, col - 1)
      end
      if key == "<<" then merges[#merges + 1] = value
      else out[key] = value end
    end
    apply_merges(out, merges)
    return out
  end

  local function block_scalar(k, c, parent_col)
    local s = L[k]
    local style = s:sub(c, c)
    local hdr = s:sub(c + 1):match("^([%d+-]*)")
    if not rest_empty(k, c + 1 + #hdr) then fail(k, "text after a block scalar indicator") end
    local chomp = hdr:match("[+-]") or ""
    local digit = tonumber(hdr:match("%d") or "")
    i = k + 1
    local ci
    if digit then ci = math.max(parent_col, 0) + digit end
    local lines = {}
    while i <= n do
      local t = L[i]
      if t:match("^ *$") then
        lines[#lines + 1] = ""
        i = i + 1
      else
        local ind = #t:match("^( *)")
        if not ci then
          if ind <= parent_col then break end
          ci = ind
        end
        if ind < ci then break end
        lines[#lines + 1] = t:sub(ci + 1)
        i = i + 1
      end
    end
    local last = #lines
    while last > 0 and lines[last] == "" do last = last - 1 end
    local trailing = #lines - last
    local body
    if style == "|" then
      body = table.concat(lines, "\n", 1, last)
    else
      local buf, empties, prev_more = {}, 0, false
      for j = 1, last do
        local t = lines[j]
        if t == "" then
          empties = empties + 1
        else
          local more = t:match("^[ \t]") ~= nil
          if #buf > 0 then
            if more or prev_more then buf[#buf + 1] = string.rep("\n", empties + 1)
            elseif empties > 0 then buf[#buf + 1] = string.rep("\n", empties)
            else buf[#buf + 1] = " " end
          elseif empties > 0 then
            buf[#buf + 1] = string.rep("\n", empties)
          end
          buf[#buf + 1] = t
          empties, prev_more = 0, more
        end
      end
      body = table.concat(buf)
    end
    if last == 0 then
      return chomp == "+" and string.rep("\n", trailing) or ""
    end
    if chomp == "-" then return body end
    if chomp == "+" then return body .. "\n" .. string.rep("\n", trailing) end
    return body .. "\n"
  end

  -- A quoted scalar from column c of line k, over as many lines as it takes.
  local function quoted(k, c)
    local q = L[k]:sub(c, c)
    local parts = {}
    local line, j = k, c + 1
    while true do
      if line > n then fail(k, "an unterminated quoted string") end
      local s = L[line]
      local start = j
      local closed
      while j <= #s do
        local d = s:sub(j, j)
        if q == '"' and d == "\\" then j = j + 2
        elseif d == q then
          if q == "'" and s:sub(j + 1, j + 1) == "'" then j = j + 2 else closed = j; break end
        else j = j + 1 end
      end
      if closed then
        parts[#parts + 1] = s:sub(start, closed - 1)
        if not rest_empty(line, closed + 1) then fail(line, "text after a quoted string") end
        i = line + 1
        break
      end
      parts[#parts + 1] = s:sub(start)
      line, j = line + 1, 1
    end
    local raw = fold_quoted(table.concat(parts, "\n"), q == '"')
    if q == '"' then return unescape_double(raw, k) end
    return (raw:gsub("''", "'"))
  end

  -- ---- flow collections, read from one buffer joined across lines
  local function flow(k, c)
    local segs, line, depth, q = {}, k, 0, nil
    local from = c
    local ended = false
    while not ended do
      if line > n then fail(k, "an unterminated flow collection") end
      local s = L[line]
      local j = from
      local stop = #s
      while j <= #s do
        local d = s:sub(j, j)
        if q then
          if q == '"' and d == "\\" then j = j + 1
          elseif d == q then
            if q == "'" and s:sub(j + 1, j + 1) == "'" then j = j + 1 else q = nil end
          end
        elseif d == '"' or d == "'" then q = d
        elseif d == "#" and (j == 1 or s:sub(j - 1, j - 1):match("%s")) then stop = j - 1; break
        elseif d == "[" or d == "{" then depth = depth + 1
        elseif d == "]" or d == "}" then
          depth = depth - 1
          if depth == 0 then
            stop = j
            if not rest_empty(line, j + 1) then fail(line, "text after a flow collection") end
            ended = true
            break
          end
        end
        j = j + 1
      end
      segs[#segs + 1] = s:sub(from, stop)
      line, from = line + 1, 1
    end
    i = line
    local buf = table.concat(segs, " ")
    local p = 1
    local function ws() p = buf:find("[^%s]", p) or (#buf + 1) end
    local value
    local function fquoted()
      local qc = buf:sub(p, p)
      local j = p + 1
      while j <= #buf do
        local d = buf:sub(j, j)
        if qc == '"' and d == "\\" then j = j + 2
        elseif d == qc then
          if qc == "'" and buf:sub(j + 1, j + 1) == "'" then j = j + 2 else break end
        else j = j + 1 end
      end
      if j > #buf then fail(k, "an unterminated quoted string in a flow collection") end
      local raw = buf:sub(p + 1, j - 1)
      p = j + 1
      if qc == '"' then return unescape_double(raw, k) end
      return (raw:gsub("''", "'"))
    end
    local function fplain(in_map_key)
      local j = p
      while j <= #buf do
        local d = buf:sub(j, j)
        if d == "," or d == "]" or d == "}" or d == "[" or d == "{" then break end
        if d == ":" then
          local nx = buf:sub(j + 1, j + 1)
          if nx == "" or nx:match("[%s,%]}]") then break end
        end
        j = j + 1
      end
      local s = trim(buf:sub(p, j - 1))
      p = j
      return in_map_key and s or resolve_plain(s)
    end
    function value(as_key)
      ws()
      local anchor, str_tag
      while true do
        local d = buf:sub(p, p)
        if d == "&" then anchor = buf:match("^&([^%s,%[%]{}]+)", p); p = p + 1 + #anchor; ws()
        elseif d == "!" then
          local tag = buf:match("^(![^%s,%[%]{}]*)", p); p = p + #tag; ws()
          if tag == "!!str" then str_tag = true end
        else break end
      end
      local d = buf:sub(p, p)
      local v
      if d == "[" then
        p = p + 1
        v = {}
        while true do
          ws()
          if buf:sub(p, p) == "]" then p = p + 1; break end
          v[#v + 1] = value()
          ws()
          local e = buf:sub(p, p)
          if e == "," then p = p + 1
          elseif e == "]" then p = p + 1; break
          else fail(k, "expected ',' or ']' in a flow sequence") end
        end
      elseif d == "{" then
        p = p + 1
        v = {}
        while true do
          ws()
          if buf:sub(p, p) == "}" then p = p + 1; break end
          local key = value(true)
          ws()
          local val = NULL
          if buf:sub(p, p) == ":" then p = p + 1; val = value() end
          v[type(key) == "string" and key or tostring(key)] = val
          ws()
          local e = buf:sub(p, p)
          if e == "," then p = p + 1
          elseif e == "}" then p = p + 1; break
          else fail(k, "expected ',' or '}' in a flow mapping") end
        end
      elseif d == '"' or d == "'" then
        v = fquoted()
      elseif d == "*" then
        local name = buf:match("^%*([^%s,%[%]{}]+)", p)
        if not name or anchors[name] == nil then fail(k, "an alias to an unknown anchor") end
        p = p + 1 + #name
        v = anchors[name]
      else
        v = fplain(as_key or str_tag)
      end
      if anchor then anchors[anchor] = v end
      return v
    end
    local v = value()
    ws()
    if p <= #buf then fail(k, "text after a flow collection") end
    return v
  end

  -- An inline value at column c of line k (after "key: " or "- ").
  function parse_value(k, c, parent_col)
    local s = L[k]
    local anchor, str_tag
    while true do
      local d = s:sub(c, c)
      if d == "&" then
        anchor = s:match("^&(%S+)", c)
        c = s:find("[^ ]", c + 1 + #anchor) or (#s + 1)
      elseif d == "!" then
        local tag = s:match("^(!%S*)", c)
        if tag == "!!str" then str_tag = true end
        c = s:find("[^ ]", c + #tag) or (#s + 1)
      else break end
    end
    local v
    if c > #s or rest_empty(k, c) then
      i = k + 1
      v = nested(parent_col, false)
    else
      local d = s:sub(c, c)
      if d == "*" then
        local name = s:match("^%*([^%s,%[%]{}]+)", c)
        if not name or anchors[name] == nil then fail(k, "an alias to an unknown anchor") end
        if not rest_empty(k, c + 1 + #name) then fail(k, "text after an alias") end
        v = anchors[name]
        i = k + 1
      elseif d == "|" or d == ">" then
        v = block_scalar(k, c, parent_col)
      elseif d == "[" or d == "{" then
        v = flow(k, c)
      elseif d == '"' or d == "'" then
        v = quoted(k, c)
      else
        -- a plain scalar, continued on more-indented lines
        local parts = { plain_text(s:sub(c)) }
        local after_comment = s:sub(c):find("%s#") ~= nil
        i = k + 1
        local empties = 0
        while i <= n and not after_comment do
          local t = L[i]
          if t:match("^%s*$") then
            empties = empties + 1
            i = i + 1
          elseif t:match("^%s*#") then
            break
          elseif indent_of(i) > parent_col then
            if empties > 0 then parts[#parts + 1] = string.rep("\n", empties) else parts[#parts + 1] = " " end
            empties = 0
            local txt = t:gsub("^%s+", "")
            after_comment = txt:find("%s#") ~= nil
            local pt = plain_text(txt)
            -- a plain scalar cannot hold ": "; a key here is a mis-indented entry
            if pt:find(":%s") or pt:match(":$") then fail(i, "bad indentation (a key inside a plain value)") end
            parts[#parts + 1] = pt
            i = i + 1
          else
            break
          end
        end
        if empties > 0 then i = i - empties end
        local raw = table.concat(parts)
        v = (str_tag or #parts > 1) and raw or resolve_plain(raw)
      end
    end
    if str_tag and type(v) ~= "string" and type(v) ~= "table" then v = tostring(v) end
    if anchor then anchors[anchor] = v end
    return v
  end

  -- A node that begins at column c of line k (content is there).
  function parse_node_at(k, c, parent_col)
    local s = L[k]
    if s:sub(c):match("^%-%s") or s:sub(c) == "-" then
      i = k
      return block_seq(c)
    end
    -- &anchor or a tag in front of a block collection on the following lines
    local d = s:sub(c, c)
    if (d == "&" or d == "!") then
      return parse_value(k, c, parent_col)
    end
    if find_key(k, c) then
      i = k
      return block_map(c)
    end
    return parse_value(k, c, parent_col)
  end

  local ok, res = pcall(function()
    skip_blank()
    if i > n then return NULL end
    local root = parse_node_at(i, indent_of(i) + 1, -1)
    skip_blank()
    if i <= n then fail(i, "unexpected content (check the indentation)") end
    return root
  end)
  if not ok then
    if type(res) == "table" and res.yaml then return nil, res.msg end
    return nil, tostring(res)
  end
  return res
end

return M
