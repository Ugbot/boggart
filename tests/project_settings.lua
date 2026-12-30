-- project_settings.lua -- a repository's thread defaults (BMUX-215):
--
--   #6253 thread.model, thread.perm_mode, thread.branch_prefix and
--         thread.setup in a repo's .boggart/project.json override the user's
--         defaults for new threads in that repo; a repo without them gets the
--         user's; a project's perm_mode only narrows (capped at the user's
--         default and the process mode), and a client's mode still wins;
--         a project's setup is untrusted until a person says yes, the user's
--         own runs;
--   BMUX-336 a new thread starts with the model and mode last chosen in the
--         same repository, unless project.json or the client says otherwise;
--         a remembered mode is capped like the user's, plan is not remembered
--   #6254 `boggart config explain KEY` prints the value and the layer
--         (default, user, project) that set it, and says when a project's
--         mode was capped.
--
-- Runs against real throwaway repos; skips (77) when git is not on PATH.
local uv = require("uv")
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  -- grouped, so a caller's own 2>/dev/null wins over the merge (a build that
  -- logs on stderr must not reach a --json parse)
  local p = io.popen("{ " .. cmd .. "; } 2>&1; echo \"::$?\"")
  local out = p:read("a"); p:close()
  local body, code = out:match("^(.-)::(%d+)%s*$")
  return ((body or out):gsub("%s+$", "")), tonumber(code)
