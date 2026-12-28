-- tests/agent_root_git.lua -- the git tools work in the calling agent's root.
--
-- Two agents run in one process, each with a working directory of its own
-- (thread rec.workdir). git_diff, checkpoint, history, restore and worktree
-- used to run in ".", the process's directory, so either agent saw (and could
-- restore) somebody else's tree. Here A and B each change their own checkout
-- while the process sits in a third one with a change of its own.
--
-- Fully offline: model calls go through a scripted transport.
-- Run: boggart --eval tests/agent_root_git.lua
local uv = require("uv")
local F = dofile("tests/agent_root_fixture.lua")("agent_root_git")
local ck, write, read = F.ck, F.write, F.read

for _, n in ipairs({ "A", "B", "P" }) do
  write(F[n] .. "/base.txt", "base\n")
  for _, a in ipairs({ { "init", "-q" }, { "add", "base.txt" },
      { "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
        "commit", "-q", "-m", "base" } }) do
    local out, code = git.run(F[n], a)
    assert(code == 0, tostring(out))
  end
  write(F[n] .. "/only_" .. n .. ".txt", "from " .. n .. "\n")
end
uv.chdir(F.P)

local function calls(n)
  return { { "git_diff", {} }, { "checkpoint", { label = "cp_" .. n } },
    { "write", { path = "later_" .. n .. ".txt", content = "later\n" } },
    { "restore", { sha = "refs/boggart/checkpoints/cp_" .. n } },
    { "worktree", { op = "add", path = "wt_" .. n, detach = true } }, { "worktree", { op = "list" } },
    { "history", {} } }
end
local out = F.run({ A = calls("A"), B = calls("B") })

for n, other in pairs({ A = "B", B = "A" }) do
  local r = out[n]
  ck(#r == 7, n .. " got every result (" .. #r .. ")")
  ck(r[1]:find("only_" .. n, 1, true), n .. "'s git_diff shows its own change: " .. r[1]:sub(1, 200))
  ck(not r[1]:find("only_" .. other, 1, true) and not r[1]:find("only_P", 1, true), n .. "'s git_diff shows nobody else's")
  ck(r[2]:find("^checkpoint"), n .. "'s checkpoint: " .. r[2])
  local _, code = git.run(F[n], { "rev-parse", "--verify", "-q", "refs/boggart/checkpoints/cp_" .. n })
  ck(code == 0, n .. "'s checkpoint is a ref in its own repository")
  ck(r[4]:find("^restored"), n .. "'s restore: " .. r[4])
  ck(sys.stat(F[n] .. "/later_" .. n .. ".txt") == nil, n .. "'s restore undid its own later write")
  ck(sys.stat(F[n] .. "/wt_" .. n) == "dir", n .. "'s worktree path is taken from its root: " .. r[5])
  ck(r[6]:find("wt_" .. n, 1, true) and not r[6]:find("wt_" .. other, 1, true), n .. "'s worktree list is its own repository's")
  ck(r[7]:find("cp_" .. n, 1, true) or r[7]:find("only_" .. n, 1, true), n .. "'s history is its own: " .. r[7])
  ck(not r[7]:find("only_" .. other, 1, true), n .. "'s history shows nobody else's")
end
ck(git.run(F.P, { "for-each-ref", "refs/boggart/" }) == "", "the process's own repository got no refs")
ck(read(F.P .. "/only_P.txt") == "from P\n", "and its tree is untouched")

-- no root set: the tools work in the process's directory, as before
local d = require("gittools").tools.git_diff.run({})
ck(d:find("only_P", 1, true) and not d:find("only_A", 1, true), "with no agent root git_diff is the process's directory")

F.finish()
