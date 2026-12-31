-- chatsurface.lua -- what boggart does on every chat service: lua/slack.lua,
-- lua/telegram.lua and lua/dingtalk.lua are each one of these plus the service's
-- own deliveries and calls.
--
--   * identity. The bot is a principal like any other: the one bound to its user
--     on this surface. An unbound bot is bound to agent:boggart on first
--     contact, so the bindings table always answers "who is the bot here".
--     People are the same table; an unbound person is told how to get bound and
--     nothing runs. Anyone in a chat can type at a bot, so an unknown sender is
--     refused rather than run as the owner.
--   * work. A conversation (a Slack thread, a Telegram chat) has a session of its
--     own, owned by the bot's principal, and what is said to the bot is queued
--     there as a prompt through the serve's one door (control.enqueue_prompt).
--   * progress. The conversation hears when the turn starts, a line per tool call
--     (at most TOOL_POSTS a turn), and the answer (or the failure); a handoff
--     that points at its session is posted there too.
--   * approvals. The turn parks its gated calls (the serve's park path, as a
--     /threads turn does) and asks in the conversation. "approve [id]" and
--     "reject [id] [reason]" answer, or a button where the service has them, and
--     only from the person whose message started the turn. An unanswered ask
--     expires on the serve's park deadline.
--   * handoffs. "accept [id] [note]" and "decline [id] <reason>" answer one
--     (lua/handoff.lua) as the sender's principal, so only the addressee can.
--
-- A service's secrets are read from files (or the environment), never taken from
-- a request: $BOGGART_HOME/serve/<name>/<file> or BOGGART_<NAME>_<FILE>.
local json = require("json")
local M = {}

local function P() return require("principals") end

-- cut(s, n) -> at most n bytes of s, never half a character
function M.cut(s, n)
  if #s <= n then return s end
  while n > 0 and (s:byte(n + 1) & 0xC0) == 0x80 do n = n - 1 end
  return s:sub(1, n)
end

