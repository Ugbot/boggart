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

-- commit WITH a message: success -> text; failure -> model fallback
script("[main abc123] tidy up\n 1 file changed", 0)
local c = gitcmd.run("commit", "tidy up")
ok(c.text and c.text:find("tidy up"), "commit with message + success -> text")
ok(last_cmd:find("git add %-A") and last_cmd:find("commit %-m"), "commit stages all then commits")
script("nothing to commit, working tree clean", 1)
local cf = gitcmd.run("commit", "tidy up")
ok(cf.run and cf.run:find("failed") and cf.run:find("tidy up"),
   "commit failure -> { run } with the error and the intended message")

-- commit with NO message: straight to the model to write one
local cn = gitcmd.run("commit", "")
ok(cn.run and cn.run:find("commit message"), "commit without a message asks the model to write one")

-- push: success -> text; failure -> model fallback
script("Everything up-to-date", 0)
ok(gitcmd.run("push").text:find("pushed"), "push success -> text")
script("! [rejected] main -> main (fetch first)", 1)
local pf = gitcmd.run("push")
ok(pf.run and pf.run:find("rejected") and pf.run:find("upstream"),
   "push failure -> { run } handing the rejection to the agent")

-- sync failure -> model fallback
script("CONFLICT (content): Merge conflict in x", 1)
ok(gitcmd.run("sync").run:find("Resolve"), "sync failure -> { run } for conflict resolution")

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
