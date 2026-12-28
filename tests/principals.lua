-- principals.lua -- who did it (BTEAM-7, BTEAM-8, BTEAM-10).
--   1. the principals, surface_bindings and sponsorships tables exist, and a
--      store from before them gains the attribution columns on open;
--   2. bindings: a surface identity resolves to one principal, rebinding moves
--      it, unbinding forgets it; only a human sponsors, only an agent is
--      sponsored;
--   3. attribution: a session names who started it, a named agent's session
--      is agent:<name> sponsored by its parent's human, and that agent's
--      records (a permission decision among them), memory writes, journal
--      messages and claims all name it;
--   4. commits: an agent principal's commit has the agent as author and its
--      sponsor in Co-Authored-By; a human's commit keeps the repository's
--      identity.
local json = require("json")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  local r = sys.exec(cmd, 60)
  if r.code ~= 0 then error("setup failed: " .. cmd .. "\n" .. tostring(r.out)) end
  return (tostring(r.out):gsub("%s+$", ""))
end
local function cols(tbl)
  local out = {}
  for _, r in ipairs(bog.db:query("PRAGMA table_info(" .. tbl .. ")")) do out[r.name] = true end
  return out
end

-- ---- 1. a store from before principals is migrated -------------------------------
bog.userdir = os.tmpname() .. "_boggart_principals"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
do
  -- the shape of these tables before BTEAM-8: no principal column anywhere
  local old = assert(db.open(bog.userdir .. "/boggart.db"))
  assert(old:exec([[
    CREATE TABLE sessions (id INTEGER PRIMARY KEY, title TEXT, model TEXT,
      created INTEGER, updated INTEGER, messages TEXT);
    CREATE TABLE records (id INTEGER PRIMARY KEY, ts INTEGER, run_id INTEGER,
      agent_id INTEGER, parent_id INTEGER, kind TEXT NOT NULL, payload TEXT);
    INSERT INTO sessions(id,title,model,created,updated,messages) VALUES(1,'old','m',1,1,'[{"role":"user","content":"hi"}]');
  ]]))
  old:close()
end
bog.store.open()
for _, t in ipairs({ "principals", "surface_bindings", "sponsorships" }) do
  ck(bog.db:query("SELECT name FROM sqlite_master WHERE type='table' AND name=?", { t })[1], t .. " exists")
end
for _, t in ipairs({ "sessions", "memory", "records" }) do
  ck(cols(t).principal, t .. " gains a principal column on an old store")
end
eq(bog.db:query("SELECT principal FROM sessions WHERE id=1")[1].principal, nil,
  "an old row stays unattributed rather than guessed")

local P = require("principals")
bog.store.kv_set(P.SETTING, "Ana")
eq(P.local_id(), "human:ana", "the configured local principal, normalized")
ck(P.get("human:ana"), "and recorded")
P.put({ id = "human:ana", name = "Ana", email = "ana@example.com" })

-- ---- 2. bindings and sponsorship -----------------------------------------------------
eq(P.bind("github", "octo-ana", "human:ana"), "human:ana", "bind a forge account")
eq(P.resolve("github", "octo-ana"), "human:ana", "it resolves")
P.bind("github", "octo-ana", "human:bo")
eq(P.resolve("github", "octo-ana"), "human:bo", "rebinding moves the identity, never two principals")
ck(P.get("human:bo"), "binding to an unknown principal records it")
ck(P.unbind("github", "octo-ana"), "unbind")
eq(P.resolve("github", "octo-ana"), nil, "and it is gone")
eq(P.resolve("nowhere", "x"), nil, "an unknown identity resolves to nothing")
local s, why = P.sponsor("agent:a", "agent:b")
ck(not s and tostring(why):find("human"), "an agent cannot sponsor: " .. tostring(why))
s, why = P.sponsor("human:x", "human:ana")
ck(not s and tostring(why):find("agent"), "a human has no sponsor: " .. tostring(why))
eq(P.sponsor("agent:a", "human:ana"), "human:ana", "a human sponsors an agent")
P.sponsor("agent:a", "human:bo")
eq(P.sponsor_of("agent:a"), "human:bo", "one sponsor per agent: the latest")

