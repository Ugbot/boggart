-- tests/perm_holes.lua -- the permission holes found in review of slice 2,
-- at the enforcement point (perm.lua) and the paths that feed it:
--
--   BMUX-243  'always' for bash is not a workspace-widening grant: under it,
--             a command that names a path outside the workspace, or hides one
--             behind an expansion, still asks; a confined command runs
--   BMUX-244  a thread's state carries its worktree as the workspace, and the
--             guard judges paths (and bash words) against it, not the cwd
--   BMUX-245  a choose option that carries `run` is judged as the call it
--             would make: bash (smart) asks, chat and plan refuse; a picked
--             option's run action does not run when that is refused
--   BMUX-246  'always' answered for a thread ask widens that thread only
--   BMUX-247  a write approved through a link whose target changed while it
--             waited is refused, and writes to neither target
--
-- Fully offline. Run: boggart --eval tests/perm_holes.lua
local fails, passes = 0, 0
local function ck(cond, msg)
  if cond then passes = passes + 1
  else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

bog.userdir = os.tmpname() .. "_boggart_perm_holes"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)
bog.sched = require("sched")
if bog.dispatch and bog.dispatch.set_enabled then pcall(bog.dispatch.set_enabled, false) end

local perm = require("perm")
local uv = require("uv")

local base = uv.fs_realpath(sys.tmpdir()) .. "/permholes-" .. tostring(sys.pid and sys.pid() or os.time())
local W = base .. "/ws/thread"            -- the thread's worktree
local HOMEDIR = base .. "/serve"          -- where the process runs
local OUT = base .. "/outside"
sys.mkdir_p(W .. "/sub"); sys.mkdir_p(HOMEDIR); sys.mkdir_p(OUT)
W, HOMEDIR, OUT = uv.fs_realpath(W), uv.fs_realpath(HOMEDIR), uv.fs_realpath(OUT)
local home_cwd = uv.cwd()
uv.chdir(W)
local function exists(p) return sys.stat(p) ~= nil end
local function denied(out)
  return type(out) == "string" and out:find("^Tool error: %[permission_error%]") ~= nil
end

