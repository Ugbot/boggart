-- testrun/live.lua -- the test runs of this process as lines, for /test and the
-- terminal's activity strip (docs/testrun.md, "Following a run").
--
--   require("testrun.live").start()        -- once, at boot: follows testrun:*
--   live.text()                            -- the newest run, a line a suite
--   live.line(run_id, suite)               -- one suite's line, or nil
--
-- Everything shown comes from the events; no log is read.
local M = {}

M.KEEP = 4            -- runs remembered
M.STEPS = 200         -- builds and suites remembered of one run
M.WIDTH = 24          -- a name's column

local runs = {}       -- oldest first: { id, project, profile, mode, total, steps = {}, by = {}, done }

local function plain(s, n) return (tostring(s or "-"):gsub("%c", " "):sub(1, n or 60)) end

local function find(id)
  for i = #runs, 1, -1 do if runs[i].id == id then return runs[i] end end
end

local function note(name, d)
  if name == "testrun:plan" then
    runs[#runs + 1] = { id = d.run_id, project = d.project, profile = d.profile, mode = d.mode,
                        total = d.builds + d.suites, steps = {}, by = {} }
    if #runs > M.KEEP then table.remove(runs, 1) end
    return
  end
  local r = find(d.run_id)
  if not r then return end
  if name == "testrun:done" then
    r.done = d
    -- what the verdict made of each suite, which can be worse than how it ended
    for _, s in ipairs(r.steps) do if s.kind == "suite" then s.status = d.suites[s.name] or s.status end end
  elseif name == "testrun:suite_start" or name == "testrun:suite_end" then
    -- a build and a suite may share a name
    local key = d.kind .. " " .. d.suite
    local s = r.by[key]
    if not s then
      if #r.steps >= M.STEPS then return end
      s = { name = d.suite, kind = d.kind }
      r.steps[#r.steps + 1], r.by[key] = s, s
    end
    s.attempt = d.attempt
    if name == "testrun:suite_start" then s.status, s.started = "running", require("uv").hrtime() / 1e6
    else s.status, s.ms, s.flaky, s.counts = d.status, d.ms, d.flaky, d.counts end
  end
end

local function secs(ms) return string.format("%.1f s", (tonumber(ms) or 0) / 1000) end

local function step_line(s)
  local out = { string.format("%-" .. M.WIDTH .. "s %-8s", (s.kind == "build" and "build " or "") .. plain(s.name, 40), plain(s.status)) }
  local c = s.counts or {}
  if s.kind == "suite" and s.status ~= "running" then
    for _, k in ipairs({ "pass", "fail", "error", "skip", "flaky" }) do
      if (c[k] or 0) > 0 then out[#out + 1] = string.format("%d %s", c[k], k) end
    end
  end
  out[#out + 1] = secs(s.status == "running" and require("uv").hrtime() / 1e6 - s.started or s.ms)
  if (s.attempt or 1) > 1 then out[#out + 1] = "attempt " .. s.attempt end
  if s.flaky then out[#out + 1] = "[flaky]" end
  return table.concat(out, "  ")
end

function M.line(id, suite, kind)
  local r = find(id)
  local s = r and r.by[(kind or "suite") .. " " .. suite]
  return s and "test " .. step_line(s):gsub(" +", " ") or nil
end

-- The newest run, whether it goes on or has ended.
function M.text()
  local r = runs[#runs]
  if not r then return "no tests have run in this process: test_run runs them for an agent, `boggart test` in a shell" end
  local ended = 0
  for _, s in ipairs(r.steps) do if s.status ~= "running" then ended = ended + 1 end end
  local d = r.done
  local head = { "tests " .. plain(r.project), "profile " .. plain(r.profile), "mode " .. plain(r.mode),
                 d and string.upper(d.status) .. " in " .. secs(d.ms) or string.format("%d of %d done", ended, r.total) }
  if d then
    head[#head + 1] = "[sandbox " .. plain(d.sandbox) .. "]"
    if (d.tamper or 0) > 0 then head[#head + 1] = "[tamper: " .. d.tamper .. "]" end
  end
  local out = { table.concat(head, "  ") }
  for _, s in ipairs(r.steps) do out[#out + 1] = "  " .. step_line(s) end
  if #r.steps >= M.STEPS and r.total > M.STEPS then out[#out + 1] = string.format("  ... and %d more", r.total - M.STEPS) end
  if d and d.verdict then out[#out + 1] = "  verdict: " .. plain(d.verdict, 400) end
  return table.concat(out, "\n")
end

-- Follow the runs. The handle hangs off bog, so a reload replaces it.
function M.start()
  local events = require("events")
  if bog.testrun_live then events.off(bog.testrun_live) end
  bog.testrun_live = events.on("testrun:*", note, { desc = "test runs for /test", source = "testrun" })
end

return M
