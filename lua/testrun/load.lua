-- testrun/load.lua -- load a boggart.tests.lua manifest as data.
--
-- The chunk is compiled text-only (no binary chunks) with the name
-- "@tests:<root>" and an environment from testrun.dsl, then run under an
-- instruction and a memory cap (tools.bounded_call, the budget generated tool
-- bodies run under). A loop, a deep recursion or an allocation storm is
-- stopped with an error; a missing global is an error naming it.
--
--   local m, err, kind = load.source(src, { root = "/repo" })
--   local m, err, kind = load.file("/repo")    -- reads /repo/boggart.tests.lua
--
-- kind is "timeout" (instruction cap or wall-clock deadline), "resource"
-- (memory or a size cap), "runtime" (the manifest raised, or declared
-- something invalid) or "io". The kind comes from which limit stopped the
-- chunk, not from the error text, so a manifest cannot raise its way into
-- another kind.
local dsl = require("testrun.dsl")

local M = {}

M.MANIFEST = "boggart.tests.lua"
M.LIMITS = {
  instructions = 20e6,          -- far more than any real manifest needs
  memory_kb = 64 * 1024,
  check_every = 1000,
  -- The instruction count does not see time inside one C call, so a loop of
  -- string.find over a 16 MiB string runs for minutes inside 20M
  -- instructions. A manifest never yields, so wall time is its own time.
  wall_ms = 10000,
  source_bytes = 1024 * 1024,
}

local function host_from_caps()
  local caps = sys.caps()
  local arch = tostring(require("uv").os_uname().machine):lower()
  arch = ({ amd64 = "x86_64", x64 = "x86_64", aarch64 = "arm64" })[arch] or arch
  return { os = caps.name, arch = arch, shell_kind = caps.shell_kind, path_sep = caps.path_sep }
end

-- Load a manifest from its source text.
--   opts.root  project root, used in the chunk name and kept on the result
--   opts.path  file the source came from (informational)
--   opts.host  override sys.caps() (tests)
-- Returns the manifest { root, path, source_digest, host, project, decls }
-- or nil, err, kind.
function M.source(src, opts)
  opts = opts or {}
  local tools = require("tools")
  if type(src) ~= "string" then return nil, "manifest source must be a string", "runtime" end
  if #src > M.LIMITS.source_bytes then
    return nil, string.format("manifest is %d bytes; the limit is %d bytes", #src, M.LIMITS.source_bytes), "resource"
  end
  local root = opts.root or "."
  local host = opts.host or host_from_caps()
  local env, state = dsl.new({ host = host, libs = tools.bounded_libs() })
  local chunk, cerr = load(src, "@tests:" .. root, "t", env)
  if not chunk then return nil, tostring(cerr), "runtime" end
  local ok, err, kind = tools.bounded_call(chunk, M.LIMITS)
  if not ok then
    local short = kind == tools.ERR.timeout and "timeout" or kind == tools.ERR.resource and "resource" or "runtime"
    return nil, "manifest: " .. tostring(err), short
  end
  local fine, ferr = dsl.finish(state)
  if not fine then return nil, "manifest: " .. ferr, "runtime" end
  return {
    root = root,
    path = opts.path,
    source_digest = require("hash_c").sha256(src),
    source_kind = opts.source_kind or (opts.path and "file" or "inline"),
    host = { os = host.os, arch = host.arch, shell_kind = host.shell_kind, path_sep = host.path_sep },
    project = state.project,
    decls = state.decls,
  }
end

-- Load <root>/boggart.tests.lua. The manifest must be a regular file inside
-- the root: a symlink is followed only when it resolves inside the root, so a
-- checkout cannot point the loader at an arbitrary file (whose text a syntax
-- error would quote).
function M.file(root, opts)
  opts = opts or {}
  local uv = require("uv")
  local path = root .. "/" .. M.MANIFEST
  local kind, _, size = sys.stat(path)
  if not kind then return nil, "no " .. M.MANIFEST .. " at " .. root, "io" end
  if kind ~= "file" then return nil, path .. " is not a regular file", "io" end
  local lst = uv.fs_lstat(path)
  if lst and lst.type == "link" then
    local real_root = uv.fs_realpath(root)
    local real = uv.fs_realpath(path)
    if not real_root or not real or real:sub(1, #real_root + 1) ~= real_root .. "/" then
      return nil, path .. " is a symlink that resolves outside " .. root, "io"
    end
  end
  if size and size > M.LIMITS.source_bytes then
    return nil, string.format("%s is %d bytes; the limit is %d bytes", path, size, M.LIMITS.source_bytes), "resource"
  end
  local f, ferr = io.open(path, "rb")
  if not f then return nil, "cannot read " .. path .. ": " .. tostring(ferr), "io" end
  local src = f:read("a")
  f:close()
  local o = {}
  for k, v in pairs(opts) do o[k] = v end
  o.root, o.path = root, path
  return M.source(src, o)
end

return M
