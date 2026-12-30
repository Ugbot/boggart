-- toolpolicy.lua -- the persisted per-tool Allow/Ask/Block table (BBONE-142):
-- entries keyed (scope, provider, tool) survive a restart, change what
-- perm decides, and are editable from the TUI command, the studio and the
-- control routes. A persisted block outranks a session's "always"; a project
-- entry outranks a global one; a named provider and an exact tool outrank
-- "*" and globs.
local passed, failed = 0, 0
local function ok(c, what) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", what, "\n") end end
local function eq(a, b, what)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", what, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local perm = require "perm"
local tp = require "toolpolicy"
local json = require "json"

local saved_raw = bog.store.kv_get(tp.KEY)
local saved_project = bog.project
bog.store.kv_set(tp.KEY, "")
tp.invalidate()
bog.project = "global"

local function smart() return { mode = "smart", approve_all = false, tool_policy = {} } end
local function auto() return { mode = "auto", approve_all = false, tool_policy = {} } end

-- ---- providers ----------------------------------------------------------------
local p, t = tp.provider_of("mcp__github__create_issue")
eq(p, "mcp:github", "an MCP tool's provider is its server"); eq(t, "create_issue", "and its short name")
p, t = tp.provider_of("skill__deploy__ship")
eq(p, "skill:deploy", "a skill tool's provider is its skill"); eq(t, "ship", "skill short name")
p, t = tp.provider_of("bash")
eq(p, "builtin", "a plain name is boggart's own"); eq(t, "bash", "builtin short name")

-- ---- an empty table changes nothing -----------------------------------------------
eq(perm.policy_for("bash", smart()), "ask", "empty table: smart still asks about bash")
eq(perm.policy_for("read", smart()), "allow", "empty table: smart still allows read")
eq(perm.policy_for("mcp__github__delete_repo", auto()), "allow", "empty table: auto allows")

-- ---- validation -----------------------------------------------------------------
ok(not tp.set({ tool = "bash", verdict = "maybe" }), "an unknown verdict is refused")
ok(not tp.set({ provider = "nowhere", tool = "bash", verdict = "allow" }), "an unknown provider kind is refused")
ok(not tp.set({ verdict = "allow" }), "a tool is required")

-- ---- block, allow, ask ------------------------------------------------------------
assert(tp.set({ provider = "mcp:github", tool = "delete_*", verdict = "block" }))
eq(perm.policy_for("mcp__github__delete_repo", auto()), "deny", "a global block denies even in auto mode")
eq((perm.decide("mcp__github__delete_repo", {}, auto())), "deny", "decide denies the blocked tool")
ok(perm.tool_denied(auto(), "mcp__github__delete_repo"), "a blocked tool is denied whatever its arguments")
eq(perm.policy_for("mcp__gitlab__delete_repo", auto()), "allow", "the block names one provider only")
eq(perm.policy_for("mcp__github__create_issue", auto()), "allow", "the glob covers only matching tools")
local st = auto(); st.tool_policy["mcp__github__delete_repo"] = "allow"
eq(perm.policy_for("mcp__github__delete_repo", st), "deny", "a session 'always' does not reopen a persisted block")

assert(tp.set({ provider = "builtin", tool = "bash", verdict = "allow" }))
eq(perm.policy_for("bash", smart()), "allow", "a persisted allow runs bash without asking in smart mode")
st = smart(); st.tool_policy.bash = "ask"
eq(perm.policy_for("bash", st), "ask", "the session's own word beats a persisted allow")
local ws = os.getenv("PWD") or "."
local v, why = perm.decide("bash", { command = "cat /etc/hosts" }, { mode = "smart", tool_policy = {}, workspace = ws })
eq(v, "ask", "a persisted allow for bash still asks about a path outside the workspace")

-- the table can be turned off for a state that judges one call on its own
st = smart(); st.tool_table = false
eq(perm.policy_for("bash", st), "ask", "tool_table=false leaves the stored table out")

