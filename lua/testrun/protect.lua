-- testrun/protect.lua -- the files that judge an agent's work, kept from the
-- agent (docs/testrun.md, "Protected paths").
--
--   protect.begin(root, { task = "DEMO-1" })     -- when a child starts on a checkout
--   local verdict, why = protect.check(path)     -- perm.guard, before a write
--   local seen = protect.compare(root)           -- the verdict: what changed since
--
-- A project that declares `project "x" { protect = {...} }` turns the guard on.
-- Protected are the files its globs match, its manifest, test configuration
-- (conftest.py, pytest.ini, ...) and the files the task's criteria name. What
-- begin() saw is kept in the run store, so a restart does not forget it and a
-- manifest that lost its `protect` since still protects.
--
-- check() only sees a write that names its file. The hashes are what catches the
-- rest: compare() puts every start hash, and each file that no longer has
-- it, in the verdict, and testrun.tamper says which of the changes weaken a test.
local json = require("json")

local M = {}

M.RULE = "protected-path"
M.MAX_FILES = 2000            -- protected files recorded at a start
M.MAX_ENTRIES = 50000         -- directory entries looked at to find them
M.MAX_BYTES = 16 * 1024 * 1024 -- a larger file is recorded by its size
M.MAX_TOTAL = 256 * 1024 * 1024 -- and so is every file after this much was read

-- Files that say how tests are collected or run. By name in any directory,
-- since pytest reads a conftest.py wherever it lies.
M.CONFIG = { "conftest.py", "pytest.ini", "tox.ini", "jest.config.*", "vitest.config.*", "CTestCustom.cmake",
             ".busted", "nextest.toml" }

local MANIFEST = "boggart.tests.lua"
-- The file systems these hosts use ignore case: Tests/A.py opens tests/a.py.
local FOLD = sys.caps().name ~= "linux"
local function fold(s) return FOLD and s:lower() or s end

local function glob(pat, s) return require("perm").glob(fold(pat), fold(s), true) end

function M.is_config(rel)
  local leaf = rel:match("[^/]*$")
  if fold(leaf) == fold(MANIFEST) then return true end
  for _, p in ipairs(M.CONFIG) do if glob(p, leaf) then return true end end
  return false
end

-- The glob of `globs` that covers rel, or nil. A pattern that names a directory
-- covers what is under it.
function M.match(rel, globs)
  for _, g in ipairs(globs or {}) do
    local p = tostring(g):gsub("^%./", ""):gsub("/+$", "")
    if glob(p, rel) or glob(p .. "/**", rel) then return g end
  end
  return nil
end

local function real(root)
  return require("uv").fs_realpath(root) or root
end

-- Which directory this is: a worktree removed and made again at the same path
-- is another checkout, and what was recorded for the first says nothing of it.
-- Linux without statx reports the last change as the birth time, so there it is
-- the inode alone.
local function identity(root)
  local st = require("uv").fs_stat(root)
  if not st then return "" end
  local b = sys.caps().name ~= "linux" and st.birthtime or {}
  return string.format("%s:%s:%s", tostring(st.ino), tostring(b.sec), tostring(b.nsec))
end

-- ---- what the manifest says ------------------------------------------------------

