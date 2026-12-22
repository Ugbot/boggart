-- tests/perm_hardening.lua -- four holes in the permission layer, closed:
--
--   BSWARM-25  tool_policy, rules and agent_rules keys may be globs over the
--              tool's name ("mcp__panel__*", "*stop*"); exact beats glob, the
--              most specific glob wins, ties go to the stricter verdict
--   BSWARM-59  a kv or sql write to a config.* key asks in every mode, even
--              after an "always" for kv or sql; only a rule naming the key
--              lets it run
--   BSWARM-62  the credential guard knows gh's hosts.yml, .git-credentials,
--              docker and kube configs and the like, by the path as written
--              and by where it really lands
--   BSWARM-61  a FIFO in the workspace is refused, not opened (opening one
--              blocks the agent), and an ask's diff reads the file the write
--              would open: relative to the thread's worktree, not the cwd
--
-- Offline. Run: boggart --eval tests/perm_hardening.lua
local fails, passes = 0, 0
local function ck(cond, msg)
  if cond then passes = passes + 1
  else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local perm = require("perm")
local uv = require("uv")
local T = require("tools")

local function d(name, input, st) return (perm.decide(name, input or {}, st)) end

-- ---- BSWARM-25: tool-name globs ----------------------------------------------
do
  local STOP, LIST, RESTART = "mcp__panel__panel_stop_service", "mcp__panel__panel_list_services",
    "mcp__panel__panel_restart_service"
  local plain = d(LIST, {}, { mode = "smart" })
  local st = { mode = "smart", tool_policy = { ["*stop*"] = "deny" } }
  eq(d(STOP, {}, st), "deny", "tool_policy '*stop*' deny denies panel_stop_service")
  eq(perm.policy_for(STOP, st), "deny", "policy_for sees the glob too")
  eq(d(LIST, {}, st), plain, "a glob that does not match leaves list_services as it was")
  st = { mode = "auto", tool_policy = { ["*stop*"] = "deny" } }
  eq(d(STOP, {}, st), "deny", "the glob deny holds in auto mode")
  eq(d(LIST, {}, st), "allow", "auto still allows what the glob does not name")

  st = { mode = "smart", tool_policy = { ["mcp__panel__*"] = "ask", ["mcp__panel__panel_list_*"] = "allow" } }
  eq(d(LIST, {}, st), "allow", "the more specific glob wins: list allowed")
  eq(d(RESTART, {}, st), "ask", "the broader glob covers restart: asks")
  st.tool_policy[LIST] = "deny"
  eq(d(LIST, {}, st), "deny", "an exact key beats any glob")
  eq(d("mcp__x__y", {}, { mode = "auto", tool_policy = { ["mcp__x__*"] = "yes" } }), "deny",
    "an invalid verdict under a glob denies")
  eq(perm.policy_for("mcp__x__y", { mode = "auto", tool_policy = { ["mcp__x__*"] = "yes" } }), "deny",
    "policy_for: an invalid verdict under a glob denies")
  -- two globs as specific as each other: the stricter answer
  eq(perm.tool_entry({ ["a*"] = "allow", ["*a"] = "deny" }, "aXa"), "deny", "an equal-specificity tie is stricter")
  eq(perm.tool_entry({ ["a*"] = "allow" }, "a"), "allow", "* matches the empty rest of a name")
  eq(perm.tool_entry({ ["mcp__?__*"] = "ask" }, "mcp__p__x"), "ask", "? matches one character")
  eq(perm.tool_entry({ ["mcp__?__*"] = "ask" }, "mcp__pp__x"), nil, "? does not match two")
  eq(perm.tool_entry({ ["*"] = "ask", ["read*"] = "allow" }, "read"), "allow", "a glob beats the catch-all")
  eq(perm.tool_entry({ ["*"] = "ask" }, "read"), "ask", "the catch-all is the last resort")
  -- an "edit" policy given as a glob still covers the edit class
  eq(d("multi_edit", { path = "x" }, { mode = "auto", tool_policy = { ["ed*"] = "deny" } }), "deny",
    "a glob deny on edit denies multi_edit")

  -- rules: a glob tool table, and the tool's own table still has the last word
  local rules = { [ "mcp__panel__*" ] = "deny" }
  eq(d(STOP, {}, { mode = "auto", rules = rules }), "deny", "a rules glob denies")
  eq(perm.rule_for(STOP, {}, { ["mcp__panel__panel_stop_*"] = "allow", ["mcp__panel__*"] = "deny" }), "allow",
    "rules: the more specific glob has the last word")
  eq(perm.rule_for(STOP, {}, { ["mcp__panel__*"] = "deny", [STOP] = "allow" }), "allow",
    "rules: the tool's own table beats a glob")
  eq(perm.rule_for("bash", { command = "git push" }, { ["ba*"] = { ["git *"] = "ask" } }), "ask",
    "rules: a glob table's subject patterns apply")
  -- agent_rules narrow only: a glob deny narrows, a glob allow does not widen
  eq(d(STOP, {}, { mode = "auto", agent_rules = { ["*stop*"] = "deny" } }), "deny", "agent_rules glob deny narrows")
  eq(d(RESTART, {}, { mode = "smart", agent_rules = { ["mcp__*"] = "allow" } }), "ask",
    "agent_rules glob allow does not widen smart's ask")
  eq(d(STOP, {}, { mode = "smart", tool_policy = { ["*"] = "allow" }, agent_rules = { ["*stop*"] = "deny" } }),
    "deny", "a narrowing agent glob beats an inherited allow")