-- ---- 3. attribution --------------------------------------------------------------------
local sid = bog.store.sess_create("ana's chat", "mock")
eq(P.of_session(sid), "human:ana", "a session names who started it")
local listed
for _, r in ipairs(bog.store.sess_list(20, "global")) do if r.id == sid then listed = r end end
eq(listed and listed.principal, "human:ana", "and the session list says so")
local kid = bog.store.thread_create{ parent_id = sid, title = "review", spec = { agent = "Reviewer" } }
eq(P.of_session(kid), "agent:reviewer", "a named agent's session is its agent principal")
eq(P.sponsor_of("agent:reviewer"), "human:ana", "sponsored by the human behind its parent")
local grandkid = bog.store.thread_create{ parent_id = kid, title = "helper" }
eq(P.of_session(grandkid), "agent:reviewer", "an unnamed child works as its parent")
local sub = bog.store.thread_create{ parent_id = kid, spec = { agent = "linter" } }
eq(P.sponsor_of("agent:linter"), "human:ana", "an agent's named child is answered for by the same human")

require("telemetry").decision({ run_id = 77, agent_id = kid }, { tool = "bash", policy = "ask", decision = "deny" })
local rec = bog.store.records_for(77)[1]
eq(rec and rec.kind, "decision", "the permission decision is recorded")
eq(rec and rec.principal, "agent:reviewer", "with the principal it was made for")
bog.store.record_append("note", { run_id = 78, principal = "human:bo" })
eq(bog.store.records_for(78)[1].principal, "human:bo", "an explicit principal wins")

bog.current_agent = kid
bog.store.mem_put("style", "tabs", nil)
bog.current_agent = nil
eq(bog.db:query("SELECT principal FROM memory WHERE title='style'")[1].principal, "agent:reviewer",
  "a memory names the agent that wrote it")
bog.store.mem_put("style", "spaces", nil)
eq(bog.db:query("SELECT principal FROM memory WHERE title='style'")[1].principal, "human:ana",
  "and then the person who overwrote it")

bog.db:run("INSERT INTO journal(ts,from_id,to_id,topic,kind,payload) VALUES(?,?,?,?,?,?)",
  { os.time(), kid, sid, "", "send", "{}" })
local j = bog.store.journal_for(kid, 5)[1]
eq(j and j.principal, "agent:reviewer", "a journal message names its sender's principal")

local claims = require("claims")
claims.release_all(kid)
ck(claims.claim("src/a.c", "write", kid), "the agent claims a file")
local cl
for _, r in ipairs(claims.list()) do if r.path == "src/a.c" then cl = r end end
eq(cl and cl.writer_principal, "agent:reviewer", "the claim names the agent principal")
claims.release_all(kid)

-- ---- 4. commits --------------------------------------------------------------------------
local base = (os.getenv("HOME") or "/tmp") .. string.format("/principals-%d-%d", os.time(), math.random(1, 1e9))
local repo = base .. "/repo"
sh("mkdir -p " .. shq(repo))
sh("cd " .. shq(repo) .. " && git init -q && git config user.name repo-human"
  .. " && git config user.email human@test.invalid && git config commit.gpgsign false")
local function write(name, text) local f = assert(io.open(repo .. "/" .. name, "w")); f:write(text); f:close() end
local function log(fmt) local out = git.run(repo, { "log", "-1", "--format=" .. fmt }); return (tostring(out or ""):gsub("%s+$", "")) end

write("a.txt", "a\n")
local ship = require("ship")
local c, err = ship.commit{ cwd = repo, message = "agent work", agent_id = kid, thread_id = false }
ck(c, "the agent commits: " .. tostring(err))
eq(log("%an"), "Reviewer", "the agent is the author")
eq(log("%ae"), "reviewer@" .. P.AGENT_EMAIL_DOMAIN, "with its own address")
-- git's GIT_COMMITTER_*/GIT_AUTHOR_* env beats the repo config (a CI gate sets them),
-- so "the repository's identity" is whatever git itself would use here.
local repo_committer = os.getenv("GIT_COMMITTER_NAME") or "repo-human"
local repo_author = os.getenv("GIT_AUTHOR_NAME") or "repo-human"
eq(log("%cn"), repo_committer, "the committer stays the repository's identity")
local body = log("%B")
ck(body:find("Co-Authored-By: Ana <ana@example.com>", 1, true), "its sponsor is Co-Authored-By:\n" .. body)
ck(body:find("Boggart-Principal: agent:reviewer", 1, true), "and the principal is a trailer")
eq(c and c.principal, "agent:reviewer", "the result names the principal")

