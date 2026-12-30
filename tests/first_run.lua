-- first_run.lua -- the clean-install walkthrough of docs/first-run.md
-- (BRAIN-40), run from the page itself:
--
--   * the quickstart's commands, in order, by the real binary in a new home
--     with an empty environment: no key, no daemon, and every proxy pointed at
--     a closed port, so a command that needed the network would fail
--   * the policy recipe decides as the page says it does
--   * the page's links resolve, and the ctests it names exist
--
-- Needs BOGGART_TEST_BIN and a POSIX shell; skips without them.
-- Run: BOGGART_TEST_BIN=$PWD/boggart ./boggart --eval tests/first_run.lua
local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "") or sys.caps().shell_kind == "cmd" then
  io.write("first_run: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function read(p) local f = io.open(p, "r"); if not f then return nil end; local s = f:read("a"); f:close(); return s end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local page = assert(read("docs/first-run.md"), "docs/first-run.md")
local ROOT = os.tmpname() .. "_first_run"
sys.mkdir_p(ROOT)

-- ---- the quickstart ----------------------------------------------------------
local block = assert(page:match("\n## Quickstart.-```sh\n(.-)```"), "the quickstart's commands")
local steps = {}
for line in block:gmatch("[^\n]+") do steps[#steps + 1] = line end
eq(steps[1], "export HOME=$(mktemp -d)", "the walkthrough starts by taking a new home")
ck(#steps >= 5, "and then runs commands")
local env = "env -i PATH=/usr/bin:/bin TMPDIR=" .. q(ROOT) .. " http_proxy=http://127.0.0.1:1 https_proxy=http://127.0.0.1:1 HOME="
sys.mkdir_p(ROOT .. "/home")
local outputs = {}
for i = 2, #steps do
  local cmd = steps[i]:gsub("^%./boggart", function() return q(bin) end)
  ck(cmd ~= steps[i], "a step runs boggart: " .. steps[i])
  local r = sys.exec(env .. q(ROOT .. "/home") .. " " .. cmd .. " 2>&1 </dev/null", 300)
  ck(not (r.out or ""):find("stack traceback", 1, true), steps[i] .. ": no traceback")
  eq(r.code, 0, steps[i] .. ": " .. tostring(r.out):sub(-600))
  outputs[i] = r.out or ""
end
local all = table.concat(outputs, "\n", 2)
ck(all:find("fixture", 1, true), "the demonstration calls its numbers fixture numbers")
ck(all:find("no snapshots", 1, true), "a new home has no store snapshot")
-- ~/.boggart on macOS, ~/.local/share/boggart on Linux (docs/data-directory.md)
bog.util.write_file(ROOT .. "/where.lua", "io.write(sys.paths().data) return 0")
local where = sys.exec(env .. q(ROOT .. "/home") .. " " .. q(bin) .. " --eval " .. q(ROOT .. "/where.lua") .. " </dev/null", 60).out or ""
ck(where:sub(1, #ROOT + 6) == ROOT .. "/home/" and sys.stat(where .. "/boggart.db") == "file",
  "and everything went into that home: " .. where)

-- ---- the policy recipe -------------------------------------------------------
local recipe = assert(page:match("\n## Policy recipes.-```\n(.-)```"), "the policy recipe")
bog.util.write_file(ROOT .. "/recipe.txt", recipe)
bog.util.write_file(ROOT .. "/probe.lua", [[
local perm, tp = require("perm"), require("toolpolicy")
perm.set_mode("auto")
for line in io.lines(os.getenv("RECIPE")) do
  io.write("said ", tp.command((line:gsub("^/toolpolicy ", ""))), "\n")
end
for _, t in ipairs({ "code_search", "push", "pr", "mcp__github__delete_repo", "mcp__github__get_issue" }) do
  io.write(t, " = ", (perm.decide(t, {})), "\n")
end
return 0
]])
local r = sys.exec("env HOME=" .. q(ROOT .. "/home") .. " BOGGART_HOME=" .. q(ROOT .. "/policy") .. " RECIPE="
  .. q(ROOT .. "/recipe.txt") .. " " .. q(bin) .. " --eval " .. q(ROOT .. "/probe.lua") .. " 2>&1", 60)
for _, want in ipairs({ "code_search = allow", "push = ask", "pr = ask", "mcp__github__delete_repo = deny",
    "mcp__github__get_issue = allow" }) do
  ck(tostring(r.out):find(want, 1, true), "the recipe: " .. want .. ", in:\n" .. tostring(r.out))
end

-- ---- what it points at -------------------------------------------------------
for _, name in ipairs({ "first-run", "release-notes" }) do
  for link in assert(read("docs/" .. name .. ".md")):gmatch("%]%(([^)#]+)[^)]*%)") do
    ck(sys.stat("docs/" .. link), name .. ".md links " .. link)
  end
end
local cmake = read("CMakeLists.txt")
for _, t in ipairs({ "first_run", "store_snapshot", "store_restore" }) do
  ck(page:find("`" .. t .. "`", 1, true) and cmake:find("%f[%w_]" .. t .. "%f[^%w_]"), "the ctest " .. t .. " is named and exists")
end

sys.rmtree(ROOT)
if fails > 0 then io.write("FAIL first_run: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("first_run: " .. count .. " checks passed")
