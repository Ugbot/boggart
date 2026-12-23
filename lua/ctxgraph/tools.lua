-- ctxgraph/tools.lua -- the model's graph tools, and the harness's own
-- expansion after each tool round (assumptions 15 and 16).
--
-- All are offered only on a graph-memory tier (lua/tools.lua decides that).
-- expand, graph_recall and note need no approval: the first two read the
-- conversation's own graph, and note adds an unverified claim to it, which
-- changes nothing outside the conversation. note_state is gated like a write:
-- a claim marked reproduced is one that later readers trust.
local cg = require("ctxgraph")
local outline = require("ctxgraph.outline")
local ex = require("ctxgraph.extract")
local stubs = require("ctxgraph.stubs")
local ingest = require("ctxgraph.ingest")
local port = require("ctxgraph.backend")

local M = {}

local function need_graph(sess)
  if not (sess and cg.enabled(sess)) then
    return nil, "Tool error: graph memory is off for this conversation (BOGGART_MEMORY=local turns it on)"
  end
  return cg.backend(sess)
end

function M.expand(sess, a, by)
  local be, err = need_graph(sess)
  if not be then return err end
  local id = type(a) == "table" and a.id
  if type(id) ~= "string" or id == "" then return "Tool error: expand requires 'id' (a record id from the outline)" end
  -- its own graph first, then (a fork) its parent's as of the fork
  local _, src = cg.locate(sess, id)
  local text, why
  if src then text, why = outline.expand(be, src.sid, id, { max_seq = src.max_seq })
  elseif cg.split_foreign(id) then
    -- another conversation of this project, as graph_recall named it
    local fsid, fid = cg.foreign(sess, id)
    if fsid then
      text, why = outline.expand(be, fsid, fid)
      if text then text = "(from conversation " .. fsid .. ")\n" .. text end
    else why = fid end
  else why = "no record " .. id .. " in this conversation's graph" end
  if not text then return "Tool error: " .. why .. ". graph_recall{query} finds ids." end
  cg.rt(sess).expanded[id] = true
  cg.count(sess, "expand", { id = id, by = by or "model", bytes = #text })
  return text
end

-- A backend may attach `coverage` (what it searched, what it could not, and
-- why) to the hits table it returns. One line per distinct report, so the
-- model can tell "nothing matched" from "half the search did not run".
-- Scalars and arrays of scalars only, keys sorted, each line capped.
local function coverage_line(cov)
  if type(cov) ~= "table" then return nil end
  local keys = {}
  for k in pairs(cov) do if type(k) == "string" then keys[#keys + 1] = k end end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    local v = cov[k]
    if type(v) == "table" then
      local items = {}
      for _, x in ipairs(v) do if type(x) ~= "table" then items[#items + 1] = tostring(x) end end
      v = #items > 0 and table.concat(items, ",") or nil
    end
    if v ~= nil then parts[#parts + 1] = k .. "=" .. tostring(v) end
  end
  if #parts == 0 then return nil end
  return stubs.line("coverage: " .. table.concat(parts, "; "), 240)
end

function M.recall(sess, a)
  local be, err = need_graph(sess)
  if not be then return err end
  local q = type(a) == "table" and a.query
  if type(q) ~= "string" or q == "" then return "Tool error: graph_recall requires 'query'" end
  local limit = math.max(1, math.min(tonumber(a.limit) or 8, 50))
  -- how far to read: what was asked for (the project by default), held to
  -- this conversation when reads across conversations are off. `mode` is what
  -- the backend's own search is given, which may be narrower.
  local wanted = a.mode == nil and "project" or a.mode
  local mode, bad = port.read_mode(be, wanted)
  if not mode then return "Tool error: graph_recall " .. bad end
  local across = wanted ~= "session" and cg.cross_session(sess)
  if not across then mode = "session" end
  local project = across and cg.project(sess) or nil
  -- a backend finds the project by its name; without one there is none to read
  if mode == "project" and not project then mode = "session" end
  local reach = mode == "open" and "open" or (project and "project" or "session")
  local own_sids = {}
  for _, src in ipairs(cg.sources(sess)) do own_sids[src.sid] = true end
  -- own records first, then a fork's parent's (as of the fork), each newest
  -- first; an id held by both is the conversation's own. Hits from outside
  -- the conversation (hit.scope) are kept apart: they fill what it leaves.
  local hits, seen = {}, {}
  local foreign, fseen = {}, {}
  local function outside(h)
    local id = h.sid and ("@" .. h.sid .. ":" .. h.id) or h.id
    if fseen[id] or (h.sid and own_sids[h.sid]) then return end
    fseen[id] = true
    foreign[#foreign + 1] = { id = id, stub = h.stub, scope = h.scope or "project", sid = h.sid }
  end
  local covers, said = {}, {}
  local function cover(found)
    local line = type(found) == "table" and coverage_line(found.coverage)
    if line and not said[line] then said[line] = true; covers[#covers + 1] = line end
  end
  -- a reach that was asked for and not had is said, so few hits are not read
  -- as few records
  if a.mode ~= nil and reach ~= wanted then
    covers[1] = "coverage: mode=" .. reach .. " (" .. wanted .. " is not available here)"
  end
  for _, src in ipairs(cg.sources(sess)) do
    if #hits >= limit then break end
    -- a parent's graph is read as of the fork, and only that graph
    local found = be.search(src.sid, q, src.parent and { limit = limit, mode = "session" }
      or { limit = limit, mode = mode, project = project, exclude = own_sids })
    cover(found)
    for _, h in ipairs(found) do
      if (h.scope or "session") ~= "session" then
        -- never shown past what was asked for, whatever the backend returned
        if not src.parent and (mode == "open" or (mode == "project" and h.scope == "project")) then outside(h) end
      elseif #hits < limit and not seen[h.id] and cg.visible(h, src) then
        if src.max_seq then
          -- a parent's record as of the fork: its stub may have moved on since
          local r = outline.as_of(be.get(src.sid, h.id), src.max_seq)
          if r then h = { id = h.id, type = h.type, seq = h.seq, score = h.score, stub = r.stub } end
        end
        seen[h.id] = true; hits[#hits + 1] = h
      end
    end
  end
  -- then earlier conversations of the same project, read only, by an id that
  -- names their graph so expand can find it: here for a backend whose own
  -- search does not reach them
  if project and mode == "session" and #hits < limit and type(be.search_project) == "function" then
    local found = be.search_project(cg.sid(sess), project, q, { limit = limit - #hits, exclude = own_sids })
    cover(found)
    for _, h in ipairs(found) do outside(h) end
  end
  for i = #foreign, math.max(0, limit - #hits) + 1, -1 do foreign[i] = nil end
  cg.count(sess, "recall", { query_bytes = #q, hits = #hits + #foreign, foreign = #foreign,
                             mode = reach })
  if #hits + #foreign == 0 then
    local none = "No records match \"" .. stubs.line(q, 80) .. "\"."
    if #covers > 0 then none = none .. "\n" .. table.concat(covers, "\n") end
    return none
  end
  -- The order is the backend's ranking (the built-in one ranks by recency),
  -- so the header promises only that the best come first.
  local out = { string.format("%d record%s (best first; expand{id} for one in full):", #hits + #foreign,
                              #hits + #foreign == 1 and "" or "s") }
  for _, line in ipairs(covers) do out[#out + 1] = line end
  for _, h in ipairs(hits) do out[#out + 1] = "- " .. h.id .. "  " .. h.stub end
  local function group(title, want)
    local n = 0
    for _, h in ipairs(foreign) do
      if want(h) then
        if n == 0 then out[#out + 1] = title end
        n = n + 1
        out[#out + 1] = "- " .. h.id .. "  " .. h.stub
      end
    end
  end
  group("from earlier conversations in this project:", function(h) return h.sid and h.scope == "project" end)
  group("shared in this project:", function(h) return not h.sid and h.scope == "project" end)
  group("from outside this project:", function(h) return h.scope ~= "project" end)
  return table.concat(out, "\n")
end

function M.note(sess, a)
  local be, err = need_graph(sess)
  if not be then return err end
  local text = type(a) == "table" and a.text
  if type(text) ~= "string" or text == "" then return "Tool error: note requires 'text'" end
  local sid = cg.sid(sess)
  local about = type(a.about) == "string" and a.about ~= "" and a.about or nil
  -- The subject may be a parent's record (a fork): the claim then names it
  -- in frontmatter but carries no link, since a link must resolve inside the
  -- graph that holds it and the claim lives in this conversation's graph.
  local subject, subject_graph
  if about then
    for _, cand in ipairs({ about, "file/" .. ex.relpath(about, nil) }) do
      local r, src = cg.locate(sess, cand)
      if r then subject = cand; subject_graph = src.parent and src.sid or nil; break end
    end
  end
  local gs = cg.gstate(sess)
  gs.seq = gs.seq + 1
  local seq = gs.seq
  cg.save_state(sess)
  local id = "claim/" .. ex.sha((subject or about or "") .. "\0note:" .. text .. "\0" .. sid):sub(1, 16)
  local links = {}
  if subject and not subject_graph then links[1] = { type = "about", dst = subject } end
  local rec = { id = id, type = "claim", title = text, state = "unverified", seq = seq, links = links,
    frontmatter = { subject = subject or about, subject_graph = subject_graph, predicate = "note", origin = sid,
                    by = "model" },
    body = text, digest = ex.sha(text), tokens = (#text + 3) // 4 }
  rec.stub = stubs.claim(rec)
  local _, created = be.record_claim(sid, rec)
  cg.count(sess, "note", { id = id, about = subject })
  return (created and "Noted " or "Already noted ") .. id .. " [unverified]"
    .. (about and not subject and ("; '" .. about .. "' is not a record, so it is kept as text") or "")
end

-- Who moved a claim, in the words set_claim_state stores: whoever approved the
-- call, or the model itself when nobody was asked. A state the model gave
-- itself must not read as anyone's review.
local function claim_actor()
  local a = require("invoke").approval()
  if not (a and a.asked) then return "model" end
  local who = a.kind
  if a.name then who = who .. ":" .. a.name end
  if a.actor then who = who .. ":" .. a.actor end
  return stubs.line(who, 200)
end

function M.note_state(sess, a)
  local be, err = need_graph(sess)
  if not be then return err end
  a = type(a) == "table" and a or {}
  if type(a.id) ~= "string" or a.id == "" then return "Tool error: note_state requires 'id' (a claim id)" end
  if not port.CLAIM_STATES[a.state or ""] then
    return "Tool error: note_state requires 'state': reproduced, refuted or unverified"
  end
  local sid = cg.sid(sess)
  local rec = be.get(sid, a.id)
  if not rec or rec.type ~= "claim" then
    return "Tool error: no claim " .. a.id .. " in this conversation's own graph"
  end
  if (rec.frontmatter or {}).by == "harness" then
    return "Tool error: " .. a.id .. " is what the harness observed; only a note's state can be changed"
  end
  -- The evidence must be a record of something that happened, that a reader can
  -- open: another claim, or text the model wrote, would prove nothing.
  local evidence
  if a.state ~= "unverified" or a.evidence ~= nil then
    if type(a.evidence) ~= "string" or a.evidence == "" then
      return "Tool error: note_state requires 'evidence' (the id of the step that showed it) for " .. a.state
    end
    local ev = cg.locate(sess, a.evidence)
    if not ev then return "Tool error: no record " .. a.evidence .. " to serve as evidence. graph_recall{query} finds ids." end
    if ev.type == "claim" or ev.type == "procedure" then
      return "Tool error: a " .. ev.type .. " is not evidence; name the step that showed it"
    end
    evidence = a.evidence
  end
  local actor = claim_actor()
  local prior = ingest.snapshot(rec)
  local ok, why = be.set_claim_state(sid, a.id, a.state, { actor = actor, evidence = evidence })
  if not ok then return "Tool error: " .. tostring(why) end
  -- The stub names the state, and outlines and recall show only the stub; and
  -- a fork taken before this keeps the claim as it saw it.
  rec = be.get(sid, a.id)
  rec.stub = stubs.claim(rec)
  local gs = cg.gstate(sess)
  if gs.forks and #gs.forks > 0 then
    gs.seq = gs.seq + 1
    ingest.keep_for_forks(gs, prior, rec, gs.seq)
    cg.save_state(sess)
  end
  be.put_nodes(sid, { rec })
  cg.count(sess, "note_state", { id = a.id, state = a.state, actor = actor, evidence = evidence })
  return a.id .. " [" .. a.state .. "] by " .. actor .. (evidence and (", evidence " .. evidence) or "")
end

M.defs = {
  expand = { effect = "read",
    description = "Show a collapsed record from the conversation outline in full: a span's steps, a step's "
      .. "messages and output, a file's versions, an error's occurrences. Pass the id exactly as the outline "
      .. "or graph_recall shows it. The outline itself does not change; the content arrives as this result.",
    input_schema = { type = "object", properties = {
      id = { type = "string", description = "record id, e.g. s/7/span/2 or file/src/parser.c" } },
      required = { "id" } } },
  graph_recall = { effect = "read",
    description = "Search this conversation's collapsed records by text (commands, paths, errors, what was "
      .. "done), then earlier conversations in the same project (ids shown as @<conversation>:<id>). "
      .. "Returns stub lines with ids, best first (the backend's ranking), and a coverage line when the "
      .. "backend reports one; expand a record to see it.",
    input_schema = { type = "object", properties = {
      query = { type = "string" }, limit = { type = "integer", description = "at most this many (default 8)" },
      mode = { type = "string", enum = port.READ_MODES, description = "how far to read: session (this "
        .. "conversation), project (also its project's; the default) or open (all the backend shares)" } },
      required = { "query" } } },
  note = { effect = "read",
    description = "Record a fact worth keeping across compactions, as an unverified claim (e.g. 'the tests "
      .. "need PYTHONPATH=src'). Pass `about` to attach it to a record id or a file path.",
    input_schema = { type = "object", properties = {
      text = { type = "string" }, about = { type = "string", description = "record id or file path" } },
      required = { "text" } } },
  note_state = { effect = "write",
    description = "Change the state of a note's claim once something showed it true (reproduced) or false "
      .. "(refuted), or back to unverified. Pass as `evidence` the id of the step that showed it. Recorded "
      .. "with who approved the change.",
    input_schema = { type = "object", properties = {
      id = { type = "string", description = "claim id, as note or graph_recall shows it" },
      state = { type = "string", enum = { "reproduced", "refuted", "unverified" } },
      evidence = { type = "string", description = "record id, e.g. s/7/step/3 (not needed for unverified)" } },
      required = { "id", "state" } } },
}
-- `graph_recall`, not `recall`: core memory already has a `recall` tool
-- (lua/memory.lua) that searches durable memory, a different store.
M.NAMES = { "expand", "graph_recall", "note", "note_state" }
M.graph_recall = function(sess, a) return M.recall(sess, a) end

-- Tool definitions bound to a session getter (lua/tools.lua's calling_session).
function M.register_into(register, session_of)
  for _, name in ipairs(M.NAMES) do
    local d = M.defs[name]
    register(name, { description = d.description, input_schema = d.input_schema, effect = d.effect,
      graph_only = true,
      -- always offered: compaction's own text tells the model to expand, so
      -- deferring these meant loading one mid-turn and breaking the prefix
      defer = false,
      run = function(a) return M[name](session_of(), a) end })
  end
end

-- ---- harness auto-expand -------------------------------------------------------

-- The collapsed entities worth naming: files, packages and errors, with what
-- to look for in a step. Built once per compaction (the set only changes then).
local function index(sess, be)
  local rt = cg.rt(sess)
  if rt.index then return rt.index end
  local idx, seen = {}, {}
  for _, src in ipairs(cg.sources(sess)) do
    for _, r in ipairs(be.scan(src.sid, { "error", "file", "package" })) do
      local f = r.frontmatter or {}
      local key = r.type == "file" and f.path or (r.type == "package" and f.name) or f.line
      -- only collapsed records: what a live step touched is in the tail already
      if key and #key >= 3 and not seen[r.id] and cg.visible(r, src) and ingest.collapsed(r, src.live) then
        seen[r.id] = true
        idx[#idx + 1] = { id = r.id, type = r.type, key = key, src = src }
      end
    end
  end
  -- errors first (seeing the same failure again is the costliest repeat), then
  -- files, then packages; most recent first within a kind
  local rank = { error = 1, file = 2, package = 3 }
  table.sort(idx, function(a, b)
    if rank[a.type] ~= rank[b.type] then return rank[a.type] < rank[b.type] end
    return a.id < b.id
  end)
  rt.index = idx
  return idx
end

local function word_in(hay, w)
  local s = 1
  while true do
    local i, j = hay:find(w, s, true)
    if not i then return false end
    local before, after = hay:sub(i - 1, i - 1), hay:sub(j + 1, j + 1)
    if not before:match("[%w_%-/%.]") and not after:match("[%w_%-]") then return true end
    s = i + 1
  end
end

-- After a tool round: remember file digests (so versions get content keys),
-- then expand up to AUTOEXPAND_MAX collapsed records the round names, as a
-- marked text block on the round's own result message.
function M.after_round(sess, msg, rmsg)
  if not cg.enabled(sess) then return 0 end
  local rt = cg.rt(sess)
  local calls_text, results_text = {}, {}
  local results = {}
  if rmsg and type(rmsg.content) == "table" then
    for _, b in ipairs(rmsg.content) do
      if b.type == "tool_result" then results[b.tool_use_id] = type(b.content) == "string" and b.content or "" end
    end
  end
  for _, b in ipairs(msg.content or {}) do
    if b.type == "tool_use" then
      local inp = b.input or {}
      if (b.name == "write" or b.name == "edit") and type(inp.path) == "string" then
        local data = require("util").read_file(inp.path)
        if data then rt.digests[b.id] = ex.sha(data) end
      end
      for _, k in ipairs({ "path", "command", "task" }) do
        if type(inp[k]) == "string" then calls_text[#calls_text + 1] = inp[k] end
      end
      local r = results[b.id]
      if r and (r:sub(1, 11) == "Tool error:" or (ex.exit_code(r) or 0) ~= 0) then
        results_text[#results_text + 1] = ex.error_line(r) or ""
      end
    elseif b.type == "text" then
      calls_text[#calls_text + 1] = b.text or ""
    end
  end
  if os.getenv("BOGGART_GRAPH_AUTOEXPAND") == "0" or sess.graph_autoexpand == false then return 0 end
  if not (rmsg and type(rmsg.content) == "table") then return 0 end
  local be = cg.backend(sess)
  local named = table.concat(calls_text, "\n")
  local picked = {}
  for _, e in ipairs(index(sess, be)) do
    if #picked >= cg.AUTOEXPAND_MAX then break end
    if not rt.expanded[e.id] then
      local hit
      if e.type == "error" then
        for _, l in ipairs(results_text) do if l == e.key then hit = true end end
      else
        hit = word_in(named, e.key)
      end
      if hit then picked[#picked + 1] = e end
    end
  end
  local budget = cg.AUTOEXPAND_TOKENS * 4
  local n = 0
  for _, e in ipairs(picked) do
    local room = budget - 200
    if room < 400 then break end
    local text = outline.expand(be, e.src.sid, e.id, { max_bytes = math.min(room, outline.EXPAND_BYTES),
                                                      max_seq = e.src.max_seq })
    if text then
      local block = "[harness: auto-expanded " .. e.id .. ", which this step names; it was collapsed at an "
        .. "earlier compaction. Read-only view.]\n" .. text
      rmsg.content[#rmsg.content + 1] = { type = "text", text = block }
      budget = budget - #block
      rt.expanded[e.id] = true
      n = n + 1
      cg.count(sess, "expand", { id = e.id, by = "harness", bytes = #block })
    end
  end
  return n
end

return M
