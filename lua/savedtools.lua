-- savedtools.lua -- the tools agents saved, for a client that is not the
-- Studio Library (BBONE-180): the private and the shared list, one tool's
-- revisions, the difference between two, and asking to publish one.
--
-- It is a read model over what Studio already calls: lua/toolrevisions.lua
-- for the versions kept and lua/toolshare.lua for the scopes and publishing.
-- A publish is a publish_tool call like an agent's, made in an actor of its
-- own with nobody at a prompt, so its ask, which carries the exact source as a
-- diff against what is shared now, waits in the one approval inbox
-- (lua/approvals.lua). Nothing is written until somebody allows it there, and
-- only if the tool is still at the revision that was named. A review does not
-- outlive its serve: after a restart, ask again.
--
--   GET  /tools/saved                            {private, shared, reviews}
--   GET  /tools/saved/:scope/:name               {tool, revisions, sample_args}
--   GET  /tools/saved/:scope/:name/diff          ?from=&to= -> {from, to, added, removed, hunk}
--   POST /tools/saved/:scope/:name/publish       {expected_revision, shared_revision?, cases?} -> 202 {review}
local json = require("json")
local M = {}

M.API = "saved-tools/1"
M.MAX_WAITING = 8       -- reviews one serve holds at a time
M.KEEP = 16             -- reviews remembered, the finished ones included
M.ROWS_MAX = 2000       -- diff rows in one answer
M.CASES_MAX = 8

local reviews, serial = {}, 0

local function T() return require("tools") end
local function share() return require("toolshare") end
local function clean(s, max) return require("threadsource").clean(tostring(s or ""), max) end
local function err(status, message, extra)
  extra = extra or {}
  extra.error = message
  return nil, status, extra
end

local SCOPES = { session = true, project = true, ["global"] = true, shared = true }
local function good_name(name) return type(name) == "string" and #name <= 128 and name:match("^[%a_][%w_]*$") ~= nil end

-- The directory a scope's files are in, or nil: session tools have none, and
-- a project nobody has looked up is not looked up from a route (it runs git).
local function dir_of(scope)
  if scope == "session" or not SCOPES[scope] then return nil end
  if scope == "project" and not T().project_root_cached() then return nil end
  return T().tools_dir(scope)
end

-- source(scope, name) -> { text, revision, description, input_schema } | nil, why
local function source(scope, name)
  if not (SCOPES[scope] and good_name(name)) then return nil, "no such tool" end
  if scope == "shared" then
    local t = share().shared_tools()[name]
    if not t then return nil, "no shared tool " .. name end
    return { text = t.text, revision = T().revision_of(t.text), description = t.def.description,
      input_schema = t.def.input_schema }
  end
  if scope ~= "session" and not dir_of(scope) then return nil, "no " .. scope .. " tool " .. name end
  return share().private_source(name, scope)
end

local function item(scope, name, src)
  local live = T().registry[name]
  return { name = name, scope = scope, revision = src.revision, description = clean(src.description, 400),
    -- another scope's tool of the same name may be the one sessions run
    in_use = live ~= nil and live.body ~= nil and live.scope == scope }
end

