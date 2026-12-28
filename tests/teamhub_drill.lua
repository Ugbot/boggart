-- teamhub_drill.lua -- the hub drill (BTEAM-25; docs/team.md, "Quickstart: a
-- second machine"): a machine given only a link joins the hub, pulls the
-- team's skills and a pending handoff, and hands work back, while the hub is
-- killed (SIGKILL) in the middle of the sync, twice.
--   1. pull: the hub dies after the first page. The sync fails and says so;
--      the watermark of the page that arrived is kept, and after a restart the
--      next sync brings exactly the rest;
--   2. push: the hub dies after taking a batch, before its answer arrives. The
--      next sync sends that batch again (the hub already has it) and the rest;
--      the hub ends with every version once;
--   3. both sides then hold the same versions, and a sync moves nothing.
-- The hub (ana) is a `boggart serve` process of its own; bo's machine is this
-- process, so the kill lands between two requests, not at a guessed time.
if package.config:sub(1, 1) == "\\" then return 0 end
local bin = os.getenv("BOGGART_TEST_BIN")
if not bin or bin == "" then io.write("teamhub_drill: skipped (needs BOGGART_TEST_BIN)\n"); os.exit(77) end
local json = require("json")
local proc = require("proc")
local uv = require("uv")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function read(p) return require("util").read_file(p) end

local base = os.tmpname() .. "_boggart_hubdrill"
sys.mkdir_p(base .. "/hub"); sys.mkdir_p(base .. "/bo")
local HUBENV = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_TOKEN_FILE HOME=%s BOGGART_HOME=%s "
  .. "BOGGART_TEAM_DIR=%s BOGGART_PRINCIPAL=human:ana ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:1 ",
  shq(base .. "/hub"), shq(base .. "/hub"), shq(base .. "/hub-team"))

-- ---- the hub process ---------------------------------------------------------------------
local pid, port
local function alive() return pid and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) == true end
local function until_(secs, f)
  local at = uv.hrtime() + secs * 1e9
  while uv.hrtime() < at do
    local r = f()
    if r then return r end
    uv.sleep(50)
  end
end
local starts = 0
local function start_hub()
  starts = starts + 1
  local log = base .. "/hub" .. starts .. ".log"
  local p = io.popen(string.format("exec %s %s serve --port %d --model claude-test-local >%s 2>&1 </dev/null & echo $!",
    HUBENV, shq(bin), port or 0, shq(log)))
  pid = tonumber(p:read("l")); p:close()
  local got = until_(120, function() return (read(log) or ""):match("serving on http://127%.0%.0%.1:(%d+)") end)
  if not ck(got, "the hub came up: " .. tostring(read(log))) then return false end
  port = tonumber(got)
  return true
end
local function kill_hub()
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
  ck(until_(60, function() return not alive() end), "the hub is gone")
  pid = nil
end
local function hub(args)
  local r = proc.run(HUBENV .. shq(bin) .. " team " .. args .. " 2>&1", 120)
  return r.out or "", r.code
end