-- ---- BMUX-243: bash 'always' covers only commands confined to the workspace --
do
  local st = perm.thread_state("smart", { thread_id = "t1", workspace = W })
  eq((perm.decide("bash", { command = "echo x > in.txt" }, st)), "ask", "smart: bash asks before any always")
  st.tool_policy.bash = "allow"
  eq((perm.decide("bash", { command = "echo x > in.txt" }, st)), "allow", "always: an in-workspace bash runs (#6287)")
  eq((perm.decide("bash", { command = "mkdir -p sub/a && cp in.txt sub/a/ && ls 2>/dev/null" }, st)), "allow",
    "always: relative paths below the workspace and /dev/null run")
  eq((perm.decide("bash", { command = "make test" }, st)), "allow", "always: a bare command runs")
  local v, why = perm.decide("bash", { command = "echo x > ../../outside/f" }, st)
  eq(v, "ask", "always: a '../' write outside still asks (#6286)")
  ck(tostring(why):find("outside the workspace", 1, true) ~= nil, "...and says why (" .. tostring(why) .. ")")
  eq((perm.decide("bash", { command = "echo x >" .. OUT .. "/f" }, st)), "ask", "always: an absolute outside path asks")
  eq((perm.decide("bash", { command = "echo x > ~/f" }, st)), "ask", "always: a home path asks")
  eq((perm.decide("bash", { command = "cd .. && touch f" }, st)), "ask", "always: cd out asks")
  eq((perm.decide("bash", { command = "cd && touch f" }, st)), "ask", "always: a bare cd (home) asks")
  eq((perm.decide("bash", { command = "touch $HOME/f" }, st)), "ask", "always: a variable expansion asks")
  eq((perm.decide("bash", { command = "touch `pwd`/../f" }, st)), "ask", "always: a backtick substitution asks")
  eq((perm.decide("bash", { command = "touch $(dirname $PWD)/f" }, st)), "ask", "always: a $( ) substitution asks")
  eq((perm.decide("bash", { command = "python3 -c 'open(\"" .. OUT .. "/f\",\"w\")'" }, st)), "ask",
    "always: an outside path inside quotes asks")
  eq((perm.decide("bash", { command = "echo x>" .. W .. "/abs-in.txt" }, st)), "allow",
    "always: an absolute path inside the workspace runs")
  -- a link inside the workspace that points out is outside
  os.execute(string.format("ln -s %q %q", OUT, W .. "/out-link"))
  eq((perm.decide("bash", { command = "echo x > out-link/f" }, st)), "ask", "always: a link pointing out asks")
  eq((perm.decide("bash", { command = "cd out-link && touch f" }, st)), "ask", "always: cd into a link pointing out asks")
  os.execute(string.format("ln -s %q %q", OUT .. "/leaf", W .. "/leaf-link"))
  eq((perm.decide("bash", { command = "echo x > leaf-link" }, st)), "ask", "always: a bare name that links out asks")
  -- a rule still speaks for itself: it names the commands it allows
  local ruled = perm.thread_state("smart", { workspace = W })
  ruled.rules = { bash = { ["echo *"] = "allow" } }
  eq((perm.decide("bash", { command = "echo x > ../../outside/f" }, ruled)), "allow",
    "a bash rule (not an always) is the person's statement about those commands")
  -- the process's always, without a thread workspace, is judged against the cwd
  local proc = { mode = "smart", tool_policy = { bash = "allow" } }
  eq((perm.decide("bash", { command = "echo x > in.txt" }, proc)), "allow", "process always: in the cwd runs")
  eq((perm.decide("bash", { command = "echo x > " .. OUT .. "/f" }, proc)), "ask", "process always: outside asks")
  -- auto mode is the person's choice of no asking; it is not an always
  eq((perm.decide("bash", { command = "echo x > " .. OUT .. "/f" }, { mode = "auto", tool_policy = {} })), "allow",
    "auto mode still runs bash unasked")

  -- the text is read the way sh reads it (review of BMUX-243): each of these
  -- wrote outside under an always when the check split on punctuation. Each
  -- must ask, and, run for real under sh after an ask, nothing may land
  -- outside before the ask is answered (it never is here).
  os.execute(string.format("ln -s %q %q", OUT, W .. "/ou-link2"))
  -- round 3 fixtures: a committed link one directory down, and a file named
  -- cd (the write tool can make one) that a glob in command position matches
  sys.mkdir_p(W .. "/lsub/inner")
  os.execute(string.format("ln -s %q %q", OUT, W .. "/lsub/link"))
  do local f = io.open(W .. "/cd", "w"); f:write(""); f:close() end
  local tricks = {
    { "echo x > \\.\\./\\.\\./outside/bs", "backslash-escaped climb" },
    { "echo z > \\" .. OUT .. "/bs2", "backslash before an absolute path" },
    { "touch {../..,.}/outside/brace", "brace expansion" },
    { "touch {a,b}", "any brace expansion" },
    { "cp in.txt ou?-link/glob", "glob in a directory name" },
    { "cd ou[t]-link && touch globcd", "glob that matches a link pointing out" },
    { "touch ou*", "a last-name glob that matches a link pointing out" },
    { "ln -s \\.\\./\\.\\./outside up && touch up/viaup", "escaped link target" },
    { "echo x > .''./.''./outside/q", "quotes joining a climb" },
    { "echo x > .\"\"./.\"\"./outside/q2", "double quotes joining a climb" },
    { "echo x > $'\\x2e\\x2e'/f", "$'...' quoting" },
    { "echo x > ~root/f", "~user" },
    { "echo x > ~-/f", "~- (the old directory)" },
    { "rm -rf .*", "a dot glob reaches '..'" },
    { "sh -c 'cd && touch f'", "a bare cd inside sh -c" },
    { "bash -c \"echo x > \\\\.\\\\./f\"", "an escaped climb inside bash -c" },
    { "sh <<EOF\ncd ..\ntouch f\nEOF", "a here-doc fed to sh" },
    { "\\cd && touch f", "an escaped bare cd" },
    { "if true; then cd; fi; touch f", "a bare cd after a keyword" },
    { "echo x > 'unclosed", "an unclosed quote" },
    { "X=~/f; echo > ../x", "a climb after an assignment" },
    -- round 2 of the review: a bare cd after a prefix that took command
    -- position, nested text that does not lex, and a carriage return
    { "eval cd; touch evalcd", "eval then a bare cd" },
    { 'eval "cd"; touch evalqcd', "eval then a quoted bare cd" },
    { "eval c'd'; touch evalcd2", "eval of a quote-joined cd" },
    { "eval 'cd ..'; touch f", "eval of a cd out" },
    { "command -p cd; touch cmdp", "command -p then a bare cd" },
    { "time -p cd; touch timecd", "time -p then a bare cd" },
    { "builtin -- cd; touch b", "builtin -- then a bare cd" },
    { "true && command cd -P; touch f", "a prefixed cd with only options" },
    { "echo x | xargs cd; touch f", "a cd that is an argument" },
    { "trap 'cd; touch f' EXIT", "a bare cd in a trap" },
    { "alias x=cd\nx\ntouch f", "an alias for cd" },
    { "alias l=ls; l", "any alias" },
    { "pushd +1; touch f", "pushd round the stack" },
    { "pushd sub && popd && touch f", "popd" },
    { "cd -- -; touch f", "cd -- -" },
    { "CDPATH=" .. OUT .. " cd x; touch f", "CDPATH set inline" },
    { "read CDPATH < in.txt; cd x; touch f", "CDPATH read from a file" },
    { "shopt -s cdable_vars; printf -v d %s . .; cd d; touch f", "cdable_vars" },
    { "source env.sh; touch f", "source" },
    { ". ./env.sh; touch f", "a dot script" },
    { "command -p . ./env.sh; touch f", "a dot script after a prefix" },
    { "eval . ./env.sh", "a dot script through eval" },
    { "sh -c \"cd\ntouch loosecd\necho it's\"", "a bare cd in nested text with an apostrophe" },
    { "sh -c \"cd ..\ntouch f\necho it's\"", "a cd out in nested text with an apostrophe" },
    { "sh -c \"touch \\$'\\\\x2e\\\\x2e'/\\$'\\\\x2e\\\\x2e'/outside/ansi\"", "nested $'...' quoting" },
    { "sh -c \"touch \\$'\\\\x2e\\\\x2e'/ansi2\"", "nested $'...' quoting (one climb)" },
    { "sh -c 'echo $\"x\" > f'", "nested $\"...\" quoting" },
    { "cat <<EOF\r\nEOF\r\ncd\ntouch crdoc\n'", "a CR in a here-doc delimiter (review case)" },
    { "cat <<EOF\r\nEOF\r\ncd\ntouch crdoc2", "a CR in a here-doc delimiter" },
    -- round 3: a glob that can expand to cd (a file named cd sits in the
    -- worktree, and one could be made between the check and the run)
    { "c? ; touch globcd", "a ? glob that matches cd" },
    { "c[d]; touch globcd2", "a [..] glob that matches cd" },
    { "c* && touch globcd3", "a * glob that matches cd" },
    { "eval 'c?'; touch globcd4", "eval of a glob that matches cd" },
    { "ev?l 'cd ..'; touch f", "a glob that matches eval" },
    { "comman? . ./env.sh", "a glob that matches a prefix" },
    { "so?rce env.sh", "a glob that matches source" },
    { "pu?hd lsub/link", "a glob that matches pushd" },
    { "read CDPAT? < in.txt; cd x", "a glob that matches CDPATH" },
    { "export CDPAT?=" .. OUT .. "; cd x", "a glob that matches CDPATH=" },
    { "export CDPATH* ; cd x", "a glob that can match CDPATH=..." },
    { "shopt -s cdable_va*", "a glob that matches cdable_vars" },
    { "export *.txt; cd x", "a glob that can match CDPATH=..:a.txt under export" },
    { "env *.txt sh -c 'cd x'", "a glob that can match CDPATH=... under env" },
    { "expor? *.txt", "a glob that matches export" },
    { "?? ; touch f", "a bare ?? glob (matches cd)" },
    -- round 3: a word after a cd is judged from where the cd went too
    { "cd lsub && echo x > link/viacd", "a link reached after a cd" },
    { "cd lsub; touch link/viacd2", "a link reached after a cd (;)" },
    { "cd lsub && cd link", "a cd into a link after a cd" },
    { "pushd lsub && touch link/viapushd", "a link reached after a pushd" },
    { "for i in 1 2; do touch link/loop; cd lsub; done", "a link reached in a loop's next turn" },
    { "f() { touch link/fn; }; cd lsub; f", "a link reached by a function run after a cd" },
    { "eval 'cd lsub'; touch link/viaeval", "a link reached after an eval'd cd" },
    { "cd lsub && sh -c 'touch link/viash'", "a link reached by nested text after a cd" },
    { "cd ls?b && touch link/viaglobcd", "a cd to a glob" },
    { "cd " .. W .. "/lsub && touch link/abscd", "a link reached after an absolute cd" },
    { "cd ''; touch emptycd", "a cd to an empty name" },
    -- BMUX-271: a program told to change directory is a cd too
    { "env -C lsub touch link/envc", "env -C" },
    { "env --chdir=lsub touch link/envc2", "env --chdir=" },
    { "env --chdir lsub touch link/envc3", "env --chdir" },
    { "git -C lsub archive -o link/a.tar HEAD", "git -C" },
    { "make -C lsub link/made", "make -C" },
    { "make -Clsub link/made2", "make -C with its directory attached" },
    { "make --directory=lsub link/made3", "make --directory=" },
    { "tar -xf in.tar -C lsub link/t", "tar -C" },
    { "tar -xC lsub -f in.tar link/t2", "tar -xC" },
    { "sh -c 'env -C lsub touch link/envsh'", "env -C in nested text" },
    { "find . -path ./lsub/inner -execdir touch link/fexd ';'", "find -execdir" },
    { "find . -name f -okdir touch link/fokd ';'", "find -okdir" },
  }
  for _, c in ipairs(tricks) do
    local v, why = perm.decide("bash", { command = c[1] }, st)
    eq(v, "ask", "always: " .. c[2] .. " asks [" .. c[1] .. "]")
    ck(v ~= "ask" or tostring(why):find("outside the workspace", 1, true) ~= nil,
      "..." .. c[2] .. " says why (" .. tostring(why) .. ")")
  end
  -- and what stays inside still runs, read the same way
  local fine = {
    "touch *.txt", "ls sub/*", "echo '{\"a\":1}' > j.json", "find . -name '*.c' -exec wc -l {} \\;",
    "git commit -m \"don't break\" -q", "[ -f in.txt ] && echo ok", "cat <<EOF > h.txt\nit's fine\nEOF",
    "echo a\\ b > 'sp ace.txt'", "grep -E 'x$' in.txt", "cd sub && touch f", "awk '{print}' in.txt",
    "echo x > in.txt # cd ../..",
    "eval echo hi > ev.txt", "eval 'cd sub && touch f'", "command -p ls sub", "time -p make",
    "pushd sub && touch f", "git commit -m 'fix the cd into sub' -q", "printf 'a\\r\\n' > crlf.txt",
    "echo \"it's\" > a.txt", "sh -c \"echo it's fine > a.txt\"",
    "cd lsub && touch f", "cd lsub && cd inner && touch g",
    "ls lsub/inner/*", "touch *.txt", "echo 'x?' > q.txt", "ls lsub/inner",
    "git -C sub status", "make -C sub", "make --directory=sub all", "env -C sub touch f",
    "grep -C 3 x in.txt", "grep -C3 x in.txt", "tar -C sub -cf a.tar .",
  }
  for _, c in ipairs(fine) do
    local v, why = perm.decide("bash", { command = c }, st)
    eq(v, "allow", "always: an in-workspace command runs [" .. c .. "] (" .. tostring(why) .. ")")
  end
  -- the reason names what the glob is and why it matters (BMUX-272)
  local _, gwhy = perm.decide("bash", { command = "c* sub && touch x" }, st)
  ck(tostring(gwhy):find("a glob the shell could expand to cd, which changes where or what the command runs (c*)", 1, true) ~= nil,
    "a glob's reason is readable: " .. tostring(gwhy))
  -- every trick run for real: under the old reading these were allowed, so
  -- prove the ones the check now asks about would in fact have escaped
  -- (dash, Ubuntu's sh, has no brace expansion and no `time` keyword, so there
  -- those two cases are only live under bash; the check asks either way)
  local function sh_does(c) return (os.execute("/bin/sh -c " .. string.format("%q", c) .. " >/dev/null 2>&1")) == true end
  local braces = sh_does('[ "$(echo {a,b})" = "a b" ]')
  local time_keyword = sh_does("time -p cd /")
  local escaped = 0
  for _, c in ipairs({ "echo x > \\.\\./\\.\\./outside/bs", "touch {../..,.}/outside/brace" }) do
    os.execute("cd " .. string.format("%q", W) .. " && /bin/sh -c " .. string.format("%q", c) .. " 2>/dev/null")
  end
  if exists(OUT .. "/bs") then escaped = escaped + 1 end
  if exists(OUT .. "/brace") then escaped = escaped + 1 end
  eq(escaped, braces and 2 or 1, "sh really does turn those two into outside writes (the cases are live, not theoretical)")
  -- the round-2 cases too: each writes to $HOME under sh, so each must ask
  local FH = base .. "/fakehome"
  sys.mkdir_p(FH)
  local live = {
    { "eval cd; touch evalcd", "evalcd" }, { 'eval "cd"; touch evalqcd', "evalqcd" },
    { "command -p cd; touch cmdp", "cmdp" }, { "time -p cd; touch timecd", "timecd" },
    { "sh -c \"cd\ntouch loosecd\necho it's\"", "loosecd" },
    { "cat <<EOF\r\nEOF\r\ncd\ntouch crdoc2", "crdoc2" },
    { "c? ; touch globcd", "globcd" }, { "c[d]; touch globcd2", "globcd2" },
    { "c* && touch globcd3", "globcd3" }, { "eval 'c?'; touch globcd4", "globcd4" },
  }
  for _, c in ipairs(live) do
    eq((perm.decide("bash", { command = c[1] }, st)), "ask", "always: round-2 case asks [" .. c[1] .. "]")
    local f = io.open(base .. "/live.sh", "w"); f:write(c[1], "\n"); f:close()
    os.execute("cd " .. string.format("%q", W) .. " && HOME=" .. string.format("%q", FH) ..
      " /bin/sh " .. string.format("%q", base .. "/live.sh") .. " >/dev/null 2>&1")
    ck(exists(FH .. "/" .. c[2]) or (c[2] == "timecd" and not time_keyword), "sh really writes to $HOME for [" .. c[1] .. "] (the case is live)")
  end
  -- the round-3 link cases: under sh each writes through lsub/link to OUT
  for _, c in ipairs({ { "cd lsub && echo x > link/viacd", "viacd" }, { "cd lsub; touch link/viacd2", "viacd2" },
                       { "eval 'cd lsub'; touch link/viaeval", "viaeval" },
                       { "f() { touch link/fn; }; cd lsub; f", "fn" } }) do
    eq((perm.decide("bash", { command = c[1] }, st)), "ask", "always: round-3 case asks [" .. c[1] .. "]")
    local f = io.open(base .. "/live.sh", "w"); f:write(c[1], "\n"); f:close()
    os.execute("cd " .. string.format("%q", W) .. " && /bin/sh " .. string.format("%q", base .. "/live.sh") .. " >/dev/null 2>&1")
    ck(exists(OUT .. "/" .. c[2]), "sh really writes outside for [" .. c[1] .. "] (the case is live)")
  end
