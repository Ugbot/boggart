-- testrun/infer.lua -- a manifest for a project that declares none
-- (docs/testrun.md, "Inferred manifests").
--
--   local text, info = infer.source("/repo")       -- boggart.tests.lua text, or nil, err
--   local m, err, kind = infer.load("/repo")       -- loaded, source_kind = "inferred"
--   local path, err = infer.init("/repo")          -- writes /repo/boggart.tests.lua
--
-- The guess is made from the files at the root, in the order verify_cmd.detect_test
-- uses, so `boggart test` and a skill's completion gate pick the same tool for
-- the same checkout. It differs in one place: verify_cmd falls back to `make
-- test` for any Makefile, which fails on every Makefile without that target;
-- a manifest is a draft someone reviews, so only a Makefile that names its own
-- test target is used.
--
-- The guess is rendered as manifest text and loaded through the normal loader,
-- so an inferred run and a run of the file `init` writes go through the same
-- checks and give the same steps. What differs is the trust: every step of an
-- inferred manifest is stamped `inferred` (testrun.plan), and gate mode does
-- not count it (testrun.verdict), since nobody declared what "tested" means.
local load = require("testrun.load")

local M = {}

-- package.json and Makefile are read whole; anything past this is not a
-- manifest the guess should trust its parse of.
M.READ_CAP = 1024 * 1024

local function join(dir, name) return dir .. "/" .. name end

local function has(dir, name) return sys.stat(join(dir, name)) ~= nil end

local function read(dir, name)
  local p = join(dir, name)
  local kind, _, size = sys.stat(p)
  if kind ~= "file" or (size and size > M.READ_CAP) then return nil end
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

local function make_has_test(dir)
  local src = read(dir, "Makefile")
  return src ~= nil and ("\n" .. src):find("\ntest%s*:") ~= nil
end

-- Which JS runner package.json depends on. jest only counts with jest-junit,
-- the reporter the jest adapter reads; without it the run could not be parsed.
local function js_runner(dir)
  local src = read(dir, "package.json")
  if not src then return nil end
  local okd, pkg = pcall(require("json").decode, src)
  if not okd or type(pkg) ~= "table" then return nil end
  local deps = {}
  for _, k in ipairs({ "dependencies", "devDependencies" }) do
    if type(pkg[k]) == "table" then for name in pairs(pkg[k]) do deps[name] = true end end
  end
  if deps.vitest then return "vitest" end
  if deps.jest and deps["jest-junit"] then return "jest" end
  return nil
end

