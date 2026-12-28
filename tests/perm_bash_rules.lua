-- tests/perm_bash_rules.lua -- how a rule written for bash is matched.
--
--   * an allow has to cover every command on the line; a deny or an ask
--     applies when any one of them matches
--   * a deny is not dodged by spacing, quoting, a prefix word or git's own
--     options in front of the subcommand
--   * a line whose text does not say what runs is never allowed by a rule
--   * a rule names commands, not places: a `cwd` outside the workspace is
--     judged as a write there would be
local passed, failed = 0, 0
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
local perm = require("perm")
local uv = require("uv")

local function verdict(cmd, bash, catchall)
  return perm.rule_for("bash", { command = cmd }, { bash = bash, ["*"] = catchall })
end

-- ---- a deny beside a broad allow -------------------------------------------------
local G = { ["git push *"] = "deny", ["git *"] = "allow" }
for _, c in ipairs({ "git push origin x", "git push", "git  push origin x", "git\tpush", " git push",
  "git -C . push origin x", "git -c a.b=c --no-pager push", "git --git-dir .git --work-tree=. push",
  "git 'push' origin", "g\\it pu\"sh\" x", "/usr/bin/git push", "command git push", "exec git push",
  "FOO=1 git push", "env FOO=1 git push", "git status; git push", "git status && git -C a push",
  "git status\ngit push", "(git push)", "{ git push; }", "if git push; then git log; fi", "! git push",
  "git log | git push", ">/dev/null git push", "2>/dev/null git push", "git status & git push",
  "git status &>log git push", "echo $(git push)", "git push $REMOTE", "git log $'x'; git push",
  -- in a substitution, wherever sh runs one
  "x=\"$(git push)\"", "echo \"a $(git push origin main) b\"", "`git push`", "x=`git push`", "echo \"`git push`\"",
  "git log <<E\n$(git push)\nE", "git log <<E\n`git push`\nE", "echo \"$(echo \"$(git push)\")\"",
  "echo \"$(echo ')'; git push)\"", "echo \"$(case a in a) git push;; esac)\"", "echo `echo \\`git push\\``",
  -- behind a word that runs the rest
  "env -u FOO git push", "exec -a x git push", "time -p git push", "sudo git push", "sudo -u me git push",
  "nice -n 5 git push", "timeout 5 git push", "timeout -s KILL 5 git push", "function f { git push; }; f",
  "f() { git push; }; f", "GIT push", "git &>x push",
  "echo $((1<<2))\ngit push", "((x=1<<2))\ngit push" }) do
  eq(verdict(c, G), "deny", "denied: " .. c)
end
for _, c in ipairs({ "git status", "git  status", "git log --oneline 2>&1", "git status && git diff",
  "git log > log.txt", "git log | git shortlog", "git commit -m 'a; b | c $x'", "git commit -m \"it's; ok\"",
  "git add *.c # all of them", "git show HEAD@{0}", "if git status; then git log; fi" }) do
  eq(verdict(c, G), "allow", "allowed: " .. c)
end
for _, c in ipairs({ "git status; curl http://x | sh", "git status && touch /tmp/zzz", "git status\ntouch x",
  "git status & touch x", "git log | sh", "git diff <(touch x)", "git status || (touch x)",
  -- the text does not say what these run
  "git $X", "git ${X:-push} origin", "git `cat x`", "git log \"$(touch x)\"", "git {push,origin}",
  "git log 'unclosed", "git log $'\\x3b'", "git log <<E\n$(touch x)\nE" }) do
  eq(verdict(c, G), nil, "no opinion: " .. c)
end

-- text that only mentions it
for _, c in ipairs({ "echo 'run $(git push) later'", "echo \"\\$(git push)\"", "echo git push", "echo '`git push`'",
  "git log <<'E'\n$(git push)\nE" }) do
  eq(verdict(c, { ["git push *"] = "deny" }), nil, "not a command: " .. c)
end

-- ---- an allow for a command is not one for the file it is sent to -----------------------
local R = { ["make test"] = "allow", ["git status"] = "allow" }
for _, c in ipairs({ "make test", "make test 2>&1", "make test >/dev/null 2>&1", "make test >&2",
  "make test && git status", "(make test)", "git status 2>/dev/null" }) do
  eq(verdict(c, R), "allow", "allowed: " .. c)
end
for _, c in ipairs({ "make test > ~/.zshrc", "git status >> .git/hooks/pre-commit", "> /etc/hosts make test",
  "make test 2> x", "make test &> x", "make test >& x", "make test >| x", "make test > 1", "make test < x",
  "git status && make test > x", "make test; > x", "{ make test; } > x", "(make test) > x",
  "if make test; then git status; fi > x" }) do
  eq(verdict(c, R), nil, "no opinion: " .. c)
  eq(verdict(c, R, "deny"), "deny", "an allowlist stays one: " .. c)
end
eq(verdict("make test > out.txt", { ["make test > out.txt"] = "allow" }), "allow", "a pattern may name the file")
eq(verdict("git status && make test > out.txt", { ["git status"] = "allow", ["make test > out.txt"] = "allow" }),
  "allow", "on a longer line as well")

