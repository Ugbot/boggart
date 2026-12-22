-- tests/cli_help.lua -- `boggart serve --help` and `boggart bmux --help` print
-- their own mode's help, not the general manual (BMUX-176).
--
-- Each runs with BOGGART_HOME pointing at a directory that does not exist:
-- help is read when an install is broken, so it must not need the data dir.
-- Needs BOGGART_TEST_BIN (set by CMake), and says so when it skips.
-- Run: BOGGART_TEST_BIN=$PWD/boggart boggart --eval tests/cli_help.lua
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end

local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "") then
  io.write("cli_help: skipped (needs BOGGART_TEST_BIN)\n")
  return 0
end

local function run(args)
  local p = io.popen(string.format("BOGGART_HOME=/nonexistent/boggart-cli-help %q %s 2>&1; echo \"EXIT=$?\"", bin, args), "r")
  local out = p:read("a"); p:close()
  local code = tonumber(out:match("EXIT=(%d+)%s*$"))
  return out:gsub("EXIT=%d+%s*$", ""), code
end

local serve, sc = run("serve --help")
ck(sc == 0, "serve --help exits 0 (got " .. tostring(sc) .. ")")
ck(serve:sub(1, #"usage: boggart serve") == "usage: boggart serve", "serve --help starts 'usage: boggart serve'")
for _, w in ipairs{ "--socket", "--token", "--port", "--host", "--bmux-session", "token file",
                    "/routes", "BOGGART_SERVE_TOKEN_FILE", "pair", "tokens" } do
  ck(serve:find(w, 1, true) ~= nil, "serve --help mentions " .. w)
end
ck(not serve:find("environment:\n where requests go", 1, true), "serve --help is not the general help")

local short = run("serve -h")
ck(short == serve, "serve -h prints the same as serve --help")

local bmux, bc = run("bmux --help")
ck(bc == 0, "bmux --help exits 0 (got " .. tostring(bc) .. ")")
ck(bmux:sub(1, #"usage: boggart bmux") == "usage: boggart bmux", "bmux --help starts 'usage: boggart bmux'")
for _, w in ipairs{ "--socket", "--token", "ls", "rename", "kill" } do
  ck(bmux:find(w, 1, true) ~= nil, "bmux --help mentions " .. w)
end

-- The general help is unchanged: still the manual, and it now points at the
-- per-mode help it no longer has to carry.
local top, tc = run("--help")
ck(tc == 0, "--help exits 0")
ck(top:match("^boggart %S+ %-%- a self%-modifying coding agent") ~= nil, "--help still starts with the banner")
ck(top:find("\nenvironment:", 1, true) ~= nil, "--help still has its environment section")

-- `serve pair` is a command of its own; --help after it is not serve's help.
local pair = run("serve pair --help")
ck(pair:sub(1, #"usage: boggart serve") ~= "usage: boggart serve", "serve pair --help is not the listener's help")

if fails == 0 then
  io.write("ok  cli_help: serve and bmux answer --help with their own usage\n")
else
  io.write(string.format("FAIL cli_help: %d check(s) failed\n", fails))
  os.exit(1)
end
