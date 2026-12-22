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
  if (read(f) or ""):find(".boggart" .. "/lua/scrum", 1, true) then loads[#loads + 1] = f end
end
ok(#loads == 0, "no shipped Lua loads the private scrum overlay: " .. table.concat(loads, ", "))

-- Nor does anything tracked name a checkout in somebody's home dir by its
-- ~ path: where a developer keeps a sibling project is a setting
-- (llmstation's dev_builds takes the path), not a literal in public files.
do
  local hits = {}
  local files = walk("lua", "%.lua$")
  for _, d in ipairs(docs) do files[#files + 1] = d end
  for _, f in ipairs(files) do
    local s = read(f) or ""
    for _, pat in ipairs({ "~/" .. "llm-station", "~/" .. "aibywire" }) do
      if s:find(pat, 1, true) then hits[#hits + 1] = f .. " (" .. pat .. ")" end
    end
  end
  ok(#hits == 0, "no tracked file names a home-dir checkout: " .. table.concat(hits, ", "))
end

---------------------------------------------------------------------------
-- BTEAM-47: gap tables and status lines do not call shipped features missing.
---------------------------------------------------------------------------

-- The cells of a markdown table row, trimmed. Cells holding a literal | do
-- not occur in the rows checked here.
local function cells(line)
  local out = {}
  for c in line:gsub("^%s*|", ""):gmatch("([^|]*)|") do
    out[#out + 1] = c:match("^%s*(.-)%s*$")
  end
  return out
end

local function exists(p) return sys.stat(p) == "file" end

-- A row is found by a plain-text label in its first cell; `col` is boggart's
-- column. While every evidence file exists, that cell must not say ❌ (or the
-- old "mode enum only"). The evidence check comes first so that removing the
-- feature turns this into a failure that points at the doc, not a silent pass.
local ROWS = {
  { "docs/feature-gaps.md", "**Permission *policy engines***", 3, { "lua/perm.lua" } },
  { "docs/feature-gaps.md", "**Background / scheduled / triggered agents**", 3, { "lua/triggers.lua" } },
  { "docs/feature-gaps.md", "**Structured output from a session**", 3, { "lua/tools_swarm.lua" } },
  { "docs/feature-gaps.md", "**ACP** (Agent Client Protocol)", 3, { "lua/acp.lua" } },
  { "docs/feature-gaps.md", "Image input / display", 2, { "lua/images.lua" } },
  { "docs/feature-gaps.md", "Session export", 2, { "lua/sessexport.lua" } },
  { "docs/feature-gaps.md", "Permission model", 2, { "lua/perm.lua" } },
  { "docs/feature-gaps.md", "Deny-capable hook", 2, { "lua/events.lua" } },
  { "docs/feature-gaps.md", "Pattern rules", 2, { "lua/perm.lua" } },
  { "docs/feature-gaps.md", "External-directory guard", 2, { "lua/perm.lua" } },
  { "docs/feature-gaps.md", "**Doom-loop guard**", 2, { "lua/perm.lua" } },
  { "docs/feature-gaps.md", "**OS sandbox for the subprocess tier**", 2, { "src/ljail.c" } },
  { "docs/feature-gaps.md", "**Structured output from a run**", 2, { "lua/tools_swarm.lua" } },
  { "docs/feature-gaps.md", "**Triggers**", 2, { "lua/triggers.lua" } },
  { "docs/feature-gaps.md", "MCP consume / serve", 2, { "lua/mcpserve.lua" } },
  { "docs/feature-gaps.md", "**Control server**", 2, { "src/lserve.c", "lua/control.lua" } },
  { "docs/feature-gaps.md", "**ACP** (editor interop standard)", 2, { "lua/acp.lua" } },
  { "docs/comparisons.md", "**OS sandboxing + approvals**", 3, { "src/ljail.c" } },
  { "docs/comparisons.md", "Project instructions file", 3, { "lua/prompt.lua" } },
  { "docs/comparisons.md", "MCP (consume + serve)", 3, { "lua/mcpserve.lua" } },
  { "docs/comparisons.md", "Image / multimodal input", 3, { "lua/images.lua" } },
  { "docs/comparisons.md", "Plan tool / web search", 3, { "lua/plan.lua", "lua/web.lua" } },
  { "docs/comparisons.md", "IDE ext / SDK / desktop / cloud", 3, { "lua/acp.lua", "lua/control.lua" } },
  { "docs/comparisons.md", "Web search", 3, { "lua/web.lua" } },
  { "docs/comparisons.md", "Session export", 3, { "lua/sessexport.lua" } },
  { "docs/comparisons.md", "Images", 3, { "lua/images.lua" } },
  { "docs/comparisons.md", "Cheap-model compaction", 3, { "lua/route.lua" } },
}

local text = {}
local function doc(p)
  text[p] = text[p] or assert(read(p), p)
  return text[p]
end

for _, r in ipairs(ROWS) do
  local path, label, col, evidence = r[1], r[2], r[3], r[4]
  for _, e in ipairs(evidence) do ok(exists(e), "evidence " .. e .. " exists for " .. label) end
  local found = 0
  for line in (doc(path) .. "\n"):gmatch("([^\n]*)\n") do
    if line:match("^%s*|") then
      local c = cells(line)
      if c[1] and c[1]:find(label, 1, true) == 1 then
        found = found + 1
        local cell = c[col] or ""
        ok(not cell:find("❌", 1, true) and not cell:find("mode enum only", 1, true),
           string.format("%s row %q calls a shipped feature missing: %s", path, label, cell))
      end
    end
  end
  ok(found > 0, string.format("%s has a row starting %q", path, label))
end

-- Prose claims: the phrase may not appear while the evidence ships.
local PHRASES = {
  { "docs/direction.md", "daemon + inbound transport** boggart does not have", { "src/lserve.c", "lua/triggers.lua" } },
  { "docs/direction.md", "Snapshot backend specced", { "lua/snapshot.lua" } },
  { "docs/direction.md", "auto-workspace wiring", { "lua/gittools.lua", "lua/tools.lua" } },
  { "docs/feature-gaps.md", "| 9 | **MCP serve**", { "lua/mcpserve.lua" } },
  { "docs/peers.md", "still accurate", { "lua/tui/help.lua", "lua/tui/cards.lua" } },
  { "docs/peers.md", "lua/claudemd.lua", {} },
  { "docs/comparisons.md", "a policy engine boggart does not have", { "lua/perm.lua" } },
}
for _, p in ipairs(PHRASES) do
  for _, e in ipairs(p[3]) do ok(exists(e), "evidence " .. e .. " exists") end
  ok(not doc(p[1]):find(p[2], 1, true), p[1] .. " still says: " .. p[2])
end

-- workspace.md: "Running the loop today" names only tools that exist, and the
-- built auto-claim is not on the Later list.
do
  local ws = doc("docs/workspace.md")
  local loop = ws:match("\n## Running the loop today\n(.-)\n%-%-%-")
  ok(loop ~= nil, "workspace.md has a 'Running the loop today' section")
  local tools = {}
  for k in pairs(require("gittools").tools) do tools[k] = true end
  for k in pairs(require("claims").tools) do tools[k] = true end
  for _, t in ipairs({ "multi_edit", "apply_patch", "write", "edit" }) do tools[t] = true end
  local named = 0
  for name in (loop or ""):gmatch("`([%w_]+)`") do
    if name:match("^[a-z_]+$") and not name:match("^git_worktree$") and name ~= "warn" and name ~= "refuse"
       and name ~= "path" and name ~= "session" then
      named = named + 1
      ok(tools[name], "workspace.md 'Running the loop today' names a tool that exists: " .. name)
    end
  end
  ok(named >= 8, "the loop section names the workspace tools (" .. named .. ")")
  ok(require("gittools").auto_checkpoint_enabled ~= nil, "the per-turn checkpoint exists in gittools")
  ok((read("lua/tools.lua") or ""):find("claim_note", 1, true), "edit/write take a claim (claim_note)")
  local later = ws:match("%- %*%*Later:%*%*(.-)\n\n") or ws:match("%- %*%*Later:%*%*(.*)$") or ""
  ok(not later:lower():find("auto%-claim"), "workspace.md does not list auto-claim as Later")
  ok(not ws:find("auto-claim on `edit`/`write` (Next)", 1, true), "workspace.md does not list auto-claim as Next")
  -- The per-turn checkpoint is built (gittools.on_turn_end), so the status
  -- list calls it built and neither Next nor Later carries it.
  local status = ws:match("\n## 6%. Status and phasing\n(.*)$") or ""
  local built = status:match("%- %*%*Built since:%*%*(.-)\n%- %*%*") or ""
  ok(require("gittools").on_turn_end ~= nil, "the per-turn checkpoint hook exists in gittools")
  ok(built:find("turn:end", 1, true) ~= nil, "workspace.md lists the per-turn checkpoint as built")
  ok(not later:lower():find("checkpoint"), "workspace.md does not list the per-turn checkpoint as Later")
  ok(not status:find("%*%*Next:%*%*[^\n]*checkpoint"), "workspace.md does not list the per-turn checkpoint as Next")
end

io.write(string.format("docs_truth: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
