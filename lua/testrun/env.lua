-- testrun/env.lua -- the environment a test or verification child runs in.
--
-- Built from scratch, never inherited (docs/testrun.md, "Child environment"):
--   * PATH and a small allow-list pass through from the parent;
--   * the caller's `allow` names pass through too, unless they look like
--     credentials (lua/secretish.lua) or are BOGGART_* -- those are refused even
--     when allow-listed, and reported;
--   * HOME, TMPDIR, TEST_TMPDIR and XDG_* point into a per-run directory;
--   * TZ, LANG and GIT_CONFIG_NOSYSTEM are pinned;
--   * the caller's `set` values are added, under the same secret refusal.
-- `secret_ok = { NAME = reason }` is the one way to pass a secret-looking name
-- on purpose; the reason is recorded in the report.
--
-- The report lists every parent name that did not reach the child with a
-- reason ("secret", "boggart", "not allowed") -- names only, never values.
--
--   local run = env.mkrun(base)          -- { id, dir, home, tmp, xdg }
--   local e, report = env.build{ run = run, allow = {...}, set = {...} }
--   proc.start{ argv = {...}, env = e }
--   env.rmrun(run.dir)                   -- true | nil, err
local secretish = require("secretish")

local M = {}

-- Names every child gets from the parent when present. Kept small: anything a
-- particular toolchain needs (JAVA_HOME, CARGO_HOME, ...) is the caller's
-- `allow`. SystemRoot/ComSpec/PATHEXT/WINDIR are needed for anything to start
-- on Windows and are simply absent on POSIX.
M.DEFAULT_ALLOW = { "PATH", "USER", "LOGNAME", "SHELL", "TERM",
                    "SystemRoot", "ComSpec", "PATHEXT", "WINDIR" }

-- The one BOGGART_* name a child may see: it marks the run's processes for the
-- stray sweep (testrun/sched.lua M.sweep); everything else BOGGART_* would point a nested
-- boggart at the parent's store.
M.BOGGART_KEEP = { BOGGART_RUN_MARKER = true }

local function is_boggart(name)
  return name:upper():sub(1, 8) == "BOGGART_" and not M.BOGGART_KEEP[name]
end

-- A name the child environment can hold: non-empty, no '=' and no NUL.
function M.valid_name(name)
  return type(name) == "string" and name ~= "" and not name:find("[=%z]")
end

local function rand_hex(n)
  local t = {}
  for i = 1, n do t[i] = string.format("%x", math.random(0, 15)) end
  return table.concat(t)
end

-- A run id that sorts by time and does not collide between runs in the same
-- second (or between processes: the pid is in it).
function M.run_id()
  local pid = (sys.pid and sys.pid()) or 0
  return os.date("!%Y%m%dT%H%M%S") .. "-" .. tostring(pid) .. "-" .. rand_hex(6)
end

-- Create a run directory under `base` (default <store>/testrun) with private
-- home, tmp and xdg/{config,cache,data,state}, owner-only. Returns the paths
-- table, or nil, err. With no base and no store dir it fails rather than fall
-- back to a shared temp dir another user could have created first.
function M.mkrun(base, id)
  if not base or base == "" then
    local root = bog and bog.userdir
    if type(root) ~= "string" or root == "" then
      return nil, "no store dir (bog.userdir) to hold run dirs"
    end
    base = root .. "/testrun"
  end
  id = id or M.run_id()
  local dir = base .. "/" .. id
  local run = {
    id = id, dir = dir,
    home = dir .. "/home", tmp = dir .. "/tmp",
    xdg = {
      config = dir .. "/xdg/config", cache = dir .. "/xdg/cache",
      data = dir .. "/xdg/data", state = dir .. "/xdg/state",
    },
  }
  for _, p in ipairs({ run.home, run.tmp, run.xdg.config, run.xdg.cache, run.xdg.data, run.xdg.state }) do
    local ok, err = sys.mkdir_p(p)
    if not ok and sys.stat(p) ~= "dir" then return nil, "cannot create " .. p .. ": " .. tostring(err) end
  end
  if sys.chmod then
    pcall(sys.chmod, base, 448)  -- 0700
    pcall(sys.chmod, dir, 448)
  end
  return run
end

-- Give every directory in the tree at `path` owner rwx so its entries can be
-- listed and unlinked. lstat only: a symlink is never followed, so nothing
-- outside the tree is touched. Errors are ignored; the retry reports them.
local function make_writable(uv, path, depth)
  if depth > 64 then return end
  local st = uv.fs_lstat(path)
  if not st or st.type ~= "directory" then return end
  uv.fs_chmod(path, (st.mode % 4096) | 448)  -- u+rwx
  local req = uv.fs_scandir(path)
  if not req then return end
  while true do
    local name = uv.fs_scandir_next(req)
    if not name then break end
    make_writable(uv, path .. "/" .. name, depth + 1)
  end
end

-- rmrun(dir) -> true | nil, err
-- Remove a run dir. A child can leave read-only directories behind (Go makes
-- its module cache read-only; a test may chmod 500 a temp dir), which a plain
-- rmtree cannot empty. On a failure the tree's directories get u+rwx and the
-- removal is retried once; a failure after that is returned, never dropped.
function M.rmrun(dir)
  local ok, err = sys.rmtree(dir)
  if ok then return true end
  local okuv, uv = pcall(require, "uv")
  if okuv and uv.fs_lstat then
    make_writable(uv, dir, 0)
    ok, err = sys.rmtree(dir)
    if ok then return true end
  end
  return nil, tostring(err)
