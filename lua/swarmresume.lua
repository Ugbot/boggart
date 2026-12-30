-- swarmresume.lua -- `boggart swarm --resume [id]`: a swarm that was cut off
-- goes on (BSWARM-112).
--
-- Everything it needs is already on the session rows: each agent's transcript,
-- stored as its turn goes (thread.agent_opts' checkpoint), and for a worker the
-- spawn call that made it (sessions.spec.spawn, thread.keep_spawn). So a resume
-- is: take over the coordinator's row, answer the calls that were cut off for
-- what they are (api.repair_interrupted: parked, outcome unknown, not
-- executed; none is run again), do the same for every worker that had not
-- finished, put those back on the scheduler under the limits they were spawned
-- with, and see that no result is lost on the way to the coordinator.
--
-- What does not carry over: time and spend. A worker's deadline_s, budget and
-- budget_usd count again from the resume, because the clocks and ledgers they
-- are measured on ended with the process.
local M = {}
local json = require("json")

-- The text of a message's text blocks.
local function text_of(m)
  if type(m.content) == "string" then return m.content end
  local out = {}
  for _, b in ipairs(m.content or {}) do
    if type(b) == "table" and b.type == "text" and type(b.text) == "string" then out[#out + 1] = b.text end
  end
  return table.concat(out)
end

-- At most LIST_MAX of them: a long-lived coordinator may have had hundreds.
local LIST_MAX = 40
local function list(items)
  local n = #items - LIST_MAX
  return table.concat(items, ", ", 1, math.min(#items, LIST_MAX)) .. (n > 0 and (" and " .. n .. " more") or "")
end

-- resolve(id?) -> row | nil, why. The swarm to go on with: the one named, or
-- with no id the newest of this project that did not finish.
function M.resolve(id)
  local store = bog.store
  if id == nil then
    local sid = store.swarm_unfinished()
    if not sid then
      return nil, "nothing to resume: no unfinished swarm in this project. A finished one takes a new "
        .. "message by its id: boggart swarm --resume ID -p TEXT"
    end
    return store.thread_load(sid)
  end
  local n = math.tointeger(tonumber(id))
  local row = n and store.thread_load(n)
  if not row then return nil, "--resume " .. tostring(id) .. ": no such session" end
  local root, seen = row, {}
  while root.parent_id and not seen[root.id] do
    seen[root.id] = true
    root = store.thread_load(root.parent_id) or { id = root.parent_id }
  end
  if root ~= row then
    return nil, string.format("--resume %d: that is a worker of swarm %d; resume the swarm: boggart swarm --resume %d",
      n, root.id, root.id)
  end
  if type(row.spec) ~= "table" or row.spec.agent ~= "coordinator" then
    return nil, string.format("--resume %d: that session is a conversation, not a swarm: boggart --resume %d", n, n)
  end
  return row
end

-- A record made for a stored row takes up its transcript. -> how it stands:
--   "empty"     nothing was stored: it had not begun
--   "answered"  its last message is a finished reply
--   "open"      it was cut off, and its next request goes on from there
local function take_up(rec, row)
  local S = rec.session
  local msgs = bog.sessionlog.for_resume(row.id, row.messages)
  S.messages = require("transcript").reload(msgs, { keep_unsigned = S.model == row.model })
  if #S.messages == 0 then return "empty" end
  local approvals = require("approvals")
  bog.api.repair_interrupted(S, { waitpoint = function(name, input)
    return approvals.waiting_for(name, input, { session = row.id })
  end })
  bog.store.thread_save(row.id, { messages = S.messages })
  -- topic subscriptions live on the bus, which is new
  local topics = {}
  for _, m in ipairs(S.messages) do
    for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
      if b.type == "tool_use" and b.name == "subscribe" and type(b.input) == "table" then
        topics[b.id] = b.input.topic
      elseif b.type == "tool_result" and not b.is_error and type(topics[b.tool_use_id]) == "string" then
        swarm.subscribe(row.id, topics[b.tool_use_id])
      end
    end
  end
  local last = S.messages[#S.messages]
  if last.role ~= "assistant" then return "open" end
  return "answered", text_of(last)
end

-- Whether the parent has read this child's answer: await gives it under a line
-- naming the agent, inbox gives it after "from N: ".
local function was_read(S, id, answer)
  local a, b = string.format("### agent %d (", id), string.format("from %d: %s", id, answer)
  for _, m in ipairs(S.messages) do
    for _, r in ipairs(m.role == "user" and type(m.content) == "table" and m.content or {}) do
      if r.type == "tool_result" and not r.is_error then
        local t = text_of(r)
        if t:find(a, 1, true) or t:find(b, 1, true) then return true end
      end
    end
  end
  return false
end

-- A finished child's answer, on its way to the parent again if it was lost. An
-- await takes each result off the bus as it comes and hands them over together,
-- so one cut off in the middle had results nobody read; and a process can die
-- between a child's last save and its message. -> true when it waits for the
-- parent.
local function restore_answer(parent, kid, box)
  local payload, waiting, answer
  for _, r in ipairs(bog.db:query("SELECT payload, processed_at FROM journal "
      .. "WHERE from_id=? AND to_id=? ORDER BY id DESC", { kid.id, box })) do
    local ok, m = pcall(json.decode, r.payload)
    if ok and type(m) == "table" and m.kind == "result" then
      payload, waiting, answer = r.payload, r.processed_at == nil, tostring(m.text or "")
      break
    end
  end
  if waiting then return true end -- swarm.redeliver puts it back
  if not payload then
    local row = bog.store.thread_load(kid.id)
    local last = row.messages[#row.messages]
    answer = last and last.role == "assistant" and text_of(last) or "(it ended with no answer)"
    payload = json.encode{ kind = "result", from = kid.id, ok = kid.status == "done", text = answer,
      agent = type(row.spec) == "table" and row.spec.agent or "agent" }
  end
  if was_read(parent.session, kid.id, answer) then return false end
  if not bog.db:query("SELECT 1 FROM swarm_stash WHERE mailbox IN (?,?) AND payload=? LIMIT 1",
      { tostring(box), tostring(box) .. ":shown", payload })[1] then
    require("tools_swarm").stash_push(box, payload)
  end
  return true
end

-- One unfinished child goes on. -> true | nil, why, taken (another process has
-- it: its row is not this one's to settle)
local function go_on(parent, kid, told)
  local row = bog.store.thread_load(kid.id)
  local spec = type(row.spec) == "table" and row.spec or {}
  local p = spec.spawn
  if spec.placer then return nil, "it ran elsewhere, through " .. tostring(spec.placer) end
  -- never guessed: an agent whose limits are not known is not run without them
  if type(p) ~= "table" then return nil, "it was started by a version that did not store its limits" end
  if p.cannot then return nil, tostring(p.cannot) end
  if p.workdir and sys.stat(p.workdir) ~= "dir" then return nil, "its directory is gone: " .. tostring(p.workdir) end
  local held = bog.store.session_owner(kid.id)
  if held or not bog.store.thread_claim(kid.id, kid.status) then
    return nil, held and held.why or "another process has it", true
  end
  local task = p.task
  p.parent_id, p.resume_id, p.keep_model = parent.id, kid.id, p.model ~= nil
  -- under its parent's permissions, as when the parent's spawn call made it
  local rec = require("invoke").with_context(parent.opts.invocation_context, bog.thread.new_agent, p)
  local copied = rec.session.messages -- a fork that had not begun starts from its parent's
  local how, answer = take_up(rec, row)
  if how == "empty" then
    if p.fork then rec.session.messages = copied end
  else
    task = nil
    rec.answered = answer
  end
  M.children(rec, told)
  bog.thread.start(rec, task)
  return true
end

-- Every child of `parent`: the unfinished ones go on, theirs with them, and the
-- answers of the finished ones reach it. told: lists for the coordinator's note.
function M.children(parent, told)
  local top = told.coord == parent.id
  local function tell(what, s) if top then local t = told[what]; t[#t + 1] = s end end
  local box = parent.id
  for _, kid in ipairs(bog.store.thread_children(parent.id)) do
    local name = (kid.title or ""):gsub("%s+", " "):sub(1, 60)
    if kid.status == "done" or kid.status == "error" or kid.status == "killed" then
      if restore_answer(parent, kid, box) then tell("finished", tostring(kid.id)) end
    else
      local ok, went, why, taken = pcall(go_on, parent, kid, told)
      if not ok then went, why = nil, tostring(went) end
      if went then
        told.running = told.running + 1
        tell("going", string.format("%d (%s)", kid.id, name))
      else
        if not taken then pcall(bog.store.thread_set_status, kid.id, "error") end
        swarm.send(kid.id, box, json.encode{ kind = "result", from = kid.id, agent = "agent", ok = false,
          text = "(cut off with the swarm, and it could not go on: " .. why .. ")" })
        bog.log(string.format("agent %d was not resumed: %s", kid.id, why))
        tell("lost", string.format("%d (%s)", kid.id, why))
      end
    end
  end
end

-- What the coordinator is told, once, with its next request.
local function note(told)
  local out = { "[harness] This swarm was cut off and has been started again. Nothing that was running then was "
    .. "run a second time: a result marked [interrupted] says what is known of that call." }
  if #told.going > 0 then
    out[#out + 1] = "Agents that go on from where they stopped, under the same ids: " .. list(told.going)
      .. ". Do not spawn them again; await them."
  end
  if #told.finished > 0 then
    out[#out + 1] = "Agents that had finished, with answers waiting for you: " .. list(told.finished)
      .. ". Await them to read the answers."
  end
  if #told.lost > 0 then
    out[#out + 1] = "Agents that could not go on, and are reported failed: " .. list(told.lost) .. "."
  end
  return table.concat(out, "\n")
end

-- open(id?) -> coord, state | nil, why. state: { cut = the coordinator's turn
-- has to go on, answer = its last reply when it had finished, running = how
-- many workers go on, note = what the coordinator is to be told or nil }.
-- opts.talk: the coordinator will be given something new to do, which is all
-- that a swarm that finished can go on with.
-- Nothing is changed and no message is redelivered when it returns nil.
function M.open(id, opts)
  local row, why = M.resolve(id)
  if not row then return nil, why end
  local finished = row.status == "idle" or row.status == "done"
  if finished and not (opts and opts.talk) then
    return nil, string.format("nothing to resume: swarm %d has finished. It takes a new message: "
      .. "boggart swarm --resume %d -p TEXT", row.id, row.id)
  end
  local held = bog.store.session_owner(row.id)
  if held or not bog.store.thread_claim(row.id, row.status) then
    return nil, string.format("--resume %d: %s", row.id, held and held.why or "another process has just resumed it")
  end
  -- a swarm that is a serve thread's keeps to that thread's sandbox out here
  if bog.mode ~= "serve" then require("threadmode").hold_session(row.id) end
  bog.log(string.format("resuming swarm %d: %s", row.id, (row.title or ""):gsub("%s+", " "):sub(1, 60)))
  local coord = bog.thread.new_agent{ agent = "coordinator", title = "coordinator",
    model = bog.session.model, resume_id = row.id, keep_model = boggart.model ~= nil }
  coord._titled = (row.title or "") ~= "coordinator"
  if finished then
    coord.earlier = {}
    for _, kid in ipairs(bog.store.thread_children(row.id)) do coord.earlier[kid.id] = true end
  end
  local how, answer = take_up(coord, row)
  local told = { coord = coord.id, going = {}, finished = {}, lost = {}, running = 0 }
  local n = swarm.redeliver(coord.id)
  if n > 0 then bog.log(string.format("resume: redelivered %d undelivered message(s) from the journal", n)) end
  M.children(coord, told)
  local cut = how == "open"
  local state = { cut = cut, answer = answer, running = told.running }
  if cut or told.running > 0 or #told.lost > 0 then
    state.note = note(told)
    coord.session.inbox = { state.note }
  end
  return coord, state
end

return M
