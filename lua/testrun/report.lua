-- testrun/report.lua -- what a verdict leaves behind (docs/testrun.md, "Verdict").
--
--   local report = require("testrun.report")
--   local paths = report.write(v, res.dir)   -- verdict.json, merged.junit.xml, testlog.jsonl
--   local id, err = report.record(v)         -- one evidence row, redacted
--   local text = report.summary(v, paths)    -- at most 40 lines, for an agent
--
-- Everything here reads the verdict record (testrun.verdict), never the logs:
-- the record's text has already been scrubbed by testrun.redact.
local json = require("json")

local M = {}

M.MAX_LINES = 40
M.MAX_LINE = 200
-- Failing tests carried in the evidence row (all of them are in verdict.json).
M.EVIDENCE_TESTS = 20

local function null(x) return x == nil or x == json.null end
local function list(t) if t == json.array or null(t) then return {} end return t end

-- ---- JUnit ------------------------------------------------------------------------

local XML_ESC = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&apos;" }
local function xml(s)
  s = tostring(s == nil and "" or s)
  -- Control characters other than tab, newline and CR are not legal XML 1.0.
  s = s:gsub("[%z\1-\8\11\12\14-\31]", "?")
  return (s:gsub("[&<>\"']", XML_ESC))
end

local function secs(ms) return string.format("%.3f", (tonumber(ms) or 0) / 1000) end

