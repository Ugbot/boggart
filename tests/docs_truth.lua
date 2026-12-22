-- tests/docs_truth.lua -- the public docs say what the code does (BBONE-76,
-- BTEAM-47).
--
-- Docs drift silently: a gap table keeps its ❌ long after the feature lands,
-- and a doc keeps linking to a plan that left the repository. Each check here
-- pairs a claim in a doc with the code that settles it, so the suite fails the
-- moment the two disagree, whichever side moved.
--
-- Run from the source root: boggart --eval tests/docs_truth.lua
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

-- Every file under dir whose name matches pat, recursively.
local function walk(dir, pat, out)
  out = out or {}
  for _, name in ipairs(sys.listdir(dir) or {}) do
    local p = dir .. "/" .. name
    local kind = sys.stat(p)
    if kind == "dir" then walk(p, pat, out)
    elseif kind == "file" and name:match(pat) then out[#out + 1] = p end
  end
  return out
end

assert(read("CMakeLists.txt"), "run from the source root")

local docs = walk("docs", "%.md$")
for _, top in ipairs({ "README.md", "CONTRIBUTING.md", "CONTEXT.md", "AGENTS.md" }) do
  if read(top) then docs[#docs + 1] = top end
end
ok(#docs > 20, "the docs tree was found (" .. #docs .. " files)")

---------------------------------------------------------------------------
-- BBONE-76: private planning material is not on public main. Its last public
-- copy is the tag before-removal/2026-12-22/plan-docs; nothing public may
-- still link to it as if it were here.
---------------------------------------------------------------------------
local REMOVED = {
  "docs/ecosystem-brain-roadmap-2026-09-21.md",
  "docs/superpowers/plans/2026-09-21-boggart-process-learning.md",
  "docs/superpowers/plans/2026-09-21-boggart-process-learning.publication.json",
  "docs/superpowers/plans/2026-09-21-boggart-process-learning.tracker.json",
  "scrum.lua",
}
for _, p in ipairs(REMOVED) do
  ok(sys.stat(p) == nil, p .. " is not in the public tree")
end

-- A markdown link target naming a removed file is a dead link; a plain mention
-- (the pointer to the tag) is fine.
local dead = {}
for _, doc in ipairs(docs) do
  local s = read(doc) or ""
  for target in s:gmatch("%]%(([^)]+)%)") do
    for _, p in ipairs(REMOVED) do
      local base = p:match("[^/]+$")
      if target:find(base, 1, true) then dead[#dead + 1] = doc .. " -> " .. p end
    end
  end
end
ok(#dead == 0, "no doc links to a removed file: " .. table.concat(dead, ", "))

-- scrum.lua was a stub that loaded a file from the user's home; nothing in the
-- shipped Lua may reach for a personal overlay file by path.
local loads = {}
for _, f in ipairs(walk("lua", "%.lua$")) do
  if (read(f) or ""):find(".boggart/lua/scrum", 1, true) then loads[#loads + 1] = f end
end
ok(#loads == 0, "no shipped Lua loads the private scrum overlay: " .. table.concat(loads, ", "))

io.write(string.format("docs_truth: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
