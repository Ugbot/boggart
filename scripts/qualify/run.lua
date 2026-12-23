-- scripts/qualify/run.lua -- run the qualification steps after a fresh build
-- and write the record (BTEST-31). Started by scripts/qualify.sh or
-- scripts/qualify.ps1 with the freshly built binary:
--
--   boggart --eval scripts/qualify/run.lua
--
-- Settings come from the environment, which both wrappers set:
--   QUALIFY_SOURCE         source checkout (the working directory by default)
--   QUALIFY_BUILD_DIR      the fresh build directory
--   QUALIFY_BIN            the boggart binary built there
--   QUALIFY_CONFIG         build configuration for multi-config generators
--   QUALIFY_BUILD_SECONDS  how long the fresh build took
--   QUALIFY_OUT_DIR        where the record goes (docs/research/qualification)
--   QUALIFY_JOBS           ctest parallelism (default 1: the record must not
--                          depend on scheduling)
--   QUALIFY_STUDIO         "off" skips the Studio step
--   QUALIFY_NOTE           what the record must say about the machine, such as
--                          a container or a virtual display
--
-- Steps: full ctest with a JUnit report; one scripted agent session (the
-- thread loop of tests/t3_loop_e2e.lua against the stand-in Messages API, in
-- its own HOME); Studio window interaction through the ui-check target when
-- the Studio is built. Exit 0 only for a "pass" verdict.
local uv = require("uv")
local source = os.getenv("QUALIFY_SOURCE") or "."
local lib = dofile(source .. "/scripts/qualify/lib.lua")
local windows = package.config:sub(1, 1) == "\\"
local sep = windows and "\\" or "/"

local function env(name, default)
  local v = os.getenv(name)
  if v == nil or v == "" then return default end
  return v
end
local build_dir = assert(env("QUALIFY_BUILD_DIR"), "QUALIFY_BUILD_DIR is required")
local bin = assert(env("QUALIFY_BIN"), "QUALIFY_BIN is required")
local config = env("QUALIFY_CONFIG")
local out_dir = env("QUALIFY_OUT_DIR", source .. "/docs/research/qualification")
local jobs = env("QUALIFY_JOBS", "1")

local function first_line(words)
  local p = io.popen(lib.command(words, windows) .. " 2>&1")
  if not p then return nil end
  local line = p:read("l"); p:close()
  return line
