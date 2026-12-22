-- thread_auto_settle.lua -- the serve settles a thread on its own (BMUX-191):
--   * a PR that turns merged settles the thread (settled_by pr_merged) and
--     says so with thread:settled; a later poll that still says merged does
--     not settle it again
--   * a thread idle past auto_settle_idle_s() settles (settled_by idle); a
--     recent, pinned, archived, already-settled or interrupted one does not
--   * BOGGART_THREADS_AUTO_SETTLE_IDLE_S=0 turns the idle settle off
--   * a person's settled=false resets the idle clock (updated moves)
-- Runs in process against a throwaway store; no serve, no git.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  ok(a == b, string.format("%s (got %s, want %s)", name, tostring(a), tostring(b)))
end

bog.userdir = os.tmpname() .. "_boggart_auto_settle"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local ts = require("threadstore")
local api = require("threadapi")

local events = {}
local h = bog.events.on("thread:settled", function(_, d) events[#events + 1] = d end,
  { desc = "test: thread:settled", source = "thread_auto_settle.lua" })

local function meta(id) return ts.get(id).meta or {} end

-- ---- PR merge --------------------------------------------------------------------
local pr = ts.create({ title = "pr thread", state = "idle", repo = "/src/demo" })
local open = { number = 7, url = "https://example.invalid/pr/7", state = "open", summary = { state = "success" } }
api.apply_pr_status(pr.id, open)
ok(meta(pr.id).settled ~= true, "an open PR does not settle the thread")
local merged = { number = 7, url = open.url, state = "merged", head_sha = "abc", summary = { state = "success" } }
api.apply_pr_status(pr.id, merged, open)
eq(meta(pr.id).settled, true, "a merged PR settles the thread")
eq(meta(pr.id).settled_by, "pr_merged", "and records why")
eq(#events, 1, "thread:settled is emitted once")
eq(events[1] and events[1].thread_id, pr.id, "for that thread")
eq(events[1] and events[1].reason, "pr_merged", "with the reason")
api.apply_pr_status(pr.id, merged, merged)
eq(#events, 1, "a repeat merged status does not settle again")

-- ---- idle ------------------------------------------------------------------------
local now = os.time()
local day = 86400
local old = ts.create({ title = "old", state = "idle" })
local fresh = ts.create({ title = "fresh", state = "idle" })
local pinned = ts.create({ title = "pinned", state = "idle", meta = { pinned = true } })
local archived = ts.create({ title = "archived", state = "archived" })
local intr = ts.create({ title = "interrupted", state = "idle",
  meta = { interrupted = { reason = "crash", at = now - 30 * day } } })

local later = now + 8 * day
local got = api.auto_settle_tick(later)
local set = {}
for _, id in ipairs(got) do set[id] = true end
ok(set[old.id] and set[fresh.id], "threads untouched for 8 days settle at the 7-day default")
ok(not set[pinned.id], "a pinned thread is not settled")
ok(not set[archived.id], "an archived thread is left alone")
ok(not set[intr.id], "an interrupted thread waiting on resume is not settled")
ok(not set[pr.id], "an already settled thread is not settled again")
eq(meta(old.id).settled_by, "idle", "an idle settle records why")

-- a thread touched recently is not idle
local recent = ts.create({ title = "recent", state = "idle" })
got = api.auto_settle_tick(now + 60)
eq(#got, 0, "nothing settles a minute after its last change")

-- a person unsettles: the PATCH changes updated, so the idle clock restarts
ts.set(old.id, { meta = { settled = nil } })
eq(#api.auto_settle_tick(now + 60), 0, "an unsettled thread is not settled again straight away")

-- the setting
local uv = require("uv")
uv.os_setenv("BOGGART_THREADS_AUTO_SETTLE_IDLE_S", "0")
eq(api.auto_settle_idle_s(), 0, "0 turns the idle settle off")
eq(#api.auto_settle_tick(now + 365 * day), 0, "and nothing settles")
uv.os_setenv("BOGGART_THREADS_AUTO_SETTLE_IDLE_S", "60")
eq(api.auto_settle_idle_s(), 60, "the environment sets the limit")
local s2 = {}
for _, id in ipairs(api.auto_settle_tick(now + 120)) do s2[id] = true end
ok(s2[recent.id], "a thread idle past a 60s limit settles")
uv.os_unsetenv("BOGGART_THREADS_AUTO_SETTLE_IDLE_S")
bog.store.kv_set("config.threads.auto_settle_idle_s", "0")
eq(api.auto_settle_idle_s(), 0, "0 in the config turns it off too")

bog.events.off(h)
io.write(string.format("thread_auto_settle: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
