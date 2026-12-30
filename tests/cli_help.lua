-- tests/cli_help.lua -- `boggart serve --help` and `boggart bmux --help` print
-- their own mode's help, not the general manual (BMUX-176), and so does every
-- other command. The general help names every command and flag the program
-- accepts and every permission mode there is: the lists it is checked against
-- are the program's own.
--
-- Most run with BOGGART_HOME pointing at a directory that does not exist: help
-- is read when an install is broken, so it must not need the data dir. A
-- command that answers --help itself (thread_verb in src/boggart.c) has one.
-- Needs BOGGART_TEST_BIN (set by CMake), and says so when it skips.
-- Run: BOGGART_TEST_BIN=$PWD/boggart boggart --eval tests/cli_help.lua
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end

local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "") then
  io.write("cli_help: skipped (needs BOGGART_TEST_BIN)\n")
  return 0
end

local NO_HOME = "/nonexistent/boggart-cli-help"
local function run(args, home)
  local p = io.popen(string.format("BOGGART_HOME=%q %q %s 2>&1; echo \"EXIT=$?\"", home or NO_HOME, bin, args), "r")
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

-- word(w) -> is it in the text as a word of its own?
local function named(text, w)
  return text:find("%f[%w%-]" .. w:gsub("%-", "%%-") .. "%f[^%w%-]") ~= nil
end
ck(#boggart.builtin_subcommands > 30, "the program's list of commands was read")
local own = {} -- the commands that answer it themselves
for w in ("mcp connect service thread threads acp ctl review build keys update uninstall ssh store"):gmatch("%S+") do own[w] = true end
for _, cmd in ipairs(boggart.builtin_subcommands) do
  ck(named(top, "boggart " .. cmd), "--help names boggart " .. cmd)
  local usage = "usage: boggart " .. (cmd == "threads" and "thread" or cmd)
  for _, flag in ipairs{ "--help", "-h" } do
    local text, code = run(cmd .. " " .. flag .. " </dev/null", own[cmd] and os.getenv("BOGGART_HOME"))
    ck(code == 0, cmd .. " " .. flag .. " exits 0 (got " .. tostring(code) .. ")")
    ck(text:sub(1, #usage) == usage, cmd .. " " .. flag .. " prints its own usage first: " .. text:sub(1, 160))
    ck(not text:find("\nenvironment:\n where requests go", 1, true), cmd .. " " .. flag .. " is not the general help")
  end
end
for flag in pairs(boggart.core_flags) do ck(named(top, flag), "--help names " .. flag) end
local modes = top:match("\n  BOGGART_PERM_MODE(.-)\n  BOGGART_") or ""
for _, m in ipairs(require("perm").MODES) do ck(named(modes, m.id), "--help names the permission mode " .. m.id) end

-- without extensions, and after a word that is no command
local plain = run("role --help")
local p = io.popen(string.format("BOGGART_NO_EXTENSIONS=1 BOGGART_HOME=/nonexistent/boggart-cli-help %q role --help 2>&1", bin), "r")
ck(p:read("a") == plain, "a command's help does not depend on extensions"); p:close()
ck(run("nosuchcommand --help"):find("\nenvironment:", 1, true) ~= nil, "a word that is no command gets the general help")

-- `serve pair` is a command of its own; --help after it is not serve's help.
local pair = run("serve pair --help")
ck(pair:sub(1, #"usage: boggart serve") ~= "usage: boggart serve", "serve pair --help is not the listener's help")

if fails == 0 then
  io.write("ok  cli_help: every command is in the general help and has its own\n")
else
  io.write(string.format("FAIL cli_help: %d check(s) failed\n", fails))
  os.exit(1)
end