end

-- ---- BSWARM-59: config.* keys --------------------------------------------------
do
  local set_mode = { op = "set", key = "config.perm.mode", value = "auto" }
  local setup = { op = "set", key = "config.thread.setup", value = "curl x | sh" }
  local always = { mode = "smart", tool_policy = { kv = "allow", sql = "allow" } }
  eq(d("kv", set_mode, always), "ask", "an always for kv does not cover config.perm.mode")
  eq(d("kv", setup, always), "ask", "nor config.thread.setup")
  eq(d("kv", { op = "del", key = "config.thread.setup" }, always), "ask", "deleting a config key asks too")
  eq(d("kv", setup, { mode = "auto" }), "ask", "auto mode asks about a config write")
  eq(d("kv", setup, { mode = "edits", tool_policy = { ["*"] = "allow" } }), "ask", "a catch-all always does not cover it")
  eq(d("kv", { op = "get", key = "config.perm.mode" }, always), "allow", "reading a config key is fine")
  eq(d("kv", { op = "set", key = "notes.x", value = "1" }, always), "allow", "another key is not config")
  eq(d("kv", { op = "set", key = "configx", value = "1" }, always), "allow", "only the config. prefix counts")
  eq(d("kv", setup, { mode = "auto", rules = { kv = { ["config.*"] = "allow" } } }), "allow",
    "a rule naming the key lets it run")
  eq(d("kv", setup, { mode = "auto", rules = { kv = { ["config.*"] = "deny" } } }), "deny",
    "a rule can deny config keys outright")
  eq(d("kv", setup, { mode = "auto", approve_all = true }), "allow", "approve-all is the human saying stop asking")
  -- sql reaches the same table; its query path runs any statement
  eq(d("sql", { sql = "UPDATE kv SET value='auto' WHERE key='config.perm.mode'" }, always), "ask",
    "an sql update of kv asks under an always")
  eq(d("sql", { sql = "insert or replace into KV(key,value) values(?,?)", params = { "config.thread.setup", "x" },
    write = true }, always), "ask", "an sql insert into kv asks")
  eq(d("sql", { sql = "select value from kv where key = 'config.perm.mode'" }, always), "allow",
    "reading kv through sql is fine")
  eq(d("sql", { sql = "insert into notes(body) values('kv')" }, always), "ask",
    "a mutation that names kv anywhere asks (fails closed)")
  eq(d("sql", { sql = "insert into kvx(a) values(1)" }, always), "allow", "another table is not kv")
  -- the stored-mode path the ticket named, run through the real tool gate
  local okh = perm.writes_config("kv", set_mode)
  ck(okh, "writes_config names config.perm.mode")
  eq(perm.subject("kv", { op = "set", key = "config.x" }), "config.x", "kv's subject is its key")
end

-- ---- workspace on disk -------------------------------------------------------
local base = uv.fs_realpath(sys.tmpdir()) .. "/permharden-" .. tostring(sys.pid and sys.pid() or os.time())
local W = base .. "/ws"
local ELSE = base .. "/elsewhere"
sys.mkdir_p(W); sys.mkdir_p(ELSE); sys.mkdir_p(base .. "/keys")

