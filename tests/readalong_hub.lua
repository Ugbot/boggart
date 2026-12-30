-- readalong_hub.lua -- a hub to read along with (BTEAM-32), for
-- bmux_ctui_follow and studio_readalong: a real `boggart serve` on TCP with a
-- home of its own, one saved session and the stand-in Messages API, whose only
-- reply is written in two parts some seconds apart.
--   local hub = dofile('tests/readalong_hub.lua')(dir, boggart, await)
--   hub.link()       a new #follow link; hub.share, its share
--   hub.prompt(text) starts a turn in the session
--   hub.unshare(); hub.stop()
-- await(check, what) is the suite's own wait.
return function(dir, bin, await)
  local uv, json, util = require 'uv', require 'json', require 'util'
  local hub = {}
  local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  local function sh(cmd) local p = io.popen(cmd .. ' 2>&1'); local s = p:read('a'); p:close(); return s end
  sys.mkdir_p(dir .. '/.boggart'); sys.chmod(dir, 448)
  local script = dir .. '/script.json'
  assert(util.write_file(script, json.encode({ { drip = { parts = { 'written as you watch, ', 'and then finished' }, gap = 5 } } })))
  hub.model = io.popen('python3 tests/fixtures/http/messages_server.py ' .. q(dir .. '/requests') .. ' 170 ' .. q(script))
  hub.mport = assert(tonumber(hub.model:read('l')), 'stand-in model started')
  local env = 'env -u BOGGART_SERVE_SOCKET -u BOGGART_SERVE_URL BOGGART_PRINCIPAL=human:ana BOGGART_SERVE_TOKEN=hubtoken '
    .. 'HOME=' .. q(dir) .. ' BOGGART_HOME=' .. q(dir .. '/.boggart') .. ' ANTHROPIC_API_KEY=k ANTHROPIC_BASE_URL=http://127.0.0.1:'
    .. hub.mport .. ' ' .. q(bin) .. ' '
  assert(util.write_file(dir .. '/seed.lua', [[
if not bog.db then bog.store.open() end
local id = bog.store.sess_create("parser work", "claude-test-local")
bog.store.sess_save(id, "parser work", "claude-test-local", { { role = "user", content = "fix the parser" },
  { role = "assistant", content = "looking at the lexer" } })
print("session " .. id)
]]))
  hub.session = assert(tonumber(sh(env .. '--eval ' .. q(dir .. '/seed.lua')):match('session (%d+)')), 'a session to share')
  local log = dir .. '/serve.log'
  local p = io.popen('exec ' .. env .. 'serve --port 0 --model claude-test-local >' .. q(log) .. ' 2>&1 </dev/null & echo $!')
  hub.pid = tonumber(p:read('l')); p:close()
  await(function()
    hub.port = (util.read_file(log) or ''):match('serving on http://127%.0%.0%.1:(%d+)')
    return hub.port
  end, 'the hub is up')
  hub.url = 'http://127.0.0.1:' .. hub.port
  function hub.link()
    local out = sh(env .. 'team share-session ' .. hub.session .. ' --json --url ' .. hub.url)
    local inv = json.decode(out)
    hub.share = inv.share
    return inv.url
  end
  function hub.prompt(text)
    local out = sh('curl -s --max-time 30 -H "Authorization: Bearer hubtoken" -H "Content-Type: application/json" -d '
      .. q(json.encode({ text = text, session = hub.session })) .. ' ' .. hub.url .. '/prompt')
    assert(out:find('accepted', 1, true), out)
  end
  function hub.unshare() assert(sh(env .. 'team unshare ' .. hub.share):find('ended', 1, true), 'unshared') end
  function hub.stop()
    pcall(uv.kill, hub.pid, 'sigkill')
    sh('curl -s --max-time 5 http://127.0.0.1:' .. hub.mport .. '/quit')
    hub.model:close()
  end
  return hub
end