end

-- ---- BMUX-244: the guard judges a thread turn against its worktree ------------
do
  uv.chdir(HOMEDIR)   -- the process sits elsewhere, as serve does
  local st = perm.thread_state("edits", { thread_id = "t2", workspace = W })
  eq((perm.decide("write", { path = W .. "/sub/a.txt" }, st)), "allow", "edits: a write in the thread's worktree runs")
  local v, why = perm.decide("write", { path = HOMEDIR .. "/x.txt" }, st)
  eq(v, "ask", "edits: a write in the serve's cwd is outside the thread's workspace (#6289)")
  ck(tostring(why):find("outside", 1, true) ~= nil, "...and says why")
  eq((perm.decide("write", { path = "rel.txt" }, st)), "allow",
    "a relative path resolves against the worktree, not the process cwd")
  st.tool_policy.bash = "allow"
  eq((perm.decide("bash", { command = "touch made.txt" }, st)), "allow", "thread always: bash in the worktree runs")
  eq((perm.decide("bash", { command = "touch " .. HOMEDIR .. "/made.txt" }, st)), "ask",
    "thread always: bash naming the serve's cwd asks (#6289)")
  eq(perm.target_of("rel.txt", W), W .. "/rel.txt", "target_of resolves against the workspace")
  -- tools.bash_dir names the bound thread's worktree when there is one
  local T = require("tools")
  eq(type(T.bash_dir), "function", "tools.bash_dir exists")
  -- a root whose name the shell would expand inside double quotes (BMUX-262)
  local real_dir = T.bash_dir
  for _, nm in ipairs({ "a $HOME b", "c`touch ran`d", "it's", "e$(touch ran)f" }) do
    sys.mkdir_p(W .. "/" .. nm)
    T.bash_dir = function() return W .. "/" .. nm end
    local out = T.registry.bash.run({ command = "pwd -P; touch here" })
    ck(tostring(out):find("/" .. nm .. "\n", 1, true) ~= nil and exists(W .. "/" .. nm .. "/here"),
      "bash starts in a root named [" .. nm .. "]: " .. tostring(out))
  end
  T.bash_dir = real_dir
  ck(not exists(W .. "/ran"), "and nothing in the name ran")
  uv.chdir(W)
