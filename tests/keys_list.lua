-- tests/keys_list.lua -- `boggart keys list` (lua/keyslist.lua,
-- docs/keybindings.md): the studio's recorded keymap and the bmux Ctrl-B map,
-- with the user's keybindings overlay applied. BMUX-216.
-- Run with `./boggart --eval tests/keys_list.lua`.
local K = require("keyslist")
local json = require("json")
local uv = require("uv")

local fails = 0
local function check(ok, msg)
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local dir = assert(uv.fs_mkdtemp((os.getenv("TMPDIR") or "/tmp") .. "/keyslist-XXXXXX"))
local function write(path, text) local h = assert(io.open(path, "w")); h:write(text); h:close() end

-- ---- the studio: the real keymap, an overlay applied, snapshot, list ----------------
local snap = dir .. "/studio/keymap.json"
do
  package.path = "studio/data/?.lua;studio/data/?/init.lua;" .. package.path
  package.loaded.core = package.loaded.core or {}
  local command = require("core.command")
  local keymap = require("core.keymap")
  local noop = function() end
  command.add(nil, { ["kl:one"] = noop, ["kl:two"] = noop })
  keymap.add({ ["ctrl+k"] = "kl:one", ["alt+f7"] = "kl:two" })
  -- the overlay rebinds ctrl+k and unbinds alt+f7, as the studio applies it
  local kf = require("keyfile")
  kf.apply_studio({ studio = { ["ctrl+k"] = "kl:two", ["alt+f7"] = false } }, keymap, command)
  assert(K.write_snapshot(keymap, snap))

  local text, code = K.main({ "list", "--studio" }, { snapshot = snap })
  check(code == 0, "list exits 0")
  check(text:find("^studio %(recorded "), "a header says when the keymap was recorded: " .. text:sub(1, 80))
  check(text:find("\n  kl:two%s+[^\n]*ctrl%+k"), "the rebound command shows its new key")
  check(not text:find("kl:one", 1, true), "the command that lost its only key is not listed")
  check(not text:find("alt+f7", 1, true), "an unbound stroke is gone")
  check(text:find("core:find-command", 1, true), "the studio's built-in bindings are listed")
  check(not text:find("bmux cTUI", 1, true), "--studio lists the studio only")

  local j = json.decode((K.main({ "list", "--json" }, { snapshot = snap })))
  local found
  for _, r in ipairs(j.studio.rows) do if r.command == "kl:two" then found = r end end
  check(found and found.keys[1] == "ctrl+k", "--json rows carry command and keys")
  check(type(j.studio.taken_at) == "number", "--json says when the snapshot was taken")
end

-- ---- no snapshot: said plainly, and bmux still lists ----------------------------------
do
  local text, code = K.main({}, { snapshot = dir .. "/none.json" })
  check(code == 0, "a missing snapshot is not an error")
  check(text:find("start the studio once", 1, true), "it says how to get one")
  check(text:find("bmux cTUI", 1, true), "and the bmux list still prints")
end

-- ---- bmux: defaults, keys.json, the overlay on top -----------------------------------
do
  local keys, kb = dir .. "/keys.json", dir .. "/kb.lua"
  write(keys, '{"g":"help"}')
  write(kb, 'return { bmux = { g = "threads", T = "none" } }')
  local text = K.main({ "--bmux" }, { snapshot = snap, keys_path = keys, keyfile_path = kb })
  check(not text:find("^studio"), "--bmux lists bmux only")
  check(text:find("\n  threads%s+g%s"), "the overlay's key for threads")
  check(text:find("\n  fleet%s+f%s"), "an untouched default")
  check(text:find("\n  remove_workspace%s+%-%s"), "an action with no key still shows, keyless")
  local rows = K.bmux_rows(keys, kb)
  local P = require("bmux.palette")
  check(#rows == #P.ACTIONS, "every bmux action is a row")
end

-- ---- usage errors ---------------------------------------------------------------------
do
  local _, code = K.main({ "frob" }, { snapshot = snap })
  check(code == 2, "an unknown verb is a usage error")
  _, code = K.main({ "--nope" }, { snapshot = snap })
  check(code == 2, "an unknown flag is a usage error")
end

-- ---- the real command line -------------------------------------------------------------
do
  local bin = os.getenv("BOGGART_TEST_BIN") or uv.exepath()
  local home = dir .. "/home"
  assert(uv.fs_mkdir(home, 448))
  assert(uv.fs_mkdir(home .. "/studio", 448))
  local f = assert(io.open(snap, "rb")); local body = f:read("a"); f:close()
  write(home .. "/studio/keymap.json", body)
  local cmd = string.format("BOGGART_HOME='%s' HOME='%s' '%s' keys list 2>&1", home, home, bin)
  local p = assert(io.popen(cmd))
  local out = p:read("a"); local ok = p:close()
  check(ok, "boggart keys list exits 0: " .. out:sub(1, 200))
  check(out:find("kl:two", 1, true) and out:find("bmux cTUI", 1, true),
    "boggart keys list prints both maps: " .. out:sub(1, 200))
end

if fails == 0 then
  io.write("ok  keys_list: all assertions passed\n")
else
  io.write(string.format("FAILED: %d assertion(s)\n", fails))
  os.exit(1)
end