end
local function write(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end

if select(2, sh("git --version")) ~= 0 then
  io.write("project_settings: git not on PATH, skipping\n")
  os.exit(77)
end

local original = assert(uv.cwd())
local tmp = os.tmpname()
os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_d"))
local real = assert(uv.fs_realpath(tmp .. "_d"))
bog.userdir = real .. "/home"
assert(sys.mkdir_p(bog.userdir))
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local function init_repo(path, manifest)
  assert(sys.mkdir_p(path))
  local G = "git -C " .. q(path) .. " "
  sh("git init -q -b main " .. q(path))
  sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid"); sh(G .. "config commit.gpgsign false")
  write(path .. "/a.txt", "one\n")
  if manifest then
    assert(sys.mkdir_p(path .. "/.boggart"))
    write(path .. "/.boggart/project.json", json.encode(manifest))
  end
  sh(G .. "add -A"); sh(G .. "commit -q -m init")
end

local proj = real .. "/proj"
init_repo(proj, { name = "p", thread = { model = "claude-project", perm_mode = "auto",
  branch_prefix = "team/", setup = "echo project-setup > setup-ran.txt" } })
local narrow = real .. "/narrow"
init_repo(narrow, { name = "n", thread = { perm_mode = "manual" } })
local legacy = real .. "/legacy"
init_repo(legacy, { name = "l", perm_mode = "chat", worktree = { setup = "true" } })
local plain = real .. "/plain"
init_repo(plain, nil)
local bad = real .. "/bad"
init_repo(bad, { name = "b", thread = { branch_prefix = "../escape/", perm_mode = "root", model = 7 } })

local evil = real .. "/evil"
init_repo(evil, { name = "e", thread = { model = "claude\27]0;owned\7-x" } })
local long = real .. "/long"
init_repo(long, { name = "l", thread = { model = ("m"):rep(201) } })

local T = require("threadops")
local ts = require("threadstore")
local C = require("threadconfig")
local perm = require("perm")
local life = require("threadlife")
T.set_home(real)
uv.chdir(real)

local result_ok, err = xpcall(function()
  perm.set_mode("smart")
  -- user defaults
  assert(C.set_user("thread.model", "claude-user"))
  assert(C.set_user("thread.perm_mode", "edits"))
  assert(C.set_user("thread.branch_prefix", "me/"))
  assert(C.set_user("thread.setup", "echo user-setup > user-setup.txt"))
  local nope, why = C.set_user("thread.branch_prefix", "../x")
  eq(nope, nil, "an unsafe prefix is refused: " .. tostring(why))
  nope = C.set_user("thread.nonsense", "x")
  eq(nope, nil, "an unknown key is refused")

  -- ---- #6253: the project overrides the user for a new thread ---------------------
  local p = assert(T.open({ repo = proj, title = "project thread" }))
  eq(p.model, "claude-project", "thread.model from project.json beats the user's")
  ok(p.branch:find("^team/project%-thread%-") ~= nil, "thread.branch_prefix from project.json: " .. tostring(p.branch))
  -- auto asked, user default edits, process smart: capped at smart (the lower)
  eq(p.perm_mode, "smart", "the project's auto is capped (it only narrows)")
  eq(p.perm_mode_source, "project", "and marked as the project's")
  local prow = ts.get(p.id)
  local cfg = life.config(prow.repo)
  eq(cfg and cfg.setup, "echo project-setup > setup-ran.txt", "thread.setup from project.json beats the user's")
  eq(cfg and cfg.setup_source, "project", "the setup is the project's")
  local b = prow.meta.bootstrap
  ok(type(b) == "table" and type(b.setup) == "table" and b.setup.state == "untrusted",
    "a project's setup is untrusted until a person says yes")

  -- a repo without settings gets the user's
  local u = assert(T.open({ repo = plain, title = "user thread" }))
  eq(u.model, "claude-user", "no project setting: the user's model")
  ok(u.branch:find("^me/user%-thread%-") ~= nil, "no project setting: the user's prefix: " .. tostring(u.branch))
  eq(u.perm_mode, "smart", "no project setting: the user's edits is capped at the smart process (BMUX-284)")
  eq(u.perm_mode_source, nil, "the user's mode is the thread's own, not a project's")
  -- BMUX-284: a stored user default never widens a serve thread past the process
  assert(C.set_user("thread.perm_mode", "auto"))
  local ua = assert(T.open({ repo = plain, title = "user auto" }))
  eq(ua.perm_mode, "smart", "user auto under a smart serve opens in smart")
  local ue = C.explain("thread.perm_mode", plain)
  eq(ue.value, "smart", "explain: the capped user mode"); eq(ue.capped_by, "process", "explain: capped by the process")
  assert(C.set_user("thread.perm_mode", "manual"))
  local um = assert(T.open({ repo = plain, title = "user manual" }))
  eq(um.perm_mode, "manual", "a user default below the process narrows")
  perm.set_mode("auto")
  assert(C.set_user("thread.perm_mode", "edits"))
  local uw = assert(T.open({ repo = plain, title = "user edits" }))
  eq(uw.perm_mode, "edits", "under an auto process the user's edits applies")
  perm.set_mode("smart")
  local ucfg = life.config(ts.get(u.id).repo)
  eq(ucfg and ucfg.setup_source, "user", "no project setup: the user's")
  local ub = ts.get(u.id).meta.bootstrap
  ok(type(ub) == "table" and ub.setup and ub.setup.state == "trusted", "the user's own setup is trusted")

  -- a project can narrow below the user's default
  local n = assert(T.open({ repo = narrow, title = "narrow" }))
  eq(n.perm_mode, "manual", "a project narrows below the user's default")
  eq(n.model, "claude-user", "the keys a project does not set come from the user")
  -- the older spellings still count as the project's
  local l = assert(T.open({ repo = legacy, title = "legacy" }))
  eq(l.perm_mode, "chat", "a top-level perm_mode is still the project's")
  eq((life.config(legacy) or {}).setup, "true", "worktree.setup is still the project's setup")
  -- invalid project values are ignored, the user's apply
  local bd, bcode, bwhy = T.open({ repo = bad, title = "bad values" })
  ok(bd == nil and bcode == "bad_request" and tostring(bwhy):find('"root" is not a permission mode', 1, true),
    "but an unknown mode opens no thread: " .. tostring(bwhy))
  bd = assert(T.open({ repo = bad, title = "bad values", perm_mode = "smart" }))
  ok(bd.branch:find("^me/") ~= nil, "an unsafe project prefix is ignored: " .. tostring(bd.branch))
  eq(bd.model, "claude-user", "a non-string project model is ignored")
  eq(bd.perm_mode, "smart", "a client that names the mode gets it")

  -- a client's choices beat both layers
  local c = assert(T.open({ repo = proj, title = "client", model = "claude-client", perm_mode = "manual",
    branch = "explicit-branch" }))
  eq(c.model, "claude-client", "a client's model beats the project's")
  eq(c.perm_mode, "manual", "a client's mode beats the project's")
  eq(c.perm_mode_source, nil, "and is the thread's own")
  eq(c.branch, "explicit-branch", "a client's branch beats the prefix")

  -- with no user default the process mode caps
  C.set_user("thread.perm_mode", nil)
  perm.set_mode("edits")
  local p2 = assert(T.open({ repo = proj, title = "process cap" }))
  eq(p2.perm_mode, "edits", "no user default: the project's auto is capped at the process mode")
  perm.set_mode("smart")

  -- ---- BMUX-336: a new thread inherits the last model and mode used in its repo ------
  do
    local sticky = real .. "/sticky"
    init_repo(sticky, nil)
    assert(C.set_user("thread.model", "claude-user"))
    local s1 = assert(T.open({ repo = sticky, title = "first" }))
    eq(s1.model, "claude-user", "nothing chosen yet: the user's model")
    assert(require("threadmodel").switch(s1.id, { model = "claude-picked" }))
    assert(require("threadmode").set(s1.id, "manual"))
    local s2 = assert(T.open({ repo = sticky, title = "second" }))
    eq(s2.model, "claude-picked", "the model last switched to in this repo")
    eq(s2.perm_mode, "manual", "the mode last chosen in this repo")
    eq(s2.perm_mode_source, nil, "an inherited mode is the thread's own, not a project's")
    -- a remembered mode never widens past the process
    assert(require("threadmode").set(s2.id, "auto"))
    local s3 = assert(T.open({ repo = sticky, title = "third" }))
    eq(s3.perm_mode, "smart", "a remembered auto is capped at the smart process")
    -- plan is a step, not remembered; back to the process mode forgets
    assert(require("threadmode").set(s3.id, "plan"))
    eq(assert(T.open({ repo = sticky, title = "after plan" })).perm_mode, "smart", "plan is not inherited")
    assert(require("threadmode").set(s3.id, "process"))
    assert(require("threadmodel").switch(s3.id, { model = "serve" }))
    local s4 = assert(T.open({ repo = sticky, title = "fourth" }))
    eq(s4.model, "claude-user", "back to the serve's model: nothing is remembered")
    -- what one open asked for is that thread's alone; a switch is what is remembered
    assert(T.open({ repo = sticky, title = "client pick", model = "claude-opened", perm_mode = "chat" }))
    local s5 = assert(T.open({ repo = sticky, title = "fifth" }))
    eq(s5.model, "claude-user", "a model passed to open is not inherited")
    eq(s5.perm_mode, nil, "nor a mode")
    assert(require("threadmodel").switch(s5.id, { model = "claude-again" }))
    eq(assert(T.open({ repo = sticky, title = "explicit", model = "claude-x" })).model, "claude-x",
      "a client's model beats the remembered one")
    -- project.json still wins over what was used last
    assert(require("threadmodel").switch(p.id, { model = "claude-elsewhere" }))
    eq(assert(T.open({ repo = proj, title = "project again" })).model, "claude-project",
      "project.json beats the remembered model")
    -- another repository keeps its own
    eq(assert(T.open({ repo = narrow, title = "narrow again" })).model, "claude-user",
      "what one repo remembers does not leak into another")
  end

  -- ---- #6254: explain names the layer -----------------------------------------------
  local e = C.explain("thread.model", proj)
  eq(e.value, "claude-project", "explain: the value"); eq(e.layer, "project", "explain: the project layer")
  eq(e.layers.user, "claude-user", "explain: the user layer is listed under it")
  e = C.explain("thread.model", plain)
  eq(e.layer, "user", "explain: the user layer where the project is silent")
  e = C.explain("thread.handoff_tokens", plain)
  eq(e.layer, "default", "explain: the default layer"); eq(e.value, 2000, "explain: the default value")
  e = C.explain("thread.perm_mode", proj)
  eq(e.value, "smart", "explain: a capped project mode"); eq(e.requested, "auto", "explain: what the project asked for")
  eq(e.capped_by, "process", "explain: what capped it")
  local none, nwhy = C.explain("thread.nope", proj)
  eq(none, nil, "explain of an unknown key fails: " .. tostring(nwhy))

  -- a repository's model is held to what POST /threads/:id/model takes (BMUX-287)
  for _, r in ipairs({ evil, long }) do
    e = C.explain("thread.model", r)
    eq(e.layer, "user", "a thread.model with control bytes or over 200 bytes is ignored")
    eq(e.layers.project, nil, "and is not shown")
  end
  eq((C.set_user("thread.model", "a\27[2Jb")), nil, "nor may the user layer hold one")

  -- the CLI, as a person runs it
  local bin = os.getenv("BOGGART_TEST_BIN")
  if bin and bin ~= "" then
    local home = real .. "/clihome"
    sys.mkdir_p(home .. "/h"); sys.mkdir_p(home .. "/bh")
    sh("chmod 700 " .. q(home .. "/h") .. " " .. q(home .. "/bh"))
    local env = string.format("HOME=%s BOGGART_HOME=%s BOGGART_PERM_MODE=smart ", q(home .. "/h"), q(home .. "/bh"))
    local out, code = sh(env .. q(bin) .. " config set thread.model claude-cli-user 2>/dev/null")
    eq(code, 0, "config set exits 0: " .. out)
    out, code = sh("cd " .. q(proj) .. " && " .. env .. q(bin) .. " config explain thread.model 2>/dev/null")
    eq(code, 0, "config explain exits 0")
    ok(out:find("thread.model = claude-project", 1, true) ~= nil, "explain prints the value: " .. out)
    ok(out:find("set by: project", 1, true) ~= nil, "explain names the project layer: " .. out)
    ok(out:find("user     claude-cli-user", 1, true) ~= nil, "explain lists the user layer: " .. out)
    out = sh(env .. q(bin) .. " config explain thread.model --repo " .. q(plain) .. " 2>/dev/null")
    ok(out:find("set by: user", 1, true) ~= nil, "explain names the user layer: " .. out)
    out = sh(env .. q(bin) .. " config explain thread.branch_prefix --repo " .. q(plain) .. " 2>/dev/null")
    ok(out:find("set by: default", 1, true) ~= nil, "explain names the default layer: " .. out)
    out = sh(env .. q(bin) .. " config explain thread.perm_mode --repo " .. q(proj) .. " 2>/dev/null")
    ok(out:find("capped at the process mode", 1, true) ~= nil, "explain says the project's mode was capped: " .. out)
    out, code = sh(env .. q(bin) .. " config explain thread.model --json --repo " .. q(proj) .. " 2>/dev/null")
    local okj, d = pcall(json.decode, out)
    ok(okj and type(d) == "table" and d.layer == "project", "--json carries the layer: " .. out)
    out, code = sh(env .. q(bin) .. " config explain thread.bogus 2>/dev/null")
    eq(code, 2, "an unknown key exits 2")
  end
end, debug.traceback)
uv.chdir(original)
if not result_ok then failed = failed + 1; io.write("FAIL: error: ", tostring(err), "\n") end
io.write(string.format("project_settings: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