end

-- The parent's environment as a name -> value map.
local function parent_env()
  local okuv, uv = pcall(require, "uv")
  if okuv and uv.os_environ then
    local ok, t = pcall(uv.os_environ)
    if ok and type(t) == "table" then return t end
  end
  return {}
end

-- parent() -> the parent's environment (testrun.redact reads secret values from it).
M.parent = parent_env

-- One UTF-8 locale for every run. An older macOS has no C.UTF-8, and naming a
-- locale that is not there gives a program US-ASCII.
function M.lang(caps)
  if caps.name == "macos" and sys.stat("/usr/share/locale/C.UTF-8") == nil then return "en_US.UTF-8" end
  return "C.UTF-8"
end

-- build(opts) -> env (name -> value), report
--   opts.run        paths from mkrun (required)
--   opts.allow      extra names to pass through from the parent
--   opts.set        name -> value added to the child (secret names refused)
--   opts.secret_ok  name -> reason: pass this secret-looking name on purpose
--   opts.parent     name -> value to read instead of the real environment
--   opts.fold_case  match parent names ignoring case (default: on Windows,
--                   where the environment is case-insensitive and PATH is
--                   usually stored as "Path"); admitted names take the
--                   allow-list's spelling
-- report = { dropped = { {name=, reason=} ... } sorted by name,
--            passed = { names } sorted, secret_ok = { name = reason } }
function M.build(opts)
  opts = opts or {}
  local run = assert(opts.run, "testrun.env.build: opts.run is required")
  local parent = opts.parent or parent_env()
  local secret_ok = opts.secret_ok or {}
  local env, dropped, seen_drop, used_ok = {}, {}, {}, {}
  local caps = sys.caps and sys.caps() or {}
  local fold = opts.fold_case
  if fold == nil then fold = caps.shell_kind == "cmd" end
  -- Upper-cased name -> the parent's own spelling, for case-folded lookups.
  local folded = {}
  if fold then
    for name in pairs(parent) do
      if type(name) == "string" then folded[name:upper()] = folded[name:upper()] or name end
    end
  end
  local function lookup(name)
    if parent[name] ~= nil or not fold then return parent[name], name end
    local real = folded[name:upper()]
    if real then return parent[real], real end
    return nil
  end

  local function drop(name, reason)
    if seen_drop[name] then return end
    seen_drop[name] = true
    dropped[#dropped + 1] = { name = name, reason = reason }
  end

  -- Why a name may not enter the child, or nil when it may.
  local function refusal(name)
    if not M.valid_name(name) then return "invalid" end
    if is_boggart(name) then return "boggart" end
    if secretish.is_secret(name) then
      if secret_ok[name] then used_ok[name] = tostring(secret_ok[name]); return nil end
      return "secret"
    end
    return nil
  end

  local function admit(name)
    local v, real = lookup(name)
    if v == nil then return end
    local why = refusal(name)
    if why then drop(real, why) else env[name] = v end
  end
  for _, n in ipairs(M.DEFAULT_ALLOW) do admit(n) end
  for _, n in ipairs(opts.allow or {}) do admit(n) end

  -- Private locations and pinned settings. These override anything admitted.
  env.HOME = run.home
  env.TMPDIR, env.TEST_TMPDIR = run.tmp, run.tmp
  env.XDG_CONFIG_HOME, env.XDG_CACHE_HOME = run.xdg.config, run.xdg.cache
  env.XDG_DATA_HOME, env.XDG_STATE_HOME = run.xdg.data, run.xdg.state
  env.TZ, env.LANG = "UTC", M.lang(caps)
  env.GIT_CONFIG_NOSYSTEM = "1"
  if caps.shell_kind == "cmd" then
    env.USERPROFILE, env.TMP, env.TEMP = run.home, run.tmp, run.tmp
    env.LOCALAPPDATA = run.home .. "/AppData/Local"
  end

  for name, v in pairs(opts.set or {}) do
    local why = refusal(name)
    if why then drop(name, why) else env[name] = tostring(v) end
  end

  local present = {}
  for name in pairs(env) do present[fold and name:upper() or name] = true end
  for name in pairs(parent) do
    if not present[fold and name:upper() or name] then drop(name, "not allowed") end
  end
  table.sort(dropped, function(a, b) return a.name < b.name end)
  local passed = {}
  for name in pairs(env) do passed[#passed + 1] = name end
  table.sort(passed)
  return env, { dropped = dropped, passed = passed, secret_ok = used_ok }
end

-- program(name, root, path) -> the file that starting `name` in root runs, looked for on
-- `path` as execvp does, and its stat | nil.
function M.program(name, root, path)
  local uv = require("uv")
  local function at(p)
    if p:sub(1, 1) ~= "/" then p = root .. "/" .. p end
    local st = uv.fs_stat(p)
    if st and st.type == "file" and uv.fs_access(p, "X") then return p, st end
  end
  if name:find("/", 1, true) then return at(name) end
  for dir in (tostring(path or "/bin:/usr/bin") .. ":"):gmatch("([^:]*):") do
    local p, st = at((dir == "" and "." or dir) .. "/" .. name)
    if p then return p, st end
  end
end

return M
