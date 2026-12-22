-- tests/github_auth.lua -- `boggart auth github` (BTEAM-55), against a
-- stand-in GitHub API (tests/fixtures/http/github_user_server.py):
--
--   * a bad token: "invalid token", exit 1, nothing stored, the token in no output
--   * a token on the command line is refused (it would sit in shell history)
--   * a good token from stdin: stored for user tester; the auth file and the
--     github.json record do not carry it in the clear; doctor prints
--     "github: token (user tester)" and never the token
--   * the slot is bound to the checked API: a request naming the slot gets the
--     header attached in C (200 from /user), and another host is refused
--   * --logout forgets it
--
-- Exits 77 without BOGGART_TEST_BIN or a POSIX shell; 1 without python3.
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end

local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("github_auth: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n"); os.exit(77)
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function run(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\""); local s = p:read("a"); p:close()
  local out, code = s:match("^(.-)::(%d+)%s*$")
  return out or s, tonumber(code)
end
local function read(path) local f = io.open(path, "rb"); if not f then return nil end; local s = f:read("a"); f:close(); return s end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 400)) end

local GOOD, BAD = "ghp_goodTOKENvalue1234567890", "ghp_badTOKENvalue0987654321"
math.randomseed(os.time() + math.floor(os.clock() * 1e6))
local root = string.format("/tmp/ghauth-%d", math.random(1, 1e8))
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
local cwd = io.popen("pwd"):read("l")

local srv = io.popen(string.format("python3 %q %q", cwd .. "/tests/fixtures/http/github_user_server.py", GOOD), "r")
local port = tonumber(srv:read("l"))
if not ck(port ~= nil, "the stand-in GitHub API started (python3 on PATH?)") then os.exit(1) end
local api = "http://127.0.0.1:" .. port

local env = string.format("env -u GH_TOKEN -u GITHUB_TOKEN -u GITHUB_API_KEY HOME=%q BOGGART_HOME=%q "
  .. "BOGGART_GITHUB_API=%q BOGGART_GH=%q ANTHROPIC_API_KEY=test-key", root .. "/home", root .. "/bh", api,
  root .. "/no-gh")
local function boggart(args, stdin)
  local feed = stdin and ("printf '%s\\n' " .. q(stdin) .. " | ") or "</dev/null "
  return run(feed .. env .. " " .. q(bin) .. " " .. args)
end

local function body()
  -- a bad token
  local out, code = boggart("auth github", BAD)
  ck(code == 1, "a bad token exits 1 (" .. tostring(code) .. ") [" .. oneline(out) .. "]")
  ck(out:find("invalid token", 1, true), "a bad token says invalid token [" .. oneline(out) .. "]")
  ck(not out:find(BAD, 1, true), "a bad token is not echoed")
  out = boggart("auth github --status")
  ck(out:find("github: none", 1, true), "nothing stored after a 401 [" .. oneline(out) .. "]")

  -- never from argv
  out, code = boggart("auth github " .. GOOD)
  ck(code == 2 and out:find("stdin", 1, true), "a token on the command line is refused [" .. oneline(out) .. "]")
  out = boggart("auth github --status")
  ck(out:find("github: none", 1, true), "the argv token was not stored [" .. oneline(out) .. "]")

  -- a good token
  out, code = boggart("auth github", GOOD)
  ck(code == 0, "a good token exits 0 (" .. tostring(code) .. ") [" .. oneline(out) .. "]")
  ck(out:find("user tester", 1, true), "login names the user [" .. oneline(out) .. "]")
  ck(not out:find(GOOD, 1, true), "the good token is not echoed")
  local authfile = read(root .. "/bh/auth") or ""
  ck(authfile:find("key.github=", 1, true), "the auth file has the github slot")
  ck(not authfile:find(GOOD, 1, true), "the auth file does not hold the token in the clear")
  local meta = read(root .. "/bh/github.json") or ""
  ck(meta:find('"tester"', 1, true) and not meta:find(GOOD, 1, true), "github.json has the login, not the token")
  local _, _, _, mode = sys.stat(root .. "/bh/github.json")
  ck(mode and (mode & 0x3F) == 0, string.format("github.json is private (mode %o)", mode or 0))

  out = boggart("doctor")
  ck(out:find("github%s+token %(user tester%)"), "doctor prints github: token (user tester) [" .. oneline(out:match("[^\n]*github[^\n]*")) .. "]")
  ck(not out:find(GOOD, 1, true), "doctor never prints the token")

  -- the stored token is usable through the slot, and only for its API's host
  local probe = root .. "/probe.lua"
  local f = io.open(probe, "w")
  f:write(string.format([[
local s = http.request{ url = %q, method = "GET", timeout = 10, auth = true, key_slot = "github", auth_style = "bearer" }
io.write("status=", tostring(s), "\n")
io.write("here=", tostring(auth.slot_allowed(%q, "github")), "\n")
io.write("elsewhere=", tostring(auth.slot_allowed("https://elsewhere.example/user", "github")), "\n")
]], api .. "/user", api .. "/user"))
  f:close()
  out = boggart("--eval " .. q(probe))
  ck(out:find("status=200", 1, true), "a request naming the slot authenticates [" .. oneline(out) .. "]")
  ck(out:find("here=true", 1, true), "the slot is allowed for the checked API")
  ck(out:find("elsewhere=false", 1, true), "the slot is refused for another host [" .. oneline(out) .. "]")

  -- forget it
  out, code = boggart("auth github --logout")
  ck(code == 0, "--logout exits 0 [" .. oneline(out) .. "]")
  out = boggart("auth github --status")
  ck(out:find("github: none", 1, true), "after --logout nothing is stored [" .. oneline(out) .. "]")
end

local ok, err = xpcall(body, debug.traceback)
if not ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end
os.execute(string.format("curl -s --max-time 5 %s/quit >/dev/null 2>&1", api))
srv:close()
if fails == 0 then
  os.execute("rm -rf " .. q(root))
  io.write("ok  github_auth\n"); os.exit(0)
end
io.write(string.format("FAIL github_auth: %d check(s) failed (files in %s)\n", fails, root))
os.exit(1)
