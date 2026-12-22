-- story/anchor.lua -- the one paragraph-anchor store (docs/story-model.md,
-- "Prose anchors"). Edits (story/edit.lua), drafting (story/draft.lua), the
-- line lookups (story/structure.lua), extraction (story/extract.lua) and the
-- detectors all read and write anchors through here.
--
-- Two things used to be called anchors: the ids `edit` gave paragraphs (A1,
-- A2, ... kept in <book>/.boggart/story/anchors.json by text hash) and the
-- inline tags drafting writes after each paragraph (`<!-- l:3.2 B4 -->`, the
-- plan line and model beat it came from). They are one thing now: every
-- paragraph has an A-id record here, and the record carries the plan line and
-- beat. The inline tag is only how a write tells the store where a new
-- paragraph came from -- a later edit that rewrites the paragraph without the
-- tag keeps its id, and so keeps its line and beat too.
--
-- A record is { id, h (hash of the paragraph WITHOUT its tag, so adding or
-- losing a tag is not an edit), line, beat, x (the hash last extracted, so
-- extraction knows which paragraphs changed since), seen (the plan keys that
-- extraction found in it, so a beat written over several calls is judged on
-- all of its paragraphs) }. links[A] are the events
-- that happen in that paragraph; findings[A] what the last extraction of it
-- found wrong.
--
-- Ids must survive edits: a hand edit is re-aligned by longest common
-- subsequence on the hashes, and a changed paragraph sitting in the same gap
-- keeps its id. Nothing outside an edited span ever changes id.
local sb = require("story.book")
local json = require("json")
local M = {}

function M.hash(s) return require("workflow").hash(s):sub(1, 16) end

local TAG = "<!%-%- l:([%d%.]+)%s*(B?%d*)%s*%-%->"

-- ---- inline tags -----------------------------------------------------------------------------------------
function M.tag(line, beat) return "<!-- l:" .. line .. (beat and (" " .. beat) or "") .. " -->" end

-- text -> line, beat (nil when untagged)
function M.tag_of(text)
  local l, ref = tostring(text or ""):match(TAG)
  if not l then return nil end
  return l, ref ~= "" and ref or nil
end

