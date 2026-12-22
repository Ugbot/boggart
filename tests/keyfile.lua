-- tests/keyfile.lua -- the keybindings overlay file (lua/keybindings.lua,
-- lua/keyfile.lua, docs/keybindings.md): loading, validation, the studio
-- keymap and the bmux Ctrl-B map. BMUX-216.
-- Run with `./boggart --eval tests/keyfile.lua`.
local kf = require("keyfile")
local uv = require("uv")

local fails = 0
local function check(ok, msg)
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local dir = assert(uv.fs_mkdtemp((os.getenv("TMPDIR") or "/tmp") .. "/keyfile-XXXXXX"))
local function write(path, text) local h = assert(io.open(path, "w")); h:write(text); h:close() end

-- ---- the shipped default binds nothing and loads clean -------------------------
do
  local spec, problems = kf.load("lua/keybindings.lua")
  check(#problems == 0, "the shipped keybindings.lua loads: " .. table.concat(problems, ";"))
  check(next(spec.studio) == nil and next(spec.bmux) == nil, "and binds nothing")
end

-- ---- the overlay directory wins on package.path ---------------------------------
do
  assert(uv.fs_mkdir(dir .. "/lua", 448))
  write(dir .. "/lua/keybindings.lua", 'return { bmux = { g = "threads" } }')
  local saved = package.path
  package.path = dir .. "/lua/?.lua;" .. package.path
  check(kf.path() == dir .. "/lua/keybindings.lua", "an overlay keybindings.lua is the one found: " .. tostring(kf.path()))
  local spec = kf.load()
  check(spec.bmux.g == "threads", "and the one loaded")
  package.path = saved
end

-- ---- broken files change nothing --------------------------------------------------
do
  local p = dir .. "/bad.lua"
  write(p, "return {")
  local spec, problems = kf.load(p)
  check(#problems == 1 and next(spec.studio) == nil, "a syntax error: one problem, empty spec")
  write(p, "error('boom')")
  spec, problems = kf.load(p)
  check(#problems == 1 and problems[1]:find("boom", 1, true), "a runtime error is reported")
  write(p, "return 42")
  spec, problems = kf.load(p)
  check(#problems == 1 and problems[1]:find("must return a table", 1, true), "a non-table is refused")
  write(p, "return { studio = 'x' }")
  spec, problems = kf.load(p)
  check(#problems == 1 and type(spec.studio) == "table", "a non-table section is refused, the rest kept")
  spec, problems = kf.load(dir .. "/missing.lua")
  check(#problems == 0 and next(spec.bmux) == nil, "a missing file is no bindings, no problem")
end

-- ---- stroke validation -------------------------------------------------------------
check(kf.valid_stroke("ctrl+k"), "ctrl+k")
check(kf.valid_stroke("cmd+shift+p"), "cmd+shift+p")
check(kf.valid_stroke("f5"), "a bare key")
check(not kf.valid_stroke("shift+ctrl+k"), "modifiers out of keymap order never match, refused")
check(not kf.valid_stroke("ctrl+ctrl+k"), "a repeated modifier")
check(not kf.valid_stroke("hyper+k"), "an unknown modifier")
check(not kf.valid_stroke("ctrl+"), "no key")
check(not kf.valid_stroke(""), "empty")

-- ---- the studio keymap (the real core.keymap, with no window) -------------------------
do
  package.path = "studio/data/?.lua;studio/data/?/init.lua;" .. package.path
  package.loaded.core = package.loaded.core or {}
  local command = require("core.command")
  local keymap = require("core.keymap")
  local noop = function() end
  command.add(nil, { ["kt:one"] = noop, ["kt:two"] = noop, ["kt:three"] = noop })
  keymap.add({ ["ctrl+k"] = "kt:one", ["ctrl+j"] = "kt:three" })
  local spec = { studio = {
    ["ctrl+k"] = "kt:two",                   -- rebind
    ["ctrl+j"] = false,                      -- unbind
    ["alt+x"] = { "kt:one", "kt:three" },    -- a new chord, two commands
    ["shift+ctrl+q"] = "kt:one",             -- malformed stroke
    ["ctrl+alt+f9"] = "kt:nope",              -- unknown command
    ["ctrl+alt+f10"] = 7,                     -- not a command
  } }
  local problems = kf.apply_studio(spec, keymap, command)
  check(keymap.map["ctrl+k"][1] == "kt:two" and #keymap.map["ctrl+k"] == 1, "ctrl+k rebound")
  check(keymap.get_binding("kt:two") == "ctrl+k", "the cheatsheet shows the new stroke")
  check(keymap.map["ctrl+j"] == nil, "ctrl+j unbound")
  check(keymap.get_binding("kt:three") ~= "ctrl+j", "and no longer shown for its command")
  check(keymap.map["alt+x"][1] == "kt:one" and keymap.map["alt+x"][2] == "kt:three", "a list keeps its order")
  check(keymap.map["ctrl+alt+f9"] == nil and keymap.map["ctrl+alt+f10"] == nil, "bad entries bind nothing")
  check(#problems == 3, "three problems logged: " .. table.concat(problems, " | "))
  local all = table.concat(problems, "\n")
  check(all:find("shift+ctrl+q", 1, true) and all:find("kt:nope", 1, true) and all:find("ctrl+alt+f10", 1, true),
    "each problem names its entry")
end

-- ---- bmux: keys.json, then the overlay on top ------------------------------------------
do
  local P = require("bmux.palette")
  local keys, kb = dir .. "/keys.json", dir .. "/kb.lua"
  write(keys, '{"g":"help"}')
  write(kb, 'return { bmux = { g = "threads", T = "none", z = "no_such_action" } }')
  local map, problems, stamp = P.load_all(keys, nil, kb)
  check(map.g == "threads", "the overlay wins over keys.json")
  check(map.T == nil, "none unbinds")
  check(map.z == "zoom", "an unknown action keeps the default binding")
  check(#problems == 1 and problems[1]:find("no_such_action", 1, true), "and is reported: " .. table.concat(problems, ";"))
  write(kb, 'return { bmux = { g = "fleet" } }')
  local map2, _, stamp2 = P.load_all(keys, map, kb)
  check(stamp2 ~= stamp and map2.g == "fleet", "an edit to the overlay changes the stamp (live reload)")
  write(kb, "return {")
  local map3, p3 = P.load_all(keys, map2, kb)
  check(map3.g == "help" and #p3 == 1, "a broken overlay leaves keys.json's bindings")
end

if fails == 0 then
  io.write("ok  keyfile: all assertions passed\n")
else
  io.write(string.format("FAILED: %d assertion(s)\n", fails))
  os.exit(1)
end
