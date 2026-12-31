-- patch.lua -- atomic multi-hunk file changes, for the multi_edit and
-- apply_patch tools (BBENCH-28).
--
-- The contract both tools share: every hunk is checked against the files as
-- they are before a byte is written, and a change that cannot be applied in
-- full is not applied at all. A refactor that lands half its hunks leaves the
-- tree in a state nobody asked for and the model cannot see, which is worse
-- than refusing the whole call.
--
--   apply_edits(text, edits)    -> new_text | nil, err   (multi_edit's core)
--   parse(patch)                -> files | nil, err      (git unified diff or
--                                                         the Codex envelope)
--   targets(patch, cwd)         -> paths | nil, err      (every path a patch
--                                                         reads, writes or
--                                                         removes; for perm)
--   plan(files, opts)           -> changes | nil, err    (all hunks checked)
--   commit(changes [, fs])      -> true | nil, err       (temp+rename, rolled
--                                                         back on failure; or
--                                                         through a toolfs
--                                                         backend)
local M = {}

-- ---- text as lines ---------------------------------------------------------

-- split(text) -> lines, eol. eol is whether the text ended with a newline, so
-- join can give back exactly the bytes that went in.
function M.split(text)
  if text == "" then return {}, false end
  local eol = text:sub(-1) == "\n"
  local body = eol and text:sub(1, -2) or text
  local lines = {}
  for line in (body .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  return lines, eol
end

function M.join(lines, eol)
  if #lines == 0 then return "" end
  return table.concat(lines, "\n") .. (eol and "\n" or "")
end

-- ---- multi_edit ------------------------------------------------------------

local function count_plain(s, needle)
  local n, at = 0, 1
  while true do
    local i = s:find(needle, at, true)
    if not i then return n end
    n, at = n + 1, i + #needle
  end
end

local function replace_plain(s, old, new, all)
  local out, at = {}, 1
  while true do
    local i = s:find(old, at, true)
    if not i then break end
    out[#out + 1] = s:sub(at, i - 1)
    out[#out + 1] = new
    at = i + #old
    if not all then break end
  end
  out[#out + 1] = s:sub(at)
  return table.concat(out)
end

-- apply_edits(text, edits) -> new_text, first_lines | nil, err
-- Edits apply in order, each to the result of the ones before it, so a later
-- edit can target text an earlier one wrote. The error names the 1-based index
-- of the edit that failed, which is what the model needs to fix its call.
-- first_lines[i] is the line where edit i's replacement starts.
function M.apply_edits(text, edits)
  if type(edits) ~= "table" or #edits == 0 then return nil, "`edits` must be a non-empty array" end
  local lines_at = {}
  for i, e in ipairs(edits) do
    if type(e) ~= "table" then return nil, string.format("edit %d: not an object", i) end
    if type(e.old) ~= "string" or e.old == "" then
      return nil, string.format("edit %d: requires a non-empty 'old'", i)
    end
    if type(e.new) ~= "string" then return nil, string.format("edit %d: requires 'new'", i) end
    if e.old == e.new then return nil, string.format("edit %d: 'old' and 'new' are the same", i) end
    local n = count_plain(text, e.old)
    if n == 0 then return nil, string.format("edit %d: `old` not found", i) end
    if n > 1 and e.replace_all ~= true then
      return nil, string.format("edit %d: `old` matches %d times; add context to make it unique, "
        .. "or set replace_all", i, n)
    end
    local first = text:find(e.old, 1, true)
    lines_at[i] = select(2, text:sub(1, first - 1):gsub("\n", "\n")) + 1
    text = replace_plain(text, e.old, e.new, e.replace_all == true)
  end
  return text, lines_at
end

-- ---- parsing ---------------------------------------------------------------
--
-- A parsed patch is a list of file operations:
--   { kind = "update"|"add"|"delete", path, move_to?, chunks = {...},
--     add_lines?, add_eol? }
-- and a chunk is
--   { old = {lines}, new = {lines}, hint = old-file line | nil,
--     anchor = line to find first | nil, eof = bool,
--     old_no_eol = bool, new_no_eol = bool }

-- A patch that came with CRLF line ends throughout loses them; where only some
-- lines end in one, those are lines of a CRLF file, and keep it.
local function patch_lines(text)
  local out, crlf = {}, true
  for line in (text .. "\n"):gmatch("(.-)\n") do out[#out + 1] = line end
  if out[#out] == "" then out[#out] = nil end
  for _, line in ipairs(out) do crlf = crlf and line:sub(-1) == "\r" end
  if crlf then for i, line in ipairs(out) do out[i] = line:sub(1, -2) end end
  return out
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- The Codex envelope: *** Begin Patch / *** Add|Delete|Update File: /
-- *** Move to: / @@ [anchor] / ' ', '-', '+' lines / *** End of File /
-- *** End Patch. Hunks carry no line numbers; they are located by content.
local function parse_codex(text)
  local L = patch_lines(text)
  local i = 1
  while i <= #L and trim(L[i]) == "" do i = i + 1 end
  if trim(L[i] or "") ~= "*** Begin Patch" then return nil, "patch does not start with *** Begin Patch" end
  i = i + 1
  local files, ended = {}, false
  while i <= #L do
    local line = L[i]
    local add = line:match("^%*%*%* Add File: (.+)$")
    local del = line:match("^%*%*%* Delete File: (.+)$")
    local upd = line:match("^%*%*%* Update File: (.+)$")
    if trim(line) == "*** End Patch" then ended = true; break
    elseif add then
      local f = { kind = "add", path = trim(add), add_lines = {}, add_eol = true }
      i = i + 1
      while i <= #L and not L[i]:match("^%*%*%* ") do
        if L[i]:sub(1, 1) ~= "+" then
          return nil, string.format("patch line %d: an added file's lines must start with '+'", i)
        end
        f.add_lines[#f.add_lines + 1] = L[i]:sub(2)
        i = i + 1
      end
      files[#files + 1] = f
    elseif del then
      files[#files + 1] = { kind = "delete", path = trim(del) }
      i = i + 1
    elseif upd then
      local f = { kind = "update", path = trim(upd), chunks = {} }
      i = i + 1
      local mv = L[i] and L[i]:match("^%*%*%* Move to: (.+)$")
      if mv then f.move_to = trim(mv); i = i + 1 end
      local cur
      local function open(anchor)
        cur = { old = {}, new = {}, anchor = anchor, eof = false }
        f.chunks[#f.chunks + 1] = cur
      end
      while i <= #L do
        local l = L[i]
        if l == "*** End of File" then
          if not cur then open(nil) end
          cur.eof = true
        elseif l:match("^%*%*%* ") then break
        elseif l:match("^@@") then
          local a = trim(l:sub(3))
          open(a ~= "" and a or nil)
        else
          if not cur then open(nil) end
          local c, rest = l:sub(1, 1), l:sub(2)
          -- a bare empty line is an empty context line: editors strip the
          -- single space a context line for a blank line starts with
          if l == "" then c, rest = " ", "" end
          if c == " " then cur.old[#cur.old + 1] = rest; cur.new[#cur.new + 1] = rest
          elseif c == "-" then cur.old[#cur.old + 1] = rest
          elseif c == "+" then cur.new[#cur.new + 1] = rest
          else return nil, string.format("patch line %d: expected ' ', '-' or '+' (got %q)", i, l) end
        end
        i = i + 1
      end
      if #f.chunks == 0 and not f.move_to then
        return nil, "update of " .. f.path .. " has no hunks"
      end
      files[#files + 1] = f
    elseif trim(line) == "" then
      i = i + 1
    else
      return nil, string.format("patch line %d: expected a *** file header (got %q)", i, line)
    end
  end
  -- A patch cut off mid-stream (a truncated model reply) must not apply its
  -- first half: the end marker is the proof it is whole.
  if not ended then return nil, "patch has no *** End Patch line (truncated?)" end
  return files
end

-- git writes a name with bytes outside ASCII, a quote or a control character
-- as a C string: "a/caf\303\251.txt". -> the name itself
local ESC = { a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v", ['"'] = '"', ["\\"] = "\\" }
local function unquote(p)
  if #p < 2 or p:sub(1, 1) ~= '"' or p:sub(-1) ~= '"' then return p end
  return (p:sub(2, -2):gsub("\\(.)([0-7]?[0-7]?)", function(c, oct)
    if c:find("[0-7]") and #oct == 2 then return string.char(tonumber(c .. oct, 8) & 255) end
    return (ESC[c] or "\\" .. c) .. oct
  end))
end

local function strip_prefix(p)
  p = trim(p:gsub("\t.*$", ""))
  if p == "/dev/null" then return nil end
  return (unquote(p):gsub("^[ab]/", ""))
end

-- A "diff --git" block that brings no hunks, and may: a pure rename, an empty
-- file added, a deletion, a change of mode (which this tool leaves out).
-- Anything else lost them on the way here. -> true | nil, why
local EMPTY = { "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391",   -- git's id of an empty file, SHA-1 and SHA-256
                "473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813" }
local function empty_blob(id)
  for _, e in ipairs(EMPTY) do if id and #id >= 4 and e:sub(1, #id) == id then return true end end
  return false
end
local function whole_without_hunks(x)
  if x.kind == "add" then
    if not x.saw_header and empty_blob(x.new_id) then return true end
  elseif not x.saw_header and (not x.index or (x.kind == "delete" and empty_blob(x.old_id))) then
    if x.kind == "delete" or x.new_mode or (x.move_to and (x.similarity or 100) == 100) then return true end
  end
  return nil, "the change to " .. x.path .. " has no hunks (truncated?)"
end

-- A git / GNU unified diff: optional "diff --git" headers, ---/+++ pairs,
-- "@@ -a,b +c,d @@" hunks whose line counts say where each hunk ends (so a
-- removed line that starts "--" is not mistaken for a header).
local function parse_unified(text)
  local L = patch_lines(text)
  local files, f, i = {}, nil, 1
  local tail = false         -- just past a hunk, where a line it did not count would be
  local function new_file()
    f = { kind = "update", chunks = {} }
    files[#files + 1] = f
  end
  while i <= #L do
    local line = L[i]
    if line:match("^diff %-%-git ") then
      new_file()
      local a, b = line:match("^diff %-%-git a/(.-) b/(.+)$")
      if not a then
        a, b = line:match('^diff %-%-git ("a/.-") ("b/.+")$')
        if a then a, b = strip_prefix(a), strip_prefix(b) end
      end
      if a then f.path, f.git_b = a, b end
      tail = false
      i = i + 1
    elseif line:match("^%-%-%- ") and (L[i + 1] or ""):match("^%+%+%+ ") then
      if not f or #f.chunks > 0 or f.saw_header then new_file() end
      f.saw_header = true
      local old, new = strip_prefix(line:sub(5)), strip_prefix(L[i + 1]:sub(5))
      if old == nil and new == nil then return nil, "patch line " .. i .. ": both sides are /dev/null" end
      if old == nil then f.kind, f.path = "add", new
      elseif new == nil then f.kind, f.path = "delete", old
      else
        f.path = old
        if new ~= old then f.move_to = new end
      end
      tail = false
      i = i + 2
    elseif tail and line:match("^[+-]") and not line:match("^%-%-%s*$") then   -- "-- " starts a mail's signature
      return nil, string.format("patch line %d: the hunk before it has more lines than its header says, "
        .. "or the patch is truncated", i)
    elseif tail and i == #L and text:sub(-1) ~= "\n" and ("diff --git "):sub(1, #line) == line then
      return nil, string.format("patch line %d is cut off: %q", i, line)
    elseif line:match("^Binary files .* differ$") or line == "GIT binary patch" then
      return nil, "the patch changes a binary file" .. (f and f.path and " (" .. f.path .. ")" or "")
        .. ", which this tool cannot apply"
    elseif f and line:match("^copy from ") then
      return nil, "the patch copies " .. unquote(trim(line:sub(11))) .. ", which this tool cannot do: add the new file instead"
    elseif f and line:match("^rename from ") then f.path = unquote(trim(line:sub(13))); i = i + 1
    elseif f and line:match("^rename to ") then
      f.move_to = unquote(trim(line:sub(11)))
      if f.git_b and f.move_to ~= f.git_b and f.move_to ~= (f.git_b:match(" b/(.+)$")) then
        return nil, string.format("patch line %d: renames to %q, not to %q as its header says (truncated?)", i, f.move_to, f.git_b)
      end
      i = i + 1
    elseif f and line:match("^similarity index ") then f.similarity = tonumber(line:match("(%d+)%%$")) or 0; i = i + 1
    elseif f and line:match("^index ") then
      f.index = true
      f.old_id, f.new_id = line:match("^index (%x+)%.%.(%x+)")
      i = i + 1
    elseif f and line:match("^new mode %d%d%d%d%d%d$") then f.new_mode = line:match("%d+"); i = i + 1
    elseif f and line:match("^new file mode") then
      f.kind = "add"
      if line:match("100755") then f.new_mode = "100755" end
      i = i + 1
    elseif f and line:match("^deleted file mode") then f.kind = "delete"; i = i + 1
    elseif line:match("^@@") then
      if not f then return nil, "patch line " .. i .. ": hunk before any file header" end
      local a, b, c, d = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
      if not a then return nil, string.format("patch line %d: malformed hunk header %q", i, line) end
      local ch = { old = {}, new = {}, hint = tonumber(a),
                   old_n = b == "" and 1 or tonumber(b), new_n = d == "" and 1 or tonumber(d) }
      -- "@@ -0,0" in a hunk means "before the first line"
      if ch.old_n == 0 then ch.hint = tonumber(a) + 1 end
      i = i + 1
      local last
      while i <= #L and (#ch.old < ch.old_n or #ch.new < ch.new_n or (L[i] or ""):sub(1, 1) == "\\") do
        local l = L[i]
        local c1, rest = l:sub(1, 1), l:sub(2)
        if l == "" then c1, rest = " ", "" end
        if c1 == " " then ch.old[#ch.old + 1] = rest; ch.new[#ch.new + 1] = rest; last = " "
        elseif c1 == "-" then ch.old[#ch.old + 1] = rest; last = "-"
        elseif c1 == "+" then ch.new[#ch.new + 1] = rest; last = "+"
        elseif c1 == "\\" then
          -- "\ No newline at end of file" qualifies the line before it
          if last == "-" or last == " " then ch.old_no_eol = true end
          if last == "+" or last == " " then ch.new_no_eol = true end
        else
          return nil, string.format("patch line %d: hunk ended early (expected %d old and %d new lines)",
            i, ch.old_n, ch.new_n)
        end
        i = i + 1
      end
      if #ch.old ~= ch.old_n or #ch.new ~= ch.new_n then
        return nil, string.format("hunk at line %d of %s is truncated", ch.hint, tostring(f.path))
      end
      f.chunks[#f.chunks + 1] = ch
      tail = true
    else
      if line:match("^%-%-%s*$") then tail = false end
      i = i + 1   -- preamble and other git metadata
    end
  end
  local out, modes = {}, {}
  for _, x in ipairs(files) do
    if not x.path and x.git_b then x.path = x.git_b end
    if not x.path then return nil, "a file in the patch has no path" end
    if #x.chunks == 0 then
      local whole, why = whole_without_hunks(x)
      if not whole then return nil, why end
    end
    -- a file's mode is not changed here: whoever applies the patch says so
    if x.new_mode then modes[#modes + 1] = (x.move_to or x.path) .. " (" .. x.new_mode .. ")" end
    if x.kind == "add" then
      x.add_lines, x.add_eol = {}, true
      for _, ch in ipairs(x.chunks) do
        for _, l in ipairs(ch.new) do x.add_lines[#x.add_lines + 1] = l end
        if ch.new_no_eol then x.add_eol = false end
      end
      out[#out + 1] = x
    elseif x.kind == "delete" or #x.chunks > 0 or x.move_to then
      out[#out + 1] = x
    end
  end
  if #out == 0 and #modes > 0 then
    return nil, "the patch changes only the mode of " .. table.concat(modes, ", ") .. ", which is chmod's to do"
  end
  if #out == 0 then return nil, "no file changes found in the patch" end
  out.modes = #modes > 0 and modes or nil
  return out
end

function M.parse(text)
  if type(text) ~= "string" or text == "" then return nil, "`patch` must be a non-empty string" end
  local files, err = (text:match("^%s*%*%*%* Begin Patch") and parse_codex or parse_unified)(text)
  for _, f in ipairs(files or {}) do
    -- the file system would stop at the NUL, and open another file than was judged
    if (f.path .. (f.move_to or "")):find("\0", 1, true) then return nil, "a path in the patch holds a NUL byte" end
  end
  return files, err
end

local function resolve(cwd, p)
  if p:sub(1, 1) == "/" or p:sub(1, 1) == "~" or not cwd or cwd == "" then return p end
  return cwd:gsub("/+$", "") .. "/" .. p
end

-- targets(patch, cwd) -> every path the patch touches (a move gives both its
-- source and destination), joined to cwd when relative. The permission layer
-- judges each one as it judges an edit's path.
function M.targets(patch, cwd)
  local files, err = M.parse(patch)
  if not files then return nil, err end
  local out, seen = {}, {}
  for _, f in ipairs(files) do
    for _, p in ipairs({ f.path, f.move_to }) do
      if p then
        p = resolve(cwd, p)
        if not seen[p] then seen[p] = true; out[#out + 1] = p end
      end
    end
  end
  return out
end

-- ---- applying hunks --------------------------------------------------------

local function rstrip(s) return (s:gsub("%s+$", "")) end

local function matches_at(lines, seq, at, loose)
  if at < 1 or at + #seq - 1 > #lines then return false end
  for k = 1, #seq do
    local a, b = lines[at + k - 1], seq[k]
    if a ~= b and not (loose and rstrip(a) == rstrip(b)) then return false end
  end
  return true
end

-- Find where `seq` starts at or after `from`: the hinted line first (a
-- unified diff's own number), then the first match scanning forward. Exact
-- text first; only if nothing matches, ignoring trailing whitespace, since
-- models and editors drop it.
local function locate(lines, seq, from, hint, prefer_end)
  for _, loose in ipairs({ false, true }) do
    if prefer_end and matches_at(lines, seq, #lines - #seq + 1, loose) and #lines - #seq + 1 >= from then
      return #lines - #seq + 1
    end
    if hint and hint >= from and matches_at(lines, seq, hint, loose) then return hint end
    for at = from, #lines - #seq + 1 do
      if matches_at(lines, seq, at, loose) then return at end
    end
  end
  return nil
end

local function cr(s) return s ~= nil and s:sub(-1) == "\r" end

-- What a hunk puts into a CRLF file ends its lines as the file does, though the
-- patch, as a model writes it, has none of that.
local function line_ends(lines, at, ch)
  if not (cr(lines[at]) or (#ch.old == 0 and cr(lines[at - 1]))) then return ch.new end
  for _, l in ipairs(ch.new) do if cr(l) then return ch.new end end
  for _, l in ipairs(ch.old) do if cr(l) then return ch.new end end
  local new = {}
  for i, l in ipairs(ch.new) do new[i] = l .. "\r" end
  return new
end

-- apply_chunks(text, chunks, path) -> new_text | nil, err
local function apply_chunks(text, chunks, path)
  local lines, eol = M.split(text)
  local repl, cursor = {}, 1
  for n, ch in ipairs(chunks) do
    local from = cursor
    if ch.anchor then
      local a = locate(lines, { ch.anchor }, cursor)
      if not a then
        return nil, string.format("hunk %d of %s: anchor line %q not found", n, path, ch.anchor)
      end
      from = a + 1
    end
    local at
    if #ch.old == 0 then
      -- a pure insertion: where the diff says, or the end of the file
      if ch.hint then at = math.max(from, math.min(ch.hint, #lines + 1))
      elseif ch.anchor then at = from          -- just after its anchor
      else at = #lines + 1 end
    else
      at = locate(lines, ch.old, from, ch.hint, ch.eof)
      if not at then
        local why = ""
        if not utf8.len(text) and table.concat(ch.old, "\n"):find("\xEF\xBF\xBD", 1, true) then
          why = "; the file is not UTF-8, and the patch has U+FFFD where its other bytes are: they were lost on the way"
        end
        return nil, string.format("hunk %d of %s does not apply: its %d line(s) of context and removals "
          .. "were not found%s (first: %q)%s", n, path, #ch.old,
          ch.hint and (" at or after line " .. ch.hint) or "", ch.old[1], why)
      end
    end
    repl[#repl + 1] = { at = at, len = #ch.old, new = line_ends(lines, at, ch) }
    cursor = at + #ch.old
    if ch.new_no_eol then eol = false elseif ch.old_no_eol then eol = true end
  end
  local out, i = {}, 1
  for _, r in ipairs(repl) do
    for k = i, r.at - 1 do out[#out + 1] = lines[k] end
    for _, l in ipairs(r.new) do out[#out + 1] = l end
    i = r.at + r.len
  end
  for k = i, #lines do out[#out + 1] = lines[k] end
  -- a file that was empty gains a trailing newline like any added file
  if #lines == 0 then eol = true end
  -- a last line with no end has no half of one either
  if not eol and cr(out[#out]) and not cr(lines[#lines]) then out[#out] = out[#out]:sub(1, -2) end
  return M.join(out, eol)
end
M.apply_chunks = apply_chunks

local function exists(path)
  local f = io.open(path, "rb")
  if f then f:close(); return true end
  return false
end

-- plan(files, opts) -> changes | nil, err. Reads every file and applies every
-- hunk in memory; nothing is written. opts.cwd resolves relative paths,
-- opts.read and opts.exists override how files are read and probed (a
-- toolfs backend that is not the local disk, tests). Each change is
--   { path, old = text|nil (nil: the file is new), new = text|nil (nil: it is
--     deleted), dest = where the new text lands (path, or the move target),
--     kind }
function M.plan(files, opts)
  opts = opts or {}
  local read = opts.read or function(p)
    local f = io.open(p, "rb")
    if not f then return nil end
    local s = f:read("*a"); f:close(); return s
  end
  local exists = opts.exists or exists
  local changes, seen = {}, {}
  local function claim(p)
    if seen[p] then return nil, p .. " appears more than once in the patch" end
    seen[p] = true
    return true
  end
  for _, f in ipairs(files) do
    local path = resolve(opts.cwd, f.path)
    local ok, err = claim(path)
    if not ok then return nil, err end
    if f.kind == "add" then
      if exists(path) then return nil, "cannot add " .. f.path .. ": it already exists" end
      changes[#changes + 1] = { kind = "add", path = path, dest = path,
        new = M.join(f.add_lines, f.add_eol ~= false) }
    elseif f.kind == "delete" then
      local old = read(path)
      if not old then return nil, "cannot delete " .. f.path .. ": it does not exist" end
      -- what a diff removes with a file is all that was in it
      if f.chunks and #f.chunks > 0 and apply_chunks(old, f.chunks, f.path) ~= "" then
        return nil, "cannot delete " .. f.path .. ": it holds something other than what the patch removes"
      end
      changes[#changes + 1] = { kind = "delete", path = path, old = old }
    else
      local old = read(path)
      if not old then return nil, "cannot update " .. f.path .. ": it does not exist" end
      local new, aerr = apply_chunks(old, f.chunks or {}, f.path)
      if not new then return nil, aerr end
      local dest = path
      if f.move_to then
        dest = resolve(opts.cwd, f.move_to)
        if dest ~= path then
          local ok2, err2 = claim(dest)
          if not ok2 then return nil, err2 end
          if exists(dest) then return nil, "cannot move " .. f.path .. " to " .. f.move_to .. ": it exists" end
        end
      end
      changes[#changes + 1] = { kind = dest ~= path and "move" or "update", path = path, dest = dest,
        old = old, new = new }
    end
  end
  return changes
end

-- ---- committing ------------------------------------------------------------

local seq = 0
local function parent_of(p) return p:match("^(.*)/[^/]+$") end

local function write(path, data)
  local f, err = io.open(path, "wb")
  if not f then return nil, err end
  local ok, werr = f:write(data)
  local cok, cerr = f:close()
  if not ok then return nil, werr end
  if not cok then return nil, cerr end
  return true
end

-- commit through a file backend that is not the local disk (lua/toolfs.lua).
-- A backend has no rename to make the swap atomic, so the guarantee is the
-- next one down: each file is written whole, in order, and a failure part
-- way writes back the originals held in memory and removes what was added.
local function commit_via(changes, fs)
  for _, c in ipairs(changes) do
    -- refuse before writing anything, not after half the patch has landed
    if (c.new == nil or c.dest ~= c.path) and type(fs.remove) ~= "function" then
      return nil, "the file backend cannot remove files, so " .. c.path
        .. " cannot be deleted or moved; nothing was written"
    end
  end
  local done = {}
  local function rollback()
    for k = #done, 1, -1 do
      local c = done[k]
      if c.old ~= nil then fs.write(c.path, c.old) end
      if c.new ~= nil and (c.old == nil or c.dest ~= c.path) then fs.remove(c.dest) end
    end
  end
  for _, c in ipairs(changes) do
    local ok, err = true, nil
    if c.new ~= nil then
      local dir = parent_of(c.dest)
      if dir and dir ~= "" then fs.mkdir_p(dir) end
      ok, err = fs.write(c.dest, c.new)
      if ok and c.dest ~= c.path then
        done[#done + 1] = c
        ok, err = fs.remove(c.path)
        if ok then goto next end
      end
    else
      ok, err = fs.remove(c.path)
    end
    if not ok then
      rollback()
      return nil, "cannot write " .. tostring(c.dest or c.path) .. ": " .. tostring(err)
        .. "; the files already changed were restored"
    end
    done[#done + 1] = c
    ::next::
  end
  return true
end

-- commit(changes [, fs]) -> true | nil, err. With fs (a toolfs backend that is
-- not the local disk) the changes go through it; see commit_via. Otherwise
-- every new text is first written to a
-- temp file beside its destination (so the rename stays on one filesystem);
-- only when all of them are on disk are they renamed into place. A failure
-- while staging removes the temps and changes nothing; a failure while
-- renaming puts back what was already swapped, from the originals held in
-- memory.
function M.commit(changes, fs)
  if fs then return commit_via(changes, fs) end
  local okuv, uv = pcall(require, "uv")
  if not okuv then uv = nil end
  local staged = {}
  local function unstage()
    for _, s in ipairs(staged) do if s.tmp then os.remove(s.tmp) end end
  end
  for _, c in ipairs(changes) do
    local s = { c = c }
    if c.new ~= nil then
      local dir = parent_of(c.dest)
      if dir and dir ~= "" and sys and sys.mkdir_p then sys.mkdir_p(dir) end
      seq = seq + 1
      s.tmp = string.format("%s.boggart-patch-%d-%d", c.dest,
        (sys and sys.pid and sys.pid()) or 0, seq)
      local ok, err = write(s.tmp, c.new)
      if not ok then
        os.remove(s.tmp); unstage()
        return nil, "cannot stage " .. c.dest .. ": " .. tostring(err) .. "; nothing was written"
      end
      -- a replaced file keeps its mode (an executable script stays one)
      if uv and c.old ~= nil and uv.fs_stat and uv.fs_chmod then
        local st = uv.fs_stat(c.path)
        if st and st.mode then pcall(uv.fs_chmod, s.tmp, st.mode % 4096) end
      end
    end
    staged[#staged + 1] = s
  end
  local done = {}
  local function rollback()
    for k = #done, 1, -1 do
      local c = done[k].c
      if c.old ~= nil then write(c.path, c.old) end
      if c.new ~= nil and (c.old == nil or c.dest ~= c.path) then os.remove(c.dest) end
    end
  end
  for idx, s in ipairs(staged) do
    local c, ok, err = s.c, true, nil
    if c.new ~= nil then
      ok, err = os.rename(s.tmp, c.dest)
      if ok then
        s.tmp = nil
        if c.dest ~= c.path then
          local rok, rerr = os.remove(c.path)
          if not rok then
            done[#done + 1] = s
            ok, err = nil, rerr
          end
        end
      end
    else
      ok, err = os.remove(c.path)
    end
    if not ok then
      if c.new ~= nil and s.tmp == nil and done[#done] ~= s then done[#done + 1] = s end
      rollback()
      for k = idx, #staged do if staged[k].tmp then os.remove(staged[k].tmp) end end
      return nil, "cannot write " .. tostring(c.dest or c.path) .. ": " .. tostring(err)
        .. "; the files already changed were restored"
    end
    done[#done + 1] = s
  end
  return true
end

return M