-- ---- specificity ------------------------------------------------------------------
assert(tp.set({ provider = "*", tool = "*", verdict = "ask" }))
assert(tp.set({ provider = "mcp:docs", tool = "*", verdict = "allow" }))
eq(perm.policy_for("mcp__docs__search", smart()), "allow", "a named provider beats the */* catch-all")
eq(perm.policy_for("read", smart()), "ask", "the catch-all reaches tools nothing else names")
eq(perm.policy_for("bash", smart()), "allow", "an exact builtin entry beats the catch-all")
assert(tp.set({ provider = "mcp:docs", tool = "search", verdict = "block" }))
eq(perm.policy_for("mcp__docs__search", auto()), "deny", "an exact tool beats its provider's *")
assert(tp.set({ provider = "mcp:docs", tool = "search", verdict = "default" }))
eq(perm.policy_for("mcp__docs__search", smart()), "allow", "clearing an entry falls back to the next match")
eq(perm.policy_for("control:GET:/fleet", auto()), "allow", "control routes are not governed by the table")

-- ---- scopes -----------------------------------------------------------------------
assert(tp.set({ scope = "alpha", provider = "builtin", tool = "bash", verdict = "block" }))
eq(perm.policy_for("bash", smart()), "allow", "a project entry does not apply outside that project")
bog.project = "alpha"
eq(perm.policy_for("bash", auto()), "deny", "the current project's entry beats the global one")
eq(perm.policy_for("mcp__docs__x", smart()), "allow", "global entries still apply inside a project")
bog.project = "global"