end
local function read(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function file_exists(path) local f = io.open(path, "rb"); if f then f:close() end return f ~= nil end
-- Run words with output to a log; returns true on exit 0, the exit code and
-- the elapsed seconds.
local function run(words, log)
  local started = os.time()
  local ok, _, code = os.execute(lib.command(words, windows) .. " > " .. lib.quote(log, windows) .. " 2>&1")
  return ok == true, code, os.difftime(os.time(), started)
end

local record = {
  date = os.date("!%Y-%m-%d"),
  sha = first_line({ "git", "-C", source, "rev-parse", "HEAD" }),
  cmake = first_line({ "cmake", "--version" }),
  build_dir = build_dir,
  note = env("QUALIFY_NOTE"),
  steps = {},
}
record.dirty = (first_line({ "git", "-C", source, "status", "--porcelain", "--untracked-files=no" }) or "") ~= ""
if windows then
  record.os = "Windows " .. (first_line({ "cmd", "/c", "ver" }) or "")
  record.arch = env("PROCESSOR_ARCHITECTURE", "unknown")
else
  record.os = first_line({ "uname", "-sr" }) or "unknown"
  record.arch = first_line({ "uname", "-m" }) or "unknown"
end
local cache = read(build_dir .. sep .. "CMakeCache.txt") or ""
local compiler = cache:match("CMAKE_C_COMPILER:[%w]+=([^\r\n]+)")
record.compiler = compiler and (first_line({ compiler, "--version" }) or compiler) or "unknown"
local build_seconds = tonumber(env("QUALIFY_BUILD_SECONDS", ""))
record.build = { status = "pass", seconds = build_seconds, detail = "configure + build of every target" }

-- 1. Full ctest. The JUnit report, not the console text, is what is parsed.
local junit = build_dir .. sep .. "qualify-junit.xml"
local ctest = { "ctest", "--test-dir", build_dir, "--output-junit", junit, "-j", jobs }
if config then ctest[#ctest + 1] = "-C"; ctest[#ctest + 1] = config end
local ctest_ok, ctest_code, ctest_seconds = run(ctest, build_dir .. sep .. "qualify-ctest.log")
local report = read(junit)
if report then
  record.ctest = lib.parse_junit(report)
  local status = (ctest_ok and record.ctest.failed == 0) and "pass" or "fail"
  record.steps[#record.steps + 1] = { name = "ctest (full)", status = status, seconds = ctest_seconds,
    detail = string.format("%d/%d passed; log qualify-ctest.log", record.ctest.passed, record.ctest.total) }
else
  record.steps[#record.steps + 1] = { name = "ctest (full)", status = "fail", seconds = ctest_seconds,
    detail = "no JUnit report (ctest exit " .. tostring(ctest_code) .. "); see qualify-ctest.log" }
end

-- 2. Scripted agent session: the thread loop of tests/t3_loop_e2e.lua in a
-- private root, so nothing of the operator's configuration leaks in. The
-- root sits under the temp directory because the serve socket path inside it
-- must stay short. cmake -E env sets variables the same way under sh and
-- cmd.exe; the fixture path is relative, so this runs from the source tree.
local session_log = build_dir .. sep .. "qualify-session.log"
local temp = windows and env("TEMP", ".") or env("TMPDIR", "/tmp"):gsub("/+$", "")
local root = uv.fs_mkdtemp(temp .. sep .. "bq-XXXXXX")
local session
if not root then
  session = { status = "fail", detail = "cannot create a session root under " .. temp }
else
  local ok, code, seconds = run({ "cmake", "-E", "env", "T3_E2E_ROOT=" .. root, "BOGGART_TEST_BIN=" .. bin,
    bin, "--eval", "tests/t3_loop_e2e.lua" }, session_log)
  local text = "\n" .. (read(session_log) or "")
  local skips = select(2, text:gsub("\nSKIP ", "\n"))
  if code == 77 then
    session = { status = "skip", seconds = seconds, detail = "prerequisites missing (git, python3, POSIX shell); see qualify-session.log" }
  elseif not ok then
    session = { status = "fail", seconds = seconds, detail = "exit " .. tostring(code) .. "; see qualify-session.log" }
  elseif skips > 0 then
    session = { status = "partial", seconds = seconds, detail = skips .. " loop steps skipped; see qualify-session.log" }
  else
    session = { status = "pass", seconds = seconds, detail = "thread loop against the stand-in API; log qualify-session.log" }
  end
  -- The session stops what it started; its root is scratch, not evidence.
  run({ "cmake", "-E", "rm", "-rf", root }, build_dir .. sep .. "qualify-session-cleanup.log")
end
session.name = "scripted agent session"
record.steps[#record.steps + 1] = session

-- 3. Studio window interaction. ui-check drives the real window and needs a
-- window server, which is why it is a build target rather than a ctest.
local studio_built = cache:find("BOGGART_BUILD_APP:BOOL=ON", 1, true) ~= nil
if env("QUALIFY_STUDIO") == "off" then
  record.steps[#record.steps + 1] = { name = "Studio window interaction", status = "skip", detail = "QUALIFY_STUDIO=off" }
elseif not studio_built then
  record.steps[#record.steps + 1] = { name = "Studio window interaction", status = "skip", detail = "Studio not built (BOGGART_BUILD_APP off)" }
else
  local words = { "cmake", "--build", build_dir, "--target", "ui-check" }
  if config then words[#words + 1] = "--config"; words[#words + 1] = config end
  local studio_ok, studio_code, studio_seconds = run(words, build_dir .. sep .. "qualify-studio.log")
  record.steps[#record.steps + 1] = { name = "Studio window interaction", status = studio_ok and "pass" or "fail",
    seconds = studio_seconds, detail = studio_ok and "ui-check; log qualify-studio.log"
      or ("ui-check exit " .. tostring(studio_code) .. "; see qualify-studio.log") }
end

assert(os.execute(lib.command({ "cmake", "-E", "make_directory", out_dir }, windows)), "cannot create " .. out_dir)
local path = out_dir .. "/" .. lib.filename(record)
if file_exists(path) then path = path:gsub("%.md$", "-" .. os.time() .. ".md") end
local f = assert(io.open(path, "wb")); f:write(lib.render(record)); f:close()
local verdict = lib.verdict(record)
io.write("qualify: ", verdict, "; record written to ", path, "\n")
os.exit(verdict == "pass" and 0 or 1)