local function body()
  for i = 1, 4 do
    local f = io.open(base .. "/s.json", "w"); f:write('{"instructions":"step ' .. i .. '"}'); f:close()
    local out, code = hub("join eng")
    out, code = hub("share skill step" .. i .. " --team eng --file " .. shq(base .. "/s.json"))
    eq(code, 0, "ana shares a skill: " .. out)
  end
  local out, code = hub("handoff to bo finish the parser --team eng --json")
  eq(code, 0, "and hands bo work: " .. out)
  if not start_hub() then return end
  out, code = hub("hub invite bo --team eng --json --url " .. shq("http://127.0.0.1:" .. port))
  eq(code, 0, "and invites him: " .. out)
  local link = out:match('"url"%s*:%s*"([^"]+)"')
  link = link and link:gsub("\\/", "/")
  if not ck(link, "an invite link") then return end

  -- bo's machine: this process
  bog.userdir = base .. "/bo"
  if bog.db then bog.db:close() end
  bog.db = nil
  bog.store.open()
  bog.store.kv_set("config.principal", "human:bo")
  local moot, H, hubc = require("moot"), require("handoff"), require("teamhub")
  local root = base .. "/bo-team"
  moot.root_override = root
  hubc.PULL_LIMIT, hubc.PUSH_MAX = 2, 2

  -- after(method, n, fn): fn runs when bo's nth artifacts request of that
  -- method has been answered; a value it returns replaces the answer
  local T = require("threadcli")
  local new_conn, hook, seen = T.new_conn, nil, 0
  T.new_conn = function(...)
    local c = new_conn(...)
    local call = c.call
    c.call = function(self, method, path, ...)
      local st, dec = call(self, method, path, ...)
      if hook and method == hook.method and path:find("/team/artifacts", 1, true) == 1 then
        seen = seen + 1
        if seen == hook.n then
          local h = hook
          hook, seen = nil, 0
          kill_hub()
          if h.lose then return nil, "connection reset" end
        end
      end
      return st, dec
    end
    return c
  end
  local function held()
    local n = 0
    for _, v in ipairs((moot.scan(root))) do n = n + (v and 1 or 0) end
    return n
  end

  local j, jerr = hubc.join_hub(link)
  ck(j and j.principal == "human:bo", "bo joins with only the link: " .. tostring(jerr))

  -- ---- 1. killed between two pages of a pull ----------------------------------------------
  hook = { method = "GET", n = 1 }
  local r, why = hubc.sync()
  ck(r == nil and tostring(why):find("cannot reach", 1, true), "the sync fails and says why: " .. tostring(why))
  eq(held(), 2, "the page that arrived is kept")
  local mark = hubc.state().marks[root] or {}
  ck((tonumber(mark.pull) or 0) > 0, "with its watermark")
  if not start_hub() then return end
  r, why = hubc.sync()
  ck(r, "the hub is back; bo syncs again: " .. tostring(why))
  r = r or {}
  eq(r.pulled, 3, "and gets the rest, nothing twice")
  eq(held(), 5, "every version is there")
  eq(#H.inbox(), 1, "ana's handoff is in his inbox")
  eq((H.inbox()[1] or {}).from_principal, "human:ana", "from her")
  ck(require("skills").load("step4"), "and her skills load")

  -- ---- 2. killed while a push is being answered ----------------------------------------------
  local back = assert(H.create{ to = "ana", title = "review the parser", team = "eng" })
  for i = 1, 4 do assert(moot.write({ kind = "note", id = "n" .. i, scope = "eng", body = { text = "note " .. i } })) end
  hook = { method = "POST", n = 2, lose = true }
  r, why = hubc.sync()
  ck(r == nil and tostring(why):find("cannot reach", 1, true), "a sync cut off in its push fails: " .. tostring(why))
  if not start_hub() then return end
  r, why = hubc.sync()
  ck(r, "and the next one finishes: " .. tostring(why))
  r = r or {}
  eq(r.have, 2, "the batch whose answer was lost is already on the hub")
  eq(r.pushed, 1, "only the last version was still to go")
  eq(#(r.rejected or {}), 0, "nothing refused")

  -- ---- 3. both sides are complete ------------------------------------------------------------
  r, why = hubc.sync()
  ck(r and r.pushed == 0 and r.pulled == 0 and r.have == 0, "one more sync moves nothing: " .. tostring(why))
  local function files(dir)
    local l = proc.run("cd " .. shq(dir) .. " && find eng -type f | sort", 30).out or ""
    return l, select(2, l:gsub("\n", ""))
  end
  local hf, hn = files(base .. "/hub-team")
  local bf = files(root)
  eq(hn, 10, "the hub holds ten versions")
  eq(bf, hf, "bo's machine holds the same ones")
  out, code = hub("handoff inbox --json")
  ck(code == 0 and out:find(back.id, 1, true), "bo's handoff is in ana's inbox: " .. out)
end

local ok, err = xpcall(body, debug.traceback)
if not ok then fails = fails + 1; io.write("  FAIL: ", tostring(err), "\n") end
if pid then os.execute(string.format("kill -KILL %d 2>/dev/null", pid)) end
if fails > 0 then io.write("FAIL teamhub_drill: ", fails, " of ", count, " check(s) (", base, ")\n"); os.exit(1) end
sys.rmtree(base)
print("teamhub_drill: " .. count .. " checks passed")
