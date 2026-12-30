-- studio_inbox: the cross-agent approval Inbox in Studio (BMUX-164). Two
-- structured Claude Code stand-ins (tests/fixtures/foreign, BMUX-334) run on
-- a real `boggart serve`, each asking to Edit a.txt, so GET /approvals holds
-- two Fleet items from different agents; a local swarm-gate ask is added on
-- Studio's side. The Inbox lists all three oldest first, the selected item's
-- detail draws the edit's first '+' line, Deny on one serve item resolves it
-- (GET /approvals then has 1, and the agent got a deny), Allow on the local
-- one goes through the local gate, and Allow on the last empties the inbox.
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
application.add_thread(function()
  local json = require 'json'
  local F = dofile('tests/studio_threads_fixture.lua')('studio_inbox', {
    script = { { text = 'ok' } },
    before_serve = function(F) F.stub_log = F.root .. '/stub.jsonl'; F.env = F.env .. ' FOREIGN_STUB_LOG=' .. F.q(F.stub_log) end,
  })
  F.run(function()
    local IV = require 'core.inboxview'
    local function stub_lines()
      local out = {}
      for l in (F.read(F.stub_log) or ''):gmatch('[^\n]+') do local ok, v = pcall(json.decode, l); if ok then out[#out + 1] = v end end
      return out
    end
    local function serve_inbox() return F.ok('GET', '/approvals').approvals end

    -- two agents, each with one live ask
    local host = F.ok('GET', '/fleet').host_id
    local seq = 0
    local function fleet(path, body)
      seq = seq + 1
      body.host_id, body.client_id, body.command_seq = host, 'inbox', seq
      return F.ok('POST', path, body)
    end
    local agents = {}
    for i = 1, 2 do
      local L = fleet('/fleet/launch', { provider = 'claude', structured = true, cwd = F.repo, name = 'asker' .. i,
        cmd = F.cwd .. '/tests/fixtures/foreign/claude' })
      agents[i] = L.agent_id
      local row
      F.await(function()
        for _, r in ipairs(F.ok('GET', '/fleet').agents or {}) do if r.id == L.agent_id and r.capabilities.prompt then row = r end end
        return row
      end, 'agent ' .. i .. ' ready')
      fleet('/fleet/commands', { agent_id = row.id, generation = row.generation, action = 'prompt',
        text = 'ASK a.txt', input_revision = row.input_revision })
      F.await(function() return #serve_inbox() == i end, 'ask ' .. i .. ' in GET /approvals')
    end

    -- a local sub-agent's parked ask, on Studio's own gate
    local gate = bog.approvals
    local local_rec = { agent_id = 'w7', name = 'bash', summary = 'make test', ts = 1 }
    local local_decided
    bog.approvals = {
      get = function(id) return id == 'w7' and local_rec.decision == nil and local_rec or nil end,
      list = function() return local_rec.decision == nil and { local_rec } or {} end,
      decide = function(id, d) if id == 'w7' then local_rec.decision = d; local_decided = d end end,
    }

    local v = IV.open()
    F.await(function() return #v:items() == 3 end, 'the Inbox lists both agents\' asks and the local one')
    local items = v:items()
    assert(items[1].source == 'studio', 'oldest first: the local ask (ts 1) leads')
    local who = {}
    for _, it in ipairs(items) do if it.source == 'fleet' then who[it.agent_id] = true end end
    assert(who[agents[1]] and who[agents[2]], 'one item per agent')
    assert(IV.who(items[1]) == 'local agent w7', 'labelled: ' .. IV.who(items[1]))

    -- what the call is: arguments, server account, project, run, program (BBONE-171)
    local said = {}
    for _, l in ipairs(IV.detail_lines({ source = 'serve', tool = 'mcp__acct__send', args = { to = 'bob' },
      credential = 'acct (stdio acct)', scope = 'atlas', run_id = 'run-7', program = 'return 1' })) do said[#said + 1] = l[2] end
    said = table.concat(said, '\n')
    for _, want in ipairs({ 'as: acct (stdio acct)', 'project: atlas', 'run: run-7', 'to: bob', 'return 1' }) do
      assert(said:find(want, 1, true), 'the detail shows ' .. want .. ': ' .. said)
    end

    -- select the first agent's ask: the detail draws its hunk
    local target
    for _, it in ipairs(items) do if it.agent_id == agents[1] then target = it end end
    local row_hit
    F.await(function()
      for _, h in ipairs(v.hits) do if h.item.label == 'item' and h.item.ask == target.id then row_hit = h end end
      return row_hit
    end, 'the item row is drawn')
    F.click_rect(row_hit)
    F.await(function() return v.selected_id == target.id end, 'the row selects its item')
    local first_plus
    F.await(function()
      first_plus = nil
      for _, l in ipairs(v.detail_shown or {}) do if l[1] == 'add' then first_plus = l[2]; break end end
      return first_plus
    end, 'the detail draws the diff')
    assert(first_plus == '+ TWO 1', 'the first + line: ' .. tostring(first_plus))
    local shown = {}
    for _, l in ipairs(v.detail_shown) do shown[#shown + 1] = l[2] end
    assert(table.concat(shown, '\n'):find('a.txt', 1, true), 'the detail names the file')

    -- a notice's link (BBONE-179): macOS hands it over as a drop event. It
    -- selects the ask it names; a dead one or a malformed one only says so.
    local other
    for _, it in ipairs(v:items()) do if it.agent_id == agents[2] then other = it end end
    application.on_event('filedropped', 'bmux://inbox/' .. other.id, 0, 0)
    F.await(function() return v.selected_id == other.id and not v.wanted end, 'the link selects its ask')
    application.on_event('filedropped', 'bmux://inbox/' .. target.id .. '?decision=allow', 0, 0)
    assert(v.wanted == nil and application.log_items[#application.log_items].text:find('names no inbox item', 1, true), 'a link with more in it is refused')
    application.on_event('filedropped', 'bmux://inbox/perm:gone-1', 0, 0)
    F.await(function() return v.message and v.message.text:find('no longer waits', 1, true) end, 'a dead link says so')
    assert(#serve_inbox() == 2 and local_decided == nil, 'links answered nothing')

    local function button(label, id)
      return F.await(function()
        for _, h in ipairs(v.hits) do if h.item.label == label and h.item.ask == id then return h end end
      end, label .. ' for ' .. id)
    end
    -- the serve's Fleet items take allow or deny only
    for _, h in ipairs(v.hits) do assert(not (h.item.label == 'Always' and h.item.ask == target.id), 'no Always for a Fleet agent') end

    -- Deny resolves one: GET /approvals has 1, and the agent heard deny
    F.click_rect(button('Deny', target.id))
    F.await(function() return #serve_inbox() == 1 end, 'GET /approvals has 1 after Deny')
    F.await(function()
      for _, l in ipairs(stub_lines()) do
        if l.control_response and l.control_response.response.behavior == 'deny' then return true end
      end
    end, 'the agent was told deny')
    F.await(function() return v.message and v.message.text:find('Denied Edit for agent asker1', 1, true) end, 'deny reported')
    F.await(function() return #v:items() == 2 end, 'two left')

    -- Allow on the local ask goes through the local gate
    F.click_rect(button('Allow', 'studio:w7'))
    assert(local_decided == 'approve', 'the local gate got approve: ' .. tostring(local_decided))
    F.await(function() return #v:items() == 1 end, 'one left')

    -- Allow the other agent's ask
    local last = v:items()[1]
    assert(last.agent_id == agents[2], 'the second agent\'s ask is what remains')
    F.click_rect(button('Allow', last.id))
    F.await(function() return #serve_inbox() == 0 end, 'GET /approvals is empty')
    F.await(function()
      for _, l in ipairs(stub_lines()) do
        if l.control_response and l.control_response.response.behavior == 'allow' then return true end
      end
    end, 'the agent was told allow')
    F.await(function() return #v:items() == 0 end, 'Nothing needs you')
    bog.approvals = gate

    -- an ask a provider decides (perm.add_provider, claims): the chat's buttons send, they do not decide
    local perm, AgentView = require 'perm', require 'core.agentview'
    local sent, note
    perm.add_provider('board', { claims = function(r) return r.name == 'bash' end, on_ask = function() end,
      on_answer = function(_, a) sent = a.decision; return true end })
    local rec, st = perm.request('bash', { command = 'true' }), perm.state()
    perm.track(rec)
    local chat = setmetatable({ pending = rec, mode = st.mode, push = function(_, _, t) note = t end }, { __index = AgentView })
    local mode, all = st.mode, st.approve_all
    chat:decide('always')
    assert(note:find('not always', 1, true) and not sent and st.approve_all == all, 'Always allow is refused: ' .. tostring(note))
    chat:decide('approve')
    assert(sent == 'approve' and rec.decision == nil, 'Approve goes to the provider')
    st.mode = 'auto'; chat:reconsider_pending(); st.mode = mode
    assert(rec.decision == nil, 'a more permissive mode answers nothing')
    perm.answer(rec, 'approve', { provider = 'board' }); perm.settle(rec); perm.remove_provider('board')
    assert(rec.decision == 'approve', 'the provider decides')
    local one = IV.local_items({ list = function() return { { agent_id = 'w8', name = 'bash', claim = {} } } end })[1]
    assert(table.concat(one.decisions, ',') == 'allow,deny', 'and the Inbox offers no Always for one')
    print('studio_inbox: asks from two agents and a local one in one Inbox; diff detail; Deny and Allow resolve them')
  end)
end)