-- junit(v) -> text of merged.junit.xml: one <testsuite> per suite, one
-- <testcase classname="<suite>" name="<test id>"> per parsed test. A build or
-- suite that did not pass and has no test records of its own (not run, timed
-- out, an unbelievable report) is written as one testcase named
-- "build:<name>" or "suite:<name>" under classname "testrun", so the file never
-- looks greener than the verdict.
function M.junit(v)
  local by_suite, order = {}, {}
  for _, t in ipairs(list(v.tests)) do
    if not by_suite[t.suite] then by_suite[t.suite] = {}; order[#order + 1] = t.suite end
    local b = by_suite[t.suite]
    b[#b + 1] = t
  end
  local out = { '<?xml version="1.0" encoding="UTF-8"?>' }
  local all = { tests = 0, failures = 0, errors = 0, skipped = 0 }
  local blocks = {}
  local function suite_block(name, cases, ms)
    local c = { tests = #cases, failures = 0, errors = 0, skipped = 0 }
    local lines = {}
    for _, t in ipairs(cases) do
      local head = string.format('    <testcase classname="%s" name="%s" time="%s"', xml(t.classname or name),
        xml(t.id), secs(t.ms))
      local msg = null(t.message) and "" or t.message
      if t.status == "fail" then
        c.failures = c.failures + 1
        lines[#lines + 1] = head .. '>'
        lines[#lines + 1] = string.format('      <failure message="%s"/>', xml(msg))
        lines[#lines + 1] = '    </testcase>'
      elseif t.status == "error" or t.status == "flaky" then
        -- A flake as an error: this file is never greener than the verdict.
        if t.status == "flaky" then msg = "flaky: failed, then passed when run again" .. (msg ~= "" and ": " .. msg or "") end
        c.errors = c.errors + 1
        lines[#lines + 1] = head .. '>'
        lines[#lines + 1] = string.format('      <error message="%s"/>', xml(msg))
        lines[#lines + 1] = '    </testcase>'
      elseif t.status == "skip" then
        c.skipped = c.skipped + 1
        lines[#lines + 1] = head .. '>'
        lines[#lines + 1] = string.format('      <skipped message="%s"/>', xml(msg))
        lines[#lines + 1] = '    </testcase>'
      else
        lines[#lines + 1] = head .. '/>'
      end
    end
    for k, n in pairs(c) do all[k] = all[k] + n end
    blocks[#blocks + 1] = string.format('  <testsuite name="%s" tests="%d" failures="%d" errors="%d" skipped="%d" time="%s">',
      xml(name), c.tests, c.failures, c.errors, c.skipped, secs(ms))
    for _, l in ipairs(lines) do blocks[#blocks + 1] = l end
    blocks[#blocks + 1] = '  </testsuite>'
  end
  local synthetic = {}
  for _, kind in ipairs({ "builds", "suites" }) do
    for _, s in ipairs(list(v[kind])) do
      local has = by_suite[s.name] and s.kind == "suite"
      if s.verdict ~= "pass" and not has then
        local r = list(s.reasons)
        synthetic[#synthetic + 1] = {
          classname = "testrun", id = s.kind .. ":" .. s.name, ms = s.ms,
          status = (s.verdict == "fail") and "fail" or "error",
          message = s.status .. ": " .. tostring(r[#r] or s.rule),
        }
      end
    end
  end
  local ms_of = {}
  for _, s in ipairs(list(v.suites)) do ms_of[s.name] = s.ms end
  for _, name in ipairs(order) do suite_block(name, by_suite[name], ms_of[name]) end
  if #synthetic > 0 then suite_block("testrun", synthetic, 0) end
  out[#out + 1] = string.format('<testsuites name="%s" tests="%d" failures="%d" errors="%d" skipped="%d" time="%s">',
    xml(null(v.project) and "testrun" or v.project), all.tests, all.failures, all.errors, all.skipped, secs(v.ms))
  for _, b in ipairs(blocks) do out[#out + 1] = b end
  out[#out + 1] = '</testsuites>'
  return table.concat(out, "\n") .. "\n"
end

-- ---- JSONL ------------------------------------------------------------------------

-- jsonl(v) -> text of testlog.jsonl: a "run" line, a "step" line per build and
-- suite (then a "rerun" line per failed test run again alone, with the tests
-- that process really ran), a "test" line per test, and a closing "verdict" line.
function M.jsonl(v)
  local lines = {}
  local function emit(t) lines[#lines + 1] = json.encode(t) end
  emit({ event = "run", schema = v.schema, run_id = v.run_id, project = v.project, profile = v.profile,
         mode = v.mode, seed = v.seed, cell = v.cell, started = v.started, plan_digest = v.plan_digest })
  for _, kind in ipairs({ "builds", "suites" }) do
    for _, s in ipairs(list(v[kind])) do
      emit({ event = "step", kind = s.kind, name = s.name, status = s.status, verdict = s.verdict, rule = s.rule,
             trust = s.trust, code = s.code, ms = s.ms, counts = s.counts, attempts = s.attempts, flaky = s.flaky,
             flaky_level = s.flaky_level })
      for _, r in ipairs(list(s.reruns)) do
        emit({ event = "rerun", suite = s.name, test = r.test, attempt = r.attempt, status = r.status, code = r.code,
               ms = r.ms, ran = r.ran })
      end
    end
  end
  if not null(v.baseline) then
    emit({ event = "baseline", sha = v.baseline.sha, key = v.baseline.key, cached = v.baseline.cached,
           error = v.baseline.error })
    -- what ran in the base worktree; nothing did when the result was cached
    for _, kind in ipairs({ "builds", "suites" }) do
      for _, s in ipairs(v.baseline.cached and {} or list(v.baseline[kind])) do
        emit({ event = "step", tree = "base", kind = kind == "builds" and "build" or "suite", name = s.name,
               status = s.status, new = s.new, code = s.code, ms = s.ms })
      end
    end
  end
  for _, t in ipairs(list(v.tests)) do
    emit({ event = "test", suite = t.suite, id = t.id, status = t.status, ms = t.ms })
  end
  emit({ event = "verdict", run_id = v.run_id, status = v.status, exit_code = v.exit_code, counts = v.counts,
         ms = v.ms })
  return table.concat(lines, "\n") .. "\n"
end

-- ---- files -------------------------------------------------------------------------

local function write_file(path, text)
  local tmp = path .. ".tmp"
  local f, err = io.open(tmp, "wb")
  if not f then return nil, err end
  local ok, werr = f:write(text)
  f:close()
  if not ok then os.remove(tmp); return nil, werr end
  local okr, rerr = os.rename(tmp, path)
  if not okr then os.remove(tmp); return nil, rerr end
  return true
end

-- write(v, dir) -> { verdict =, junit =, jsonl = } paths, or nil, err. Each
-- file is written whole and renamed into place. The run dir must exist: a run
-- stopped before it started (the disk floor) creates nothing, and neither does
-- its verdict.
function M.write(v, dir)
  if type(dir) ~= "string" or dir == "" then return nil, "no run dir" end
  if sys.stat(dir) ~= "dir" then return nil, "the run dir was not created: " .. dir end
  local paths = { verdict = dir .. "/verdict.json", junit = dir .. "/merged.junit.xml", jsonl = dir .. "/testlog.jsonl" }
  local ok, err = write_file(paths.verdict, json.encode(v) .. "\n")
  if not ok then return nil, "verdict.json: " .. tostring(err) end
  ok, err = write_file(paths.junit, M.junit(v))
  if not ok then return nil, "merged.junit.xml: " .. tostring(err) end
  ok, err = write_file(paths.jsonl, M.jsonl(v))
  if not ok then return nil, "testlog.jsonl: " .. tostring(err) end
  return paths
end

-- ---- evidence ----------------------------------------------------------------------

-- The evidence payload: the record without the full test list, plus the first
-- failing tests. verdict.json holds everything. `secret_ok` goes in as the
-- list of admitted names (env_admitted): the evidence module treats every
-- value under a secret-looking key as a credential and would learn the
-- reasons as secrets to scrub from every later row.
function M.evidence_payload(v)
  local p = {}
  for k, x in pairs(v) do if k ~= "tests" and k ~= "secret_ok" then p[k] = x end end
  -- the tests that stayed green are only counted
  if not null(v.p2p) then
    p.p2p, p.p2p_count = {}, #list(v.p2p)
    for _, t in ipairs(list(v.p2p)) do if t.head ~= "pass" then p.p2p[#p.p2p + 1] = t end end
    if #p.p2p == 0 then p.p2p = json.array end
  end
  -- the start hashes can be thousands; start_digest stands for them
  if not null(v.protected) then
    p.protected = {}
    for k, x in pairs(v.protected) do if k ~= "start" then p.protected[k] = x end end
    local changed = list(v.protected.changed)
    if #changed > 20 then p.protected.changed, p.protected.changed_count = { table.unpack(changed, 1, 20) }, #changed end
  end
  local admitted = {}
  for k in pairs(type(v.secret_ok) == "table" and v.secret_ok or {}) do admitted[#admitted + 1] = k end
  table.sort(admitted)
  p.env_admitted = #admitted > 0 and admitted or json.array
  local failing, n = {}, 0
  for _, t in ipairs(list(v.tests)) do
    if t.status == "fail" or t.status == "error" then
      n = n + 1
      if #failing < M.EVIDENCE_TESTS then failing[#failing + 1] = t end
    end
  end
  p.failing_tests = #failing > 0 and failing or json.array
  p.failing_count = n
  return p
end

-- record(v) -> event_id | nil, err. Appends kind "testrun.verdict" under the
-- verdict's run_id. The evidence module redacts again on the way in.
function M.record(v)
  local okm, evidence = pcall(require, "evidence")
  if not okm then return nil, "evidence module unavailable" end
  return evidence.append({ run_id = v.run_id, kind = "testrun.verdict", payload = M.evidence_payload(v),
                           provenance = { observation = "testrun" } })
end

-- ---- summary -----------------------------------------------------------------------

local function line_of(s)
  s = tostring(s):gsub("%c+", " ")
  if #s > M.MAX_LINE then s = s:sub(1, M.MAX_LINE - 3) .. "..." end
  return s
end

-- A path loses its head, not its tail: the file name is what the reader acts on,
-- and a deep build directory (CI scratch dirs) pushed "verdict.json" off the end.
local function path_line(label, path)
  local s = label .. tostring(path):gsub("[\r\n]+", " ")
  if #s <= M.MAX_LINE then return s end
  return label .. "..." .. s:sub(#s - (M.MAX_LINE - #label - 3) + 1)
end
M._path_line = path_line

-- summary(v, paths) -> text of at most MAX_LINES lines for an agent: the
-- status and counts, the reasons, each suite that did not pass, the first
-- failing tests, and where verdict.json is.
function M.summary(v, paths, max_lines)
  max_lines = max_lines or M.MAX_LINES
  local head, body, tailv = {}, {}, {}
  local c = v.counts or {}
  local sc, tc = c.suites or {}, c.tests or {}
  head[#head + 1] = line_of(string.format("testrun %s (exit %d) run %s profile %s mode %s",
    string.upper(v.status), v.exit_code, tostring(v.run_id), null(v.profile) and "-" or v.profile, v.mode))
  local function flaky(n) return (n or 0) > 0 and string.format(", %d flaky", n) or "" end
  head[#head + 1] = line_of(string.format("suites: %d pass, %d fail, %d inconclusive, %d infra%s; tests: %d pass, %d fail, %d error, %d skip%s; sandbox %s",
    sc.pass or 0, sc.fail or 0, sc.inconclusive or 0, sc.infra or 0, flaky(sc.flaky), tc.pass or 0, tc.fail or 0,
    tc.error or 0, tc.skip or 0, flaky(tc.flaky), v.sandbox))
  local cached = {}
  for _, s in ipairs(list(v.suites)) do if s.cached then cached[#cached + 1] = s.name .. " (" .. s.cached_from .. ")" end end
  if #cached > 0 then head[#head + 1] = line_of("not run again, their inputs have not changed since: " .. table.concat(cached, ", ")) end
  local a = v.selection.affected
  if a and #list(a.left_out) > 0 then
    head[#head + 1] = line_of(string.format("not touched by the %d files changed since %s: %s", a.changed, a.base:sub(1, 12), table.concat(a.left_out, ", ")))
  end
  if a and #list(a.unclaimed) > 0 then head[#head + 1] = line_of("changed, and no suite's input: " .. table.concat(a.unclaimed, ", ")) end
  -- whole: its end says who can allow more
  if v.sandbox_said then tailv[1] = (v.sandbox_said:gsub("%c+", " ")) end
  if paths and paths.verdict then tailv[#tailv + 1] = path_line("verdict: ", paths.verdict) end

  for _, r in ipairs(list(v.reasons)) do body[#body + 1] = { kind = "reason", text = "- " .. r } end
  local failing = {}
  for _, t in ipairs(list(v.tests)) do
    if t.status == "fail" or t.status == "error" then failing[#failing + 1] = t end
  end
  for _, t in ipairs(failing) do
    local msg = null(t.message) and "" or (": " .. t.message)
    body[#body + 1] = { kind = "test", text = string.format("  %s %s::%s%s", t.status, t.suite, t.id, msg) }
  end

  local room = max_lines - #head - #tailv
  local out = {}
  for _, l in ipairs(head) do out[#out + 1] = l end
  local shown = 0
  -- Reasons first, then failing tests; whatever does not fit is counted on
  -- one line, which the room above already allows for.
  for i, b in ipairs(body) do
    local left = #body - i + 1
    if room - shown <= 1 and left > 1 then
      local rs, ts = 0, 0
      for j = i, #body do if body[j].kind == "reason" then rs = rs + 1 else ts = ts + 1 end end
      local parts = {}
      if rs > 0 then parts[#parts + 1] = string.format("%d more reasons", rs) end
      if ts > 0 then parts[#parts + 1] = string.format("%d more failing tests", ts) end
      out[#out + 1] = line_of("... " .. table.concat(parts, " and ") .. " in verdict.json")
      shown = shown + 1
      break
    end
    out[#out + 1] = line_of(b.text)
    shown = shown + 1
  end
  for _, l in ipairs(tailv) do out[#out + 1] = l end
  return table.concat(out, "\n")
end

return M
