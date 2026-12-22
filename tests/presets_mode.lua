-- presets_mode: presets.json is owner-only (BSWARM-31). It sits beside the
-- credential store and names the endpoints a user talks to; io.open alone
-- wrote it at the umask (0644). Checked:
--   * a fresh save is 0600
--   * a 0644 file an older build left is 0600 after one save
--   * no temp file is left beside it
--   * doctor warns about a loose presets.json and is quiet once it is 0600
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

if package.config:sub(1, 1) == "\\" then
  print("presets_mode: skipped (no POSIX modes on Windows)")
  os.exit(77)
end

local presets = require("presets")
local p = presets.path()
local dir = p:match("^(.*)/[^/]*$")
sys.mkdir_p(dir)
os.remove(p)

local function mode()
  local kind, _, _, m = sys.stat(p)
  return kind == "file" and (m & 0x1FF) or nil
end
local function leftovers()
  local n = 0
  for _, name in ipairs(sys.listdir(dir) or {}) do
    if name:find("^presets%.json%.tmp") then n = n + 1 end
  end
  return n
end

-- a fresh save
ok(presets.set("a", { url = "http://127.0.0.1:1", wire = "openai", model = "m" }) ~= nil, "set a preset")
eq(mode(), 384, "a fresh presets.json is 0600")
eq(presets.load().a and presets.load().a.model, "m", "the preset reads back")
eq(leftovers(), 0, "no temp file left after a save")

-- an old world-readable file
local f = assert(io.open(p, "w")); f:write('{"old":{"url":"http://x","wire":"anthropic"}}'); f:close()
sys.chmod(p, 420) -- 0644
eq(mode(), 420, "the stand-in old file is 0644")
local text = require("lifecycle").doctor()
ok(text:find("presets.json is mode 0644", 1, true) ~= nil, "doctor warns about a 0644 presets.json")
presets.set("b", { url = "http://127.0.0.1:2", wire = "anthropic", model = "n" })
eq(mode(), 384, "one save tightens an old 0644 file to 0600")
local t = presets.load()
ok(t.old and t.b, "the save kept the old preset and added the new one")
eq(leftovers(), 0, "no temp file left after the second save")
text = require("lifecycle").doctor()
ok(text:find("presets.json is mode", 1, true) == nil, "doctor is quiet once it is 0600")
ok(text:find("presets", 1, true) ~= nil, "doctor reports the presets file")

-- remove goes through save too
ok(presets.remove("old"), "remove a preset")
eq(mode(), 384, "still 0600 after a remove")

print(string.format("presets_mode: %d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
