-- tests/multi_edit.lua -- the multi_edit tool (BBENCH-28): several exact
-- replacements in one file, all or nothing.
--
--   * three edits apply in order, the file is written once
--   * a miss at edit 2 leaves the file byte-identical and names index 2
--   * a non-unique `old` fails unless replace_all
--   * it is judged as an edit: outside the workspace asks (and is refused
--     when the ask is refused), an edit rule's deny covers it, edits mode
--     runs it, credentials are denied
--   * smart mode asks once, with the diff of every edit
--
-- Fully offline. Run: boggart --eval tests/multi_edit.lua
local fails, passes = 0, 0
local function ck(cond, msg)
  if cond then passes = passes + 1
  else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local perm = require("perm")
local uv = require("uv")
local util = bog.util

local base = uv.fs_realpath(sys.tmpdir()) .. "/multiedit-" .. tostring(sys.pid and sys.pid() or os.time())
local W, OUT = base .. "/ws", base .. "/outside"
sys.mkdir_p(W); sys.mkdir_p(OUT)
W, OUT = uv.fs_realpath(W), uv.fs_realpath(OUT)
local home_cwd = uv.cwd()
uv.chdir(W)

-- Direct tool runs below go through the process's permission state: run
-- them in auto mode (a ctest has no one to answer an ask). The cases about
-- asking pass a state of their own.
bog.perm_state = { mode = "auto", approve_all = false, tool_policy = {}, hydrated = true }

local function denied(out)
  return type(out) == "string" and out:find("^Tool error: %[permission_error%]") ~= nil
end
local SRC = "local a = 1\nlocal b = 2\nlocal c = 3\nreturn a + b + c\n"

-- ---- three edits apply ------------------------------------------------------
do
  util.write_file("f.lua", SRC)
  local out = bog.tools.run("multi_edit", { path = "f.lua", edits = {
    { old = "local a = 1", new = "local a = 10" },
    { old = "local b = 2", new = "local b = 20" },
    -- sees edit 1's result
    { old = "local a = 10\n", new = "local a = 10 -- ten\n" },
  } })
  ck(type(out) == "string" and out:find("^Edited") ~= nil, "three edits succeed (" .. tostring(out) .. ")")
  eq(util.read_file("f.lua"), "local a = 10 -- ten\nlocal b = 20\nlocal c = 3\nreturn a + b + c\n",
    "the file holds all three edits")
end

-- ---- a miss at edit 2 writes nothing ---------------------------------------
do
  util.write_file("g.lua", SRC)
  local out = bog.tools.run("multi_edit", { path = "g.lua", edits = {
    { old = "local a = 1", new = "local a = 10" },
    { old = "local z = 9", new = "local z = 90" },
    { old = "local c = 3", new = "local c = 30" },
  } })
  ck(type(out) == "string" and out:find("^Tool error") ~= nil, "a miss is an error")
  ck(tostring(out):find("edit 2", 1, true) ~= nil, "the error names edit 2 (" .. tostring(out) .. ")")
  eq(util.read_file("g.lua"), SRC, "the file is byte-identical after the miss")

  local dup = bog.tools.run("multi_edit", { path = "g.lua", edits = { { old = "local", new = "LOCAL" } } })
  ck(tostring(dup):find("matches 3 times", 1, true) ~= nil, "a non-unique old fails (" .. tostring(dup) .. ")")
  eq(util.read_file("g.lua"), SRC, "...and writes nothing")
  local all = bog.tools.run("multi_edit", { path = "g.lua",
    edits = { { old = "local", new = "LOCAL", replace_all = true } } })
  ck(tostring(all):find("^Edited") ~= nil, "replace_all replaces every occurrence")
  eq(select(2, util.read_file("g.lua"):gsub("LOCAL", "")), 3, "...all three")

  local empty = bog.tools.run("multi_edit", { path = "g.lua", edits = {} })
  ck(tostring(empty):find("non%-empty") ~= nil, "an empty edits list is refused")
end

-- ---- judged as an edit ------------------------------------------------------
do
  local outside = OUT .. "/o.lua"
  util.write_file(outside, SRC)
  local st = { mode = "edits", tool_policy = {}, workspace = W }
  eq((perm.decide("multi_edit", { path = W .. "/f.lua" }, st)), "allow", "edits mode runs multi_edit in the workspace")
  local v, why = perm.decide("multi_edit", { path = outside }, st)
  eq(v, "ask", "outside the workspace asks")
  ck(tostring(why):find("outside the workspace", 1, true) ~= nil, "...and says why")
  eq((perm.decide("multi_edit", { path = W .. "/.env" }, st)), "deny", "a credentials file is denied")

  local ruled = { mode = "auto", tool_policy = {}, workspace = W, rules = { edit = { ["**/f.lua"] = "deny" } } }
  eq((perm.decide("multi_edit", { path = W .. "/f.lua" }, ruled)), "deny", "an edit rule's deny covers multi_edit")
  local off = { mode = "auto", tool_policy = { edit = "deny" }, workspace = W }
  eq((perm.decide("multi_edit", { path = W .. "/f.lua" }, off)), "deny", "edit turned off turns multi_edit off")
  eq((perm.decide("multi_edit", { path = W .. "/f.lua" }, { mode = "plan", tool_policy = {} })), "deny",
    "plan mode refuses it")

  -- the refused ask writes nothing
  local asked = 0
  local run = perm.wrap_run(bog.tools.run, st, { on_ask = function(rec) asked = asked + 1; rec.decision = "reject" end })
  local okc, out = coroutine.resume(coroutine.create(function()
    return run("multi_edit", { path = outside, edits = { { old = "local a = 1", new = "x" } } })
  end))
  ck(okc and denied(out), "a refused outside-workspace multi_edit is a permission error (" .. tostring(out) .. ")")
  eq(asked, 1, "...asked once")
  eq(util.read_file(outside), SRC, "...and the outside file is unchanged")
end

-- ---- smart mode: one ask with the whole diff -------------------------------
do
  util.write_file("h.lua", SRC)
  local st = { mode = "smart", tool_policy = {}, workspace = W }
  local recs = {}
  local run = perm.wrap_run(bog.tools.run, st, { on_ask = function(rec)
    recs[#recs + 1] = rec; rec.decision = "approve"
  end })
  local okc, out = coroutine.resume(coroutine.create(function()
    return run("multi_edit", { path = "h.lua", edits = {
      { old = "local a = 1", new = "local a = 100" },
      { old = "local c = 3", new = "local c = 300" },
    } })
  end))
  ck(okc and tostring(out):find("^Edited") ~= nil, "approved multi_edit runs (" .. tostring(out) .. ")")
  eq(#recs, 1, "one approval for the whole call")
  local d = recs[1] and recs[1].diff
  local text = {}
  for _, row in ipairs(d and d.hunk or {}) do text[#text + 1] = row[1] .. row[2] end
  text = table.concat(text, "\n")
  ck(text:find("+local a = 100", 1, true) and text:find("+local c = 300", 1, true),
    "the ask's diff holds both edits")
end

uv.chdir(home_cwd)
os.execute(string.format("rm -rf %q", base))
io.write(string.format("multi_edit: %d passed, %d failed\n", passes, fails))
if fails > 0 then os.exit(1) end
