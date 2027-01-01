-- story/passes.lua -- named edit passes over a chapter or a span of it
-- (docs/story-style.md, "Drafting and editing flow", step 4).
--
--   story pass list                                     the passes and what each looks for
--   story pass run name=deslop|tighten|voice  n= | path= | text=  [span=a-b] [rewrite=true model=]
--   story pass apply id=PS3                             the author applies a pass's changes
--   story pass log [n= | path=]                         which pass changed what, line by line
--
-- A pass FLAGS by default and rewrites only what is mechanical and safe:
--   deslop   the slop pack and this book's own bans; fixes doubled words
--   tighten  filler and padding; fixes the redundant forms ("nodded his head",
--            "in order to")
--   voice    the book's own rules for the set/POV and drift from the author's
--            baseline; applies the book's own substitution rules
-- rewrite=true asks a model to rewrite the paragraphs that still have
-- findings. A rewrite is offered only if it has fewer of the pass's findings
-- and does not move the prose toward the AI median (measured against the
-- book's baseline, or the paragraph itself when there is none): an edit pass
-- that flattens the author's voice is worse than no pass.
--
-- Nothing reaches the manuscript at `run`: it returns a reviewable diff and
-- keeps the changes as a pending pass in <book>/.boggart/story/passes.json.
-- `apply` (the author only: a model's pass is a suggestion like any other)
-- writes them, refusing any line that changed since the run, and appends one
-- record per changed line to <book>/.boggart/story/passes.jsonl -- which pass,
-- which line, before and after, and why.
local sb = require("story.book")
local si = require("story.index")
local ss = require("story.style")
local lint = require("story.lint")
local bl = require("story.baseline")
local slop = require("story.slop")
local json = require("json")
local M = {}

local function E(m) return "Error: " .. m end

-- A phrase as a case-insensitive whole-word pattern ("in order to" ->
-- "%f[%a][iI][nN] [oO][rR]..."): Lua patterns have no /i flag.
local function ci(phrase)
  local p = phrase:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"):gsub("%a", function(c)
    return "[" .. c:lower() .. c:upper() .. "]"
  end):gsub(" ", "%%s+")
  return "%f[%a]" .. p .. "%f[%A]"
end

-- keep the first letter's case when a fix replaces a sentence-initial phrase
local function cased(found, repl)
  if found:sub(1, 1):match("%u") then return repl:sub(1, 1):upper() .. repl:sub(2) end
  return repl
end

local function phrase_fix(from, to)
  local pat = ci(from)
  return { what = "'" .. from .. "' -> '" .. to .. "'", apply = function(s)
    return s:gsub(pat, function(m) return cased(m, to) end)
  end }
end

-- "the the" -> "the"; "had had" and "that that" are grammar, not typos
local KEEP_DOUBLE = { had = true, that = true, is = true, can = true }
local doubled = { what = "doubled word", apply = function(s)
  local n = 0
  local out = s:gsub("(%f[%a](%a+))(%s+)(%2)%f[%A]", function(first, w)
    if KEEP_DOUBLE[w:lower()] then return nil end
    n = n + 1
    return first
  end)
  return out, n
end }

M.TIGHTEN_RULES = {
  { id = "Tighten.Filler", type = "existence", level = "suggestion", message = "filler: '{token}'",
    tokens = { "very", "really", "suddenly", "somehow", "began to", "started to", "seemed to", "kind of", "sort of",
               "a little bit", "the fact that", "in order to", "at this point in time", "each and every" } },
  { id = "Tighten.Redundant", type = "existence", level = "warning", message = "redundant: '{token}'",
    tokens = { "nodded his head", "nodded her head", "nodded their heads", "shrugged his shoulders",
               "shrugged her shoulders", "shrugged their shoulders", "blinked his eyes", "blinked her eyes" } },
  { id = "Tighten.Long", type = "metric", metric = "sentence_max", max = 45, level = "suggestion" },
  { id = "Slop.Adjacent", type = "repetition", what = "adjacent", level = "warning", message = "doubled word '{word} {word}'" },
}

M.PASSES = {
  deslop = {
    about = "LLM tells: the slop pack and this book's own bans (flags); fixes doubled words",
    rules = function(b) return slop.rules(b) end,
    fixes = function() return { doubled } end,
    instruction = "Remove the AI tells flagged below (stock phrases, 'not X but Y' constructions, doubled words) "
      .. "with the plainest wording that keeps the meaning. Change nothing else.",
  },
  tighten = {
    about = "filler and padding (flags); fixes redundant forms like 'nodded his head', 'in order to'",
    rules = function() return M.TIGHTEN_RULES end,
    fixes = function()
      return { doubled,
        phrase_fix("nodded his head", "nodded"), phrase_fix("nodded her head", "nodded"),
        phrase_fix("nodded their heads", "nodded"), phrase_fix("shrugged his shoulders", "shrugged"),
        phrase_fix("shrugged her shoulders", "shrugged"), phrase_fix("shrugged their shoulders", "shrugged"),
        phrase_fix("blinked his eyes", "blinked"), phrase_fix("blinked her eyes", "blinked"),
        phrase_fix("in order to", "to"), phrase_fix("at this point in time", "now"),
        phrase_fix("each and every", "every") }
    end,
    instruction = "Tighten the paragraph: cut the filler and padding flagged below and any word that does no work. "
      .. "Keep every event, image and line of dialogue. Do not add anything.",
  },
  voice = {
    about = "the book's own rules for the set/POV and drift from the author's baseline; applies the book's substitutions",
    rules = function(b, E) return E and ss.rules(E, b) or {} end,
    fixes = function(_, E)
      local out = {}
      for _, r in ipairs(E and E.rules or {}) do
        if r.type == "substitution" and r.level ~= "off" then
          for bad, good in pairs(r.swap or {}) do out[#out + 1] = phrase_fix(bad, good) end
        end
      end
      table.sort(out, function(x, y) return x.what < y.what end)
      return out
    end,
    instruction = "Bring the paragraph back into the author's voice (the voice card below): fix what is flagged, "
      .. "keep the content, do not smooth it toward generic prose.",
    drift = true,
  },
}

-- ---- where the pass runs --------------------------------------------------------------------------------
local function resolve_path(b, a)
  local path = a.path
  if not path and a.n then
    si.fresh(b)
    for _, c in ipairs(si.chapters(b)) do if c.n == tonumber(a.n) then path = c.path end end
    if not path then return nil, "no chapter " .. tostring(a.n) end
  end
  return path
end

local function file_lines(text)
  local out = {}
  for l in (text .. "\n"):gmatch("(.-)\n") do out[#out + 1] = l end
  if out[#out] == "" and text:sub(-1) == "\n" then out[#out] = nil end
  return out
end

local function meta_of(b)
  local meta = {}
  for _, s in ipairs(ss.META_SECTIONS or {}) do meta[#meta + 1] = s end
  for _, s in ipairs(b.m.drop_sections or {}) do meta[#meta + 1] = s end
  return meta
end

-- The prose lines a pass may touch: narration and dialogue paragraphs inside
-- the span, never headings, quoted documents or the meta sections.
local function editable(text, b, lo, hi)
  local u = lint.units(text, { meta = meta_of(b) })
  local out = {}
  for _, l in ipairs(u.lines) do
    if l.n >= lo and l.n <= hi and not l.all_off then out[#out + 1] = l end
  end
  return out
end

-- text with only the span's lines kept (line numbers unchanged, so findings point at the file)
local function only_span(lines, keep)
  local out = {}
  for i = 1, #lines do out[i] = keep[i] and lines[i] or "" end
  return table.concat(out, "\n")
end

-- ---- the store --------------------------------------------------------------------------------------------
local function pending_path(b) return b.root .. "/.boggart/story/passes.json" end
local function log_path(b) return b.root .. "/.boggart/story/passes.jsonl" end

local function load_pending(b)
  local t = sb.read(pending_path(b))
  local ok, v = pcall(json.decode, t or "")
  if ok and type(v) == "table" then v.passes = v.passes or {}; v.next = v.next or 1; return v end
  return { next = 1, passes = {} }
end

local function save_pending(b, st)
  sys.mkdir_p(b.root .. "/.boggart/story")
  local f = assert(io.open(pending_path(b), "wb"))
  f:write(json.encode(st), "\n")
  f:close()
end

-- ---- run ---------------------------------------------------------------------------------------------------
local function count_findings(text, rules, b, E)
  return #lint.check(text, rules, { meta = meta_of(b), allow = E and E.allow }).findings
end

-- Does this rewrite flatten the voice? -> ok, note
local function measured(b, before, after)
  local B = bl.load(b.root)
  local d = B and bl.drift(after, B) or bl.edit_shift(before, after)
  if not d then return true, "too short to measure drift" end
  if d.normalization >= 0.75 then
    return false, string.format("AI-normalization %+.2f (toward the AI median)", d.normalization)
  end
  return true, string.format("AI-normalization %+.2f", d.normalization)
end

-- -> report text, pass record (nil for text=)
function M.run(b, a, call)
  local name = tostring(a.name or a.pass or "")
  local P = M.PASSES[name]
  if not P then
    local ns = {}
    for k in pairs(M.PASSES) do ns[#ns + 1] = k end
    table.sort(ns)
    return nil, "no pass '" .. name .. "' (" .. table.concat(ns, "|") .. ")"
  end
  local S = ss.load(b)
  local St = ss.resolve(S, { set = a.set, pov = a.pov })
  local path, text, perr
  if a.text then
    text = a.text
  else
    path, perr = resolve_path(b, a)
    if not path then return nil, perr or "needs n=, path= or text=" end
    text = sb.read(path:sub(1, 1) == "/" and path or (b.root .. "/" .. path))
    if not text then return nil, "cannot read " .. path end
  end
  local lines = file_lines(text)
  local lo, hi = 1, #lines
  if a.span and tostring(a.span) ~= "" then
    local x, y = tostring(a.span):match("^%s*(%d+)%s*%-?%s*(%d*)%s*$")
    if not x then return nil, "span= is a line range like 12-30" end
    lo, hi = tonumber(x), tonumber(y ~= "" and y or x)
  end
  local ed = editable(text, b, lo, hi)
  local keep = {}
  for _, l in ipairs(ed) do keep[l.n] = true end
  local rules = P.rules(b, St)
  local label = (path or "text") .. ((lo > 1 or hi < #lines) and (":" .. lo .. "-" .. hi) or "")
  local r = lint.check(only_span(lines, keep), rules, { meta = meta_of(b), allow = St and St.allow, label = name .. ": " .. label })

  -- mechanical fixes first, then (asked for) a model rewrite of what still has findings
  local edits = {}
  local fixes = P.fixes(b, St)
  for _, l in ipairs(ed) do
    local s, whys = l.text, {}
    for _, fx in ipairs(fixes) do
      local out, n = fx.apply(s)
      if n and n > 0 and out ~= s then s = out; whys[#whys + 1] = fx.what end
    end
    if s ~= l.text then edits[#edits + 1] = { line = l.n, before = l.text, after = s, why = table.concat(whys, "; ") } end
  end
  local notes = {}
  if a.rewrite == true or a.rewrite == "true" then
    if not call then return nil, "rewrite=true needs a model" end
    local by_line = {}
    for _, e in ipairs(edits) do by_line[e.line] = e end
    local flagged = {}
    for _, f in ipairs(r.findings) do
      if f.line and keep[f.line] then
        flagged[f.line] = flagged[f.line] or {}
        table.insert(flagged[f.line], f.message)
      end
    end
    local voice = St and ss.voice_block(St, a.pov) or ""
    for _, l in ipairs(ed) do
      local cur = by_line[l.n] and by_line[l.n].after or l.text
      local before_n = count_findings(cur, rules, b, St)
      if flagged[l.n] and before_n > 0 then
        local prompt = P.instruction .. "\n\n" .. (voice ~= "" and ("## Voice\n" .. voice .. "\n\n") or "")
          .. "## Flagged\n- " .. table.concat(flagged[l.n], "\n- ") .. "\n\n## Paragraph\n" .. cur
          .. "\n\nAnswer with the rewritten paragraph only."
        local okc, out, stop = pcall(call, prompt)
        local cut = okc and require("story.decode").cut(stop)
        local new = okc and not cut and require("story.draft").clean_prose(out) or ""
        if cut then
          notes[#notes + 1] = string.format("line %d: rewrite not offered: %s", l.n, require("story.decode").CUT)
        elseif new == "" or new:find("\n") then
          notes[#notes + 1] = string.format("line %d: model rewrite unusable, kept", l.n)
        else
          local after_n = count_findings(new, rules, b, St)
          local good, why = measured(b, cur, new)
          if after_n >= before_n then
            notes[#notes + 1] = string.format("line %d: rewrite not offered (findings %d -> %d)", l.n, before_n, after_n)
          elseif not good then
            notes[#notes + 1] = string.format("line %d: rewrite not offered: %s", l.n, why)
          else
            local w = string.format("rewrite: findings %d -> %d, %s", before_n, after_n, why)
            if by_line[l.n] then
              by_line[l.n].after = new
              by_line[l.n].why = by_line[l.n].why .. "; " .. w
            else
              local e = { line = l.n, before = l.text, after = new, why = w }
              edits[#edits + 1] = e
              by_line[l.n] = e
            end
          end
        end
      end
    end
    table.sort(edits, function(x, y) return x.line < y.line end)
  end

  local out = { r.report }
  for _, n in ipairs(notes) do out[#out + 1] = n end
  if P.drift and not a.text then
    local B = bl.load(b.root)
    local d = B and bl.drift(only_span(lines, keep), B)
    if d then out[#out + 1] = bl.report(d, label) end
  end
  if #edits == 0 then
    out[#out + 1] = "No changes proposed (" .. name .. " flags only" .. ((a.rewrite and "") or "; rewrite=true asks a model") .. ")."
    return table.concat(out, "\n")
  end
  out[#out + 1] = string.format("Proposed changes (%d line(s)):", #edits)
  for _, e in ipairs(edits) do
    out[#out + 1] = string.format("@@ %s:%d (%s: %s)", path or "text", e.line, name, e.why)
    out[#out + 1] = "- " .. e.before
    out[#out + 1] = "+ " .. e.after
  end
  if not path then
    out[#out + 1] = "(text= has no file: nothing to apply)"
    return table.concat(out, "\n")
  end
  local st = load_pending(b)
  local id = "PS" .. st.next
  st.next = st.next + 1
  st.passes[#st.passes + 1] = { id = id, pass = name, path = path, span = (lo .. "-" .. hi), status = "pending",
                                 edits = edits, rewrite = (a.rewrite == true or a.rewrite == "true") or nil }
  save_pending(b, st)
  out[#out + 1] = string.format("Pending as %s. The author applies it: /story pass apply id=%s", id, id)
  return table.concat(out, "\n")
end

-- ---- apply / log ---------------------------------------------------------------------------------------------
function M.apply(b, id)
  local st = load_pending(b)
  local rec
  for _, p in ipairs(st.passes) do if p.id == tostring(id or ""):upper() then rec = p end end
  if not rec then return nil, "no pass " .. tostring(id) end
  if rec.status ~= "pending" then return nil, rec.id .. " is already " .. rec.status end
  local full = rec.path:sub(1, 1) == "/" and rec.path or (b.root .. "/" .. rec.path)
  local text = sb.read(full)
  if not text then return nil, "cannot read " .. rec.path end
  local lines = file_lines(text)
  local applied, stale, logrecs = 0, {}, {}
  local now = os.date("!%Y-%m-%dT%H:%M:%SZ")
  for _, e in ipairs(rec.edits) do
    if lines[e.line] == e.before then
      lines[e.line] = e.after
      applied = applied + 1
      logrecs[#logrecs + 1] = json.encode({ pass = rec.pass, id = rec.id, path = rec.path, line = e.line,
        before = e.before, after = e.after, why = e.why, at = now })
    else
      stale[#stale + 1] = tostring(e.line)
    end
  end
  if applied > 0 then
    local f = assert(io.open(full, "wb"))
    f:write(table.concat(lines, "\n"), text:sub(-1) == "\n" and "\n" or "")
    f:close()
    sys.mkdir_p(b.root .. "/.boggart/story")
    local lf = assert(io.open(log_path(b), "ab"))
    lf:write(table.concat(logrecs, "\n"), "\n")
    lf:close()
  end
  rec.status = (#stale == 0) and "applied" or (applied > 0 and "partial" or "stale")
  rec.stale = #stale > 0 and stale or nil
  save_pending(b, st)
  return string.format("%s (%s): applied %d line(s) to %s%s", rec.id, rec.pass, applied, rec.path,
    #stale > 0 and ("; NOT applied, changed since the run: line " .. table.concat(stale, ", ")) or "")
end

function M.log(b, path)
  local t = sb.read(log_path(b)) or ""
  local out = {}
  for line in t:gmatch("[^\n]+") do
    local ok, r = pcall(json.decode, line)
    if ok and type(r) == "table" and (not path or r.path == path) then
      out[#out + 1] = string.format("%s %-8s %s:%d  %s", r.id, r.pass, r.path, r.line, r.why or "")
      out[#out + 1] = "    - " .. r.before
      out[#out + 1] = "    + " .. r.after
    end
  end
  if #out == 0 then return "No pass has changed " .. (path or "this book") .. " yet." end
  return table.concat(out, "\n")
end

-- ---- the `pass` noun ------------------------------------------------------------------------------------------
local function caller(a)
  return function(user)
    local sd = require("story.draft")
    return sd.model_impl(sd.SYSTEM, user, { model = a.model, max_tokens = sd.SHORT_TOKENS })
  end
end

local function pass_run(a)
  local b, e = sb.resolve(a.book)
  if not b then return E(e) end
  local out, err = M.run(b, a, caller(a))
  if not out then return E(err) end
  return out
end

local function pass_apply(a)
  if not a._author then return E("only the author applies a pass (it edits the manuscript): /story pass apply id=") end
  local b, e = sb.resolve(a.book)
  if not b then return E(e) end
  local out, err = M.apply(b, a.id)
  if not out then return E(err) end
  return out
end

local function pass_log(a)
  local b, e = sb.resolve(a.book)
  if not b then return E(e) end
  local path = a.path
  if not path and a.n then path = resolve_path(b, a) end
  return M.log(b, path)
end

local function pass_list()
  local ns = {}
  for k in pairs(M.PASSES) do ns[#ns + 1] = k end
  table.sort(ns)
  local out = {}
  for _, k in ipairs(ns) do out[#out + 1] = string.format("%-8s %s", k, M.PASSES[k].about) end
  return table.concat(out, "\n")
end

M.ACTIONS = { pass = { run = pass_run, apply = pass_apply, log = pass_log, list = pass_list } }
M.DEFAULT = { pass = "list" }
M.DESCRIPTION = "pass list|run (name=deslop|tighten|voice, n=|path=|text=, span=a-b lines, rewrite=true for a "
  .. "model rewrite measured against the baseline) -> findings and a reviewable diff, pending until the author's "
  .. "pass apply id=; pass log (n=|path=) shows which pass changed which line."
M.PROPS = {
  span = { type = "string", description = "pass run: file line range, e.g. 12-30; edit run: anchors, e.g. A3-A5" },
  rewrite = { type = "boolean", description = "pass run: let a model rewrite flagged paragraphs" },
}

return M