-- a Fleet agent id bound on the `agent` surface
P.bind("agent", "fleet-7", P.agent("builder", "human:bo"))
write("b.txt", "b\n")
c, err = ship.commit{ cwd = repo, message = "fleet work", agent_id = "fleet-7", thread_id = false }
ck(c, "the bound Fleet agent commits: " .. tostring(err))
eq(log("%an"), "builder", "a bound agent id authors as its principal")
-- bo has no address of its own: the repository's user.email stands in
ck(log("%B"):find("Co-Authored-By: bo <human@test.invalid>", 1, true), "sponsor without an email: " .. log("%B"))

write("c.txt", "c\n")
c, err = ship.commit{ cwd = repo, message = "human work", session_id = sid, thread_id = false }
ck(c, "the human commits: " .. tostring(err))
eq(log("%an"), repo_author, "a human principal's commit keeps the repository's author")
ck(not log("%B"):find("Boggart-Principal", 1, true), "and gets no principal trailer")

-- ---- 5. the other commit paths: a coding job, a worktree child, a thread's commit --------
-- Each commits on a managed thread, so each is read back from that worktree's git log.
local TS = require("threadstore")
local function wlog(t, fmt)
  return (tostring(git.run(t.cwd, { "log", "-1", "--format=" .. fmt }) or ""):gsub("%s+$", ""))
end
local function change(t, name) local f = assert(io.open(t.cwd .. "/" .. name, "w")); f:write("x\n"); f:close() end
local function by_agent(t, what)
  eq(wlog(t, "%an"), "Reviewer", what .. ": the agent is the author")
  local b = wlog(t, "%B")
  ck(b:find("Co-Authored-By: Ana <ana@example.com>", 1, true), what .. ": its sponsor is Co-Authored-By:\n" .. b)
  ck(b:find("Boggart-Principal: agent:reviewer", 1, true), what .. ": and the principal is a trailer")
  ck(b:find("Boggart-Thread: " .. t.id, 1, true), what .. ": the thread is still named")
end

local runjob = require("runjob")
local t1 = assert(TS.create_worktree{ repo = repo, title = "job" })
change(t1, "job.txt")
local sha, jerr = runjob.commit(t1, { session_id = kid, task_id = "T-1", message = "job work" })
ck(sha, "the job commits: " .. tostring(jerr))
by_agent(t1, "runjob")
ck(wlog(t1, "%(trailers:key=Boggart-Task,valueonly)") == "T-1", "runjob: the task trailer is in the same block")
change(t1, "job2.txt")
ck(runjob.commit(t1, { session_id = sid, message = "a person's job" }), "a human principal's job commits")
eq(wlog(t1, "%an"), repo_author, "runjob: a human principal keeps the repository's author")

local kids = require("threadkids")
local parent = assert(TS.create_worktree{ repo = repo, title = "parent" })
TS.set(parent.id, { session_id = sid })
local kt = { thread_id = nil }
do
  local ptf = kids.parent_thread_for
  kids.parent_thread_for = function() return parent.id end
  local k, why = kids.prepare{ parent_id = sid, worktree = true, agent = "reviewer", task = "look" }
  kids.parent_thread_for = ptf
  ck(k, "the worktree child is prepared: " .. tostring(why))
  kt = k
end
kids.started(kt, { id = kid })
local krow = TS.get(kt.thread_id)
change(krow, "kid.txt")
local info = kids.finished(kid, "ok")
ck(info and info.commit, "the child's work is committed: " .. tostring(info and info.commit_error))
by_agent(krow, "worktree child")

local t2 = assert(TS.create_worktree{ repo = repo, title = "agent thread" })
TS.set(t2.id, { session_id = kid })
change(t2, "verb.txt")
local perm = require("perm")
perm.state().mode = "auto"
local r, code, why = require("threadops").commit(t2.id, "thread verb", { confirmed = true })
ck(r, "the thread's commit verb: " .. tostring(code) .. " " .. tostring(why))
by_agent(t2, "thread commit")

sys.exec("rm -rf " .. shq(base), 30)
if fails > 0 then io.write("FAIL principals: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("principals: " .. count .. " checks passed")