local function names_in(dir)
  local out = {}
  if not dir or sys.stat(dir) ~= "dir" then return out end
  for _, f in ipairs(sys.listdir(dir) or {}) do
    local name = f:match("^(.+)%.lua$")
    if good_name(name) then out[#out + 1] = name end
  end
  return out
end

-- list() -> private, shared: arrays of items by name
function M.list()
  local private, shared = {}, {}
  for name, d in pairs(T().registry) do
    if d.body and d.scope == "session" then
      local src = source("session", name)
      if src then private[#private + 1] = item("session", name, src) end
    end
  end
  for _, scope in ipairs({ "project", "global" }) do
    for _, name in ipairs(names_in(dir_of(scope))) do
      local src = source(scope, name)
      if src then private[#private + 1] = item(scope, name, src) end
    end
  end
  for name, t in pairs(share().shared_tools()) do
    shared[#shared + 1] = item("shared", name, { revision = T().revision_of(t.text), description = t.def.description })
  end
  local function by_name(a, b) if a.name ~= b.name then return a.name < b.name end return a.scope < b.scope end
  table.sort(private, by_name); table.sort(shared, by_name)
  return private, shared
end

-- revisions(scope, name) -> newest first: { id, seq, time?, current }. The
-- live file is one, kept or not.
function M.revisions(scope, name)
  local src, why = source(scope, name)
  if not src then return nil, why end
  local out, dir = {}, dir_of(scope)
  local kept, live = dir and require("toolrevisions").list(dir, name) or {}, false
  for _, r in ipairs(kept) do
    live = live or r.id == src.revision
    out[#out + 1] = { id = r.id, seq = r.seq, time = r.time, current = r.id == src.revision }
  end
  if not live then
    table.insert(out, 1, { id = src.revision, seq = (kept[1] and kept[1].seq or 0) + 1, current = true })
  end
  return out, nil, src
end

local function text_of(scope, name, id, src)
  if id == src.revision then return src.text end
  local dir = dir_of(scope)
  for _, r in ipairs(dir and require("toolrevisions").list(dir, name) or {}) do
    if r.id == id then return require("util").read_file(r.path) end
  end
end

-- diff(scope, name, from?, to?) -> what changed. `to` is the live revision
-- unless named, `from` the one kept before `to`; the first one has none before
-- it, and its diff is the whole source.
function M.diff(scope, name, from, to)
  local revs, why, src = M.revisions(scope, name)
  if not revs then return err(404, why) end
  to = to or src.revision
  local after = text_of(scope, name, to, src)
  if not after then return err(404, "no revision " .. clean(to, 40) .. " of " .. name) end
  if not from then
    for i, r in ipairs(revs) do if r.id == to and revs[i + 1] then from = revs[i + 1].id end end
  end
  local before = from and text_of(scope, name, from, src) or ""
  if from and not text_of(scope, name, from, src) then
    return err(404, "no revision " .. clean(from, 40) .. " of " .. name)
  end
  local d = require("diff").compute(before, after)
  local rows = {}
  for i = 1, math.min(#d.hunk, M.ROWS_MAX) do rows[i] = { d.hunk[i][1], clean(d.hunk[i][2], 2000) } end
  return { from = from or json.null, to = to, added = d.added, removed = d.removed, start_line = d.start_line,
    hunk = #rows > 0 and rows or json.array, truncated = #d.hunk > M.ROWS_MAX }
end

-- ---- publishing --------------------------------------------------------------------
local function view(r)
  return { id = r.id, name = r.name, scope = r.scope, revision = r.revision, state = r.state,
    result = r.result or json.null, created = r.created }
end

-- end an open review without publishing: its ask leaves the inbox
local function drop(r, why)
  local perm, actor = require("perm"), "savedtools:" .. r.id
  if bog.sched.by_id[actor] then bog.sched.kill(actor) end
  if r.timer then r.timer:stop(); r.timer:close(); r.timer = nil end
  if r.rec and perm.expire(r.rec, why) then perm.settle(r.rec) end
  r.state, r.result = "refused", why
end

-- A review is open while its actor lives. One whose actor was killed (a cancel
-- of everything the server runs) would otherwise hold its tool's place.
local function open_review(r)
  if r.state ~= "waiting" and r.state ~= "publishing" then return false end
  if bog.sched.by_id["savedtools:" .. r.id] then return true end
  drop(r, "cancelled")
  return false
end

function M.reviews()
  local out = {}
  for i = #reviews, 1, -1 do open_review(reviews[i]); out[#out + 1] = view(reviews[i]) end
  return out
end

local function check_cases(cases)
  if cases == nil or cases == json.null then return true end
  if type(cases) ~= "table" or #cases > M.CASES_MAX or (next(cases) ~= nil and #cases == 0) then return false end
  for _, c in ipairs(cases) do
    if type(c) ~= "table" or (c.args ~= nil and type(c.args) ~= "table") or (c.expect ~= nil and type(c.expect) ~= "string") then
      return false
    end
  end
  return true, cases
end

-- publish(scope, name, body, by) -> review | nil, status, body. Parks the ask
-- and answers at once; the review's state says what came of it.
function M.publish(scope, name, body, by)
  if not (share().PRIVATE[scope or ""]) then return err(400, "a private tool (session, project or global) is what is published") end
  local src, why = source(scope, name)
  if not src then return err(404, why) end
  if type(body.expected_revision) ~= "string" then
    return err(400, "expected_revision is the revision you looked at", { revision = src.revision })
  end
  if body.expected_revision ~= src.revision then
    return err(409, name .. " is at revision " .. src.revision .. " now; look at it again", { revision = src.revision })
  end
  local shared = T().current_revision("shared", name)
  if shared ~= "none" and body.shared_revision ~= shared then
    return err(409, "a shared " .. name .. " is at revision " .. shared .. "; name it as shared_revision to replace it",
      { shared_revision = shared })
  end
  local okc, cases = check_cases(body.cases)
  if not okc then return err(400, "cases is at most " .. M.CASES_MAX .. " of {args, expect?}") end
  local waiting = 0
  for _, r in ipairs(reviews) do
    if open_review(r) then
      waiting = waiting + 1
      if r.name == name then return err(409, "a publish of " .. name .. " already waits", { review = view(r) }) end
    end
  end
  if waiting >= M.MAX_WAITING then return err(429, waiting .. " publishes already wait for an answer") end

  local perm, uv = require("perm"), require("uv")
  local i = 1
  while #reviews >= M.KEEP and i <= #reviews do
    if open_review(reviews[i]) then i = i + 1 else table.remove(reviews, i) end
  end
  serial = serial + 1
  local r = { id = "publish:" .. perm.process_tag() .. "-" .. serial, name = name, scope = scope,
    revision = src.revision, state = "waiting", created = os.time() }
  reviews[#reviews + 1] = r

  local limit = require("serveloop").seconds("BOGGART_SERVE_PARK_TIMEOUT", 600)
  local hooks = {
    owns_mode = true,
    before_track = function(rec)
      rec.request_id = r.id
      -- a session of its own, so it is never taken for a running turn's ask
      rec.serve_job, rec.session = r.id, r.id
      rec.agent_id, rec.agent_name = r.id, "saved tools, for " .. tostring(by and (by.principal or by.token) or "you")
      rec.deadline = os.time() + math.ceil(limit)
    end,
    on_ask = function(rec)
      local timer = uv.new_timer()
      r.rec, r.timer = rec, timer
      timer:unref()
      timer:start(math.max(1, math.ceil(limit * 1000)), 0, function() perm.expire(rec, "timeout") end)
      while rec.decision == nil do coroutine.yield("block", rec) end
      r.timer = nil
      timer:stop(); timer:close()
      if rec.decision == "approve" then r.state = "publishing" end
    end,
  }
  -- "smart", not the serve's own mode: a publish asked for here is always
  -- reviewed, unless a person's own "always" covers publish_tool
  local run = perm.wrap_run(nil, perm.thread_state("smart"), hooks)
  bog.sched.add("savedtools:" .. r.id, coroutine.create(function()
    local okr, out = pcall(run, "publish_tool", { name = name, from = scope, expected_revision = src.revision,
      shared_revision = shared ~= "none" and shared or nil, cases = cases })
    local good = okr and type(out) == "string" and not out:match("^Tool error:")
    r.state, r.result = good and "published" or "refused", clean(out, 2000)
  end), { background = true })
  return view(r)
end

-- The serve is ending: an actor that waits for an answer would keep the process
-- up until its deadline. One that runs its cases has written nothing yet.
function M.shutdown()
  for _, r in ipairs(reviews) do if open_review(r) then drop(r, "the server shut down") end end
end

-- ---- routes ------------------------------------------------------------------------
function M.install(C)
  local JSON = { content_type = "application/json" }
  local function answer(v, status, body)
    if not v then body.api = M.API; return status, json.encode(body), JSON end
    v.api = M.API
    return status or 200, json.encode(v), JSON
  end
  local function arr(t) return #t > 0 and t or json.array end
  local stop_runs = C.stop_runs
  function C.stop_runs() pcall(M.shutdown); if stop_runs then return stop_runs() end end

  C.route("GET", "/tools/saved", function()
    local private, shared = M.list()
    return answer({ private = arr(private), shared = arr(shared), reviews = arr(M.reviews()) })
  end, "the tools agents saved: private (session, project, global) and shared, and the publishes asked for")

  C.route("GET", "/tools/saved/([^/]+)/([^/]+)", function(_, scope, name)
    local revs, why, src = M.revisions(scope, name)
    if not revs then return answer(nil, 404, { error = why }) end
    local shared = T().current_revision("shared", name)
    local sample = require("toolrevisions").sample_args(src.input_schema)
    return answer({ tool = item(scope, name, src), revisions = revs,
      shared_revision = shared ~= "none" and shared or json.null, sample_args = sample })
  end, "one saved tool and its revisions, newest first")

  C.route("GET", "/tools/saved/([^/]+)/([^/]+)/diff", function(req, scope, name)
    local q = C.parse_query(req.query) or {}
    return answer(M.diff(scope, name, q.from, q.to))
  end, "what changed between two revisions of a saved tool: ?from=&to= (default: the live one against the one before it)")

  C.route("POST", "/tools/saved/([^/]+)/([^/]+)/publish", function(req, scope, name)
    local okj, body = pcall(json.decode, req.body or "")
    if not okj or type(body) ~= "table" then return answer(nil, 400, { error = "the body is a JSON object" }) end
    local v, status, why = M.publish(scope, name, body, require("approvals").decider(req))
    if not v then return answer(nil, status, why) end
    return answer({ review = v }, 202)
  end, "ask to publish a private tool: {expected_revision, shared_revision?, cases?}; the source waits in the approval inbox")
end

return M
