-- acp_prompt.lua -- the fallbacks in lua/acp.lua's prompt() and the diff
-- reads, driven in-process against a fake thread connection (BTEAM-66):
--   row poll    the stream closes without the turn's end: the thread row ends
--               the prompt, with the turn's state from recent_turns
--   open stream a stream that stays open but never carries the end: the row
--               is believed when it still says so a poll later, not before
--   lost turn   the row says ended but has no record of the turn: an error
--   cancel      a cancelled turn whose end never comes answers "cancelled"
--               once CANCEL_GRACE_S has passed, and not before
--   old_text    a parent directory swapped for a link out of cwd between the
--               checks and the open is not followed
--   ask diff    perm's bounded hunk rendered for an ask; never for a credential
local uv = require("uv")
local json = require("json")
local acp = require("acp")

local passed, failed = 0, 0
local function ok(c, name) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end end
local function eq(a, b, name) ok(a == b, string.format("%s (got %s, want %s)", name, tostring(a), tostring(b))) end
local function clock() return uv.hrtime() / 1e9 end

local frames = {}
acp.write_out = function(line) frames[#frames + 1] = line; return true end
acp.APPROVAL_POLL_S = 0.1
acp.CANCEL_GRACE_S = 0.4

-- a fake /threads connection. o.row(n) -> the thread row on the n-th GET;
-- o.close_stream: the stream closes after its replay; o.on_prompt(s): runs
-- when the turn is accepted
local function fake(o)
  local f = { gets = 0, cancels = 0 }
  function f:call(method, path)
    if path:find("/events/log", 1, true) then return 200, { last_seq = 0 } end
    if method == "POST" and path:match("/prompt$") then
      if o.on_prompt then o.on_prompt() end
      return 202, o.accepted or { turn = { id = "turn1" } }
    end
    if method == "DELETE" and path:match("/queue/") then f.dropped = path; return 200, {} end
    if method == "POST" and path:match("/cancel$") then f.cancels = f.cancels + 1; return 200, {} end
    if method == "GET" and path:match("/approvals$") then return 200, { approvals = {} } end
    if method == "GET" and path:match("^/threads/[^/]+$") then
      f.gets = f.gets + 1
      return 200, { thread = o.row(f.gets) }
    end
    return 404, { error = "no route " .. path }
  end
  function f:stream(_, on_event, on_close)
    on_event("message", { type = "replay", events = {} })
    if o.close_stream then on_close("gone") end
    return { cancel = function() end }
  end
  return f
end
local function active() return { active_turn = { id = "turn1" }, recent_turns = {} } end
local function ended(state) return { active_turn = json.null, recent_turns = { { id = "turn1", state = state or "done" } } } end
local function session() return { id = "t_acptest", cwd = "/", reject_always = {} } end
local function run(f, s)
  acp._set_conn(f)
  s = s or session()
  local t0 = clock()
  local okp, res = pcall(acp._prompt, s, { prompt = { { type = "text", text = "hi" } } })
  return okp, res, clock() - t0
end

-- ---- row poll: the stream is gone ----------------------------------------------------
do
  local f = fake({ close_stream = true, row = function(n) return n < 3 and active() or ended("done") end })
  local okp, res, took = run(f)
  ok(okp, "the prompt answers: " .. tostring(type(res) == "table" and (res.message or json.encode(res)) or res))
  eq(okp and res.stopReason, "end_turn", "the row's turn state ends it")
  eq(f.gets, 3, "the row was polled until it said ended, and believed at once")
  ok(took < 2, "within a few polls (" .. string.format("%.2f", took) .. " s)")
  local f2 = fake({ close_stream = true, row = function() return ended("cancelled") end })
  local ok2, res2 = run(f2)
  eq(ok2 and res2.stopReason, "cancelled", "a cancelled turn from the row answers cancelled")
end

-- ---- queued behind a prompt the thread held --------------------------------------------
do
  local held = { delivery = "queue", item = { id = "q_2" }, running = { id = "turn0" } }
  local older = { active_turn = { id = "turn0" }, recent_turns = {} }
  local f = fake({ accepted = held, close_stream = true, row = function(n)
    if n < 3 then return older end
    if n < 5 then return { active_turn = { id = "turn1", item = "q_2" }, recent_turns = { { id = "turn0", state = "failed" } } } end
    return { active_turn = json.null, recent_turns = { { id = "turn1", item = "q_2", state = "done" }, { id = "turn0", state = "failed" } } }
  end })
  local okp, res = run(f)
  ok(okp, "a queued prompt answers: " .. tostring(type(res) == "table" and (res.message or json.encode(res)) or res))
  eq(okp and res.stopReason, "end_turn", "with its own turn's end, not the older one's")
  eq(f.gets, 5, "after its own turn ended")
  local s = session()
  local f2
  f2 = fake({ accepted = held, on_prompt = function() s.prompting.cancel, s.prompting.cancel_at = true, clock() end,
    row = function() return older end })
  local ok2, res2 = run(f2, s)
  eq(ok2 and res2.stopReason, "cancelled", "a cancel while it waits answers cancelled")
  ok(f2.dropped and f2.dropped:find("q_2", 1, true), "and takes the prompt off the queue")
end

-- ---- row poll: the stream stays open but never ends the turn --------------------------
do
  local f = fake({ row = function() return ended("done") end })
  local okp, res, took = run(f)
  eq(okp and res.stopReason, "end_turn", "the row ends a prompt whose stream never carries the end")
  eq(f.gets, 2, "but only when it says so a poll later")
  ok(took >= acp.APPROVAL_POLL_S * 2 - 0.02, "so it waited at least two polls (" .. string.format("%.2f", took) .. " s)")
end

-- ---- the row has no record of the turn --------------------------------------------------
do
  local f = fake({ close_stream = true, row = function() return { active_turn = json.null, recent_turns = {} } end })
  local okp, err = run(f)
  ok(not okp and type(err) == "table" and err.code == -32603, "an error answers the prompt")
  ok(type(err) == "table" and tostring(err.message):find("turn's end was not seen", 1, true),
    "saying the end was not seen: " .. tostring(type(err) == "table" and err.message or err))
end

-- ---- CANCEL_GRACE_S: a cancelled turn that never ends -----------------------------------
do
  local s = session()
  local f = fake({ row = function() return active() end,
    on_prompt = function() s.prompting.cancel, s.prompting.cancel_at = true, clock() end })
  local okp, res, took = run(f, s)
  eq(okp and res.stopReason, "cancelled", "a cancel answers cancelled without the turn's end")
  eq(f.cancels, 1, "the turn was cancelled on the thread")
  ok(took >= acp.CANCEL_GRACE_S - 0.02, "not before the grace (" .. string.format("%.2f", took) .. " s)")
  ok(took < acp.CANCEL_GRACE_S + 1, "and soon after it")
  eq(s.prompting, nil, "the session takes the next prompt")
end

-- ---- old_text: a parent swapped for a link after the checks --------------------------------
do
  local tmp = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/acp_prompt_" .. uv.os_getpid()
  assert(sys.mkdir_p(tmp .. "/ws/sub")); assert(sys.mkdir_p(tmp .. "/out"))
  local root = assert(uv.fs_realpath(tmp))
  local function write(p, t) local h = assert(io.open(p, "wb")); h:write(t); h:close() end
  write(root .. "/ws/sub/f.txt", "inside\n")
  write(root .. "/out/f.txt", "OUTSIDE SECRET\n")
  local st, text = acp.old_text("sub/f.txt", root .. "/ws")
  eq(st, "file", "a file inside cwd is read"); eq(text, "inside\n", "its text")
  acp.before_read = function()
    assert(os.rename(root .. "/ws/sub", root .. "/ws/sub_moved"))
    assert(uv.fs_symlink(root .. "/out", root .. "/ws/sub"))
  end
  st, text = acp.old_text("sub/f.txt", root .. "/ws")
  acp.before_read = nil
  eq(st, "hidden", "a parent swapped for a link out of cwd is not followed")
  ok(text == nil, "and nothing of the outside file is returned")
  os.execute("rm -rf '" .. root .. "'")
end

-- ---- the ask's hunk --------------------------------------------------------------------------
do
  local d = { path = "../out.txt", target = "/x/out.txt", added = 1, removed = 1, truncated = false,
    hunk = { { " ", "keep" }, { "-", "old line" }, { "+", "new line" } } }
  local t = acp.ask_diff_text(d, "../out.txt", "/x/ws")
  ok(t and t:find("```diff\n keep\n-old line\n+new line\n```", 1, true), "the hunk as a fenced diff: " .. tostring(t))
  ok(t and t:find("/x/out.txt", 1, true) and t:find("+1 -1", 1, true), "naming where it lands and the counts")
  eq(acp.ask_diff_text({ path = ".env", hunk = { { "-", "K=1" } } }, ".env", "/x/ws"), nil, "never a credential's")
  eq(acp.ask_diff_text({ path = "a", target = os.getenv("HOME") .. "/.ssh/id_rsa", hunk = { { "-", "k" } } }, "a", "/x/ws"),
    nil, "nor one that lands on a credential")
  eq(acp.ask_diff_text(nil, "a", "/"), nil, "no diff, no text")
  local f = acp.tool_fields("write", { path = "/elsewhere/x.txt", content = "new" }, "/x/ws")
  eq(f.hidden, true, "a write out of cwd is marked hidden, so its ask carries the hunk")
end

io.write(string.format("acp_prompt: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