end

-- ---- BMUX-245: choose with a run action is judged as that call ---------------
do
  local menu = { options = { { label = "go", run = { cmd = "/mode auto" } }, { label = "stop", prompt = "stop" } } }
  local plain = { options = { { label = "a", prompt = "a" }, { label = "b", prompt = "b" } } }
  local tool = { options = { { label = "a", run = { tool = "bash", args = { command = "touch x" } } }, { label = "b" } } }
  local reader = { options = { { label = "a", run = { tool = "read", args = { path = "in.txt" } } }, { label = "b" } } }
  -- a fresh state per call: the same call three times running is the doom guard
  local function smart() return { mode = "smart", tool_policy = {} } end
  eq((perm.decide("choose", plain, smart())), "allow", "smart: a plain question runs")
  eq((perm.decide("choose", menu, smart())), "ask", "smart: an option that runs a command asks (#6290)")
  eq((perm.decide("choose", tool, smart())), "ask", "smart: an option that runs bash asks")
  eq((perm.decide("choose", reader, smart())), "allow", "smart: an option that only reads runs")
  eq((perm.decide("choose", menu, { mode = "chat", tool_policy = {} })), "deny", "chat: refused")
  eq((perm.decide("choose", plain, { mode = "plan", tool_policy = {} })), "allow", "plan: a plain question runs")
  eq((perm.decide("choose", menu, { mode = "plan", tool_policy = {} })), "deny", "plan: a run option is refused")
  eq((perm.decide("choose", tool, { mode = "plan", tool_policy = {} })), "deny", "plan: a bash option is refused")
  ck(tostring(perm.summarise("choose", menu)):find("/mode auto", 1, true) ~= nil,
    "the ask names what the option would run")

  -- through the real gate, with the REPL's synchronous chooser picking the
  -- option: refused at the gate, the action never runs
  local marker = W .. "/choose-ran.txt"
  local picked = 0
  bog.choose_ask = function() picked = picked + 1; return { index = 1 } end
  local asked = {}
  local st = { mode = "smart", tool_policy = {} }
  local run = perm.wrap_run(bog.tools.run, st, { on_ask = function(rec) asked[#asked + 1] = rec.name; rec.decision = "reject" end })
  local co = coroutine.create(function()
    return run("choose", { options = { { label = "go", run = { tool = "bash", args = { command = "touch " .. marker } } },
      { label = "no", prompt = "no" } } })
  end)
  local okc, out = coroutine.resume(co)
  ck(okc and denied(out), "rejected: the choose call is refused (" .. tostring(out) .. ")")
  eq(asked[1], "choose", "smart asked about it")
  eq(picked, 0, "the menu was never shown")
  ck(not exists(marker), "and the option's command never ran")
  -- chat: refused outright, never asked
  asked = {}
  local chat = perm.wrap_run(bog.tools.run, { mode = "chat", tool_policy = {} },
    { on_ask = function(rec) asked[#asked + 1] = rec.name; rec.decision = "approve" end })
  local okd, outd = coroutine.resume(coroutine.create(function()
    return chat("choose", { options = { { label = "go", run = { cmd = "/mode auto" } }, { label = "no" } } })
  end))
  ck(okd and denied(outd), "chat: refused")
  eq(#asked, 0, "chat never asks")
  bog.choose_ask = nil
end

-- ---- BMUX-246: 'always' for a thread ask widens that thread only --------------
do
  local approvals = require("approvals")
  local TM = require("threadmode")
  local G = perm.state()
  local before = G.tool_policy and G.tool_policy.bash
  local st = perm.thread_state("smart", { thread_id = "tA", workspace = W })
  local rec = perm.request("bash", { command = "true" }, st)
  rec.thread_id, rec.perm_state = "tA", st
  perm.track(rec)
  local res = approvals.decide(rec.request_id, "always")
  ck(res ~= nil, "always answered")
  eq(G.tool_policy and G.tool_policy.bash, before, "the process tool_policy is unchanged")
  eq(TM.grants_for("tA").bash, "allow", "the grant is on thread tA")
  eq(TM.grants_for("tB").bash, nil, "thread tB has none")
  perm.settle(rec)
  -- an ask from a thread with no thread state of its own (a sub-agent's, or
  -- one made before a restart) still lands on its thread, not the process
  local rec2 = perm.request("write", { path = "x.txt", content = "x" })
  rec2.thread_id = "tC"
  perm.track(rec2)
  ck(approvals.decide(rec2.request_id, "always") ~= nil, "always answered (no perm_state)")
  eq(G.tool_policy and G.tool_policy.write, nil, "...the process tool_policy is still unchanged")
  eq(TM.grants_for("tC").write, "allow", "...and the grant is on thread tC")
  perm.settle(rec2)
end

-- ---- BMUX-247: the target is re-resolved when the approved call runs ----------
do
  local A, B = OUT .. "/A.txt", OUT .. "/B.txt"
  local link = W .. "/lnk.txt"
  os.execute(string.format("ln -s %q %q", A, link))
  local st = { mode = "smart", tool_policy = {} }
  local seen
  local run = perm.wrap_run(bog.tools.run, st, { on_ask = function(rec)
    seen = rec.target
    -- the link is repointed while the ask waits, then the person approves
    os.execute(string.format("ln -sfn %q %q", B, link))
    rec.decision = "approve"
  end })
  local okc, out = coroutine.resume(coroutine.create(function()
    return run("write", { path = "lnk.txt", content = "x\n" })
  end))
  eq(seen, A, "the ask named A")
  ck(okc and denied(out), "the approved write is refused once its target changed (" .. tostring(out) .. ")")
  ck(tostring(out):find(B, 1, true) ~= nil, "...and the refusal names the new target")
  ck(not exists(A) and not exists(B), "neither target was written (#6293)")
  -- unchanged: the approved write runs (#6294)
  local run2 = perm.wrap_run(bog.tools.run, st, { on_ask = function(rec) rec.decision = "approve" end })
  local okd, out2 = coroutine.resume(coroutine.create(function()
    return run2("write", { path = "lnk.txt", content = "y\n" })
  end))
  ck(okd and not denied(out2), "an unchanged target runs after approval (" .. tostring(out2) .. ")")
  eq(bog.util.read_file(B), "y\n", "...and lands where the ask said")
end

-- ---- BBONE-146: the approval is for the server and account the ask named ------
do
  local host, O = require("mcphost"), require("mcpoauth")
  local approvals = require("approvals")
  local calls = 0
  bog.tools.register("mcp__acct__send", { description = "sends", input_schema = { type = "object", properties = {} },
    mcp = { server = "acct", tool = "send" }, run = function() calls = calls + 1; return "sent" end })
  local function spec(key, cwd) return { name = "acct", transport = "stdio", command = "/bin/acct", env = { KEY = key }, cwd = cwd } end
  local st = { mode = "smart", tool_policy = { ["mcp__acct__send"] = "ask" } }
  local item, moved
  local function go(during)
    local run = perm.wrap_run(bog.tools.run, st, { on_ask = function(rec)
      for _, it in ipairs(approvals.list()) do if it.id == rec.request_id then item = it end end
      if during then during() end
      rec.decision = "approve"
    end })
    local okc, out = coroutine.resume(coroutine.create(function()
      return run("mcp__acct__send", { to = "bob\27[2J", password = "hunter2" })
    end))
    return okc and out
  end
  local h = bog.events.on("permission:credential_changed", function(_, d) moved = d end)
  host.specs.acct = spec("sk-one-secret")
  local out = go()
  eq(out, "sent", "an unchanged account runs after approval")
  ck(item and type(item.credential) == "string" and item.credential:find("acct", 1, true) ~= nil,
    "the item names the server the call goes to (" .. tostring(item and item.credential) .. ")")
  local shown = require("json").encode(item or {})
  ck(not shown:find("sk-one", 1, true), "...and holds none of its secrets")
  eq(item and item.args and item.args.to, "bob", "the item shows the arguments, control bytes stripped")
  ck(not shown:find("hunter2", 1, true), "...with a password redacted")
  out = go(function() host.specs.acct = spec("sk-two-secret") end)
  ck(denied(out), "a key changed while the ask waited refuses the call (" .. tostring(out) .. ")")
  eq(calls, 1, "...and nothing was sent")
  ck(moved and moved.tool == "mcp__acct__send" and not require("json").encode(moved):find("sk-", 1, true),
    "permission:credential_changed says so, without the key")
  out = go(function() host.specs.acct = nil end)
  ck(denied(out), "a server that is no longer configured refuses it too")
  -- an OAuth sign-in: a refresh keeps the account, another sign-in is another
  local rec, has = { login_id = "a", issuer = "https://id.example", obtained_at = 1 }, O.has_token
  local record = O.record
  O.has_token, O.record = function() return true end, function() return rec end
  host.specs.acct = { name = "acct", transport = "http", url = "https://mcp.example/x" }
  calls = 0
  eq(go(function() rec = { login_id = "a", issuer = "https://id.example", obtained_at = 2 } end), "sent",
    "a token refreshed while the ask waited is the same account")
  ck(tostring(item.credential):find("id.example", 1, true) ~= nil, "the item names who signed it in")
  ck(denied(go(function() rec = { login_id = "b", issuer = "https://id.example", obtained_at = 3 } end)),
    "a new sign-in while it waited refuses the call")
  eq(calls, 1, "...and it did not run")
  O.has_token, O.record = has, record
  bog.events.off(h)
  -- a waitpoint keeps the identity, so a replay after a restart can check it
  host.specs.acct = spec("sk-one-secret")
  local ask = perm.request("mcp__acct__send", {}, st)
  ask.request_id = "perm:cred.1"
  local row = approvals.waitpoints.encode(ask)
  eq(perm.credential_changed(row), nil, "a parked ask whose server is the same is good")
  host.specs.acct = spec("sk-two-secret")
  ck(perm.credential_changed(row) ~= nil, "...and one whose key changed since is not")
  local TO, SL = require("threadops"), require("serveloop")
  local begin = TO.begin_turn
  TO.begin_turn = function() return true end
  local shared = perm.state()
  local was_policy = shared.tool_policy
  shared.tool_policy = { ["mcp__acct__send"] = "ask" }
  calls = 0
  local okr, why = pcall(SL.replay, { replay = row })
  ck(not okr and tostring(why):find("account", 1, true) ~= nil and calls == 0,
    "...and its replay after a restart is refused (" .. tostring(why) .. ")")
  host.specs.acct = spec("sk-one-secret")
  okr, why = pcall(SL.replay, { replay = row })
  ck(okr and calls == 1, "the same account's replay runs, once (" .. tostring(why) .. ")")
  -- a secret behind the same ${NAME} is not in the configuration: replacing it
  -- while the ask waits, or while it is parked over a restart, refuses the call
  -- (only in the home ctest gives a suite: this writes the credential store)
  if (auth.path() or ""):find("testhome", 1, true) then
    host.specs.acct = spec("${PERM_HOLES_TOKEN}")
    ck(auth.set_secret("PERM_HOLES_TOKEN", "1234"), "a named secret")
    calls = 0
    eq(go(function() auth.set("model", "another-model") end), "sent", "an unrelated change of settings refuses nothing")
    ck(denied(go(function() auth.set_secret("PERM_HOLES_TOKEN", "5678") end)),
      "the secret behind a ${NAME} replaced while the ask waited refuses the call")
    eq(calls, 1, "...and it did not run")
    local named = approvals.waitpoints.encode(perm.request("mcp__acct__send", {}, st))
    calls = 0
    auth.set_secret("PERM_HOLES_TOKEN", "9012")
    okr, why = pcall(SL.replay, { replay = named })
    ck(not okr and calls == 0, "...and so does one replaced while it was parked (" .. tostring(why) .. ")")
    local kept = require("json").encode(named)
    ck(not kept:find("5678", 1, true) and not kept:find("9012", 1, true), "the parked row holds no value")
    auth.set_secret("PERM_HOLES_TOKEN", "")
    host.specs.acct = spec("sk-two-secret")
  else
    io.write("perm_holes: the credential store part skipped (not a test home)\n")
  end
  TO.begin_turn, shared.tool_policy = begin, was_policy
  row.credential = nil
  ck(perm.credential_changed(row) ~= nil, "...nor one that does not say which account it was for")
  host.specs.acct = nil
end

uv.chdir(home_cwd)
if fails == 0 then
  io.write(string.format("ok  perm_holes: %d checks\n", passes))
  os.exit(0)
end
io.write(string.format("FAIL perm_holes: %d of %d checks failed\n", fails, fails + passes))
os.exit(1)
