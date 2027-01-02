-- gitplant.lua -- a repository's config, attributes and hooks name programs,
-- and an agent in a sandbox can write all of them. The git boggart runs by
-- itself in that directory (the sidebar's and Fleet's watch, a turn's status,
-- a thread's dirty count, checkpoints) must not start one: it would run
-- outside the sandbox. Every program planted here writes its name to a log.
-- A plain git status and commit come first, to show the plants are live.
-- Exits 77 when git or a POSIX shell is not there.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n) ok(a == b, n .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end
local uv = require("uv")
if package.config:sub(1, 1) ~= "/" or select(2, git.run(".", { "--version" })) ~= 0 then
  io.write("gitplant: skipped (needs git and a POSIX shell)\n")
  os.exit(77)
end
bog.store.open()

local root = string.format("%s/gitplant-%d-%d", uv.fs_realpath(sys.tmpdir()), sys.pid(), os.time())
local repo, sub, log = root .. "/repo", root .. "/repo/sub", root .. "/log"
assert(sys.mkdir_p(repo))
local function write(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
-- the set-up uses the shell's git, so nothing under test has a part in it
local function sh(cmd)
  local f = assert(io.popen("exec 2>&1; cd '" .. repo .. "' && " .. cmd)); local out = f:read("a")
  if not f:close() then error(cmd .. ": " .. out) end
  return out
end
local ID = "-c user.name=t -c user.email=t@t -c commit.gpgsign=false -c protocol.file.allow=always "
local function ran()
  local f = io.open(log, "rb"); if not f then return "" end
  local seen, names = {}, {}
  for l in f:lines() do if not seen[l] then seen[l] = true; names[#names + 1] = l end end
  f:close(); table.sort(names)
  return table.concat(names, " ")
end
local function forget() os.remove(log) end
local function script(name, body)
  local p = root .. "/" .. name
  write(p, "#!/bin/sh\necho " .. name .. " >> '" .. log .. "'\n" .. (body or "cat") .. "\n")
  sys.chmod(p, 493)
  return p
end

sh("git init -q . && git init -q '" .. root .. "/lib'")
write(root .. "/lib/lib.txt", "lib\n")
sh("cd '" .. root .. "/lib' && git add . && git " .. ID .. "commit -qm lib")
write(repo .. "/a.txt", "one\n"); write(repo .. "/b.bin", "one\n")
write(repo .. "/.gitattributes", "*.txt filter=plant diff=plant\n*.bin filter=proc\n")
sh("git " .. ID .. "submodule --quiet add '" .. root .. "/lib' sub && git add . && git " .. ID .. "commit -qm first")

-- the plants
local fsm = script("fsmonitor", "exit 1")
sh("git config core.fsmonitor '" .. fsm .. "'")
sh("git config filter.plant.clean '" .. script("clean") .. "' && git config filter.plant.smudge '" .. script("smudge")
  .. "' && git config filter.plant.required true")
sh("git config filter.proc.process '" .. script("process", "exit 1") .. "'")
sh("git config diff.external '" .. script("extdiff") .. "' && git config diff.plant.textconv '" .. script("textconv", 'cat "$1"')
  .. "' && git config diff.plant.command '" .. script("diffcmd") .. "'")
assert(sys.mkdir_p(root .. "/hooks"))
for _, h in ipairs({ "post-index-change", "reference-transaction" }) do
  os.rename(script(h, "exit 0"), root .. "/hooks/" .. h)
end
sh("git config core.hooksPath '" .. root .. "/hooks'")
sh("cd sub && git config core.fsmonitor '" .. script("sub-fsmonitor", "exit 1")
  .. "' && git config filter.plant.clean '" .. script("sub-clean") .. "' && echo '*.txt filter=plant' > .gitattributes")
local function edit()
  forget()
  write(repo .. "/a.txt", "one\ntwo\n" .. tostring(uv.hrtime()) .. "\n")
  write(repo .. "/b.bin", "one\ntwo\n"); write(sub .. "/lib.txt", "lab\n")
end

-- ---- the plants are live -------------------------------------------------------------
edit()
sh("git status --porcelain; git diff; git update-ref refs/x HEAD; git update-ref -d refs/x")
local live = " " .. ran() .. " "
for _, n in ipairs({ "fsmonitor", "clean", "process", "sub-fsmonitor", "sub-clean", "reference-transaction" }) do
  ok(live:find(" " .. n .. " ", 1, true), "plain git runs the planted " .. n .. " (ran:" .. live .. ")")
end

-- ---- reads ---------------------------------------------------------------------------
local function watched(wrap)
  local w = require("gitwatch").new{ poll_ms = 0, watch = function() end }
  local t = uv.new_timer(); uv.timer_start(t, 5, 5, function() end)
  local deadline, s = uv.now() + 60000, nil
  repeat s = w:get(repo, wrap); if s == nil then uv.run("once") end until s ~= nil or uv.now() > deadline
  uv.close(t); w:close()
  return s or {}
end
edit()
local s
for _ = 1, 5 do s = watched(); if s.files then break end end -- a busy machine can time its git out
eq(ran(), "", "the git watch starts nothing")
ok(s.dirty and s.files == 2 and s.added >= 2, "and still counts the changes (" .. tostring(s.files) .. " files, +" .. tostring(s.added) .. ")")

local jail = require("jail")
local prof = jail.backend() and jail.policy({ mode = "read-only", network = "deny" }, repo)
if prof and select(2, git.read(repo, { "rev-parse", "HEAD" }, { wrap = jail.argv(prof, {}) })) == 0 then
  edit()
  s = watched(jail.argv(prof, {}))
  eq(ran(), "", "nor does it in a jail")
  ok(s.dirty and s.files == 2, "and the jailed read counts the changes (" .. tostring(s.files) .. " files)")
  -- which is how Fleet reads a sandboxed agent's directory
  local host = require("bmux.agents").new({}, { clients = function() return 0 end, close_streams = function() end }, "h")
  local wrap = {}
  host.git = { get = function(_, _, w) wrap[#wrap + 1] = w or false end }
  host.sessions.boxed = { sandbox = { mode = "workspace-write" } }
  host.sessions.codex = { structured = {} }
  host.sessions.open = { sandbox = { mode = "off" } }
  for _, id in ipairs({ "boxed", "codex", "open" }) do host:_git({ id = id, cwd = repo, state = "alive" }) end
  ok(wrap[1] and wrap[1][2] == "jail" and wrap[2] and wrap[2][2] == "jail", "Fleet reads a sandboxed agent's directory in a jail")
  eq(wrap[3], false, "and any other as it is")
  host.git, host.sessions = nil, {}
  host:close()   -- or its clock goes on in the rest of this file
  -- it is the jail that git runs in, whatever it would run: a write is refused
  local out, code = git.read(repo, { "-c", "alias.w=!touch '" .. root .. "/escaped'", "w" }, { wrap = jail.argv(prof, {}) })
  ok(code ~= 0 and not sys.stat(root .. "/escaped"), "what git starts there cannot write (" .. tostring(out) .. ")")
else
  io.write("gitplant: no jail here, jailed read skipped\n")
end

edit()
local st = require("turnevents").git_status(repo)
eq(ran(), "", "a turn's status starts nothing")
ok(st and st["a.txt"] == " M" and st["b.bin"] == " M", "and lists the changes")
edit()
eq(require("threadstore").dirty_files(repo), 2, "a thread's dirty count")
eq(ran(), "", "starts nothing")
edit()
local out, code = git.read(repo, { "diff" })
ok(code == 0 and out:find("+two", 1, true), "a patch is git's own")
eq(ran(), "", "a patch starts nothing")
git.read(repo, { "log", "-p", "-1" }); git.read(repo, { "-C", repo, "show" })
eq(ran(), "", "nor does a log or a show of one")

-- a missing object is not fetched: the remote names a program too
sh("git config extensions.partialClone evil && git config remote.evil.promisor true && git config protocol.ext.allow always"
  .. " && git config remote.evil.url \"ext::" .. script("fetch", "exit 1") .. "\" && git config core.repositoryformatversion 1")
local blob = sh("git rev-parse HEAD:a.txt"):gsub("%s+$", "")
os.rename(repo .. "/.git/objects/" .. blob:sub(1, 2) .. "/" .. blob:sub(3), root .. "/taken")
forget()
sh("git cat-file -p " .. blob .. " || true")
ok(ran():find("fetch", 1, true), "plain git runs the planted remote (ran: " .. ran() .. ")")
edit()
git.read(repo, { "diff", "--numstat", "HEAD" })
eq(ran(), "", "a read does not fetch")
os.rename(root .. "/taken", repo .. "/.git/objects/" .. blob:sub(1, 2) .. "/" .. blob:sub(3))

-- a name that cannot be overridden with -c fails the read, and runs nothing
sh("git config 'filter.x=y.clean' '" .. script("oddname") .. "'")
write(repo .. "/.gitattributes", "*.txt filter=x=y\n")
edit()
out, code = git.read(repo, { "status" })
ok(code ~= 0 and out:find("name with =", 1, true), "a filter named x=y is refused (" .. tostring(out) .. ")")
eq(ran(), "", "and does not run")
sh("git config --remove-section 'filter.x=y'")

-- ---- checkpoints ---------------------------------------------------------------------
-- No hook and no fsmonitor. A clean filter still runs: what a checkpoint
-- stores has to be what git would store.
write(repo .. "/.gitattributes", ""); write(sub .. "/.gitattributes", "")
edit()
local cp, why = git.checkpoint(repo, "refs/boggart/t/one")
ok(cp, "a checkpoint is made: " .. tostring(why))
ok(git.restore(repo, cp), "and restored")
ok(git.diff(repo, "HEAD"), "and compared")
edit()
ok(require("gitdiff").snapshot(repo), "a snapshot by child processes")
eq(ran(), "", "none of them runs a hook or an fsmonitor")
git.run(repo, { "update-ref", "refs/x", "HEAD" })
eq(ran(), "reference-transaction", "git.run is a person's git: their hooks run, the fsmonitor does not")

-- ---- the user's own filter -------------------------------------------------------------
-- One from the global config is theirs and is used, whatever the repository
-- says under the same name.
uv.os_setenv("GIT_CONFIG_GLOBAL", root .. "/global")
write(root .. "/global", "[filter \"plant\"]\n\tclean = tr A-Z a-z\n")
write(repo .. "/.gitattributes", "*.txt filter=plant\n")
sh("git config --unset filter.plant.clean; git config --unset filter.plant.smudge; git config --unset filter.plant.required; true")
write(repo .. "/a.txt", "ONE\n")
eq((git.read(repo, { "status", "--porcelain", "a.txt" })), "", "a global clean filter still applies")
sh("git config filter.plant.clean '" .. root .. "/clean'")
forget()
write(repo .. "/a.txt", "ONE\n")
eq((git.read(repo, { "status", "--porcelain", "a.txt" })), "", "and beats the repository's filter of the same name")
eq(ran(), "", "which does not run")


-- a git that cannot say where a setting came from: every filter is overridden
local real = sh("command -v git"):gsub("%s+$", "")
assert(sys.mkdir_p(root .. "/bin"))
write(root .. "/bin/git", '#!/bin/sh\ncase " $* " in *" --show-scope "*) echo usage; exit 129;; esac\nexec "' .. real .. '" "$@"\n')
sys.chmod(root .. "/bin/git", 493)
uv.os_setenv("PATH", root .. "/bin:" .. os.getenv("PATH"))
edit()
out, code = git.read(repo, { "status", "--porcelain", "a.txt" })
ok(code == 0 and out:find("a.txt", 1, true), "an old git still reads (" .. tostring(out) .. ")")
eq(ran(), "", "and starts nothing")

io.write(string.format("gitplant: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