-- ---- paragraphs ------------------------------------------------------------------------------------------
local function file_lines(text)
  local out = {}
  for l in (text .. "\n"):gmatch("(.-)\n") do out[#out + 1] = l end
  if out[#out] == "" and text:sub(-1) == "\n" then out[#out] = nil end
  return out
end

-- -> { {first=, last=, raw= (as on disk), text= (tag stripped)} } in file order, lines
function M.paragraphs(text)
  local lines = file_lines(text)
  local out, cur = {}, nil
  local function close()
    if cur then
      cur.raw = table.concat(cur.lines, "\n")
      cur.text = sb.strip_anchors(cur.raw):gsub("%s+$", "")
      cur.lines = nil
      out[#out + 1] = cur
      cur = nil
    end
  end
  for i, l in ipairs(lines) do
    if not l:match("%S") then close()
    elseif l:match("^#") then close()   -- a heading is structure, not a paragraph to anchor
    else
      if not cur then cur = { first = i, lines = {} } end
      cur.last = i
      cur.lines[#cur.lines + 1] = l
    end
  end
  close()
  return out, lines
end

-- The inline tags of a piece of text (a written step, before it is in a
-- chapter): -> { {id= plan line, ref= beat, n= paragraph number, text=} }
function M.tags(text)
  local out = {}
  for i, p in ipairs((M.paragraphs(tostring(text or "")))) do
    local l, ref = M.tag_of(p.raw)
    if l then out[#out + 1] = { id = l, ref = ref, n = i, text = p.text } end
  end
  return out
end

-- ---- the store -------------------------------------------------------------------------------------------
local function path_of(b) return b.root .. "/.boggart/story/anchors.json" end

function M.load(b)
  local ok, v = pcall(json.decode, sb.read(path_of(b)) or "")
  if ok and type(v) == "table" then
    v.files = v.files or {}; v.links = v.links or {}; v.findings = v.findings or {}; v.next = v.next or 1
    return v
  end
  return { next = 1, files = {}, links = {}, findings = {} }
end

function M.save(b, st)
  sys.mkdir_p(b.root .. "/.boggart/story")
  local tmp = path_of(b) .. ".tmp"
  local f = assert(io.open(tmp, "wb"))
  f:write(json.encode(st), "\n")
  f:close()
  os.rename(tmp, path_of(b))
end

function M.fresh_id(st)
  local id = "A" .. st.next
  st.next = st.next + 1
  return id
end

-- Old records {id,h} vs the current hashes -> the old record index for each
-- current paragraph (nil = new). Matches by LCS keep their ids; in each gap
-- between matches, old and new pair up in order (a paragraph changed in place
-- keeps its id); the rest of the old are gone.
local function realign(old, hs)
  local n, m = #old, #hs
  local L = {}
  for i = 0, n do L[i] = {}; for j = 0, m do L[i][j] = 0 end end
  for i = n - 1, 0, -1 do
    for j = m - 1, 0, -1 do
      if old[i + 1].h == hs[j + 1] then L[i][j] = L[i + 1][j + 1] + 1
      else L[i][j] = math.max(L[i + 1][j], L[i][j + 1]) end
    end
  end
  local from, gone = {}, {}
  local i, j = 0, 0
  local go, gn = {}, {}
  local function flush()
    for k = 1, #gn do from[gn[k]] = go[k] end
    for k = #gn + 1, #go do gone[#gone + 1] = old[go[k]].id end
    go, gn = {}, {}
  end
  while i < n and j < m do
    if old[i + 1].h == hs[j + 1] then
      flush()
      from[j + 1] = i + 1
      i, j = i + 1, j + 1
    elseif L[i + 1][j] >= L[i][j + 1] then go[#go + 1] = i + 1; i = i + 1
    else gn[#gn + 1] = j + 1; j = j + 1 end
  end
  while i < n do go[#go + 1] = i + 1; i = i + 1 end
  while j < m do gn[#gn + 1] = j + 1; j = j + 1 end
  flush()
  return from, gone
end

function M.rel(b, path)
  if path:sub(1, #b.root + 1) == b.root .. "/" then return path:sub(#b.root + 2) end
  return path
end

function M.full(b, path) return path:sub(1, 1) == "/" and path or (b.root .. "/" .. path) end

-- The chapter's paragraphs with their anchors, the store brought up to date.
-- Each paragraph gets .id, .line, .beat, .h, .x (its record's fields).
-- -> paras, lines, text, store, gone ids | nil, err
function M.anchored(b, path, st)
  path = M.rel(b, path)
  local text = sb.read(M.full(b, path))
  if not text then return nil, "cannot read " .. path end
  st = st or M.load(b)
  local paras, lines = M.paragraphs(text)
  local hs = {}
  for k, p in ipairs(paras) do hs[k] = M.hash(p.text) end
  local old = st.files[path] or {}
  local from, gone = realign(old, hs)
  local rec, changed = {}, #gone > 0 or #old ~= #paras
  for k, p in ipairs(paras) do
    local o = from[k] and old[from[k]]
    local line, beat = M.tag_of(p.raw)
    -- seen: the planned deltas/learning the last extraction found in it (at text x)
    local r = { id = o and o.id or M.fresh_id(st), h = hs[k], line = line or (o and o.line), x = o and o.x,
                seen = o and o.seen }
    if line then r.beat = beat else r.beat = o and o.beat end
    rec[k] = r
    p.id, p.h, p.line, p.beat, p.x, p.seen = r.id, r.h, r.line, r.beat, r.x, r.seen
    local was = old[k]
    if not was or was.id ~= r.id or was.h ~= r.h or was.line ~= r.line or was.beat ~= r.beat then changed = true end
  end
  for _, g in ipairs(gone) do st.findings[g] = nil end
  st.files[path] = rec
  if changed then M.save(b, st) end
  return paras, lines, text, st, gone
end

-- Where an anchor lives now: path, record | nil (gone from every chapter).
function M.where(b, id, st)
  st = st or M.load(b)
  for path, rec in pairs(st.files) do
    for _, r in ipairs(rec) do if r.id == id then return path, r end end
  end
end

-- Link an event to the paragraph it happens in (idempotent).
function M.link(st, aid, ev)
  local l = st.links[aid] or {}
  for _, x in ipairs(l) do if x == ev then return false end end
  l[#l + 1] = ev
  st.links[aid] = l
  return true
end

return M
