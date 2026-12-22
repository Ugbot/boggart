-- toolfs.lua -- the one place the file tools (read, write, edit, list) reach
-- the filesystem.
--
-- Those tools used to call io.open, sys.stat and sys.listdir directly, which
-- ties them to the disk of the process running them. A host with no useful
-- local disk -- a step runner that keeps a workspace in an object store, a
-- test that wants to see exactly what a tool touched -- needs to put something
-- else behind them without touching each tool. That something is a backend:
--
--   read(path)            -> bytes | nil, err
--   write(path, bytes)    -> true  | nil, err
--   stat(path)            -> kind ("file"|"dir"|"other"|nil), mtime, size
--   listdir(path)         -> { name, ... } | nil, err
--   mkdir_p(path)         -> true | nil, err
--
-- and, optionally,
--
--   remove(path)          -> true  | nil, err
--
-- which apply_patch needs to delete or move a file; a backend without it can
-- still take every other tool, and a patch that deletes is refused whole.
-- A backend may also name a `root`: the directory a search with no path
-- (code_search, symbol_search) starts from, "." when it has none.
--
-- multi_edit and apply_patch read and write through here too, and so do the
-- generated-tool primitives (sys.read, sys.write, sys.listdir, sys.stat,
-- sys.mkdir_p, sys.glob) and the grep floor under code_search and
-- symbol_search: walk(), glob() and grep() below answer from the backend
-- when it is not the local disk.
--
-- toolfs.use(backend) installs one and returns the one it replaced;
-- toolfs.use(nil) puts the local disk back. Every function is required: a
-- backend that cannot list would make `list` fail in a way that looks like a
-- permission problem, so a partial one is refused when it is installed.
--
-- The permission guard has judged a call before the tool runs, so a backend
-- is a different place to keep files, not a way around the guard.
local util = require("util")

local M = {}

M.FUNCS = { "read", "write", "stat", "listdir", "mkdir_p" }

-- Wrapped rather than referenced so a test that replaces util.read_file or
-- sys.stat after this module loads is still the one called.
M.LOCAL = {
  name = "local",
  read = function(p) return util.read_file(p) end,
  write = function(p, data) return util.write_file(p, data) end,
  stat = function(p) return sys.stat(p) end,
  listdir = function(p) return sys.listdir(p) end,
  mkdir_p = function(p) return sys.mkdir_p(p) end,
  remove = function(p) return os.remove(p) end,
}

-- Kept on bog so a harness reload (which re-requires this module) does not
-- quietly put a host's backend back to the local disk.
local function current() return (bog and bog.__toolfs) or M.LOCAL end

function M.use(backend)
  local prev = current()
  if backend == nil then
    if bog then bog.__toolfs = nil end
    return prev
  end
  if type(backend) ~= "table" then error("toolfs.use: backend must be a table", 2) end
  for _, f in ipairs(M.FUNCS) do
    if type(backend[f]) ~= "function" then
      error("toolfs.use: backend is missing " .. f .. "()", 2)
    end
  end
  bog.__toolfs = backend
  return prev
end

function M.backend() return current() end

-- The local disk allows things a backend in general cannot: a memory-mapped
-- lazy view of a huge file (sys.view). Tools ask before taking such a path.
function M.is_local() return current() == M.LOCAL end

function M.read(p) return current().read(p) end
function M.write(p, data) return current().write(p, data) end
function M.stat(p) return current().stat(p) end
function M.listdir(p) return current().listdir(p) end
function M.mkdir_p(p) return current().mkdir_p(p) end
function M.remove(p)
  local b = current()
  if type(b.remove) ~= "function" then
    return nil, "the " .. tostring(b.name or "installed") .. " file backend cannot remove files"
  end
  return b.remove(p)
end

-- ---- walking, glob and grep over whatever backend is installed ---------------

local function join(dir, name)
  if dir == "" or dir == "." then return name end
  if dir:sub(-1) == "/" then return dir .. name end
  return dir .. "/" .. name
end

-- Directories a search never descends into: version-control internals are
-- not the code, and on a real tree they are most of the bytes.
M.SKIP_DIRS = { [".git"] = true, [".hg"] = true, [".svn"] = true }

