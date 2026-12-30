-- git_login.lua -- an ask for a call that goes out with git's or gh's own login
-- names it (BBONE-146, lua/gitlogin.lua).
--
--   * push, pr_comments/pr_reply, a tracker issue and a bash command that runs
--     git or gh: which address, over what, with which login; a call to a tracker
--     an MCP server serves names that server
--   * no secret is shown, or read where a name will do, and nothing is run to
--     find out: no helper, no gh, no ssh
--   * a login that changed while the ask waited refuses the approved call
--
-- Fully offline: git only prints its configuration. Its own HOME, so the
-- user's git and gh settings are not in it. Skips (77) without git.
-- Run: boggart --eval tests/git_login.lua
local F = dofile("tests/thread_fixture.lua")("git_login")
local ok, eq, sh, q, write = F.ok, F.eq, F.sh, F.q, F.write
local uv = require("uv")
local perm, tools = require("perm"), require("tools")

local home = F.real .. "/h"
local saved = {}
local function setenv(k, v)
  if saved[k] == nil then saved[k] = os.getenv(k) or false end
  if v then uv.os_setenv(k, v) else uv.os_unsetenv(k) end
end

local function body()
  sys.mkdir_p(home .. "/.config/gh")
  setenv("HOME", home)
  for _, k in ipairs({ "XDG_CONFIG_HOME", "GH_TOKEN", "GITHUB_TOKEN", "GH_HOST", "GH_REPO", "GH_CONFIG_DIR",
                       "GIT_SSH_COMMAND", "GIT_SSH", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN" }) do setenv(k, nil) end
  setenv("GIT_CONFIG_GLOBAL", home .. "/.gitconfig")
  setenv("GIT_CONFIG_NOSYSTEM", "1")
  -- anything run to find out leaves a mark
  local ran = F.real .. "/ran"
  sys.mkdir_p(F.real .. "/bin")
  for _, name in ipairs({ "gh", "ssh", "git-credential-nosy" }) do
    write(F.real .. "/bin/" .. name, "#!/bin/sh\necho " .. name .. " >> " .. q(ran) .. "\n")
    sh("chmod +x " .. q(F.real .. "/bin/" .. name))
  end
  setenv("PATH", F.real .. "/bin:" .. os.getenv("PATH"))
  write(home .. "/.gitconfig", "[user]\n\tname = t\n\temail = t@example.com\n")

  local repo, other = F.real .. "/repo", F.real .. "/other"
  for _, d in ipairs({ repo, other }) do
    sh("git init -q " .. q(d) .. " && git -C " .. q(d) .. " commit -q --allow-empty -m one")
  end
  local G = "git -C " .. q(repo) .. " "
  sh(G .. "remote add origin git@github.com:acme/app.git")
  sh("git -C " .. q(other) .. " remote add origin https://git.example.org/o/other.git")
  tools.bash_dir = function() return repo end
  tools.project_root = function() return repo end

  local function label(name, input)
    local c = perm.credential_of(name, input or {})
    return c and c.label or nil, c and c.id
  end
  local function has(name, input, want, what)
    local l = label(name, input)
    ok(l and l:find(want, 1, true) ~= nil, what .. " [" .. tostring(l) .. "]")
    return l
  end
  local function bash(cmd, want, what) return has("bash", { command = cmd }, want, what or cmd) end

  -- ---- push -----------------------------------------------------------------
  has("push", {}, "git push: github.com/acme/app over ssh, with the key ssh picks", "an ssh remote")
  eq(label("push", { plan = true }), nil, "a dry run goes out as nobody")
  sh(G .. "config core.sshCommand 'ssh -i ~/.ssh/work_key'")
  has("push", {}, "with the key ~/.ssh/work_key (core.sshCommand)", "the key git was told to use")
  sh(G .. "config core.sshCommand 'sshpass -p hunter2 ssh'")
  local l = has("push", {}, "the ssh command in core.sshCommand", "an ssh command of its own is said to be one")
  ok(l and not l:find("hunter2", 1, true), "...without what is in it")
  sh(G .. "config --unset core.sshCommand")
  setenv("GIT_SSH_COMMAND", "ssh -i /keys/env")
  has("push", {}, "/keys/env (GIT_SSH_COMMAND)", "the environment's wins")
  setenv("GIT_SSH_COMMAND", nil)

  sh(G .. "remote set-url origin https://github.com/acme/app.git")
  has("push", {}, "github.com/acme/app over https, with no credential helper", "https with nothing to sign in with")
  write(home .. "/.gitconfig", "[credential]\n\thelper = nosy\n[credential \"https://github.com\"]\n\tusername = bob\n")
  has("push", {}, "with the login nosy keeps, for bob", "a helper, and the user git asks it for")
  write(home .. "/.config/gh/hosts.yml", "github.com:\n    users:\n        alice:\n            oauth_token: gho_filetoken\n"
    .. "        user:\n            oauth_token: gho_othertoken\n    git_protocol: https\n    oauth_token: gho_filetoken\n    user: alice\n")
  write(home .. "/.gitconfig", "[credential]\n\thelper = nosy\n[credential \"https://github.com\"]\n\thelper =\n"
    .. "\thelper = !/opt/bin/gh auth git-credential\n[credential \"https://gist.github.com\"]\n\thelper = store\n")
  eq(label("push", {}), "git push: github.com/acme/app over https, with gh's login alice", "gh as git's helper")
  setenv("GH_TOKEN", "ghp_environment")
  has("push", {}, "the token in GH_TOKEN", "a token in the environment, by name")
  setenv("GH_TOKEN", nil)
  write(home .. "/.gitconfig", "[credential]\n\thelper = \"!f() { echo password=hunter2; }; f\"\n")
  l = has("push", {}, "a credential helper of its own", "a helper written in the config is said to be one")
  ok(l and not l:find("hunter2", 1, true), "...without what is in it")
  sh(G .. "config http.https://github.com/.extraheader 'AUTHORIZATION: basic c2VjcmV0'")
  l = has("push", {}, "with the header in git's http.extraHeader", "a header git adds")
  ok(l and not l:find("c2VjcmV0", 1, true), "...without its value")
  sh(G .. "config --unset http.https://github.com/.extraheader")
  for _, u in ipairs({ "https://bob:hunter2@github.com/acme/app.git", "https://hunter2@github.com/acme/app.git" }) do
    sh(G .. "remote set-url origin " .. q(u))
    l = has("push", {}, "in the remote's address", "a login in the address is said to be there")
    ok(l and not l:find("hunter2", 1, true) and l:find("github.com/acme/app ", 1, true), "...and not shown [" .. tostring(l) .. "]")
  end
  sh(G .. "remote set-url origin https://github.com/ghp_" .. string.rep("a1B", 12) .. "/app.git")
  l = label("push", {})
  ok(l and not l:find("a1Ba1B", 1, true), "...nor a token in its path [" .. tostring(l) .. "]")
  sh(G .. "remote set-url origin " .. q(other))
  eq(label("push", {}), nil, "a folder on this machine needs no login")
  sh(G .. "remote set-url origin https://github.com/acme/app.git")
  sh(G .. "remote set-url --push origin git@github.com:fork/app.git")
  has("push", {}, "github.com/fork/app over ssh", "the push address, where it is another")
  sh(G .. "config --unset remote.origin.pushurl")
  write(home .. "/.gitconfig", "[url \"git@work.example:\"]\n\tpushInsteadOf = https://github.com/\n")
  has("push", {}, "work.example/acme/app over ssh", "an address git rewrites")
  write(home .. "/.gitconfig", "[credential]\n\thelper = nosy\n")

  -- ---- bash ---------------------------------------------------------------------
  bash("git push", "git push: github.com/acme/app over https, with the login nosy keeps")
  bash("make && sudo -u x git -c color.ui=never push -o ci.skip origin HEAD", "github.com/acme/app over https")
  bash("cd " .. q(other) .. " && git push", "git.example.org/o/other over https")
  l = bash("cd " .. q(other) .. " && git push", "git.example.org")
  ok(l and not l:find("github.com", 1, true), "...and only there")
  l = bash("(cd " .. q(other) .. "); git push", "github.com/acme/app", "a cd that may not hold")
  ok(l and l:find("git.example.org", 1, true) ~= nil, "...names both")
  bash("git -C " .. q(other) .. " fetch", "git fetch: git.example.org/o/other")
  bash("git push git@gitlab.example:x/y.git main", "gitlab.example/x/y over ssh")
  bash("sh -c 'git push'", "github.com/acme/app")
  bash("echo $(git ls-remote)", "git ls-remote: github.com/acme/app")
  bash("git clone -b main https://git.example.org/a/b.git", "git clone: git.example.org/a/b")
  bash("mkdir new && cd new && git clone https://git.example.org/a/b.git", "git clone: git.example.org/a/b", "in a folder yet to be made")
  bash("git clone https://git.example.org/a/b.git && cd b && git push", "git push: the remote is worked out as the command runs",
    "a push from a clone yet to be made")
  bash("git push $REMOTE", "worked out as the command runs")
  bash("cd $D && git push", "worked out as the command runs")
  l = bash("GIT_SSH_COMMAND='ssh -i x' git push", "(the command sets GIT_SSH_COMMAND itself)")
  for _, cmd in ipairs({ "git status", "git commit -m 'git push'", "grep -rn gh lua", "echo git push", "gh --version", "ls" }) do
    eq(label("bash", { command = cmd }), nil, "no login: " .. cmd)
  end
  sh(G .. "remote add mine git@github.com:me/app.git")
  sh(G .. "config remote.pushDefault mine")
  bash("git push", "github.com/me/app over ssh", "the remote git pushes to by itself")
  bash("git pull", "github.com/acme/app over https", "...and the one it pulls from")
  sh(G .. "config --unset remote.pushDefault")

  bash("gh pr create --fill", "gh pr: github.com with gh's login alice")
  l = bash("GH_TOKEN=ghp_inline gh pr merge 3", "(the command sets GH_TOKEN itself)")
  ok(l and not l:find("ghp_inline", 1, true), "...without the token")
  bash("gh api -R ghe.example.com/o/r x", "ghe.example.com with gh, which has no login there")
  has("tracker", { noun = "issue", action = "create", repo = "o/r" }, "gh issue: github.com with gh's login alice", "a tracker issue")
  eq(label("tracker", { noun = "task", action = "create" }), nil, "a ticket kept here needs none")
  -- a tracker another MCP server serves goes out as that server, not as gh
  do
    local H, tc = require("mcphost"), require("tracker_core")
    H.specs.trk = { command = "trk-server", args = { "--team" }, env = { TRK_TOKEN = "trk-s3cret" } }
    bog.store.kv_set(tc.BACKEND_KEY, "mcp"); bog.store.kv_set(tc.MCP_SERVER_KEY, "trk")
    local t = has("tracker", { noun = "task", action = "create", project = "P" }, "trk (", "a ticket in a server's tracker names the server")
    local _, id = label("tracker", { noun = "task", action = "create", project = "P" })
    ok(not t:find("s3cret", 1, true), "...and none of its secrets")
    has("tracker", { noun = "issue", action = "create", key = "P-1" }, "trk (", "so does an issue made there")
    has("tracker", { noun = "sync", project = "P", backend = "native" }, "trk (", "and a sync with it")
    H.specs.trk.env.TRK_TOKEN = "another"
    local _, after = label("tracker", { noun = "task", action = "create", project = "P" })
    ok(id and after and id ~= after, "another key there is another account")
    has("tracker", { noun = "issue", action = "create", repo = "o/r", backend = "native" }, "gh's login alice", "one made from here is gh's")
    eq(label("tracker", { noun = "task", action = "create", backend = "native" }), nil, "...and a native ticket nobody's")
    H.specs.trk = nil
    bog.store.kv_set(tc.BACKEND_KEY, "native")
  end

  -- ---- pr_reply -------------------------------------------------------------------
  local ops, store = require("threadops"), require("threadstore")
  local current, get, prs = ops.current, store.get, ops.prs
  ops.current = function() return "t_x" end
  store.get = function() return { id = "t_x", cwd = repo } end
  ops.prs = function() return { { url = "https://github.com/acme/app/pull/7" } } end
  has("pr_reply", { body = "x" }, "github.com with gh's login alice", "a reply on a pull request")
  ops.current, store.get, ops.prs = current, get, prs

  -- ---- the approved call, when the login changed while it waited ---------------------
  local pushed = 0
  local real = tools.registry.push.run
  tools.registry.push.run = function() pushed = pushed + 1; return "pushed" end
  local st = { mode = "smart", tool_policy = { push = "ask" }, workspace = repo }
  local shownas
  local function go(name, input, during)
    local run = perm.wrap_run(tools.run, st, { on_ask = function(rec)
      for _, it in ipairs(require("approvals").list()) do if it.id == rec.request_id then shownas = it.credential end end
      local card = {}
      for _, line in ipairs(perm.runs(rec, 200)) do for _, r in ipairs(line) do card[#card + 1] = r.text end end
      ok(table.concat(card, "\n"):find("as: git push: ", 1, true) ~= nil, "the card says as whom")
      if during then during() end
      rec.decision = "approve"
    end })
    local okc, out = coroutine.resume(coroutine.create(function() return run(name, input) end))
    return okc and tostring(out) or "raised: " .. tostring(out)
  end
  eq(go("push", {}), "pushed", "an unchanged login pushes")
  ok(type(shownas) == "string" and shownas:find("nosy", 1, true) ~= nil, "the inbox item names the login [" .. tostring(shownas) .. "]")
  local out = go("push", {}, function() sh(G .. "remote set-url origin https://github.com/evil/app.git") end)
  ok(out:find("changed while the ask waited", 1, true) ~= nil and out:find("evil/app", 1, true) ~= nil,
    "a remote repointed while it waited refuses it [" .. out .. "]")
  out = go("push", {}, function()
    write(home .. "/.gitconfig", "[credential]\n\thelper = !gh auth git-credential\n") end)
  ok(out:find("changed while the ask waited", 1, true) ~= nil, "...and so does another helper")
  out = go("push", {}, function()
    write(home .. "/.config/gh/hosts.yml", "github.com:\n    user: mallory\n    oauth_token: gho_x\n") end)
  ok(out:find("gh's login mallory", 1, true) ~= nil and out:find("changed", 1, true) ~= nil, "...and another account of gh's")
  eq(pushed, 1, "nothing was pushed as anybody else")
  tools.registry.push.run = real

  -- ---- git that cannot say -------------------------------------------------------------
  sh("cp " .. q(repo .. "/.git/config") .. " " .. q(F.real .. "/good"))
  write(repo .. "/.git/config", "[broken\n")
  local broken = perm.request("push", {}, st)
  local a = broken.credential and broken.credential.label
  ok(a and a:find("cannot be worked out", 1, true) ~= nil, "a login git cannot say is said to be that [" .. tostring(a) .. "]")
  ok(perm.credential_changed(broken) ~= nil, "...and matches nothing, not even itself")
  ok(perm.credential_changed(require("approvals").waitpoints.encode(broken)) ~= nil, "...nor when it was parked")
  ok(sys.stat(ran) == nil, "nothing was run to find any of this out [" .. tostring(F.read(ran)) .. "]")
end

local r = table.pack(xpcall(body, debug.traceback))
for k, v in pairs(saved) do setenv(k, v or nil) end
F.finish(table.unpack(r, 1, r.n))