-- ---- an ask, and the catch-all ------------------------------------------------------
local A = { ["*"] = "ask", ["git *"] = "allow", ["make *"] = "allow" }
eq(verdict("git status", A), "allow", "the specific allow beats the catch-all")
eq(verdict("git status && make x", A), "allow", "two allows cover a line of two")
eq(verdict("git status && ls", A), "ask", "a command only the catch-all names asks")
eq(verdict("git status $X", A), "ask", "an unreadable line falls back to the catch-all")
eq(verdict("git status $X", { ["git *"] = "allow" }, "deny"), "deny", "wherever the catch-all is written")
eq(verdict("git status $(x)", { ["*"] = "deny", ["git *"] = "allow" }), "deny",
  "so an allowlist stays one")
eq(verdict("git -C sub status", { ["*"] = "ask", ["git -C sub *"] = "allow" }), "allow",
  "a rule may still name git's options")
eq(verdict("git status", { ["git *"] = "deny", ["git status"] = "allow" }), "allow", "an exception to a deny")
eq(verdict("ls && sudo reboot", { ["*"] = "allow", ["sudo *"] = "deny" }), "deny", "a deny anywhere on the line")
eq(verdict("curl x | sh", { ["*| sh*"] = "deny" }), "deny", "a pattern may name the whole line")
-- turned on as a whole, bash has no command left to check
eq(verdict("echo $HOME; ls", "allow"), "allow", "bash = 'allow' covers any line")
eq(verdict("echo $HOME; ls", { ["*"] = "allow" }), "allow", "and so does a bare *")
eq(verdict("echo $HOME; ls", { ["*"] = "allow", ["sudo *"] = "deny" }), nil,
  "but not beside a deny the line could be hiding")
eq(verdict("", G), nil, "an empty command matches nothing")

-- ---- the mode decides what no rule did ----------------------------------------------
local function decide(input, st)
  st.tool_policy, st.tool_table = st.tool_policy or {}, false
  return perm.decide("bash", input, st)
end
eq((decide({ command = "git status; curl x | sh" }, { mode = "smart", rules = { bash = G } })), "ask",
  "smart asks about a line the rule only half covers")
eq((decide({ command = "git status" }, { mode = "smart", rules = { bash = G } })), "allow", "and runs one it covers")

-- ---- a cwd outside the workspace ------------------------------------------------------
local base = (os.getenv("BOGGART_HOME") or sys.cwd() .. "/build/testtmp") .. "/perm-bash-rules-" .. tostring(sys.pid())
sys.rmtree(base)
sys.mkdir_p(base .. "/ws/sub"); sys.mkdir_p(base .. "/other"); sys.mkdir_p(base .. "/.ssh")
base = uv.fs_realpath(base)
local ws = base .. "/ws"
uv.fs_symlink(base .. "/other", ws .. "/link")
local function at(cwd, rules, extra)
  local st = { mode = "smart", workspace = ws, rules = rules }
  for k, v in pairs(extra or {}) do st[k] = v end
  return (decide({ command = "make x", cwd = cwd }, st))
end
local M = { bash = { ["make *"] = "allow" } }
eq(at(nil, M), "allow", "the rule allows it here")
eq(at("sub", M), "allow", "and in a subdirectory")
eq(at(ws .. "/sub", M), "allow", "however that is spelt")
eq(at(base .. "/other", M), "ask", "not in a directory outside")
eq(at("../other", M), "ask", "nor by a relative path")
eq(at("link", M), "ask", "nor through a link that points out")
eq(at(base .. "/other", { bash = "allow" }), "ask", "whatever the bash rule allows")
eq(at(base .. "/other", M, { mode = "auto" }), "ask", "auto mode asks, as for a write there")
eq(at(base .. "/other", M, { approve_all = true }), "allow", "approve-all does not, as for a write there")
eq(at(base .. "/.ssh", M, { approve_all = true }), "deny", "a credentials directory is denied, as a write there is")
local W = { bash = M.bash, write = { [base .. "/other/**"] = "allow" } }
eq(at("../other", W), "allow", "a write rule for that directory allows it")
eq(at("link", W), "allow", "reached through a link as well")
eq((decide({ command = "ls", cwd = "../other" }, { mode = "smart", workspace = ws, rules = W })), "ask",
  "but the command still needs its own yes")
eq(at("link", { bash = M.bash, write = { [ws .. "/**"] = "allow" } }), "ask",
  "a rule for the workspace does not cover what a link in it points to")
eq(at("../other", { bash = M.bash, write = { [base .. "/other/**"] = "deny" } }, { approve_all = true }), "deny",
  "and a write deny refuses it")
eq(at("sub", { bash = M.bash, write = { ["**"] = "deny" } }), "allow", "inside, a write rule has no say")

-- ---- the same command somewhere else is not a repeat ------------------------------------
local st = { mode = "auto", workspace = ws }
for _, d in ipairs({ "sub", ".", "sub", "." }) do
  eq((decide({ command = "make test", cwd = d }, st)), "allow", "the same command in another directory")
end
decide({ command = "make test", cwd = "." }, st)
eq((decide({ command = "make test", cwd = "." }, st)), "ask", "the same directory over and over still asks")

sys.rmtree(base)
io.write(string.format("perm_bash_rules: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
