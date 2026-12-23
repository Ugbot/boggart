-- qualify.lua -- the platform qualification record (BTEST-31,
-- scripts/qualify/lib.lua): CTest's JUnit report is read correctly, a skipped
-- step can never yield a "pass" verdict, every failure lands in the ticket
-- list, and command words are quoted for both sh and cmd.exe.
--
-- Run: boggart --eval tests/qualify.lua (from the source tree)
local lib = dofile("scripts/qualify/lib.lua")
local passed, failed = 0, 0
local function ok(c, name)
  if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name) ok(a == b, name .. " (" .. tostring(a) .. " vs " .. tostring(b) .. ")") end
local function has(text, needle, name) ok(text:find(needle, 1, true) ~= nil, name .. ": missing " .. needle) end

-- Shape written by ctest --output-junit (CTest 3.21+).
local junit = [[<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="Linux-clang" tests="5" failures="1" disabled="0" skipped="1" hostname="" time="0" timestamp="">
	<testcase name="unicode" classname="unicode" time="0.2" status="run">
		<system-out>ok</system-out>
	</testcase>
	<testcase name="pty_winargs" classname="pty_winargs" time="0.01" status="run"/>
	<testcase name="jail_linux" classname="jail_linux" time="0.1" status="notrun">
		<skipped message="Skipped"/>
	</testcase>
	<testcase name="a&amp;b" classname="a&amp;b" time="3" status="fail">
		<failure message="Failed">line 3: boom</failure>
	</testcase>
	<testcase name="disabled_one" classname="disabled_one" time="0" status="disabled"/>
</testsuite>
]]
local r = lib.parse_junit(junit)
eq(r.total, 5, "junit total")
eq(r.passed, 2, "junit passed")
eq(r.failed, 1, "junit failed")
eq(r.skipped, 2, "junit skipped (notrun + disabled)")
eq(r.failures[1], "a&b", "failure name unescaped")
eq(table.concat(r.skips, ","), "jail_linux,disabled_one", "skip names in order")
eq(lib.parse_junit("").total, 0, "empty report")

local base = {
  date = "2026-12-22", sha = "0123456789abcdef", os = "Linux 6.1", arch = "aarch64",
  compiler = "clang 19", cmake = "cmake version 3.28", build_dir = "/b",
  build = { status = "pass", seconds = 300 },
  ctest = { total = 3, passed = 3, failed = 0, skipped = 0, failures = {}, skips = {} },
  steps = { { name = "ctest (full)", status = "pass" }, { name = "scripted agent session", status = "pass" },
    { name = "Studio window interaction", status = "pass" } },
}
eq(lib.verdict(base), "pass", "all steps pass")
local function with(changes)
  local copy = {}
  for k, v in pairs(base) do copy[k] = v end
  for k, v in pairs(changes) do copy[k] = v end
  return copy
end
local skipped_studio = with({ steps = { base.steps[1], base.steps[2], { name = "Studio window interaction", status = "skip", detail = "Studio not built" } } })
eq(lib.verdict(skipped_studio), "partial", "a skipped step is never a pass")
eq(lib.verdict(with({ ctest = { total = 2, passed = 1, failed = 0, skipped = 1, failures = {}, skips = { "jail_linux" } } })),
  "partial", "a skipped ctest is never a pass")
local failing = with({
  ctest = { total = 3, passed = 2, failed = 1, skipped = 0, failures = { "termctl" }, skips = {} },
  steps = { { name = "ctest (full)", status = "fail", detail = "2/3 passed" }, base.steps[2],
    { name = "Studio window interaction", status = "fail", detail = "ui-check exit 1" } },
})
eq(lib.verdict(failing), "fail", "a failed step fails the run")
eq(lib.verdict(with({ build = { status = "fail" } })), "fail", "a failed build fails the run")

local text = lib.render(failing)
has(text, "Verdict: **fail**", "verdict line")
has(text, "`0123456789abcdef`", "full source sha")
has(text, "| clang 19 |", "compiler recorded")
has(text, "- ctest termctl -- ticket: ", "failed ctest listed for a ticket")
has(text, "- Studio window interaction: ui-check exit 1 -- ticket: ", "failed step listed for a ticket")
has(lib.render(base), "## Failures to ticket\n\nNone.", "a clean run lists nothing")
has(lib.render(with({ dirty = true })), "uncommitted changes", "a dirty tree is called out")
has(lib.render(skipped_studio), "| Studio window interaction | skip |", "skip shown with its reason")
has(lib.render(with({ note = "An arm64 container, virtual display." })),
  "## Environment\n\nAn arm64 container, virtual display.\n\n| Item | Value |", "the note about the machine leads its section")
has(lib.render(base), "## Environment\n\n| Item | Value |", "no note, no gap")
eq(lib.filename(base), "2026-12-22-linux-6-1-0123456789.md", "record file name")

eq(lib.quote("plain/path_1.lua", false), "plain/path_1.lua", "sh plain word")
eq(lib.quote("it's here", false), [['it'\''s here']], "sh single quote")
eq(lib.quote("C:\\Program Files\\cl.exe", true), [["C:\Program Files\cl.exe"]], "cmd spaces quoted")
eq(lib.quote("a&b", true), [["a&b"]], "cmd metacharacter quoted")
eq(lib.quote("", true), [[""]], "cmd empty word")
ok(not pcall(lib.quote, 'say "hi"', true), "cmd refuses an embedded double quote")
eq(lib.command({ "ctest", "--test-dir", "/x y" }, false), "ctest --test-dir '/x y'", "sh command")

io.write(string.format("qualify: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
