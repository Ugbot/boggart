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

return M