-- detect(root) -> spec | nil, reason
-- spec = { kind, because, builds = { {name, cmd, size} }, suites = { {name, adapter, cmd, needs, size} } }
function M.detect(root)
  if sys.stat(root) ~= "dir" then return nil, root .. " is not a directory" end
  if has(root, "CMakeLists.txt") then
    -- A clean checkout has no build tree, so configure is declared as its own
    -- build: the suite needs both, and builds run in declaration order.
    local builds, needs = {}, {}
    local because = "CMakeLists.txt"
    if not has(root, "build") then
      builds[#builds + 1] = { name = "configure", cmd = { "cmake", "-S", ".", "-B", "build" }, size = "medium" }
      needs[#needs + 1] = "configure"
      because = because .. ", no build/ yet"
    end
    builds[#builds + 1] = { name = "build", cmd = { "cmake", "--build", "build" }, size = "large" }
    needs[#needs + 1] = "build"
    return { kind = "cmake", because = because, builds = builds, suites = {
      { name = "ctest", adapter = "ctest", cmd = { "ctest", "--test-dir", "build" }, needs = needs, size = "large" },
    } }
  end
  if has(root, "Cargo.toml") then
    return { kind = "cargo", because = "Cargo.toml", builds = {}, suites = {
      { name = "cargo", adapter = "cargo", cmd = { "cargo", "test" }, size = "large" },
    } }
  end
  if has(root, "go.mod") then
    return { kind = "go", because = "go.mod", builds = {}, suites = {
      { name = "go", adapter = "go", cmd = { "go", "test" }, size = "large" },
    } }
  end
  if has(root, "package.json") then
    local runner = js_runner(root)
    if runner == "vitest" then
      return { kind = "vitest", because = "package.json depends on vitest", builds = {}, suites = {
        { name = "vitest", adapter = "vitest", cmd = { "npx", "vitest", "run" }, size = "large" },
      } }
    elseif runner == "jest" then
      return { kind = "jest", because = "package.json depends on jest and jest-junit", builds = {}, suites = {
        { name = "jest", adapter = "jest", cmd = { "npx", "jest" }, size = "large" },
      } }
    end
    return { kind = "npm", because = "package.json", builds = {}, suites = {
      { name = "npm", adapter = "exit", cmd = { "npm", "test", "--silent" }, size = "large" },
    } }
  end
  for _, f in ipairs({ "pyproject.toml", "setup.py", "pytest.ini" }) do
    if has(root, f) then
      return { kind = "pytest", because = f, builds = {}, suites = {
        { name = "pytest", adapter = "pytest", cmd = { "python3", "-m", "pytest" }, size = "large" },
      } }
    end
  end
  if has(root, "Makefile") and make_has_test(root) then
    return { kind = "make", because = "Makefile with a test target", builds = {}, suites = {
      { name = "make", adapter = "exit", cmd = { "make", "test" }, size = "large" },
    } }
  end
  if sys.stat(join(root, "tests")) == "dir" then
    return { kind = "pytest", because = "tests/ (a guess at pytest)", builds = {}, suites = {
      { name = "pytest", adapter = "pytest", cmd = { "python3", "-m", "pytest" }, size = "large" },
    } }
  end
  return nil, "nothing to infer a manifest from at " .. root
    .. " (no CMakeLists.txt, Cargo.toml, go.mod, package.json, pyproject.toml, setup.py, pytest.ini,"
    .. " Makefile with a test target, or tests/)"
end

local function q(s) return string.format("%q", s) end

local function list(t)
  local out = {}
  for i, s in ipairs(t) do out[i] = q(s) end
  return "{ " .. table.concat(out, ", ") .. " }"
end

local function basename(root)
  local name = root:gsub("/+$", ""):match("([^/]+)$")
  return name or "project"
end

-- render(spec, root) -> manifest text. Every field is written out, so what
-- someone reviews is everything that will run.
function M.render(spec, root)
  local out = {
    "-- boggart.tests.lua -- written by `boggart test --init` from what is at the root",
    "-- (" .. spec.because .. "). A draft: review it, then commit it. Until it is committed",
    "-- and declared, gate mode counts no run as proof (docs/testrun.md).",
    "",
    "project " .. q(basename(root)) .. " {}",
    "",
  }
  for _, b in ipairs(spec.builds) do
    out[#out + 1] = string.format("build %s { cmd = %s, size = %s }", q(b.name), list(b.cmd), q(b.size))
  end
  if #spec.builds > 0 then out[#out + 1] = "" end
  for _, s in ipairs(spec.suites) do
    local needs = (s.needs and #s.needs > 0) and (", needs = " .. list(s.needs)) or ""
    out[#out + 1] = string.format("suite %s { adapter = %s, cmd = %s%s, size = %s }",
      q(s.name), q(s.adapter), list(s.cmd), needs, q(s.size))
  end
  return table.concat(out, "\n") .. "\n"
end

-- source(root) -> text, spec | nil, err
function M.source(root)
  local spec, err = M.detect(root)
  if not spec then return nil, err end
  return M.render(spec, root), spec
end

-- load(root, opts) -> manifest | nil, err, kind
-- The manifest has source_kind = "inferred" and no path; kind "none" means
-- there was nothing to infer from.
function M.load(root, opts)
  local text, err = M.source(root)
  if not text then return nil, err, "none" end
  local o = {}
  for k, v in pairs(opts or {}) do o[k] = v end
  o.root, o.path, o.source_kind = root, nil, "inferred"
  return load.source(text, o)
end

-- init(root, opts) -> path, spec | nil, err
-- Writes <root>/boggart.tests.lua from the inference. An existing manifest is
-- never overwritten: it was declared by someone, and the guess is weaker.
function M.init(root, opts)
  opts = opts or {}
  local path = join(root, load.MANIFEST)
  if sys.stat(path) ~= nil or require("uv").fs_lstat(path) then return nil, path .. " already exists; init does not overwrite a declared manifest" end
  local text, spec = M.source(root)
  if not text then return nil, spec end
  -- Check it loads before writing, so init never leaves a file the loader refuses.
  local m, lerr = load.source(text, { root = root, host = opts.host })
  if not m then return nil, "inferred manifest does not load: " .. tostring(lerr) end
  local f, ferr = io.open(path, "wb")
  if not f then return nil, "cannot write " .. path .. ": " .. tostring(ferr) end
  f:write(text)
  f:close()
  return path, spec
end

return M
