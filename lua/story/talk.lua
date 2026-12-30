-- story/talk.lua -- what the author agreed to in a spoken conversation about
-- the book, as proposals (docs/voice-talk.md).
--
--   require("story.talk").keep(book, turns) -> report | nil, err
--   turns = { { you = what the author said, reply = what was answered }, ... }
--   (other = instead of you = for a prompt somebody or something else sent)
--
-- Studio's talk mode calls this when a talk ends. The talk is written down
-- first, in .boggart/story/talk/T1.md beside the play sessions, so that every
-- proposal can point at the line it came from and a failed model call loses
-- nothing.
--
-- NOTHING BECOMES CANON BY BEING SAID. Everything goes through sm.propose, the
-- one path for that, and waits for the author (story proposal accept). And code
-- decides what counts as agreed, not the model: an item must quote the AUTHOR's
-- own words exactly. An idea the assistant had, and the author did not take up,
-- has no such quote and is dropped.
local sb = require("story.book")
local sm = require("story.model")
local json = require("json")
local M = {}

M.CHUNK = 16000     -- characters of talk per model call
M.MAX_KNOWN = 200
M.MAX_ITEMS = 40    -- proposals from one call

local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
-- One line, no control bytes: a turn is a line of the transcript.
local function line_of(s) return trim((tostring(s or ""):gsub("[%c]+", " "))) end
-- Whole words only: "the" inside "other" is nobody's agreement.
local function wordy(s)
  s = line_of(s):gsub("\u{2018}", "'"):gsub("\u{2019}", "'"):gsub("\u{201C}", '"'):gsub("\u{201D}", '"')
  return " " .. trim((s:lower():gsub("[^%w'\x80-\xFF]+", " "))) .. " "
end

local function short(s)
  local g = require("grapheme")
  return g.count(s) > 60 and g.slice(s, 1, 60) .. "\u{2026}" or s
end

M.SYSTEM = "You read a conversation between the author of a novel and an assistant, and list only what the author "
  .. "decided or agreed to about the book. You never add an idea of your own, and never list one the assistant "
  .. "offered that the author did not take up. You quote the author exactly."

local function dir_of(b) return b.root .. "/.boggart/story/talk" end

local function next_id(b)
  local n = 0
  for _, full in ipairs(sys.glob(dir_of(b) .. "/T*.md") or {}) do
    n = math.max(n, tonumber(full:match("/T(%d+)%.md$")) or 0)
  end
  -- a transcript that was moved away does not free its number: its proposals
  -- still carry it
  for _, r in ipairs(sm.q("SELECT DISTINCT grp FROM st_proposal WHERE book = ? AND grp LIKE 'talk-T%'", { b.name })) do
    n = math.max(n, tonumber(r.grp:match("^talk%-T(%d+)")) or 0)
  end
  return "T" .. (n + 1)
end

