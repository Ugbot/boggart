-- story/canon.lua -- canon import: the author's planning docs into the story
-- model (docs/story-model.md, "Canon import"), extracting only what the doc
-- states, each item with the file:line it came from.
--
--   story canon import path=<doc> [dry_run=true]
--
-- The doc is ordinary Markdown. Its `##` sections say what their items are:
--
--   ## Characters | Cast | People                 -> character entities
--   ## Places | Locations | Settings | Geography   -> place entities
--   ## Items | Objects | Artifacts | Artefacts     -> item entities
--   ## Factions | Organisations | Organizations    -> faction entities
--   ## Facts | Canon | Lore | Rules | World | Background -> facts
--
-- In an entity section, an entity is a `### Name (aka A, B)` heading (its
-- paragraph is the profile, its bullets are facts about it; `- Aliases: A, B`
-- adds names) or a one-line bullet `- **Name** (aka A): profile` (a bold
-- name always starts a new entity; a plain `- Name: profile` does so only
-- outside a ### entity, where it would be a fact about that one). In a fact
-- section every bullet is a fact; a `### Name` heading makes the bullets
-- under it facts about that entity. `Secret:` in front of a fact makes it
-- secret. Any other section is skipped and the report says so: a doc's
-- structure is the author's, and guessing at prose is inventing.
--
-- Re-importing is idempotent: an entity whose name already resolves (same
-- kind) and a fact with the same subject and body are reported as present,
-- not added again. A fact this doc once gave but no longer contains is
-- listed, never removed: dropping canon is a retcon, and that is the author's
-- call. Who asks decides what a write is, as everywhere in the model: the
-- author's import is canon, the model's is a group of proposals with the
-- doc line as evidence.
local sb = require("story.book")
local sm = require("story.model")
local json = require("json")
local M = {}

local function E(m) return "Error: " .. m end
local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

M.SECTIONS = {
  characters = "character", cast = "character", people = "character", ["dramatis personae"] = "character",
  places = "place", locations = "place", settings = "place", geography = "place",
  items = "item", objects = "item", artifacts = "item", artefacts = "item",
  factions = "faction", organisations = "faction", organizations = "faction",
  facts = "fact", canon = "fact", lore = "fact", rules = "fact", world = "fact", background = "fact",
}

-- "Vera Lind (aka Vera, The Counter)" -> "Vera Lind", { "Vera", "The Counter" }
local function name_aliases(s)
  s = trim(s):gsub("%*%*", ""):gsub("__", "")
  local name, paren = s:match("^(.-)%s*%((.-)%)%s*$")
  local aliases = {}
  if name then
    paren = paren:gsub("^[Aa][Kk][Aa]%.?%s*", ""):gsub("^[Aa]lso%s+", "")
    for raw in paren:gmatch("[^,;/]+") do
      local a = trim(raw):gsub('^"', ""):gsub('"$', "")
      if a ~= "" then aliases[#aliases + 1] = a end
    end
  else
    name = s
  end
  return trim(name), aliases
end

local function secret_of(text)
  local rest = text:match("^%*?%*?[Ss]ecret%*?%*?:%*?%*?%s*(.+)$")
  if rest then return trim(rest), "secret" end
  return text, "public"
end

-- -> { items = { {type="entity"|"fact"|"alias", line, quote, ...} }, skipped = { "heading (line n)" } }
function M.parse(text)
  local items, skipped = {}, {}
  local kind            -- what the current ## section holds (entity kind, "fact", or nil)
  local cur             -- the entity a ### heading opened (or the subject in a fact section)
  local n = 0
  for raw in (tostring(text) .. "\n"):gmatch("(.-)\n") do
    n = n + 1
    local line = raw:gsub("\r$", "")
    local h2 = line:match("^##%s+(.-)%s*#*%s*$")
    local h3 = line:match("^###+%s+(.-)%s*#*%s*$")
    if h2 and not line:match("^###") then
      local key = trim(h2):lower():gsub("[%p]+$", "")
      kind = M.SECTIONS[key]
      cur = nil
      if not kind then skipped[#skipped + 1] = trim(h2) .. " (line " .. n .. ")" end
    elseif line:match("^#%s") then
      kind, cur = nil, nil
    elseif h3 and kind then
      local name, aliases = name_aliases(h3)
      if kind == "fact" then
        cur = { subject = name }
      else
        cur = { type = "entity", kind = kind, name = name, aliases = aliases, line = n, quote = trim(line), body = {} }
        items[#items + 1] = cur
      end
    elseif kind then
      local bullet = line:match("^%s*[%-%*%+]%s+(.+)$") or line:match("^%s*%d+[%.%)]%s+(.+)$")
      if bullet then
        bullet = trim(bullet)
        local al = bullet:match("^%*?%*?[Aa]liases%*?%*?:%*?%*?%s*(.+)$") or bullet:match("^%*?%*?[Aa][Kk][Aa]%*?%*?:%*?%*?%s*(.+)$")
        if al and cur and cur.type == "entity" then
          for raw in al:gmatch("[^,;]+") do
            local a = trim(raw)
            if a ~= "" then items[#items + 1] = { type = "alias", entity = cur, alias = a, line = n, quote = trim(line) } end
          end
        elseif kind ~= "fact" and (not cur or bullet:match("^%*%*[^*]+%*%*[^:]*:")) then
          -- a bold-led bullet always starts a new entity, closing a ### one
          cur = nil
          -- "- **Name** (aka A): profile" or "- Name: profile" -- an entity per bullet
          local head, body = bullet:match("^(%*%*.-%*%*[^:]*):%s*(.*)$")
          if not head then head, body = bullet:match("^([^:]+):%s*(.*)$") end
          if not head then head, body = bullet, "" end
          local name, aliases = name_aliases(head)
          if name ~= "" then
            items[#items + 1] = { type = "entity", kind = kind, name = name, aliases = aliases, line = n,
                                  quote = trim(line), body = { trim(body) } }
          end
        else
          local body, vis = secret_of(bullet)
          items[#items + 1] = { type = "fact", subject = cur and (cur.subject or cur.name), body = body,
                                visibility = vis, line = n, quote = trim(line) }
        end
      elseif cur and cur.type == "entity" and line:match("%S") and not line:match("^%s*>") then
        cur.body[#cur.body + 1] = trim(line)
      end
    end
  end
  for _, it in ipairs(items) do
    if it.type == "entity" then it.body = table.concat(it.body, " ") end
  end
  return { items = items, skipped = skipped }
end

-- ---- what is already there -----------------------------------------------------------------------
local function same_kind(rows, kind)
  for _, r in ipairs(rows) do if r.kind == kind then return r end end
end

local function norm_body(s) return sm.norm(s) end

-- a pending proposal from an earlier import of the same doc line content
local function pending(book, kind, action, match)
  for _, r in ipairs(sm.q("SELECT payload FROM st_proposal WHERE book = ? AND kind = ? AND action = ? AND status = 'pending'",
                          { book, kind, action })) do
    local ok, p = pcall(json.decode, r.payload)
    if ok and type(p) == "table" and match(p) then return true end
  end
  return false
end

local function fact_present(book, subject_id, body)
  local nb = norm_body(body)
  local sql = "SELECT body FROM st_fact WHERE book = ? AND status IN ('canon','proposed','open_by_design') AND "
    .. (subject_id and "subject = ?" or "subject IS NULL")
  local p = subject_id and { book, subject_id } or { book }
  for _, r in ipairs(sm.q(sql, p)) do if norm_body(r.body) == nb then return true end end
  return false
end

-- ---- import -----------------------------------------------------------------------------------------
-- -> report text, or nil, error
function M.import(b, rel, opts)
  opts = opts or {}
  local author, dry = opts.author, opts.dry_run
  local full = rel:sub(1, 1) == "/" and rel or (b.root .. "/" .. rel)
  if rel:sub(1, #b.root + 1) == b.root .. "/" then rel = rel:sub(#b.root + 2) end
  local text = sb.read(full)
  if not text then return nil, "cannot read " .. full end
  local doc = M.parse(text)
  local grp = "canon:" .. rel
  local via = "import:" .. rel
  local added, present, failed, lines = 0, 0, 0, {}
  local function src(it) return rel .. ":" .. it.line end
  local function note(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end
  -- names this import introduces (so facts about them resolve before canon has them)
  local planned = {}

  local function apply(kind, action, payload, summary, it)
    if dry then added = added + 1; note("  would add %s: %s", kind, summary); return true end
    if author then
      local res, err = sm.APPLY[kind .. "." .. action](b.name, payload, via)
      if not res then failed = failed + 1; note("  NOT added (%s): %s -- %s", src(it), summary, tostring(err)); return false end
      added = added + 1
      note("  added %s %s: %s", kind, tostring(res), summary)
      return true
    end
    local id, err = sm.propose(b.name, { kind = kind, action = action, payload = payload, summary = summary,
      evidence = { path = rel, line = it.line, quote = it.quote }, origin = "import", grp = grp }, b.root)
    if not id then failed = failed + 1; note("  NOT proposed (%s): %s -- %s", src(it), summary, tostring(err)); return false end
    added = added + 1
    note("  proposed %s %s: %s", id, kind, summary)
    return true
  end

  -- the entity a name means: canon first, then one this import is adding
  local function subject_of(name)
    if not name or name == "" then return nil end
    local e = sm.resolve1(b.name, name)
    if e then return e.id end
    return planned[sm.norm(name)]
  end

  local seen_facts = {}
  for _, it in ipairs(doc.items) do
    if it.type == "entity" then
      local existing = same_kind(sm.resolve(b.name, it.name), it.kind)
      if existing then
        present = present + 1
        planned[sm.norm(it.name)] = existing.id
        for _, a in ipairs(it.aliases) do
          if not same_kind(sm.resolve(b.name, a), it.kind) then
            apply("entity", "alias", { entity = existing.id, alias = a }, existing.id .. " aka " .. a, it)
          end
        end
      elseif not author and pending(b.name, "entity", "add", function(p) return sm.norm(p.name) == sm.norm(it.name) end) then
        present = present + 1
        planned[sm.norm(it.name)] = sm.slug(it.name)
      else
        local p = { kind = it.kind, name = it.name, aliases = it.aliases, body = it.body, source = src(it) }
        local summary = it.kind .. " " .. it.name .. (#it.aliases > 0 and (" (aka " .. table.concat(it.aliases, ", ") .. ")") or "")
        if apply("entity", "add", p, summary, it) then
          local e = (author and not dry) and same_kind(sm.resolve(b.name, it.name), it.kind)
          planned[sm.norm(it.name)] = e and e.id or sm.slug(it.name)
          for _, a in ipairs(it.aliases) do planned[sm.norm(a)] = planned[sm.norm(it.name)] end
        end
      end
    elseif it.type == "alias" then
      local id = subject_of(it.entity.name)
      local hit = sm.resolve(b.name, it.alias)
      if id and (same_kind(hit, it.entity.kind) or (#hit == 0 and planned[sm.norm(it.alias)] == id and not author)) then
        present = present + 1
      elseif id then
        if not author and pending(b.name, "entity", "alias", function(p) return p.entity == id and sm.norm(p.alias) == sm.norm(it.alias) end) then
          present = present + 1
        elseif apply("entity", "alias", { entity = id, alias = it.alias }, id .. " aka " .. it.alias, it) then
          planned[sm.norm(it.alias)] = id
        end
      end
    else
      local subj = subject_of(it.subject)
      local key = (subj or "") .. "\0" .. norm_body(it.body)
      if it.subject and not subj then
        failed = failed + 1
        note("  NOT added (%s): fact about '%s', who is not in the model or this doc", src(it), it.subject)
      elseif seen_facts[key] or fact_present(b.name, subj, it.body)
          or (not author and pending(b.name, "fact", "add", function(p)
                return (p.subject or "") == (subj or "") and norm_body(p.body or "") == norm_body(it.body) end)) then
        present = present + 1
      else
        apply("fact", "add", { body = it.body, subject = subj, visibility = it.visibility, kind = "lore", source = src(it) },
          (subj and (subj .. ": ") or "") .. it.body .. (it.visibility == "secret" and " [secret]" or ""), it)
      end
      seen_facts[key] = true
    end
  end

  -- canon this doc once gave that it no longer states: listed, not removed
  local gone = {}
  for _, r in ipairs(sm.q("SELECT id, subject, body FROM st_fact WHERE book = ? AND status = 'canon' AND source LIKE ?",
                          { b.name, rel .. ":%" })) do
    if not seen_facts[(r.subject or "") .. "\0" .. norm_body(r.body)] then gone[#gone + 1] = r end
  end

  if not dry and added > 0 then sm.export(b.name, b.root) end
  local verb = dry and "would add" or (author and "added" or "proposed")
  local out = { string.format("Canon import from %s: %d %s, %d already present, %d not imported.", rel, added, verb,
    present, failed) }
  for _, l in ipairs(lines) do out[#out + 1] = l end
  if #doc.skipped > 0 then
    out[#out + 1] = "Skipped sections (not a known kind; see `story canon` help): " .. table.concat(doc.skipped, "; ")
  end
  if #gone > 0 then
    out[#out + 1] = "No longer in the doc (kept; retcon them if they are wrong now):"
    for _, r in ipairs(gone) do out[#out + 1] = "  " .. r.id .. " " .. (r.subject and (r.subject .. ": ") or "") .. r.body end
  end
  if not author and not dry and added > 0 then
    out[#out + 1] = "Canon changes only when the author accepts them: /story proposal accept group=" .. grp
  end
  return table.concat(out, "\n")
end

local function canon_import(a)
  local b, e = sb.resolve(a.book)
  if not b then return E(e) end
  if not a.path or a.path == "" then return E("canon import needs path= (a planning doc, relative to the book)") end
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  local out, err = M.import(b, a.path, { author = a._author, dry_run = a.dry_run == true or a.dry_run == "true" })
  if not out then return E(err) end
  return out
end

M.ACTIONS = { canon = { import = canon_import } }
M.DEFAULT = { canon = "import" }
M.DESCRIPTION = "canon import path= [dry_run=true]: a planning doc (## Characters/Places/Items/Factions with ### Name "
  .. "or '- Name: profile' entries; ## Facts/Lore/Rules bullets) into entities and facts, each with its file:line; "
  .. "re-import adds only what is new."
M.PROPS = {}

return M
