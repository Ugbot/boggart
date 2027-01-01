-- goal_bench: the measure of whether splitting a goal helps (tools/goal_bench.lua)
-- measures what it says it does.
--
--   * the numbers it makes out of a goal's events, on timelines worked out by
--     hand: agents at once, time lost to work that was thrown away, time spent
--     waiting for another task, conflicts, work a review sent back;
--   * a whole run of each goal with a stand-in model whose agents leave work
--     that is known to be right (tests/fixtures/goal_bench/solve.py): the goals
--     are met, the held-back checks give full marks, and one planted mistake,
--     which the project's own check does not see, costs one mark;
--   * a task whose skill's check fails is not taken for done;
--   * three agents that change the same two files at once: what does not merge
--     is done again on top of what did, as often as it takes, and nobody is
--     needed for it (lua/goaltasks.lua).
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("goal_bench")
local ck, eq = F.ck, F.eq
F.model_life = 700

rawset(_G, "GOAL_BENCH_LIBRARY", true)
local B = dofile("tools/goal_bench.lua")

F.finish(xpcall(function()
  -- ---- the numbers ----
  local function ev(at, task, from, to, why) return { at = at, task = task, from = from, to = to, why = why } end
  local two = { a = {}, b = {} }
  local r = B.timeline({ ev(0, "a", "pending", "running"), ev(0, "b", "pending", "running"), ev(10, "a", "running", "reviewing"),
    ev(12, "a", "reviewing", "accepted"), ev(20, "b", "running", "reviewing"), ev(22, "b", "reviewing", "accepted") }, two, 2, 0, 24)
  eq(r.agent_s, 34, "two agents: 12 s and 22 s of work"); eq(r.useful, 1.42, "is 1.42 at once over 24 s")
  eq(r.peak, 2, "two at most"); eq(r.lost_s, 0, "nothing lost"); eq(r.blocked_s, 0, "nothing waited")
  eq(r.alone_s, 10, "10 s with one agent")

  r = B.timeline({ ev(0, "a", "pending", "running"), ev(8, "a", "running", "reviewing"), ev(10, "a", "reviewing", "accepted"),
    ev(11, "b", "pending", "running"), ev(20, "b", "running", "accepted") }, { a = {}, b = { "a" } }, 2, 0, 20)
  eq(r.blocked_s, 10, "b waits while a is worked on, with room for a second agent"); eq(r.peak, 1, "one at a time")
  r = B.timeline({ ev(0, "a", "pending", "running"), ev(10, "a", "running", "accepted") }, { a = {}, b = { "a" } }, 1, 0, 10)
  eq(r.blocked_s, 0, "with room for one only, nothing is held up")

  r = B.timeline({ ev(0, "a", "pending", "running"), ev(0, "b", "pending", "running"), ev(10, "a", "running", "reviewing"),
    ev(10, "b", "running", "reviewing"), ev(12, "a", "reviewing", "accepted"), ev(12, "b", "reviewing", "accepted"),
    ev(13, "b", "accepted", "pending", "it does not merge with the work already in: x"), ev(13, "b", "pending", "running"),
    ev(23, "b", "running", "reviewing"), ev(25, "b", "reviewing", "accepted") }, two, 2, 0, 25)
  eq(r.conflicts, 1, "a merge that failed is a conflict"); eq(r.lost_s, 12, "and its 12 s were for nothing")
  eq(r.agent_s, 36, "though they were worked"); eq(r.useful, 0.96, "so 0.96 useful agents at once")

  r = B.timeline({ ev(0, "a", "pending", "running"), ev(5, "a", "running", "reviewing"), ev(6, "a", "reviewing", "pending", "review: no"),
    ev(6, "a", "pending", "running"), ev(9, "a", "running", "reviewing"), ev(10, "a", "reviewing", "accepted") }, { a = {} }, 1, 0, 10)
  eq(r.sent_back, 1, "work a review sent back"); eq(r.lost_s, 0, "is gone on with, not lost")
  r = B.timeline({ ev(0, "a", "pending", "running"), ev(4, "a", "running", "pending", "it changed nothing"), ev(4, "a", "pending", "running"),
    ev(9, "a", "running", "failed", "it failed") }, { a = {} }, 1, 0, 9)
  eq(r.failed, 2, "two tries that failed"); eq(r.lost_s, 9, "are lost, both"); eq(r.useful, 0, "and nothing was useful")
  r = B.timeline({ ev(0, "a", "pending", "running") }, { a = {} }, 1, 0, 7)
  eq(r.lost_s, 7, "nor is work that a deadline cut off")

  -- ---- both goals, with agents that are right ----
  local solve = "python3 " .. F.q(F.cwd .. "/tests/fixtures/goal_bench/solve.py") .. " "
  local function does(what) return { tool_use = { id = "toolu_" .. what:gsub("%W", "_"), name = "bash", input = { command = solve .. what } } } end
  -- every prompt also names the other tasks; its own comes first, before a blank line
  local function module(name)
    return "Write the module `" .. name .. "` as BRIEF.md specifies it, export its functions in kit/__init__.py and add its "
      .. "line to CHANGES.md.\n\nThis is one part"
  end
  local yes = { text = json.encode({ accept = true, summary = "as asked", findings = json.array }) }
  -- replies for `name` in the serial run (first), then in the parallel one, where it may be done three times
  local function does_all(name, first)
    local out = first or { does(name), { text = "done" } }
    for _ = 1, 3 do out[#out + 1] = does(name); out[#out + 1] = { text = "done" } end
    return out
  end
  F.start_model({ routes = {
    { match = "Review one task's work", replies = { yes }, ["repeat"] = true },
    { match = "1. Write sheets/halden.md", replies = { does("slip:halden norrby tessaro brief"), { text = "all done" } } },
    { match = module("duration"), replies = does_all("duration") },
    { match = module("wildcard"), replies = does_all("wildcard") },
    -- says it is done and wrote nothing right: the skill's check says no
    { match = module("table"), replies = does_all("table", {
      { tool_use = { id = "toolu_t0", name = "write", input = { path = "kit/table.py", content = "def render(rows):\n    return ''\n" } } },
      { text = "done" }, does("table"), { text = "done" } }) },
    { match = module("report"), replies = does_all("report") },
  } })
  local function bench(env)
    local out, code = F.shc(string.format("%s BOGGART_PERM_MODE=auto GOAL_BENCH_OUT=%s %s %s --eval tools/goal_bench.lua </dev/null",
      F.env, F.q(F.root .. "/out"), env, F.q(F.bin)))
    eq(code, 0, "the bench ends: " .. F.oneline(out))
    local okj, all = pcall(json.decode, F.read(F.root .. "/out/runs.json") or "")
    return okj and all.runs or {}, out
  end
  local runs, said = bench("ANTHROPIC_MODEL=claude-test-local GOAL_BENCH_GOALS=software GOAL_BENCH_ARMS=serial")
  local S = runs[1] or { spent = {}, missed = {} }
  ck(S.met, "the software goal is met: " .. F.oneline(said))
  eq(S.score, 69, "with full marks: " .. table.concat(S.missed, "; ")); eq(S.of, 69, "of 69")
  eq(S.peak, 1, "one agent at a time"); eq(S.conflicts, 0, "so nothing met in a merge"); eq(S.need_person, 0, "and nobody was needed")
  eq(S.asks, 0, "no agent was refused a file of its own tree")
  eq(S.failed, 1, "the task whose check failed was tried again"); ck((S.lost_s or 0) > 0, "and its first try counts as lost")
  ck((S.spent.calls or 0) >= 12, "the model calls are counted: " .. tostring(S.spent.calls))
  eq(S.spent.input_tokens and S.spent.input_tokens > 0, true, "with their tokens")

  runs, said = bench("ANTHROPIC_MODEL=claude-test-local GOAL_BENCH_GOALS=software GOAL_BENCH_ARMS=parallel")
  local P = runs[1] or { spent = {}, missed = {} }
  ck(P.met, "three at once meet it as well: " .. F.oneline(said:sub(-1500)))
  eq(P.score, 69, "with full marks: " .. table.concat(P.missed, "; "))
  eq(P.peak, 3, "three agents at once"); ck((P.conflicts or 0) >= 2, "whose work met in the merge: " .. tostring(P.conflicts))
  eq(P.asks, 0, "and nothing was asked")
  eq(P.need_person, 0, "and that needed nobody"); ck((P.lost_s or 0) > 0, "though it cost the time of doing it again")

  runs, said = bench("ANTHROPIC_MODEL=claude-test-local GOAL_BENCH_GOALS=knowledge GOAL_BENCH_ARMS=whole")
  local K = runs[1] or { spent = {}, missed = {} }
  ck(K.met, "the other goal is met too: " .. F.oneline(said))
  eq(K.score, 47, "one planted mistake"); eq(K.of, 48, "costs one mark")
  eq(K.missed and K.missed[1], "halden: Contact is Ida Brekke, not Jonas Lie", "which is named")
  ck(said:find("| knowledge | whole | 1 | 1 | 98%", 1, true), "and is in the report: " .. F.oneline(said:sub(-900)))
end, debug.traceback))
