-- memtag.lua -- per-subsystem memory tags over sys.memtag/sys.memtags
-- (src/lmem.c, perf plan T3-1). Tagging is on only when boggart was started
-- with BOGGART_MEMTAGS=1, because every Lua block then carries a header; with it
-- off, every call here is a cheap no-op, so subsystems tag unconditionally.
local M = {}

local function api() return rawget(_G, "sys") end

-- Run fn(...) with allocations charged to `name`, restoring the previous tag
-- even when fn raises, so one failing paint cannot leave every later
-- allocation charged to the TUI.
function M.with(name, fn, ...)
  local sys = api()
  local tag = sys and sys.memtag
  local prev = tag and tag(name)
  if prev == nil then return fn(...) end
  local r = table.pack(pcall(fn, ...))
  tag(prev)
  if not r[1] then error(r[2], 0) end
  return table.unpack(r, 2, r.n)
end

-- Set the tag and return what to hand back to M.restore (nil when off). For
-- call sites that cannot take a closure, such as the scheduler's resume.
function M.enter(name)
  local sys = api()
  return sys and sys.memtag and sys.memtag(name) or nil
end
function M.restore(prev)
  if prev == nil then return end
  local sys = api()
  if sys and sys.memtag then sys.memtag(prev) end
end

-- -> { {name=, live=, peak=}, ... } largest first, and the allocator total;
-- nil when tagging is off.
function M.snapshot()
  local sys = api()
  if not (sys and sys.memtags) then return nil end
  local tags, total = sys.memtags()
  if not tags then return nil end
  local rows = {}
  for name, t in pairs(tags) do rows[#rows + 1] = { name = name, live = t.live, peak = t.peak } end
  table.sort(rows, function(a, b) if a.live ~= b.live then return a.live > b.live end return a.name < b.name end)
  return rows, total
end

local function mb(b) return string.format("%.1f MB", b / 1048576) end

-- Lines for /perf.
-- Native allocations outside the Lua heap that can be counted: SQLite keeps
-- its own byte counters. Shown whether or not Lua tagging is on, since they
-- cost nothing to read.
local function native_lines()
  local okd, db = pcall(require, "db")
  if not (okd and type(db) == "table" and db.memory) then return {} end
  local used, peak = db.memory()
  return { string.format("  %-12s %10s  (peak %s, native)", "sqlite", mb(used), mb(peak)) }
end
M.native_lines = native_lines

function M.report_lines()
  local rows, total = M.snapshot()
  if not rows then
    local out = { "memory by subsystem: off (start boggart with BOGGART_MEMTAGS=1 to tag Lua allocations)" }
    for _, l in ipairs(native_lines()) do out[#out + 1] = l end
    return out
  end
  local out, sum = { string.format("memory by subsystem (Lua heap %s):", mb(total)) }, 0
  for _, r in ipairs(rows) do
    sum = sum + r.live
    out[#out + 1] = string.format("  %-12s %10s  (peak %s)", r.name, mb(r.live), mb(r.peak))
  end
  if sum ~= total then out[#out + 1] = string.format("  (tags sum to %d bytes, allocator says %d)", sum, total) end
  for _, l in ipairs(native_lines()) do out[#out + 1] = l end
  return out
end

return M
