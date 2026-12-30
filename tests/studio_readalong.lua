-- studio_readalong: Studio's Read along tab (BTEAM-32) over a hub that is a
-- `boggart serve` with a home of its own: the command takes a #follow link,
-- the tab shows what was said, then a turn as it is written, then the saved
-- text; closed, it lets the stream go; reopened by its share, it replays; an
-- ended share says so.
local application = require 'core'
if package.config:sub(1, 1) == '\\' then application.quit(true); return end
application.add_thread(function()
  local F = dofile('tests/studio_threads_fixture.lua')('studio_readalong', { script = {} })
  F.run(function()
    local core, command = require 'core', require 'core.command'
    local RV = require 'core.readalongview'
    local launcher = require 'core.agentlauncher'
    local hub = dofile('tests/readalong_hub.lua')(F.root .. '/hub', launcher.boggart_command(), function(c, w) return F.await(c, w, 60) end)
    local ok, why = xpcall(function()
      command.perform('team:read-along')
      F.enter(hub.link(), 'Follow link')
      local v = F.await(function() return core.active_view and core.active_view.reader and core.active_view end, 'a tab opens')
      assert(v:is(RV), 'the read-along tab')
      local function shown()
        local o = {}
        for _, r in ipairs(v:rows()) do o[#o + 1] = r.text end
        return table.concat(o, '\n')
      end
      F.await(function() return v.reader.status == 'live' end, 'what was said is replayed')
      assert(shown():find('fix the parser', 1, true) and shown():find('looking at the lexer', 1, true), shown())
      assert(v:get_name() == 'Read along: parser work', v:get_name())
      hub.prompt('now the grammar')
      F.await(function() return shown():find('assistant, writing\nwritten as you watch', 1, true) end, 'the reply is shown while it is written', 60)
      F.await(function() return v.reader.cursor == 4 end, 'then as it was saved', 60)
      assert(shown():find('written as you watch, and then finished', 1, true) and not shown():find('assistant, writing', 1, true), shown())
      -- a small window follows the end of the text, and leaves it when scrolled
      F.await(function() return v.most ~= nil end, 'drawn')
      v:on_text_input('x')
      assert(v.reader.cursor == 4, 'typing in it does nothing')
      core.set_active_view(v)
      command.perform('root:close')
      assert(v.reader.closed and not (v.reader.op and not v.reader.op.done), 'closed, the stream is let go')
      v = RV.open(hub.share)
      F.await(function() return v.reader.cursor == 4 and v.reader.status == 'live' end, 'opened again by its share, it replays')
      hub.unshare()
      F.await(function() return v.reader.status == 'ended' end, 'an ended share')
      assert(v.reader:headline():find('ended: the share was revoked', 1, true), v.reader:headline())
    end, debug.traceback)
    hub.stop()
    assert(ok, why)
  end)
end)
