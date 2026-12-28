-- driving_docs.lua -- docs/driving.md and docs/threads.md name only what
-- exists (BMUX-180, BMUX-150):
--
--   * every `METHOD /path` in them is a route of serve's own table, and a copy
--     of the page with one route renamed fails the same check
--   * every command in driving.md's table answers --help with its own usage,
--     and a command that does not exist is caught
--   * every `boggart thread VERB` and its options in the threads walkthrough
--     are in `boggart thread --help`
--   * the relative links resolve
--   * comparisons.md and direction.md link driving.md, and the documents that
--     call per-turn checkpoints built name the ctest that proves it
--
-- Run: boggart --eval tests/driving_docs.lua (from the source root); the
-- command checks need BOGGART_TEST_BIN.
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function read(p) local f = io.open(p, "r"); if not f then return nil end; local s = f:read("a"); f:close(); return s end
local function has(s, sub) return tostring(s):find(sub, 1, true) ~= nil end
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

local driving = assert(read("docs/driving.md"), "docs/driving.md")
local threads = assert(read("docs/threads.md"), "docs/threads.md")

-- ---- routes ------------------------------------------------------------------
local api = require("openapi")
local function norm(p) return (p:gsub("{[^}]*}", "{}"):gsub(":[%w_]+", "{}")) end
local known = {}
for _, r in ipairs(require("control").routes) do
  known[r.method .. " " .. norm(api.template(r.pattern:sub(2, -2)))] = true
end
-- missing(text) -> the routes a page names that serve does not have, how many it names
local function missing(text)
  local out, n = {}, 0
  for method, path in text:gmatch("`(%u+) (/[^`%s]*)`") do
    n = n + 1
    if not known[method .. " " .. norm(path)] then out[#out + 1] = method .. " " .. path end
  end
  return out, n
end
for name, text in pairs({ ["driving.md"] = driving, ["threads.md"] = threads }) do
  local bad, n = missing(text)
  ck(n >= 15, name .. " names its routes (found " .. n .. ")")
  ck(#bad == 0, name .. " names routes serve does not have: " .. table.concat(bad, ", "))
end
local renamed, swaps = driving:gsub("`GET /approvals`", "`GET /asks`")
ck(swaps == 1 and table.concat(missing(renamed), ",") == "GET /asks", "a renamed route is caught")

-- ---- links and claims --------------------------------------------------------
for name, text in pairs({ ["driving.md"] = driving, ["threads.md"] = threads }) do
  for link in text:gmatch("%]%(([%w_%-%./]+%.md)[^)]*%)") do ck(read("docs/" .. link), name .. " links " .. link) end
end
local comparisons, direction, gaps = read("docs/comparisons.md"), read("docs/direction.md"), read("docs/feature-gaps.md")
local s8 = comparisons:match("\n## 8%. .-\n## 9%. ") or ""
ck(has(s8, "(driving.md)"), "comparisons.md section 8 links driving.md")
ck(has(s8, "adr/t3-loop-home-surface.md"), "and names the decision that replaced its advice")
ck(has(direction, "(driving.md)"), "direction.md links driving.md")
ck(has(read("CMakeLists.txt"), "add_test(NAME turn_checkpoint"), "the ctest turn_checkpoint exists")
ck(has(s8:match("%*%*Turn%-level git checkpoints via a hidden ref.-\n2%. ") or "", "`turn_checkpoint`"),
  "comparisons.md names it beside the checkpoint claim")
ck(has(gaps:match("\n| Checkpoints / undo |[^\n]*") or "", "`turn_checkpoint`"),
  "feature-gaps.md names it beside the checkpoint claim")

-- ---- commands ----------------------------------------------------------------
local bin = os.getenv("BOGGART_TEST_BIN")
if bin then
  local function help(cmd)
    local p = assert(io.popen(q(bin) .. " " .. cmd .. " --help 2>&1 </dev/null", "r"))
    local out = p:read("a")
    local _, _, code = p:close()
    return out, code
  end
  -- why(cmd) -> why `boggart cmd` is not a command with a help of its own
  local function why(cmd)
    local out, code = help(cmd)
    if code ~= 0 then return "exit " .. tostring(code) .. ": " .. out:sub(1, 200) end
    if not has(out, "boggart " .. cmd) then return "not its own usage: " .. out:sub(1, 200) end
    return nil
  end
  local table_part = driving:match("\n## Commands\n(.*)$") or ""
  local n = 0
  for cmd in table_part:gmatch("\n| `boggart (%l+)` |") do
    n = n + 1
    local bad = why(cmd)
    ck(bad == nil, "boggart " .. cmd .. " --help: " .. tostring(bad))
  end
  ck(n >= 6, "the command table was read (" .. n .. ")")
  ck(why("drive") ~= nil, "a command that does not exist is caught")

  local text = help("thread")
  local walk = threads:match("\n## A walk through it\n.-```sh\n(.-)```") or ""
  local verbs = 0
  for line in walk:gmatch("[^\n]+") do
    local verb, rest = line:match("boggart thread (%l+)([^#]*)")
    if verb then
      verbs = verbs + 1
      ck(text:find("%f[%w]" .. verb .. "%f[%W]"), "boggart thread " .. verb .. " is in the help")
      for opt in rest:gmatch("%-%-[%w%-]+") do ck(has(text, opt), "boggart thread " .. verb .. " " .. opt .. " is in the help") end
    end
  end
  ck(verbs >= 10, "the walkthrough was read (" .. verbs .. ")")
else
  io.write("driving_docs: command checks skipped (no BOGGART_TEST_BIN)\n")
end

if fails > 0 then io.write("FAIL driving_docs: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("driving_docs: " .. count .. " checks passed")
