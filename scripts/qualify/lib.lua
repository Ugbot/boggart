-- scripts/qualify/lib.lua -- the pure half of the platform qualification run
-- (BTEST-31): parse CTest's JUnit report, decide the verdict, render the
-- record. scripts/qualify/run.lua does the I/O; tests/qualify.lua tests this.
--
-- A qualification record is evidence, so it never rounds up: a step that did
-- not run is "skip" with the reason, and any skip makes the verdict "partial",
-- never "pass".
local M = {}

local function attr(tag, name)
  return tag:match("%s" .. name .. "=\"([^\"]*)\"")
end
local function unescape(s)
  return (s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", "\""):gsub("&apos;", "'"):gsub("&amp;", "&"))
end

-- CTest writes one <testcase> per test, self-closing when it passed and
-- carrying <failure> or <skipped> (or status="fail"/"notrun") otherwise.
function M.parse_junit(xml)
  local r = { total = 0, passed = 0, failed = 0, skipped = 0, failures = {}, skips = {} }
  local at = 1
  while true do
    local s, e = xml:find("<testcase[%s>/].->", at)
    if not s then break end
    local tag = xml:sub(s, e)
    local body = ""
    if not tag:find("/>$") then
      local close_s, close_e = xml:find("</testcase>", e + 1, true)
      body = xml:sub(e + 1, (close_s or #xml + 1) - 1)
      e = close_e or #xml
    end
    local name = unescape(attr(tag, "name") or "?")
    local status = attr(tag, "status")
    r.total = r.total + 1
    if body:find("<failure", 1, true) or body:find("<error", 1, true) or status == "fail" then
      r.failed = r.failed + 1; r.failures[#r.failures + 1] = name
    elseif body:find("<skipped", 1, true) or status == "notrun" or status == "disabled" then
      r.skipped = r.skipped + 1; r.skips[#r.skips + 1] = name
    else
      r.passed = r.passed + 1
    end
    at = e + 1
  end
  return r
end

function M.verdict(record)
  local skipped = false
  if record.build and record.build.status ~= "pass" then return "fail" end
  for _, step in ipairs(record.steps or {}) do
    if step.status == "fail" then return "fail" end
    if step.status ~= "pass" then skipped = true end
  end
  if record.ctest and record.ctest.skipped > 0 then skipped = true end
  return skipped and "partial" or "pass"
end

local function slug(s)
  return (tostring(s or "unknown"):lower():gsub("[^%w]+", "-"):gsub("^-+", ""):gsub("-+$", ""))
end
function M.filename(record)
  return string.format("%s-%s-%s.md", record.date, slug(record.os), (record.sha or "unknown"):sub(1, 10))
end

-- Shell words for os.execute. cmd.exe has no single quotes and treats only
-- double quotes specially; a double quote inside a word cannot be passed
-- safely there, so it is refused rather than mangled.
function M.quote(word, windows)
  word = tostring(word)
  if windows then
    assert(not word:find('"', 1, true), "qualify: a double quote cannot be quoted for cmd.exe: " .. word)
    if word:find("[%s&|<>^%%]") or word == "" then return '"' .. word .. '"' end
    return word
  end
  if word:match("^[%w%-%./_=:,+@]+$") then return word end
  return "'" .. word:gsub("'", "'\\''") .. "'"
end
function M.command(words, windows)
  local out = {}
  for i, w in ipairs(words) do out[i] = M.quote(w, windows) end
  return table.concat(out, " ")
end

local function cell(s) return (tostring(s or ""):gsub("|", "\\|"):gsub("\n", " ")) end

function M.render(record)
  local v = M.verdict(record)
  local lines = {
    string.format("# %s qualification, %s", record.os or "unknown", record.date),
    "",
    string.format("Verdict: **%s**. Source `%s`%s.", v, record.sha or "unknown",
      record.dirty and " with uncommitted changes (not a clean qualification)" or ""),
    "",
    "Written by `scripts/qualify.sh` / `scripts/qualify.ps1` (BTEST-31). A skipped",
    "step is not qualified; any skip makes the verdict partial.",
    "",
    "## Environment",
    "",
  }
  if record.note then
    lines[#lines + 1] = tostring(record.note)
    lines[#lines + 1] = ""
  end
  for _, l in ipairs({
    "| Item | Value |", "|---|---|",
    "| OS | " .. cell(record.os) .. " |",
    "| Architecture | " .. cell(record.arch) .. " |",
    "| Compiler | " .. cell(record.compiler) .. " |",
    "| CMake | " .. cell(record.cmake) .. " |",
    "| Build directory | " .. cell(record.build_dir) .. " |",
    "",
    "## Steps",
    "",
    "| Step | Result | Seconds | Detail |", "|---|---|---|---|",
  }) do lines[#lines + 1] = l end
  local function row(name, status, seconds, detail)
    lines[#lines + 1] = string.format("| %s | %s | %s | %s |", cell(name), cell(status),
      seconds and tostring(seconds) or "", cell(detail))
  end
  if record.build then
    row("fresh build", record.build.status, record.build.seconds, record.build.detail)
  end
  for _, step in ipairs(record.steps or {}) do row(step.name, step.status, step.seconds, step.detail) end
  local c = record.ctest
  if c then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## CTest"
    lines[#lines + 1] = ""
    lines[#lines + 1] = string.format("%d tests: %d passed, %d failed, %d skipped.", c.total, c.passed, c.failed, c.skipped)
    if #c.skips > 0 then
      lines[#lines + 1] = ""
      lines[#lines + 1] = "Skipped: " .. table.concat(c.skips, ", ") .. "."
    end
  end
  local open = {}
  if record.build and record.build.status ~= "pass" then open[#open + 1] = "fresh build: " .. tostring(record.build.detail) end
  for _, step in ipairs(record.steps or {}) do
    if step.status == "fail" then open[#open + 1] = step.name .. ": " .. tostring(step.detail or "failed") end
  end
  for _, name in ipairs(c and c.failures or {}) do open[#open + 1] = "ctest " .. name end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Failures to ticket"
  lines[#lines + 1] = ""
  if #open == 0 then
    lines[#lines + 1] = "None."
  else
    lines[#lines + 1] = "Each line needs a ticket before this record is filed; add its key after the dash."
    lines[#lines + 1] = ""
    for _, item in ipairs(open) do lines[#lines + 1] = "- " .. item .. " -- ticket: " end
  end
  lines[#lines + 1] = ""
  return table.concat(lines, "\n")
end

return M