-- ---- persistence --------------------------------------------------------------------
local raw = bog.store.kv_get(tp.KEY)
ok(type(raw) == "string" and raw:find("delete_*", 1, true) ~= nil, "the table is stored under " .. tp.KEY)
local before = tp.list()
tp.invalidate()
local after = tp.list()
eq(#after, #before, "the table reads back from the store")
eq(json.encode(after), json.encode(before), "the same entries, in the same order")
-- a bad entry in a hand-edited value drops that entry only
local decoded, bad = tp.decode(json.encode({ entries = { { tool = "x", verdict = "allow" }, { tool = "y", verdict = "nope" } } }))
eq(#decoded, 1, "a bad entry is dropped"); eq(bad, 1, "and counted")
-- replace is all or nothing
ok(not tp.replace({ { tool = "a", verdict = "allow" }, { tool = "b", verdict = "never" } }), "replace refuses a bad entry")
eq(#tp.list(), #before, "a refused replace writes nothing")
-- the model cannot write the table itself without a yes
ok(perm.writes_config("kv", { op = "set", key = tp.KEY, value = "[]" }), "the stored table is a config.* key")

-- ---- the TUI command ----------------------------------------------------------------
assert(tp.replace({}))
local out = tp.command("block mcp:shell/run_*")
ok(out:find("global mcp:shell/run_*: block", 1, true) ~= nil, "/toolpolicy block writes an entry: " .. out)
eq(perm.policy_for("mcp__shell__run_cmd", auto()), "deny", "and it binds")
out = tp.command("check mcp__shell__run_cmd")
ok(out:find("block", 1, true) ~= nil, "/toolpolicy check names the verdict: " .. out)
out = tp.command("allow mcp__shell__status")
ok(out:find("mcp:shell/status: allow", 1, true) ~= nil, "a full MCP name is split into provider and tool: " .. out)
out = tp.command("project allow bash")
ok(out:find("no project", 1, true) ~= nil, "a project entry needs a current project")
bog.project = "alpha"
out = tp.command("project ask bash")
ok(out:find("alpha builtin", 1, true) == nil and out:find("alpha */bash: ask", 1, true) ~= nil, "project scope uses the current project: " .. out)
bog.project = "global"
out = tp.command("")
ok(out:find("alpha", 1, true) and out:find("mcp:shell", 1, true), "/toolpolicy lists the table")
out = tp.command("clear mcp:shell/run_*")
ok(out:find("cleared", 1, true) ~= nil, "/toolpolicy clear removes an entry")
eq(perm.policy_for("mcp__shell__run_cmd", auto()), "allow", "and the tool follows the mode again")
ok(tp.command("bogus"):find("usage", 1, true) ~= nil, "a bad command prints usage")

-- ---- the control routes -------------------------------------------------------------
local control = require "control"
local function route(method, path)
  for _, r in ipairs(control.routes) do
    if r.method == method and path:match(r.pattern) then return r.fn end
  end
end
local post = assert(route("POST", "/permissions/tools"), "POST /permissions/tools exists")
local code, body = post({ method = "POST", path = "/permissions/tools",
  body = json.encode({ provider = "mcp:jira", tool = "*", verdict = "ask" }) })
eq(code, 200, "POST sets an entry")
eq(perm.policy_for("mcp__jira__get", auto()), "ask", "the posted entry binds")
code = post({ method = "POST", path = "/permissions/tools", body = json.encode({ tool = "x", verdict = "sometimes" }) })
eq(code, 400, "POST refuses a bad verdict")
code, body = assert(route("GET", "/permissions/tools"))({ method = "GET", path = "/permissions/tools" })
eq(code, 200, "GET reads the table")
ok(body:find("mcp:jira", 1, true) ~= nil, "GET lists the posted entry")
code = assert(route("PUT", "/permissions/tools"))({ method = "PUT", path = "/permissions/tools", body = json.encode({ entries = {} }) })
eq(code, 200, "PUT replaces the table")
eq(#tp.list(), 0, "PUT {entries=[]} empties it")
ok(control.mode_changing({ method = "POST", path = "/permissions/tools" }), "writing the table is authority-changing for a scoped client")
ok(not control.mode_changing({ method = "GET", path = "/permissions/tools" }), "reading it is not")

-- ---- policy.get / policy.update inside a program (BBONE-144) ---------------------
do
  local invoke = require "invoke"
  bog.project = "global"
  assert(tp.replace({}))
  local asks, answer = {}, true
  local st = auto()
  local run = perm.wrap_run(bog.tools.run, st, { on_ask = function(rec)
    asks[#asks + 1] = rec; rec.decision = answer and "approve" or "reject"
  end })
  local function prog(code) return tostring(run("lua", { code = code })) end

  eq(prog("local p = policy.get(); return #p.entries .. '|' .. p.max_rules"), "0|100", "policy.get reads the empty table")
  eq(#asks, 0, "reading asks nobody")
  local two = [[return tostring(policy.update{ { provider = "mcp:github", tool = "delete_*", verdict = "block" },
    { tool = "bash", verdict = "allow" } }.applied)]]
  eq(prog(two), "2", "policy.update applies the batch, in auto mode too")
  eq(#asks, 1, "after one ask")
  eq(asks[1] and asks[1].name, "policy.update", "for policy.update")
  eq(asks[1] and asks[1].summary, "2 rules: allow */bash (global); block mcp:github/delete_* (global)",
    "that lists every rule, the opening ones first")
  eq(#tp.list(), 2, "both rules are in the table")
  eq((perm.decide("mcp__github__delete_repo", {}, auto())), "deny", "and bind")
  eq(prog("return policy.get().entries[1].tool"), "bash", "policy.get sees them")

  answer = false
  ok(prog([[return policy.update{ { tool = "bash", verdict = "default" } }.applied]]):find("permission_error", 1, true),
    "a refused update is a permission error")
  eq(#tp.list(), 2, "and changes nothing")
  answer = true
  st.tool_policy["policy.update"] = "allow"
  local before = #asks
  eq(prog([[return tostring(policy.update{ { tool = "bash", verdict = "default" } }.applied)]]), "1", "default removes an entry")
  eq(#asks, before + 1, "an 'always' for policy.update still asks")
  eq(#tp.list(), 1, "the entry is gone")

  ok(prog([[return policy.update{ { tool = "read", verdict = "ask" }, { tool = "list", verdict = "maybe" } }.applied]])
    :find("rule 2: verdict must be", 1, true), "one bad rule fails the batch by number")
  eq(#tp.list(), 1, "and none of it is written")
  ok(prog("return policy.update({}).applied"):find("1 to 100", 1, true), "an empty batch is refused")
  local many = [[local t = {}; for i = 1, %d do t[i] = { tool = "t" .. i, verdict = "ask" } end
    return tostring(policy.update(t).applied)]]
  ok(prog(many:format(101)):find("1 to 100", 1, true), "101 rules are refused")
  eq(#tp.list(), 1, "and written nowhere")
  eq(prog(many:format(100)), "100", "100 are taken")
  eq(#tp.list(), 101, "in one write")

  -- an edit another process made since this one last read the table survives
  assert(tp.replace({ { tool = "mine", verdict = "ask" } }))
  bog.store.kv_set(tp.KEY, json.encode({ version = 1, entries = {
    { scope = "global", provider = "*", tool = "mine", verdict = "ask" },
    { scope = "global", provider = "*", tool = "theirs", verdict = "block" } } }))
  assert(tp.update({ { tool = "added", verdict = "ask" } }))
  eq(#tp.list(), 3, "an update works from the stored table, not a cached copy")

  -- so does set, and one that lands between its read and its write (BMUX-350)
  local function other_process(entries)
    bog.store.kv_set(tp.KEY, json.encode({ version = 1, entries = entries }))
  end
  local function has(tool) for _, e in ipairs(tp.list()) do if e.tool == tool then return e.verdict end end end
  assert(tp.replace({ { tool = "mine", verdict = "ask" } }))
  other_process({ { tool = "mine", verdict = "ask" }, { tool = "theirs", verdict = "block" } })
  assert(tp.set({ tool = "added", verdict = "allow" }))
  ok(has("theirs") == "block" and has("added") == "allow" and has("mine") == "ask",
    "set keeps an entry another process just added")
  other_process({ { tool = "mine", verdict = "ask" }, { tool = "late", verdict = "block" } })
  local cleared, found = tp.set({ tool = "late", verdict = "clear" })
  ok(cleared and found == true and has("late") == nil and has("mine") == "ask",
    "clearing finds an entry this process had not seen")
  local real_get, raced = bog.store.kv_get, false
  bog.store.kv_get = function(k)
    local v = real_get(k)
    if k == tp.KEY and not raced then
      raced = true
      other_process({ { tool = "mine", verdict = "ask" }, { tool = "raced", verdict = "block" } })
    end
    return v
  end
  tp.invalidate()
  assert(tp.set({ tool = "after", verdict = "ask" }))
  bog.store.kv_get = real_get
  ok(raced and has("raced") == "block" and has("after") == "ask", "set worked out again when the table changed under it")

  -- replace can say which table it was worked out from, and is refused when
  -- the stored one is no longer that
  local was = tp.list()
  other_process({ { tool = "newer", verdict = "block" } })
  local done, why, changed = tp.replace({ { tool = "x", verdict = "allow" } }, was)
  ok(not done and changed == true and tostring(why):find("changed", 1, true), "replace refuses a table worked out from a stale one")
  tp.invalidate()
  ok(has("newer") == "block" and has("x") == nil, "and writes nothing")
  ok(tp.replace({ { tool = "x", verdict = "allow" } }, tp.list()) == true, "one worked out from the stored table is taken")
  local put = route("PUT", "/permissions/tools")
  local function PUT(b) return put({ method = "PUT", path = "/permissions/tools", body = json.encode(b) }) end
  eq((PUT({ entries = {}, was = was })), 409, "PUT with a stale `was` is a conflict")
  eq((PUT({ entries = {}, was = "x" })), 400, "PUT with a bad `was` is refused")
  eq(#tp.list(), 1, "and neither writes")
  eq((PUT({ entries = {}, was = tp.list() })), 200, "PUT with the stored table goes through")

  -- nobody to ask: refused; and an agent's allow set must name it
  local head = { mode = "auto", tool_policy = {} }
  ok(tostring(invoke.string(invoke.context({ state = head }), "lua",
    { code = [[return policy.update{ { tool = "x", verdict = "allow" } }.applied]] })):find("permission_error", 1, true),
    "with nobody to ask, policy.update is refused")
  ok(tostring(invoke.string(invoke.context({ state = head, allow = { lua = true } }), "lua",
    { code = "return #policy.get().entries" })):find("not permitted", 1, true), "an allow set without policy.get refuses it")
end

-- restore
bog.store.kv_set(tp.KEY, saved_raw or "")
tp.invalidate()
bog.project = saved_project

io.write(string.format("toolpolicy: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
