-- gitcmd.lua -- the common-git slash commands (lua/gitcmd.lua): run git
-- directly, fall back to the model only on failure. sys.exec is stubbed so the
-- decision logic is tested without touching a real repo.
local gitcmd = require("gitcmd")
local uv = require("uv")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- stub sys.exec: the next result is scripted per test
local real_exec = sys.exec
local scripted = { out = "", code = 0 }
local last_cmd = nil
sys.exec = function(cmd) last_cmd = cmd; return scripted end -- luacheck: ignore

local function script(out, code) scripted = { out = out, code = code } end

-- status / diff are read-only -> always { text = ... }
script("## main\n M foo.lua", 0)
eq(gitcmd.run("status").text, "## main\n M foo.lua", "status returns git output as text")

-- commit and push go through lua/ship.lua (argv-only git). Stub it so the
-- slash-command decision logic is tested on its own; tests/ship.lua covers git.
local real_ship = require("ship")
local calls = {}
local ship_result, ship_err = nil, nil
package.loaded.ship = {
  commit = function(o) calls[#calls + 1] = { "commit", o }; return ship_result, ship_err end,
  push = function(o) calls[#calls + 1] = { "push", o }; return ship_result, ship_err end,
}
local function ship_script(r, e) ship_result, ship_err = r, e; calls = {} end

-- commit WITH a message: success -> text; failure -> model fallback
ship_script({ sha = "abc1234def", files = { "a.lua" }, branch = "main" })
local c = gitcmd.run("commit", "tidy up")
ok(c.text and c.text:find("tidy up") and c.text:find("abc1234"), "commit with message + success -> text")
ok(calls[1] and calls[1][1] == "commit" and calls[1][2].message == "tidy up", "commit calls ship.commit")
ok(calls[1] and calls[1][2].agent_id == nil, "the REPL commit is human-started")
ship_script(nil, "nothing to commit")
local cf = gitcmd.run("commit", "tidy up")
ok(cf.run and cf.run:find("failed") and cf.run:find("tidy up") and cf.run:find("nothing to commit"),
   "commit failure -> { run } with the error and the intended message")

-- commit with NO message: straight to the model to write one
ship_script(nil, nil)
local cn = gitcmd.run("commit", "")
ok(cn.run and cn.run:find("commit message"), "commit without a message asks the model to write one")
eq(#calls, 0, "no ship call without a message")

-- push: success -> text; failure -> model fallback
ship_script({ remote = "origin", branch = "main", pushed_sha = "abc1234def" })
ok(gitcmd.run("push").text:find("pushed"), "push success -> text")
ok(calls[1] and calls[1][1] == "push" and calls[1][2].allow_default == true,
   "the REPL push may push the default branch")
ship_script({ remote = "up", branch = "feat", pushed_sha = "abc1234def" })
gitcmd.run("push", "  up   feat ")
ok(calls[1] and calls[1][2].remote == "up" and calls[1][2].branch == "feat", "push args split on whitespace")
ship_script(nil, "! [rejected] main -> main (fetch first)")
local pf = gitcmd.run("push")
ok(pf.run and pf.run:find("rejected") and pf.run:find("upstream"),
   "push failure -> { run } handing the rejection to the agent")
ship_script({ remote = "origin", branch = "main", pushed_sha = "x" })
for _, bad in ipairs({ "origin; touch x", "origin $(id)", "origin `id`", "a|b", "a && b", "a > f", "--force" }) do
  local r = gitcmd.run("push", bad)
  ok(r and r.text and r.text:find("refus") and not r.run, "push refuses: " .. bad)
end
eq(#calls, 0, "a refused push never reached ship")

package.loaded.ship = real_ship

-- sync goes to git as argv, not through a shell (cmd.exe would hand git the
-- quotes); anything a shell would read is refused
do
  local real_run, got = real_ship.run_git, nil
  local out, code = "CONFLICT (content): Merge conflict in x", 1
  real_ship.run_git = function(dir, args) got = dir .. " " .. table.concat(args, "|"); return out, code end
  last_cmd = nil
  local sf = gitcmd.run("sync").run
  ok(sf and sf:find("Resolve") and sf:find("CONFLICT", 1, true), "sync failure -> { run } for conflict resolution")
  eq(got, ". pull|--rebase", "a bare sync pulls the upstream")
  out, code = nil, "git could not start"
  sf = gitcmd.run("sync").run
  ok(sf and sf:find("git could not start", 1, true), "git that cannot start says why")
  out, code = "Already up to date.", 0
  local st = gitcmd.run("sync", "origin main").text
  ok(st and st:find("synced"), "sync with a remote and a branch")
  eq(got, ". pull|--rebase|origin|main", "each word is one argument, unquoted")
  eq(last_cmd, nil, "and no shell is run")
  for _, bad in ipairs({ "origin; touch x", "origin $(id)", "a|b", "--exec=id", "a b c" }) do
    got = nil
    local r = gitcmd.run("sync", bad)
    ok(r and r.text and r.text:find("refus") and not r.run, "sync refuses: " .. bad)
    eq(got, nil, "and runs nothing: " .. bad)
  end
  real_ship.run_git = real_run
end

-- /diff [ref] [-- paths] reaches git.diff as a ref and a list of paths
do
  local real_diff, got = git.diff, nil
  git.diff = function(dir, ref, paths) got = { dir, ref, paths }; return "" end -- luacheck: ignore
  gitcmd.run("diff", "HEAD~1 -- src/a.lua lua/b.lua")
  ok(got and got[2] == "HEAD~1" and type(got[3]) == "table" and table.concat(got[3], ",") == "src/a.lua,lua/b.lua",
    "/diff HEAD~1 -- src/a.lua lua/b.lua passes the ref and both paths")
  got = nil
  gitcmd.run("diff", "-- src/a.lua")
  ok(got and got[2] == "HEAD" and got[3] and got[3][1] == "src/a.lua", "/diff -- path is against HEAD")
  for _, bad in ipairs({ "a b", "--stat", "HEAD --", "HEAD --stat -- x" }) do
    got = nil
    ok(gitcmd.run("diff", bad).text:find("usage", 1, true) and got == nil, "/diff refuses: " .. bad)
  end
  git.diff = real_diff -- luacheck: ignore
end

-- unknown command
eq(gitcmd.run("nope"), nil, "an unknown git command returns nil")

sys.exec = real_exec -- luacheck: ignore

-- /diff runs against a REAL temp repo through the C `git.diff` (no shell): a
-- clean tree says so, an untracked file is shown, and an argument is never
-- spliced into a shell command.
if sys.exec("git --version", 10).code == 0 then
  local dir = assert(uv.fs_mkdtemp(sys.tmpdir() .. "/bog-gitcmd-XXXXXX"))
  local here = sys.cwd()
  local function g(args)
    local full = { "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false" }
    for _, a in ipairs(args) do full[#full + 1] = a end
    local out, code = git.run(dir, full); assert(code == 0, tostring(out))
  end
  g({ "init", "-q" })
  local f = assert(io.open(dir .. "/base.txt", "w")); f:write("base\n"); f:close()
  g({ "add", "base.txt" }); g({ "commit", "-q", "-m", "base" })
  assert(uv.chdir(dir))
  local clean = gitcmd.run("diff")
  ok(clean.text and clean.text:find("no changes", 1, true), "diff on a clean tree says so")
  f = assert(io.open(dir .. "/fresh.txt", "w")); f:write("fresh\n"); f:close()
  local d = gitcmd.run("diff")
  ok(d.text and d.text:find("fresh.txt", 1, true), "/diff shows an untracked file")
  local d2 = gitcmd.run("diff", "HEAD")
  ok(d2.text and d2.text:find("fresh.txt", 1, true), "/diff HEAD takes a bare ref")
  local inj = gitcmd.run("diff", "x; touch pwned")
  ok(inj and inj.text, "/diff with a shell-looking arg answers with text")
  ok(sys.stat(dir .. "/pwned") == nil, "/diff 'x; touch pwned' creates no 'pwned' file")
  local inj2 = gitcmd.run("diff", "$(touch pwned2)")
  ok(inj2 and inj2.text and sys.stat(dir .. "/pwned2") == nil, "/diff '$(touch pwned2)' runs nothing")
  local opt = gitcmd.run("diff", "--output=leak")
  ok(opt and opt.text and sys.stat(dir .. "/leak") == nil, "/diff refuses an option-shaped arg")
  assert(uv.chdir(here))
  sys.rmtree(dir)
end

io.write(string.format("gitcmd: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