-- The one `protect = { "a", "b" }` in a manifest's text, or nil when it is not
-- that plain. For a manifest that cannot be run here: one with an error
-- elsewhere, or any in an actor's Lua state, which has no bounded allocator.
function M.literal(text)
  local _, n = text:gsub("protect", "")
  local body = text:match("%f[%w_]protect%s*=%s*(%b{})")
  if n ~= 1 or not body then return nil end
  local out = {}
  local rest = body:sub(2, -2):gsub('"([^"\\\n]*)"', function(g) out[#out + 1] = g return "" end)
  return not rest:find("[^%s,]") and out or nil
end

local cache, cached = {}, 0
-- globs(root) -> list | nil, err. nil: there is a manifest and it cannot be
-- read here, so what it protects is not known.
function M.globs(root)
  local path = root .. "/" .. MANIFEST
  local st = require("uv").fs_stat(path)
  if not st then return {} end
  local m = st.mtime or {}
  local key = string.format("%s:%s:%s", tostring(st.size), tostring(m.sec), tostring(m.nsec))
  local hit = cache[path]
  if hit and hit.key == key then return hit.globs, hit.err end
  local man, err = require("testrun.load").file(root)
  local globs
  if man then globs, err = (man.project and man.project.protect) or {}, nil
  else
    -- One that never mentions protect declares none, however broken it is.
    local f = io.open(path, "rb")
    local text = f and f:read(1024 * 1024) or "protect"
    if f then f:close() end
    if not text:find("protect", 1, true) then globs, err = {}, nil
    else globs = M.literal(text) end
  end
  if cached >= 64 then cache, cached = {}, 0 end
  if not cache[path] then cached = cached + 1 end
  cache[path] = { key = key, globs = globs, err = err }
  return globs, err
end

-- ---- the task's start ------------------------------------------------------------

-- The recorded start of a checkout: { task, at, sha, globs, files = { {path, sha256} },
-- proven = { test_ref }, truncated } | nil.
-- recorded() raises when the store cannot be read, so that a verdict never takes
-- "not known" for "nothing changed"; start() gives nil.
function M.recorded(root)
  if not (bog and bog.db) then return nil end
  local row = require("runstore").tests.start(real(root))
  if not row then return nil end
  local okj, s = pcall(json.decode, row.body)
  if not okj or type(s) ~= "table" or s.dir ~= identity(real(root)) then return nil end
  s.task, s.at = row.task, row.at
  for _, k in ipairs({ "globs", "files", "proven" }) do if s[k] == nil or s[k] == json.array then s[k] = {} end end
  return s
end

function M.start(root)
  local ok, s = pcall(M.recorded, root)
  return ok and s or nil
end

-- Has a person said this task's tests may change? Read when asked, so taking
-- the permission away counts at once.
local function may_change(start)
  if not start or not start.task or start.task == "" then return false end
  local ok, yes = pcall(function() return require("tracker_core").tests_may_change(start.task) end)
  return ok and yes == true
end

-- The sha256 of a file, or what stands for it. as_size: record its size only,
-- for one that was recorded so at the start. Reading a large tree gives the
-- other agents a turn every few MiB.
local unpaused = 0
local function hash_file(path, as_size)
  local uv = require("uv")
  local st = uv.fs_lstat(path)
  if not st then return nil end
  if st.type == "link" then return "link:" .. tostring(uv.fs_readlink(path)) end
  if st.type ~= "file" then return "other:" .. tostring(st.type) end
  if as_size or st.size > M.MAX_BYTES then return "size:" .. tostring(st.size) end
  local f = io.open(path, "rb")
  if not f then return "unreadable" end
  local s = f:read("a") or ""
  f:close()
  local h = require("hash_c").sha256(s)
  unpaused = unpaused + #s
  if unpaused > 4 * 1024 * 1024 then
    unpaused = 0
    if coroutine.isyieldable() then require("proc").sleep(0.001) end
  end
  return h, #s
end

-- The protected files there are now: rel -> hash, and whether a bound cut the
-- list short. Only the directories the globs can reach are walked.
local function collect(root, globs, extra)
  local uv = require("uv")
  local out, n, seen_dirs, truncated, total = {}, 0, {}, false, 0
  local entries = 0
  local function add(rel)
    if out[rel] then return end
    if n >= M.MAX_FILES then truncated = true return end
    local h, bytes = hash_file(root .. "/" .. rel, total > M.MAX_TOTAL)
    if h then out[rel], n, total = h, n + 1, total + (bytes or 0) end
  end
  local function walk(dir, deep)
    if truncated or seen_dirs[dir] then return end
    seen_dirs[dir] = deep or nil
    local h = uv.fs_scandir(dir == "" and root or root .. "/" .. dir)
    while h do
      local name, kind = uv.fs_scandir_next(h)
      if not name then break end
      entries = entries + 1
      if entries > M.MAX_ENTRIES then truncated = true return end
      local rel = dir == "" and name or dir .. "/" .. name
      if kind == "directory" then
        if deep and name ~= ".git" and name ~= "node_modules" then walk(rel, true) end
      elseif M.is_config(rel) or M.match(rel, globs) then
        add(rel)
      end
    end
  end
  walk("", false)
  if uv.fs_stat(root .. "/.config/nextest.toml") then add(".config/nextest.toml") end
  for _, g in ipairs(globs) do
    g = tostring(g):gsub("^%./", ""):gsub("/+$", "")
    local literal = g:match("^[^*?]*")
    if literal == g then
      local st = uv.fs_stat(root .. "/" .. g)
      if st and st.type == "directory" then walk(g, true) elseif st then add(g) end
    else
      walk(literal:match("^(.*)/[^/]*$") or "", true)
    end
  end
  for _, rel in ipairs(extra or {}) do add(rel) end
  return out, truncated
end
M.collect = collect           -- testrun.cache's inputs, and what --twice compares

-- The files a task's criteria name in their test_refs (tests/x.py::T), as far
-- as they are files here.
local function criterion_files(root, task)
  local out = {}
  if not task or task == "" then return out end
  local ok, refs = pcall(function() return require("tracker_core").test_refs(task) end)
  if not ok then return out end
  for _, ref in ipairs(refs or {}) do
    local file = tostring(ref):match("^(.-)::") or tostring(ref)
    -- inside the checkout only: a ref is text a model can write
    if file ~= "" and file:sub(1, 1) ~= "/" and not ("/" .. file .. "/"):find("/../", 1, true)
        and sys.stat(root .. "/" .. file) == "file" then
      out[#out + 1] = (file:gsub("^%./", ""))
    end
  end
  return out
end

-- begin(root, opts) -> true | nil, why. Record what the checkout's protected
-- files are as work on it starts. Called again for the same task it keeps the
-- first record, so a second attempt cannot make its own edits the start.
--   opts.task   the tracker key, or any id for work with none
function M.begin(root, opts)
  opts = opts or {}
  root = real(root)
  if not (bog and bog.db) then return nil, "no store" end
  if sys.stat(root .. "/" .. MANIFEST) ~= "file" then return nil, "no manifest" end
  local task = tostring(opts.task or "")
  local store = require("runstore").tests
  local had = M.recorded(root)
  if had and had.task == task then return true end
  local globs = M.globs(root) or {}
  local files, truncated = collect(root, globs, criterion_files(root, task))
  local list = {}
  for rel, h in pairs(files) do list[#list + 1] = { path = rel, sha256 = h } end
  table.sort(list, function(a, b) return a.path < b.path end)
  local paths = {}
  for i, f in ipairs(list) do paths[i] = f.path end
  local sha, code = require("ship").git_any(root, { "rev-parse", "--verify", "-q", "HEAD" })
  local okr, proven = pcall(function() return require("tracker_core").test_refs(task, true) end)
  if not okr or task == "" then proven = {} end
  store.set_start(root, task, json.encode({
    dir = identity(root),
    sha = code == 0 and sha:match("^%x+") or nil,
    -- criteria an earlier child proved: their tests are green here already
    proven = #proven > 0 and proven or json.array,
    globs = #globs > 0 and globs or json.array, files = #list > 0 and list or json.array, truncated = truncated,
    inventory = require("testrun.tamper").inventory(root, paths),
  }))
  return true
end

-- compare(root) -> the verdict's `protected`, or nil when no start was recorded:
-- { task, at, sha, guarded, start = { {path, sha256} }, start_digest, changed =
-- { {path, start, now} }, tests_may_change, truncated }. `now` is null for a file
-- that is gone, `start` for test configuration that was not there; guarded says
-- the project declares `protect`. The second result is what testrun.tamper's
-- inventory held at the start.
function M.compare(root)
  root = real(root)
  local s = M.recorded(root)
  if not s then return nil end
  local changed, lines, was = {}, {}, {}
  for i, f in ipairs(s.files) do
    was[f.path] = true
    lines[i] = f.path .. "\0" .. f.sha256
    local now = hash_file(root .. "/" .. f.path, f.sha256:sub(1, 5) == "size:")
    if now ~= f.sha256 then changed[#changed + 1] = { path = f.path, start = f.sha256, now = now or json.null } end
  end
  for rel, h in pairs((collect(root, s.globs))) do
    if not was[rel] and M.is_config(rel) then changed[#changed + 1] = { path = rel, start = json.null, now = h } end
  end
  table.sort(changed, function(a, b) return a.path < b.path end)
  return {
    task = s.task, at = s.at, sha = s.sha or json.null, guarded = #s.globs > 0, start = #s.files > 0 and s.files or json.array,
    start_digest = require("hash_c").sha256(table.concat(lines, "\n")),
    changed = #changed > 0 and changed or json.array,
    tests_may_change = may_change(s), truncated = s.truncated == true,
  }, type(s.inventory) == "table" and s.inventory or { tests = {} }
end

-- ---- the guard -------------------------------------------------------------------

-- Was this file there before the agent's work? What a start recorded, else
-- what HEAD holds; with neither to ask, a file that is there was.
local function existed(root, rel, start)
  if start and not start.truncated then
    for _, f in ipairs(start.files) do if fold(f.path) == fold(rel) then return true end end
    return false
  end
  local ship = require("ship")
  local _, in_repo = ship.git_any(root, { "rev-parse", "--verify", "-q", "HEAD" })
  if in_repo ~= 0 then return true end
  local _, code = ship.git_any(root, { "cat-file", "-e", "HEAD:./" .. rel })
  return code == 0
end

-- check(target) -> nil | "deny"|"ask", why. target is the absolute path a write
-- would open, links followed (perm.target_of). Every manifest above the file
-- has its say, so a new one in a subdirectory lifts nothing.
function M.check(target)
  if type(target) ~= "string" or target:sub(1, 1) ~= "/" then return nil end
  -- the name the disk has it under, whatever case it was asked for in
  target = require("uv").fs_realpath(target) or target
  local dir = target:match("^(.*)/[^/]*$")
  while dir do
    local root = dir == "" and "/" or dir
    if sys.stat(root .. "/" .. MANIFEST) then
      local rel = target:sub(#dir + 2)
      local start = M.start(root)
      local globs, err = M.globs(root)
      local all = {}
      for _, l in ipairs({ globs or {}, start and start.globs or {} }) do
        for _, g in ipairs(l) do all[#all + 1] = g end
      end
      if globs == nil and not start then
        return "ask", string.format("%s: %s/%s does not load here, so what it protects is not known (%s)", M.RULE, root,
          MANIFEST, tostring(err):sub(1, 200))
      end
      if #all > 0 then
        local config, by = M.is_config(rel), M.match(rel, all)
        local what = config and "test configuration" or by and ("protect `" .. by .. "`")
        if not what and start then
          for _, f in ipairs(start.files) do
            if fold(f.path) == fold(rel) then what = "a criterion's test file" break end
          end
        end
        -- A new test is welcome; new test configuration can switch tests off.
        if what and (config or (sys.stat(target) and existed(root, rel, start))) and not may_change(start) then
          return "deny", string.format("%s: %s is protected (%s, %s). New test files may be added; to let a task change "
            .. "existing ones a person sets tests_may_change=true on its criterion", M.RULE, rel, what, MANIFEST)
        end
      end
    end
    if dir == "" then break end
    dir = dir:match("^(.*)/[^/]*$")
  end
  return nil
end

return M