local function read_line(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local t = f:read("a"); f:close()
  t = t and t:match("^%s*(.-)%s*$")
  return t ~= "" and t or nil
end

local function kv_get(k) local st = bog and bog.store; return st and st.kv_get and st.kv_get(k) or nil end
local function kv_set(k, v) local st = bog and bog.store; if st and st.kv_set then st.kv_set(k, v) end end

-- An answer to a handoff, or nil when the text is something else.
--   accept [<id>] [note] | decline [<id>] <reason>
local function handoff_command(text)
  local verb, rest = text:match("^(%a+)%s*(.-)%s*$")
  verb = verb and verb:lower()
  if verb ~= "accept" and verb ~= "decline" then return nil end
  local id, after = rest:match("^(ho_[%x]+)%s*(.-)$")
  return { verb = verb, id = id, text = id and after or rest }
end

-- An answer to an ask, or nil when the text is something else.
--   approve [<id>] | reject|deny [<id>] [reason]
local function approval_command(text)
  local verb, rest = text:match("^(%a+)%s*(.-)%s*$")
  verb = verb and verb:lower()
  if verb == "deny" then verb = "reject" end
  if verb ~= "approve" and verb ~= "reject" then return nil end
  local id, after = rest:match("^(perm:[%w%-]+)%s*(.-)$")
  return { verb = verb, id = id, text = id and after or rest }
end

-- new{ name=, title=, where=, buttons=, request=, answer= } -> the surface S
--   name       the principals surface, the hook (/hooks/<name>), the job source
--   title      the service's name as people write it
--   where      what a conversation is called there: "thread", "chat"
--   buttons    the service carries a press back, so asks have buttons
--   request(method, args) -> { url=, headers=, body= } | nil, why: one API call
--   answer(status, body)  -> result | nil, why[, wait_s]: what came back; wait_s
--                            when the service says to try again after that long
-- The service's module adds, on S:
--   S.send(place, text, buttons, done)  post; done(message id | nil, why)
--   S.settle(place, id, text)           a message that had buttons now says this
--   S.place(saved) -> place             the conversation a session answers in
--   S.verify(req), S.handle(req)        the hook
-- A place is { id=, saved=, ... }: id names the conversation for its session,
-- saved is what S.place reads back; the rest is the service's own.
function M.new(o)
  local name, title, where = o.name, o.title, o.where or "thread"
  local S = {
    SURFACE = name, HOOK = name,
    DEFAULT_BOT = "agent:boggart",
    MAX_SKEW_S = 300,           -- how old a signed delivery may be
    MAX_POST = 3500,            -- bytes of an answer posted back
    TOOL_POSTS = 15,            -- tool lines posted per turn; past it, one "more" line
    TOOL_BRIEF = 120,           -- bytes of a tool's argument shown
    MAX_WAITING = 200,          -- calls waiting to go out
    MAX_WAIT_S = 120,           -- the longest "try again after" that is waited for
    seen_max = 512,             -- delivery ids remembered, against redelivery
    now = os.time,
    -- transport(method, args) -> result | nil, why. Replaceable: tests (and an
    -- embedder with its own client) set it; otherwise calls go out over HTTP.
    transport = nil,
  }
  local ENV = "BOGGART_" .. name:upper() .. "_"

  function S.setting(file)
    if S.secrets and S.secrets[file] then return S.secrets[file] end
    local v = bog and bog.userdir and read_line(bog.userdir .. "/serve/" .. name .. "/" .. file)
    if v then return v end
    v = os.getenv(ENV .. file:upper())
    return v ~= nil and v ~= "" and v or nil
  end

  -- ---- the way out ----------------------------------------------------------------
  -- Calls go out one at a time in the order they were made, so an answer never
  -- overtakes the ask before it, and none of them holds up the serve's loop.
  local out, first, last = {}, 1, 0
  local busy, timer
  local step

  local function again(ms)
    local uv = require("uv")
    if not timer then timer = uv.new_timer(); timer:unref() end
    timer:start(ms, 0, function() step() end)
  end

  local function finish(c, r, why)
    out[first] = nil; first = first + 1; busy = nil
    if c.done then pcall(c.done, r, why) end
  end

  step = function()
    local c = out[first]
    if not c then return end
    if not busy then
      local spec, why = o.request(c.method, c.args)
      if not spec then finish(c, nil, why); return again(1) end
      spec.method, spec.timeout = "POST", 20
      local ok, req = pcall(http.begin, spec)
      if not ok or not req then finish(c, nil, "cannot reach " .. title); return again(1) end
      busy = { req = req, parts = {} }
    end
    local st, code = busy.req:status()
    busy.parts[#busy.parts + 1] = busy.req:take()
    if st == "running" then return again(25) end
    local info = busy.req:info()
    pcall(function() busy.req:close() end)
    if st ~= "done" then finish(c, nil, "cannot reach " .. title); return again(1) end
    local r, why, wait = o.answer(code, table.concat(busy.parts))
    wait = r == nil and (wait or (code == 429 and (info and info.retry_after or 1)))
    if wait and c.tries < 3 and wait <= S.MAX_WAIT_S then
      c.tries, busy = c.tries + 1, nil
      return again(math.max(1, math.ceil(wait * 1000)))
    end
    finish(c, r, why)
    return again(1)
  end

  -- call(method, args, done): one API call; done(result | nil, why)
  function S.call(method, args, done)
    if S.transport then
      local r, why = S.transport(method, args)
      if done then done(r, why) end
      return
    end
    if last - first + 1 >= S.MAX_WAITING then
      if done then done(nil, "too much is waiting to be posted") end
      return
    end
    last = last + 1
    out[last] = { method = method, args = args, done = done, tries = 0 }
    if first == last then again(0) end
  end

  -- post(place, text[, buttons[, done]]): say something in a conversation.
  -- buttons: { { label=, verb=, id=, style= }, ... }, on a service that has them
  function S.post(place, text, buttons, done)
    text = tostring(text or "")
    if #text > S.MAX_POST then text = M.cut(text, S.MAX_POST) .. "\n... (cut; the rest is in the session)" end
    return S.send(place, text, o.buttons and buttons or nil, done or function() end)
  end

  -- ---- conversations and their sessions ---------------------------------------------
  -- Kept in kv, so what is said after a restart continues the same session.
  -- Jobs in flight are this process's only.
  local jobs = {}             -- job id -> { place, user, sid, seq, running, tools }
  local asks = {}             -- request id -> { place, user, tool, message }
  local seen, order = {}, {}
  local job_seq = 0
  S._jobs, S._asks = jobs, asks

  function S.session_at(id)
    return math.tointeger(tonumber(kv_get(name .. ".thread." .. id)))
  end

  -- The conversation a session answers in, for posting what happens in it.
  function S.place_of_session(sid)
    local v = kv_get(name .. ".session." .. tostring(sid))
    return type(v) == "string" and S.place(v) or nil
  end

  -- What is said here next starts a session of its own.
  function S.forget(place) kv_set(name .. ".thread." .. place.id, "") end

  local function open_session(place, bot)
    local sid = S.session_at(place.id)
    if sid and bog.db and bog.db:query("SELECT id FROM sessions WHERE id=?", { sid })[1] then return sid end
    local okc, nsid = pcall(bog.store.sess_create, name .. ": " .. (place.title or place.saved))
    if not okc or not nsid then return nil, tostring(nsid) end
    -- the bot does the work, so the session is the bot's (attribution)
    pcall(function() bog.db:run("UPDATE sessions SET principal=? WHERE id=?", { bot, nsid }) end)
    kv_set(name .. ".thread." .. place.id, tostring(nsid))
    kv_set(name .. ".session." .. tostring(nsid), place.saved)
    return nsid
  end

  -- remember(id) -> true when this delivery was seen before
  function S.remember(id)
    if not id then return false end
    if seen[id] then return true end
    seen[id] = true
    order[#order + 1] = id
    if #order > S.seen_max then seen[table.remove(order, 1)] = nil end
    return false
  end

  -- ---- identity -------------------------------------------------------------------
  -- bot(ext) -> principal id: the binding's, made on first contact so the table
  -- is where the answer lives from then on.
  function S.bot(ext)
    if not ext then return S.DEFAULT_BOT end
    local p = P().resolve(name, ext)
    if p then return p end
    local id = P().agent(S.DEFAULT_BOT) or S.DEFAULT_BOT
    P().bind(name, ext, id)
    return id
  end

  function S.person(ext) return ext and P().resolve(name, ext) or nil end

  -- known(ext) -> principal | nil, what to say, what was done
  function S.known(ext)
    local who = S.person(ext)
    if not who then
      return nil, "I don't know who you are here yet. Someone who runs this boggart can bind you: "
        .. string.format("principals.bind(%q, %q, \"human:<you>\")", name, ext), "refused: unbound user"
    end
    local barred = P().refused(who)
    if barred then return nil, "cannot: " .. barred, "refused: " .. barred end
    return who
  end

  -- ---- answers ----------------------------------------------------------------------
  local function answer_approval(cmd, who, place)
    local id = cmd.id
    if not id then
      local here = {}
      for rid, a in pairs(asks) do
        if a.place.id == place.id then here[#here + 1] = rid end
      end
      if #here == 0 then return "nothing is waiting for approval in this " .. where end
      if #here > 1 then
        table.sort(here)
        return "more than one call is waiting: name it (" .. table.concat(here, ", ") .. ")"
      end
      id = here[1]
    end
    local a = asks[id]
    if not a or a.place.id ~= place.id then return "no call " .. id .. " waits in this " .. where end
    if a.user ~= who then return "only " .. tostring(a.user) .. ", who started this turn, can answer " .. id end
    -- forgotten before resolving: the permission:resolved it fires is this
    -- answer, not one from elsewhere to be announced again
    asks[id] = nil
    local ok, why = require("perm").resolve(id, cmd.verb)
    if not ok then
      if a.message then S.settle(a.place, a.message, id .. ": " .. tostring(why)) end
      return "cannot: " .. tostring(why)
    end
    local said = string.format("%s %s (%s) by %s", cmd.verb == "approve" and "approved" or "rejected", id,
      tostring(a.tool), who)
    if a.message then S.settle(a.place, a.message, said) end
    return said
  end

  local function answer_handoff(cmd, who, sid)
    local H = require("handoff")
    local id = cmd.id
    if not id then
      local open = {}
      for _, row in ipairs(H.inbox(who)) do
        if sid and tonumber(row.session_id) == sid then open[#open + 1] = row end
      end
      if #open == 0 then return "there is no open handoff for you on this " .. where end
      if #open > 1 then return "more than one handoff is open here: name it (" .. open[1].id .. ", ...)" end
      id = open[1].id
    end
    local row, why
    if cmd.verb == "accept" then
      row, why = H.accept(id, who, cmd.text ~= "" and cmd.text or nil)
    else
      if cmd.text == "" then return "a decline needs a reason: decline " .. id .. " <reason>" end
      row, why = H.decline(id, who, cmd.text)
    end
    if not row then return "cannot: " .. tostring(why) end
    return string.format("%s %s: %s", row.state, row.id, row.title)
  end

  -- ---- what is said to the bot --------------------------------------------------------
  -- enqueue(text, sid) -> job id. Replaceable in tests; a serve's is
  -- control.enqueue_prompt, so a prompt from here is the same job any other is.
  -- approvals = "park": a gated call waits for an answer in the conversation
  -- instead of the serve's headless policy deciding it.
  function S.enqueue(text, sid)
    local control = package.loaded.control
    if control and control.enqueue_prompt then
      return control.enqueue_prompt(text, name, { sid = sid, approvals = "park" })
    end
    local id = name .. "-" .. tostring(S.now()) .. "-" .. tostring(math.random(1e6))
    bog.events.emit("serve:prompt", { id = id, text = text, source = name, sid = tostring(sid), approvals = "park" })
    return id
  end

  -- hear(place, sender, bot, text) -> what was done (a short string), for the
  -- delivery's answer. sender and bot are ids as the bindings table has them.
  function S.hear(place, sender, bot, text)
    local who, say, did = S.known(sender)
    if not who then S.post(place, say); return did end
    local cmd = approval_command(text)
    if cmd then S.post(place, answer_approval(cmd, who, place)); return "approval " .. cmd.verb end
    cmd = handoff_command(text)
    if cmd then S.post(place, answer_handoff(cmd, who, S.session_at(place.id))); return "handoff " .. cmd.verb end
    if text == "" then return "ignored" end
    local as = S.bot(bot)
    local barred = P().refused(as)
    if barred then S.post(place, "cannot start: " .. barred); return "refused: " .. barred end
    local sid, why = open_session(place, as)
    if not sid then S.post(place, "cannot start: " .. tostring(why)); return "error" end
    local id = S.enqueue("[from " .. who .. " in " .. title .. "] " .. text, sid)
    job_seq = job_seq + 1
    jobs[id] = { place = place, user = who, sid = sid, seq = job_seq }
    return "queued " .. tostring(id)
  end

  -- press(place, sender, verb, id, message) -> what was done, what to say. A
  -- button is answered under the rules typing follows: an approval is only the
  -- turn starter's, a handoff only its addressee's.
  function S.press(place, sender, verb, id, message)
    local who, say, did = S.known(sender)
    if not who then return did, say end
    if verb ~= "accept" then
      return "approval " .. verb, answer_approval({ verb = verb, id = id, text = "" }, who, place)
    end
    say = answer_handoff({ verb = "accept", id = id, text = "" }, who, S.session_at(place.id))
    -- only a taken handoff loses its button: a refused press leaves it for the addressee
    if message and say:match("^accepted ") then S.settle(place, message, say) end
    return "handoff accept", say
  end

  -- ---- progress: the serve's events back into the conversation --------------------------
  -- the running job on a session, the newest when more than one
  function S.job_on(session)
    local sid = math.tointeger(tonumber(session))
    if not sid then return nil end
    local best
    for _, j in pairs(jobs) do
      if j.sid == sid and j.running and (not best or j.seq > best.seq) then best = j end
    end
    return best
  end

  -- brief(name, input) -> one line naming what a tool call works on
  function S.brief(tool, input)
    local arg
    if type(input) == "table" then
      for _, k in ipairs({ "command", "file_path", "path", "pattern", "query", "url", "description" }) do
        if type(input[k]) == "string" and input[k]:find("%S") then arg = input[k]; break end
      end
    end
    local line = "`" .. tostring(tool):gsub("`", "'") .. "`"
    if arg then
      arg = arg:gsub("[%c]+", " ")
      -- a command line can carry a token: the same redaction the PR loop uses
      local okr, red = pcall(function() return require("threadpr").redact(arg) end)
      arg = okr and red or arg
      if #arg > S.TOOL_BRIEF then arg = M.cut(arg, S.TOOL_BRIEF) .. "..." end
      line = line .. " " .. arg:gsub("`", "'")
    end
    return line
  end

  -- said(job, line): a line about a running turn. A service that would rather
  -- edit one message than post many replaces it (and has S.on_started(job), called
  -- once the "on it" message is out, with its id in job.started).
  function S.said(job, line) S.post(job.place, line) end

  local subs = {}
  local function on(event, desc, fn)
    subs[#subs + 1] = bog.events.on(event, function(_, ev) if ev then fn(ev) end end,
      { desc = name .. ": " .. desc, source = name .. ".lua" })
  end

  function S.subscribe()
    if #subs > 0 then return end
    on("serve:running", "say a turn asked for here started", function(ev)
      local j = jobs[ev.id]
      if not j then return end
      j.running, j.tools = true, 0
      S.post(j.place, "on it", nil, function(id) j.started = id; if id and S.on_started then S.on_started(j) end end)
    end)
    on("tool:before", "a line per tool call of a turn asked for here", function(ev)
      local j = S.job_on(ev.session)
      if not j or S.TOOL_POSTS == 0 or os.getenv(ENV .. "TOOL_PROGRESS") == "0" then return end
      j.tools = (j.tools or 0) + 1
      if j.tools <= S.TOOL_POSTS then S.said(j, S.brief(ev.name, ev.input))
      elseif j.tools == S.TOOL_POSTS + 1 then S.said(j, "(more tool calls; the rest are in the session)") end
    end)
    on("permission:ask", "ask for a turn's approval where it was asked for", function(ev)
      local j = type(ev.request_id) == "string" and S.job_on(ev.session)
      if not j then return end
      local a = { place = j.place, user = j.user, tool = ev.tool }
      asks[ev.request_id] = a
      local why = type(ev.why) == "string" and ev.why ~= "" and (" (" .. ev.why .. ")") or ""
      S.post(j.place, string.format("approval needed: %s%s\n%s\n%s, %sreply `approve %s` or `reject %s <reason>`.",
          S.brief(ev.tool, ev.input), why, type(ev.summary) == "string" and M.cut(ev.summary, 500) or "", j.user,
          o.buttons and "press a button or " or "", ev.request_id, ev.request_id), {
        { label = "Approve", verb = "approve", id = ev.request_id, style = "primary" },
        { label = "Reject", verb = "reject", id = ev.request_id, style = "danger" },
      }, function(id)
        a.message = id
        -- answered before the message was out: its buttons have nothing to press
        if id and asks[ev.request_id] ~= a and o.buttons then S.settle(a.place, id, ev.request_id .. ": answered") end
      end)
    end)
    on("permission:resolved", "close an ask that was answered", function(ev)
      local a = asks[ev.request_id]
      if not a then return end
      asks[ev.request_id] = nil
      -- answered elsewhere (the inbox, a client) or expired: the conversation hears it
      local said = string.format("%s: %s", tostring(ev.request_id), tostring(ev.decision))
      if a.message then S.settle(a.place, a.message, said) end
      S.post(a.place, said)
    end)
    on("serve:done", "post a turn's answer", function(ev)
      local j = jobs[ev.id]
      if not j then return end
      jobs[ev.id] = nil
      for rid, a in pairs(asks) do
        if a.place.id == j.place.id and a.user == j.user then
          asks[rid] = nil
          if a.message then S.settle(a.place, a.message, rid .. ": the turn ended") end
        end
      end
      local text
      if ev.cancelled then text = "cancelled"
      elseif ev.ok then
        text = (type(ev.text) == "string" and ev.text:match("%S")) and ev.text or tostring(ev.result or "done")
      else text = "failed: " .. tostring(ev.result) end
      S.post(j.place, text)
    end)
    on("handoff:new", "offer a handoff where its session answers", function(ev)
      -- the event is a summary; the session it points at is on the row
      local okh, row = pcall(function() return ev.id and require("handoff").get(ev.id) end)
      row = okh and row or nil
      local place = row and row.session_id and S.place_of_session(row.session_id)
      if not place then return end
      S.post(place, string.format("%s handed this to %s: %s\n%s `accept` to take it, or `decline <reason>`. (%s)",
        row.from_principal, row.to_principal or "anyone", row.title,
        o.buttons and "Press Accept or reply" or "Reply", row.id),
        { { label = "Accept", verb = "accept", id = row.id, style = "primary" } })
    end)
  end

  function S.unsubscribe()
    for _, s in ipairs(subs) do pcall(bog.events.off, s) end
    subs = {}
  end

  -- reply(status, body): the delivery's own answer
  function S.reply(status, body) return status, json.encode(body), { content_type = "application/json" } end

  -- act(fn, ...): act on a delivery and say what was done. The service sees 200
  -- either way: an error here is not one that sending it again would mend.
  function S.act(fn, ...)
    local ok, did = pcall(fn, ...)
    return S.reply(200, { ok = ok, did = ok and did or tostring(did) })
  end

  -- install(C): claim /hooks/<name> on a serve. The generic hook route asks
  -- C.hook_handlers before its own GitHub-style signature check.
  function S.install(C)
    C.hook_handlers = C.hook_handlers or {}
    C.hook_handlers[name] = { verify = S.verify, handle = S.handle }
    S.subscribe()
  end
  return S
end

return M