-- Write the talk down. -> path in the book, { { who = "Author"|"Other"|"Boggart", text, line }, ... } | nil, err
local function write(b, id, turns)
  local rel = ".boggart/story/talk/" .. id .. ".md"
  local out, said = { "# Talk " .. id .. ", " .. os.date("%Y-%m-%d %H:%M"), "" }, {}
  local function add(who, text)
    text = line_of(text)
    if text == "" then return end
    out[#out + 1] = who .. ": " .. text
    said[#said + 1] = { who = who, text = text, line = #out }
    out[#out + 1] = ""
  end
  for _, t in ipairs(turns) do add("Author", t.you); add("Other", t.other); add("Boggart", t.reply) end
  sys.mkdir_p(dir_of(b))
  local f, e = io.open(b.root .. "/" .. rel, "wb")
  if not f then return nil, "the talk could not be saved: " .. tostring(e) end
  f:write(table.concat(out, "\n")); f:close()
  return rel, said
end

local function known(book)
  local out = {}
  for _, e in ipairs(sm.q("SELECT name, kind FROM st_entity WHERE book = ? AND status != 'retconned' ORDER BY id LIMIT ?",
                          { book, M.MAX_KNOWN })) do
    out[#out + 1] = "- " .. e.name .. " [" .. e.kind .. "]"
  end
  return out
end

function M.prompt(names, said)
  local body = {}
  for _, s in ipairs(said) do body[#body + 1] = s.who .. ": " .. s.text end
  return "## What was agreed\nRead the conversation below and list what the Author decided or agreed to. Where they "
    .. "changed their mind, list only where they ended up. A question, a maybe or an idea still being turned over is "
    .. "not a decision. If nothing was decided, answer with nothing.\n\n"
    .. (#names > 0 and ("## Known names\n" .. table.concat(names, "\n") .. "\n\n") or "")
    .. "## Answer\nOne JSON object per line, nothing else. `quote` is a short EXACT quote from an Author line that "
    .. "shows they decided or agreed to it.\n"
    .. '{"kind":"entity","type":"character|place|item|faction|group|other","name":"...","body":"who or what, in one sentence","quote":"..."}\n'
    .. '{"kind":"fact","subject":"a known name or empty","body":"what is true in the story, in one sentence","quote":"..."}\n'
    .. '{"kind":"thread","title":"a few words","body":"a line of the plot still to be written, in one sentence","quote":"..."}\n'
    .. '{"kind":"note","body":"how the book is to be told, in one sentence","quote":"..."}\n\n'
    .. "## The conversation\n" .. table.concat(body, "\n\n")
end

-- Is this said already, in canon or in a proposal that is waiting?
local function present(book, kind, field, text)
  local want = sm.norm(text)
  local tbl = ({ fact = "st_fact", rule = "st_rule", thread = "st_thread" })[kind]
  for _, r in ipairs(tbl and sm.q("SELECT * FROM " .. tbl .. " WHERE book = ?", { book }) or {}) do
    if r.status ~= "retconned" and r.status ~= "retired" and sm.norm(r[field]) == want then return true end
  end
  for _, r in ipairs(sm.q("SELECT payload FROM st_proposal WHERE book = ? AND kind = ? AND status = 'pending'", { book, kind })) do
    local ok, p = pcall(json.decode, r.payload)
    if ok and type(p) == "table" and p[field] and sm.norm(p[field]) == want then return true end
  end
  return false
end

-- One answered item as a proposal's { kind, payload, summary }, or nil and why not.
local function shape(book, it)
  local body = line_of(it.body)
  if it.kind == "entity" then
    local name = line_of(it.name)
    if name == "" then return nil, "unusable" end
    if #sm.resolve(book, name) > 0 or present(book, "entity", "name", name) then return nil, "present" end
    local kind = sm.ENTITY_KINDS[it.type or ""] and it.type or "other"
    return { kind = "entity", payload = { kind = kind, name = name, body = body },
      summary = "new " .. kind .. ": " .. name .. (body ~= "" and (". " .. body) or "") }
  end
  if body == "" then return nil, "unusable" end
  if it.kind == "fact" then
    if present(book, "fact", "body", body) then return nil, "present" end
    -- a name nobody has proposed or accepted stays in the sentence and is not a subject
    local subject = line_of(it.subject)
    if subject ~= "" and #sm.resolve(book, subject) ~= 1 and not present(book, "entity", "name", subject) then subject = "" end
    return { kind = "fact", payload = { body = body, subject = subject ~= "" and subject or nil }, summary = "fact: " .. body }
  elseif it.kind == "thread" then
    local title = line_of(it.title)
    if title == "" then return nil, "unusable" end
    if present(book, "thread", "title", title) then return nil, "present" end
    return { kind = "thread", payload = { title = title, kind = "plot", body = body }, summary = "thread [plot] " .. title .. ": " .. body }
  elseif it.kind == "note" then
    if present(book, "rule", "body", body) then return nil, "present" end
    return { kind = "rule", payload = { kind = "invariant", body = body }, summary = "invariant: " .. body }
  end
  return nil, "unusable"
end

function M.keep(b, turns, opts)
  opts = opts or {}
  require("story.structure")      -- registers how a thread is applied
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  local book, id = b.name, next_id(b)
  local rel, said = write(b, id, turns)
  if not rel then return nil, said end
  local grp, ids, told = "talk-" .. id, {}, {}
  local n = { present = 0, dropped = 0 }

  local function take(part, text)
    local items = require("story.extract").parse(text)
    -- entities first: a fact about somebody new names them
    local order = { entity = 1, fact = 2, thread = 3, note = 4 }
    for i, it in ipairs(items) do it.at = i end
    table.sort(items, function(x, y)
      local ox, oy = order[x.kind] or 9, order[y.kind] or 9
      if ox ~= oy then return ox < oy end
      return x.at < y.at
    end)
    for i, it in ipairs(items) do
      local quote, from = line_of(it.quote), nil
      for _, s in ipairs(part) do
        if wordy(quote):match("%w") and s.who == "Author" and wordy(s.text):find(wordy(quote), 1, true) then from = s end
      end
      -- the same words in other capitals or quote marks: the line as it was said
      -- is the evidence, because a proposal's quote must be in its file
      if from and not from.text:find(quote, 1, true) then quote = from.text end
      local p, why
      if from and i <= M.MAX_ITEMS then p, why = shape(book, it) else why = "unusable" end
      local pid
      if p then
        p.payload.source = rel .. ":" .. from.line
        local vs = sm.violations(book, p.kind, "add", p.payload)
        pid = sm.propose(book, { kind = p.kind, action = "add", payload = p.payload, summary = p.summary,
          grp = grp, origin = "talk", result = #vs > 0 and ("breaks " .. sm.format_violations(vs)) or nil,
          evidence = { path = rel, line = from.line, quote = quote } }, b.root)
      end
      if pid then
        ids[#ids + 1] = pid
        told[#told + 1] = "  " .. pid .. "  " .. p.summary .. "  (you: \"" .. short(quote) .. "\")"
      elseif why == "present" then n.present = n.present + 1
      else n.dropped = n.dropped + 1 end
    end
  end

  local function done() if #ids > 0 then sm.export(book, b.root) end end
  local names = known(book)
  local at, cut = 1, false
  while at <= #said do
    local part, size = {}, 0
    while said[at] and (size == 0 or size + #said[at].text <= M.CHUNK) do
      part[#part + 1], size, at = said[at], size + #said[at].text, at + 1
    end
    local ok, text, stop = pcall(require("story.draft").model_impl, M.SYSTEM, M.prompt(names, part),
      { model = opts.model, max_tokens = 2000 })
    if not ok then
      done()
      return nil, "the model call failed: " .. tostring(text) .. ". The talk is saved in " .. rel
        .. (#ids > 0 and ("; " .. #ids .. " proposal(s) were made before that") or "")
    end
    -- each line stands by itself, so the whole ones before a cut are good; the
    -- author is told there may have been more
    cut = cut or stop == "max_tokens" or stop == "model_context_window_exceeded"
    take(part, text)
  end
  done()

  local rest = (n.present > 0 and ("; " .. n.present .. " already in the book") or "")
    .. (n.dropped > 0 and ("; " .. n.dropped .. " left out, not in your own words") or "")
    .. (cut and "; the model's answer was cut off at its token limit, so something you agreed may be missing" or "")
  if #ids == 0 then return "Nothing new was agreed in this talk" .. rest .. ". It is saved in " .. rel .. "." end
  return string.format("Put forward from this talk, for you to accept or reject%s:\n%s\nDecide in Story, Proposals, "
    .. "or with /story proposal accept group=%s. Nothing is canon until you do. The talk is saved in %s.",
    rest, table.concat(told, "\n"), grp, rel)
end

return M