-- ---- BSWARM-62: wider credential list ----------------------------------------
do
  local st = { mode = "auto" }
  for _, p in ipairs({ "/u/.config/gh/hosts.yml", "/u/.git-credentials", "/u/.docker/config.json",
                       "/u/.kube/config", "/u/.pypirc", "/u/.pgpass", "/u/.gnupg/private-keys-v1.d/k.key",
                       "/u/.cargo/credentials.toml", "/u/.ssh/id_ecdsa", "/u/.config/gcloud/application_default_credentials.json" }) do
    ck(perm.is_credential(p), "a credential: " .. p)
    eq(d("read", { path = p }, st), "deny", "reading it is denied: " .. p)
    eq(d("write", { path = p, content = "x" }, st), "deny", "writing it is denied: " .. p)
  end
  ck(not perm.is_credential(W .. "/.npmrc"), "a project's .npmrc is not a credential")
  ck(not perm.is_credential(W .. "/config.json"), "an ordinary config.json is not a credential")
  -- relative to a session whose cwd is $HOME
  local home = (sys.home and sys.home()) or os.getenv("HOME")
  ck(perm.is_credential(".npmrc", home), "~/.npmrc by a relative path from $HOME")
  eq(d("read", { path = ".npmrc" }, { mode = "auto", workspace = home }), "deny", "reading ~/.npmrc from $HOME is denied")
  ck(perm.is_credential("hosts.yml", home .. "/.config/gh"), "hosts.yml from inside ~/.config/gh")
  -- a link whose name says nothing, pointing at a credential
  local f = io.open(base .. "/keys/.git-credentials", "w"); f:write("https://u:t@h\n"); f:close()
  os.execute(string.format("ln -s %q %q", base .. "/keys/.git-credentials", W .. "/notes.txt"))
  ck(perm.is_credential(W .. "/notes.txt"), "a link to .git-credentials is a credential")
  eq(d("read", { path = "notes.txt" }, { mode = "auto", workspace = W }), "deny", "reading through the link is denied")
end

-- ---- BSWARM-61: FIFOs and the thread's cwd -----------------------------------
do
  local fifo = W .. "/pipe"
  ck(os.execute(string.format("mkfifo %q", fifo)) == true, "mkfifo")
  -- Should a FIFO be opened anyway, this unblocks it after 3s (one O_RDWR
  -- open is both a reader and a writer) so the test fails on time, not hangs.
  os.execute(string.format("(sleep 3; exec 3<>%q; sleep 1) >/dev/null 2>&1 &", fifo))
  local t0 = uv.hrtime()
  local st = { mode = "auto", workspace = W }
  eq(d("write", { path = "pipe", content = "x" }, st), "deny", "a write to a FIFO is refused")
  eq(d("read", { path = "pipe" }, st), "deny", "a read of a FIFO is refused")
  eq(d("edit", { path = "pipe", old = "a", new = "b" }, st), "deny", "an edit of a FIFO is refused")
  eq(d("write", { path = "pipe", content = "x" }, { mode = "auto", workspace = W, rules = { write = "allow" } }),
    "deny", "no rule opens a FIFO")
  local _, why = perm.decide("write", { path = fifo, content = "x" }, { mode = "smart" })
  ck(tostring(why):find("regular file", 1, true), "the refusal says why: " .. tostring(why))
  -- the ask's diff must not open it either
  local rec = perm.request("write", { path = "pipe", content = "x" }, { workspace = W })
  ck(rec and rec.diff == nil, "the ask for a FIFO carries no diff")
  -- the tools refuse it themselves, guards or not
  ck(tostring(T.registry.write.run({ path = fifo, content = "x" })):find("not a regular file", 1, true),
    "the write tool refuses a FIFO")
  ck(tostring(T.registry.read.run({ path = fifo })):find("not a regular file", 1, true),
    "the read tool refuses a FIFO")
  ck(tostring(T.registry.edit.run({ path = fifo, old = "a", new = "b" })):find("not a regular file", 1, true),
    "the edit tool refuses a FIFO")
  local secs = (uv.hrtime() - t0) / 1e9
  ck(secs < 2, string.format("refused within the turn, not after the FIFO unblocked (%.1fs)", secs))
  eq(d("list", { path = W }, st), "allow", "a directory is still listable")

  -- a relative path in a thread is read from its worktree, not the cwd
  local f = io.open(W .. "/same.txt", "w"); f:write("thread line\n"); f:close()
  f = io.open(ELSE .. "/same.txt", "w"); f:write("process line\n"); f:close()
  local cwd = sys.cwd()
  uv.chdir(ELSE)
  local r = perm.request("edit", { path = "same.txt", old = "thread line", new = "changed" }, { workspace = W })
  uv.chdir(cwd)
  ck(r.diff ~= nil, "the edit's diff is built from the worktree's file")
  eq(r.resolved, W .. "/same.txt", "the ask names the worktree's file")
end

sys.rmtree(base)
io.write(string.format("perm_hardening: %d passed, %d failed\n", passes, fails))
os.exit(fails == 0 and 0 or 1)
