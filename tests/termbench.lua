-- Headless measurements must exercise the real parser and must fail honestly.
package.path = "tools/?.lua;tools/?/init.lua;" .. package.path
local runner = require "termbench.runner"
local scenarios = require "termbench.scenarios"
local backend = require "termbench.backends.lua"
assert(backend.name=='studio-lua-reference' and backend.source.path=='tools/termbench/reference/terminalview-v1.lua')
assert(backend.source.sha256=='74b819186f68abd48ee7db85fbe12ef50cd9fcc148d11b022f35a020880a38b7','historical parser reference changed')
local native = require "termbench.backends.native"
local json = require "json"
local passed = 0
local function check(c, name) assert(c, name); passed = passed + 1 end
local function rejects(fn, name) check(not pcall(fn), name) end

local cases = scenarios.generate(2048)
check(#cases == 5, "all five workloads")
for i, case in ipairs(cases) do
  check(case.data == scenarios.generate(2048)[i].data, "deterministic " .. case.name)
  check(#case.data >= 2048, "complete units reach the byte target")
  check(utf8.len(case.data) ~= nil, "corpus does not truncate UTF-8")
  check(runner.check_stream(backend, case, { cols = 80, rows = 24 }, 7),
    "fragmentation preserves all state: " .. case.name)
end
for _, case in ipairs(cases) do
  check(runner.check_stream(native, case, { cols = 80, rows = 24 }, 1), "native stream: " .. case.name)
end
check(native.features.alt_screen and native.features.truecolor and native.features.wide and native.features.graphemes,
  "native feature boundary is explicit")
local identified = {}
for _, file in ipairs(native.source.files) do
  check(not identified[file.path], "source identities are unique: " .. file.path)
  identified[file.path] = true
end
for _, path in ipairs({ "src/lvt.c", "src/bunicode_data.h", "src/lgrapheme.c",
  "src/lpage_resize.c", "src/lpage_layout.c", "src/lpage_layout.h", "src/lterminal.c" }) do
  check(identified[path], "native identifies compiled terminal source: " .. path)
end
local terminal = require "terminal"
local saved_source = terminal.source
terminal.source = function()
  return { files = { { path = "src/lvt.c", sha256 = ("0"):rep(64) } } }
end
package.loaded["termbench.backends.native"] = nil
rejects(function() require "termbench.backends.native" end, "stale executable must not produce a speed claim")
terminal.source = saved_source
package.loaded["termbench.backends.native"] = native
local t = backend.new { cols = 8, rows = 3 }
t:feed("abc\r\n\27[31mX\27[0m\27[1;2HZ")
local s = t:snapshot()
check(s.screen[1][1].ch == "a" and s.screen[1][2].ch == "Z", "cursor addressing changes the grid")
check(s.screen[2][1].ch == "X" and s.screen[2][1].fg == 1, "real parser keeps colour")
check(s.cursor.row == 1 and s.cursor.col == 3, "cursor is screen-relative")
t:feed("\27[3;1H" .. ("line\r\n"):rep(2200))
s = t:snapshot()
check(#s.scrollback == 2000 and #s.screen == 3, "scrollback remains bounded")
t:close()
check(not backend.features.alt_screen and not backend.features.truecolor,
  "toy limitations are reported")
check(#backend.source.sha256 == 64, "report identifies exact parser source")
check(package.loaded["core.terminalview"] == nil, "adapter does not pollute studio module cache")

-- A fake clock/backend isolates accounting from machine speed. The runner
-- still has to feed every byte, reject a broken stream, and enforce budgets.
local tick, feeds, closes = 0, 0, 0
local fake = { name = "counter", features = {} }
function fake.new()
  local count = 0
  return {
    feed = function(_, bytes) count = count + #bytes; feeds = feeds + #bytes end,
    snapshot = function() return { bytes = count } end,
    close = function() closes = closes + 1 end,
  }
end
local report = runner.run(fake, {
  bytes = 100, samples = 3, chunk = 7, scenario = "plain",
  clock = function() tick = tick + 1000000; return tick end,
})
local r = report.results[1]
check(r.bytes >= 100 and r.samples_ns[1] == 1000000, "timing and byte accounting")
check(math.abs(r.mbps - r.bytes / 1000) < 1e-9, "decimal MB/s")
check(feeds == r.bytes * 6 and closes == 6, "two validation runs, warmup and three samples close")
check(json.decode(json.encode(report)).schema == 1, "report round-trips as JSON")
check(#r.corpus_sha256 == 64, "report identifies the measured corpus")
rejects(function() runner.run(fake, { bytes = 100, samples = 1,
  scenario = "plain", clock = function() tick = tick + 1000000; return tick end,
  budgets = { plain = { min_mbps = 1e9 } } }) end, "budget regression fails")
-- One sample in three left alone by the rest of the machine is enough to pass;
-- a slowdown that is in every sample is not.
local function uneven(...)
  local costs, sample, open = { ... }, 0, false
  return function()
    if open then tick = tick + costs[sample] * 1000000 else sample = sample + 1 end
    open = not open
    return tick
  end
end
local contended = runner.run(fake, { bytes = 100, samples = 3, scenario = "plain", clock = uneven(4, 1, 4),
  budgets = { plain = { min_mbps = r.mbps * 0.9 } } }).results[1]
check(contended.budget_passed and contended.best_mbps > contended.mbps * 3.9, "the fastest sample is held to the budget")
rejects(function() runner.run(fake, { bytes = 100, samples = 3, scenario = "plain", clock = uneven(2, 2, 2),
  budgets = { plain = { min_mbps = r.mbps * 0.9 } } }) end, "half the speed in every sample fails")
-- The injected delay lands inside the timed region of the named scenario
-- only, so a gate run with it fails on that scenario and no other (BMUX-12).
local slept = 0
local function fake_clock() tick = tick + 1000000; return tick end
local slowed = runner.run(fake, { bytes = 100, samples = 2, chunk = 7, scenario = "plain",
  clock = function() tick = tick + slept * 1000000; slept = 0; return fake_clock() end,
  sleep = function(ms) slept = slept + ms end, inject_delay_ms = 5 })
check(slowed.results[1].samples_ns[1] > 5000000, "injected delay is timed")
check(slowed.injected_delay.ms == 5 and slowed.injected_delay.scenario == "all", "report records the injection")
local ok_slow, slow_err = pcall(runner.run, fake, { bytes = 100, samples = 1, scenario = "plain",
  clock = function() tick = tick + slept * 1000000; slept = 0; return fake_clock() end,
  sleep = function(ms) slept = slept + ms end, inject_delay_ms = 50, inject_scenario = "plain",
  budgets = { plain = { min_mbps = 0.01 } } })
check(not ok_slow and tostring(slow_err):find("plain: [%d.]+ MB/s below", 1) ~= nil, "slowed scenario is named in the failure")
local other = runner.run(fake, { bytes = 100, samples = 1, chunk = 7,
  clock = fake_clock, sleep = function() error("slept outside the named scenario") end,
  inject_delay_ms = 50, inject_scenario = "plain", scenario = "scroll" })
check(other.results[1].scenario == "scroll", "other scenarios are not slowed")
-- The gate times CPU so a loaded machine cannot fail it; a CPU-clock delay
-- must spin, since sleeping costs no CPU and would never trip the budget.
local cpu_report = runner.run(fake, { bytes = 100, samples = 1, scenario = "plain",
  clock = "cpu", inject_delay_ms = 20 })
check(cpu_report.clock == "cpu" and cpu_report.results[1].median_ns >= 20e6, "CPU clock counts a spun delay")
check(report.clock == "wall", "wall clock is the default")
rejects(function() runner.run(fake, { inject_delay_ms = 1, inject_scenario = "typo" }) end,
  "unknown inject scenario rejected")
rejects(function() runner.run(fake, { inject_delay_ms = -1 }) end, "negative injected delay rejected")
rejects(function() runner.run(fake, { samples = 0 }) end, "zero samples rejected")
rejects(function() runner.run(fake, { chunk = 0 }) end, "zero chunk rejected")
rejects(function() runner.run(fake, { bytes = -1 }) end, "negative byte target rejected")
rejects(function() runner.run(fake, { scenario = "missing" }) end, "unknown scenario rejected")
rejects(function() runner.run(fake, { budgets = { typo = { min_mbps = 1 } } }) end,
  "misspelled budget cannot silently pass")
rejects(function() runner.run(fake, { scenario = "plain",
  budgets = { scroll = { min_mbps = 1 } } }) end, "excluded budget cannot silently pass")
-- One file has the floors of every processor, whoever names it: a gate that read
-- the file itself used to get Apple Silicon's floors on an Intel machine.
local both = { plain = { min_mbps = { arm64 = 700, x86_64 = 230 } }, scroll = { min_mbps = 5 } }
for machine, floor in pairs({ arm64 = 700, aarch64 = 700, x86_64 = 230, AMD64 = 230 }) do
  local own = runner.budgets_for(both, machine)
  check(own.plain.min_mbps == floor and own.scroll.min_mbps == 5, "the floors of " .. machine)
end
check(type(both.plain.min_mbps) == "table", "the file's own table is left alone")
rejects(function() runner.budgets_for(both, "riscv64") end, "a processor without a floor cannot silently pass")
rejects(function() runner.run(fake, { budgets = runner.budgets_for(
  { plain = { min_mbps = { arm64 = 1 }, typo = 1 } }, "arm64") }) end, "an unknown field is still refused")
do
  local file = assert(io.open("tools/termbench/ci-budgets.json", "rb"))
  local kept = require("json").decode(file:read("a")); file:close()
  for _, machine in ipairs({ "arm64", "x86_64" }) do
    local own = runner.budgets_for(kept, machine)
    for _, case in ipairs(cases) do
      check(own[case.name] and own[case.name].min_mbps > 0, "a floor for " .. case.name .. " on " .. machine)
    end
  end
end
rejects(function() runner.check_stream(fake, cases[1], {}, 0) end, "zero validation chunk rejected")
rejects(function() runner.run(backend, { bytes = 100, samples = 1,
  scenario = "alt-screen", require_features = true }) end, "conformance requirement refuses toy")
local broken = { name = "broken", features = {} }
function broken.new()
  local calls = 0
  return { feed = function() calls = calls + 1 end,
    snapshot = function() return { calls = calls } end, close = function() end }
end
rejects(function() runner.check_stream(broken, cases[1], {}, 7) end,
  "chunk-dependent state fails before any timing")
io.write(string.format("termbench: %d passed\n", passed))