-- walk(root, visit, max) calls visit(path) for every file under root (or root
-- itself when it is a file), depth
-- first in name order, and stops after max files (default 20000) so a search
-- over a bucket with no end still returns. visit returning false stops it.
function M.walk(root, visit, max)
  max = max or 20000
  if M.stat(root) == "file" then visit(root); return end
  local seen = 0
  local function go(dir)
    local names = M.listdir(dir)
    if not names then return true end
    table.sort(names)
    for _, name in ipairs(names) do
      local p = join(dir, name)
      local kind = M.stat(p)
      if kind == "dir" then
        if not M.SKIP_DIRS[name] and not go(p) then return false end
      elseif kind == "file" then
        seen = seen + 1
        if seen > max or visit(p) == false then return false end
      end
    end
    return true
  end
  go(root)
end

-- A POSIX glob segment as an anchored Lua pattern: * and ? stop at '/', a
-- [...] class keeps its meaning with ! for negation, everything else is
-- literal.
local function seg_pattern(seg)
  local out, i = { "^" }, 1
  while i <= #seg do
    local c = seg:sub(i, i)
    if c == "*" then out[#out + 1] = "[^/]*"
    elseif c == "?" then out[#out + 1] = "[^/]"
    elseif c == "[" and seg:find("]", i + 2, true) then
      local close = seg:find("]", i + 2, true)
      local body = seg:sub(i + 1, close - 1)
      if body:sub(1, 1) == "!" then body = "^" .. body:sub(2) end
      out[#out + 1] = "[" .. body:gsub("%%", "%%%%") .. "]"
      i = close
    else out[#out + 1] = c:gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0") end
    i = i + 1
  end
  out[#out + 1] = "$"
  return table.concat(out)
end

-- glob(pattern) -> { path, ... }, sorted, the same answer sys.glob gives on
-- the local disk: segments match one directory level each (no **), and a
-- wildcard does not match a leading dot unless the pattern spells it.
function M.glob(pattern)
  if M.is_local() and sys.glob then return sys.glob(pattern) end
  if type(pattern) ~= "string" or pattern == "" then return {} end
  local absolute = pattern:sub(1, 1) == "/"
  local segs = {}
  for seg in pattern:gmatch("[^/]+") do segs[#segs + 1] = seg end
  local paths = { absolute and "/" or "" }
  for _, seg in ipairs(segs) do
    local nextp = {}
    if seg:find("[%*%?%[]") then
      local pat = seg_pattern(seg)
      for _, base in ipairs(paths) do
        for _, name in ipairs(M.listdir(base == "" and "." or base) or {}) do
          if name:match(pat) and (name:sub(1, 1) ~= "." or seg:sub(1, 1) == ".") then
            nextp[#nextp + 1] = join(base, name)
          end
        end
      end
    else
      for _, base in ipairs(paths) do nextp[#nextp + 1] = join(base, seg) end
    end
    paths = nextp
  end
  local out = {}
  for _, p in ipairs(paths) do if p ~= "" and p ~= "/" and M.stat(p) then out[#out + 1] = p end end
  table.sort(out)
  return out
end

-- grep(text, root, limit, word) -> { "path:line:text", ... } over the backend.
-- text is a literal; word=true wants it bounded by non-identifier characters
-- (grep -w). Files with a NUL byte are binary and skipped, as grep -I does.
function M.grep(text, root, limit, word)
  limit = limit or 30
  local out = {}
  local function hit(line)
    if not word then return line:find(text, 1, true) ~= nil end
    local from = 1
    while true do
      local s, e = line:find(text, from, true)
      if not s then return false end
      local before, after = line:sub(s - 1, s - 1), line:sub(e + 1, e + 1)
      if not before:match("[%w_]") and not after:match("[%w_]") then return true end
      from = s + 1
    end
  end
  M.walk(root or ".", function(p)
    local data = M.read(p)
    if not data or data:find("\0", 1, true) then return true end
    local n = 0
    for line in (data .. (data:sub(-1) == "\n" and "" or "\n")):gmatch("([^\n]*)\n") do
      n = n + 1
      if hit(line) then
        out[#out + 1] = p .. ":" .. n .. ":" .. line
        if #out >= limit then return false end
      end
    end
  end)
  return out
end

return M
