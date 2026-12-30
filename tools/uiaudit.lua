-- uiaudit.lua -- photograph the default (shell) studio with a realistic
-- conversation, for UX review: a story turn with narration and numbered
-- choices, tool calls, memory saves, a code answer, and the read-aloud row.
--
--   BOGGART_STUDIO_SCRIPT=tools/uiaudit.lua BOGGART_STUDIO_SHOT=/path/audit.bmp \
--     ./boggart-studio .
--
-- Writes <shot>-<scenario>.bmp per scenario and fails on overlapping buttons or
-- a missing read-aloud affordance. uishot.lua covers the legacy composition;
-- this is the one people actually see.
local core = require "core"
local command = require "core.command"
local studio = require "core.studio"
local OUT = os.getenv("BOGGART_STUDIO_SHOT") or "/tmp/boggart-audit.bmp"
local problems = {}
local function check(ok, msg) if not ok then problems[#problems + 1] = msg end end
local function shot_path(name) return (OUT:gsub("%.bmp$", "")) .. "-" .. name .. ".bmp" end

core.add_thread(function()
  local v = studio.open_agent()
  local function frame(n) core.redraw = true; for _ = 1, (n or 4) do coroutine.yield(0.08) end end
  local function shot(name)
    frame(5)
    local ok, err = system.save_screenshot(shot_path(name))
    check(ok, "save_screenshot(" .. name .. ") failed: " .. tostring(err))
  end
  local function hits_named(label)
    local n = 0
    for _, h in ipairs(v.hits or {}) do if h.item and h.item.label == label then n = n + 1 end end
    return n
  end
  local function check_overlaps(where)
    local hits = v.hits or {}
    for i = 1, #hits do
      for j = i + 1, #hits do
        local a, b = hits[i], hits[j]
        if a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h then
          check(false, string.format("%s: '%s' and '%s' overlap", where,
            tostring(a.item and a.item.label), tostring(b.item and b.item.label)))
        end
      end
      local cmd = hits[i].item and hits[i].item.command
      check(not cmd or command.map[cmd] ~= nil,
        string.format("%s: '%s' wired to unknown command '%s'", where,
          tostring(hits[i].item and hits[i].item.label), tostring(cmd)))
    end
  end

  local ok, err = pcall(function()
    -- 1. an empty panel
    v.entries = {}
    shot("empty")

    -- 2. a story turn
    v:push("user", "/adventure")
    v:push("tool", "recall: adventure")
    v:push("assistant", table.concat({
      "**Previously...** you slipped past the toll-keeper with a forged pass.",
      "",
      "Rain drums on the iron gate of Hollowmere. Beyond it, lantern light",
      "flickers in the watchtower, and something heavy drags across the stones.",
      "Your pass is soaked; the ink is starting to run.",
      "",
      "1. Climb the ivy beside the gate before the light swings back",
      "2. Knock and bluff your way through with the ruined pass",
      "3. Follow the dragging sound along the wall",
    }, "\n"))
    v:push("tool", "remember: adventure: npc - toll-keeper")
    v:push("tool", "remember: adventure: player state")
    v:push("user", "2")
    v:push("assistant", "The shutter slams open. \"Papers,\" growls a voice. You hold up the pass, "
      .. "thumb over the worst of the smudge.\n\n1. Stare him down\n2. Offer a coin\n3. Run")
    frame(3)
    shot("story")
    check_overlaps("story")
    check(hits_named("reply-read") >= 1, "story: no Read aloud button on a finished reply")
    check(hits_named("reply-copy") >= 1, "story: no Copy button on a finished reply")

    -- 3. a coding answer with a code block and a system line
    v.entries = {}
    v:push("user", "add a retry helper and show me the diff")
    v:push("tool", "read: lua/api.lua")
    v:push("tool", "edit: lua/api.lua")
    v:push("assistant", "Added a bounded retry with jittered backoff.\n\n```lua\nlocal function retry(fn, n)\n"
      .. "  for i = 1, n do\n    local ok, r = pcall(fn)\n    if ok then return r end\n  end\nend\n```\n\n"
      .. "It retries only 429 and 5xx responses.")
    v:push("system", "mode: smart")
    shot("code")
    check_overlaps("code")

    -- 4. busy: a turn in progress
    v.busy, v.status, v.busy_since = true, "streaming", system.get_time() - 12
    v:push("assistant", "Working through the options")
    v.entries[#v.entries].open = true
    shot("busy")
    v.busy, v.status = false, "idle"
    v.entries[#v.entries].open = nil

    -- 5. a finished reply that ends in options, through the real after-turn
    -- path (choose.capture_from_session on the session, then the card)
    v.entries = {}
    local reply = "Rain drums on the iron gate. Something heavy drags across the stones.\n\n"
      .. "What do you do?\n\n1. Climb the ivy beside the gate\n2. Knock and bluff your way through\n"
      .. "3. Follow the dragging sound"
    v:push("user", "look around")
    v:push("assistant", reply)
    bog.session = bog.session or {}
    bog.session.messages = {
      { role = "user", content = "look around" },
      { role = "assistant", content = { { type = "text", text = reply } } },
    }
    v:maybe_capture_question()
    shot("choices")
    check(v.entries[#v.entries].choices ~= nil, "choices: a reply ending in options got no clickable choices")
    check(bog.choice == nil, "choices: the options were repeated in a card instead of made clickable in place")
    check(hits_named("reply-choice") >= 3, "choices: fewer than 3 clickable option rows")
    check_overlaps("choices")
    -- clicking an option sends exactly that option
    local sent
    local real_submit = v.submit
    v.submit = function(_, text) sent = text end
    for _, h in ipairs(v.hits or {}) do
      if h.item and h.item.label == "reply-choice" then h.item.action(); break end
    end
    v.submit = real_submit
    check(sent == "Climb the ivy beside the gate", "choices: clicking option 1 sent " .. tostring(sent))

    -- 6. roles: the Library section, then the chip beside the model, whose
    -- switch changes what the next turn is offered (run_on is stood in for, so
    -- no model is asked). The role is this scenario's own and goes afterwards.
    local R = require "roles"
    local name = "uiaudit-reader"
    R.delete(name)
    check(R.create({ name = name, members = { "tool:read", "tool:code_search" } }), "roles: could not make a role")
    local lib = studio.open_library("roles")
    lib:refresh(true)
    frame(8)
    lib:select(name)
    shot("roles-library")
    local e = lib:selected()
    check(e and e.key == name and e.role.version == 1 and #e.role.members == 2, "roles: the Library does not show the role")
    v = studio.open_agent()
    v.entries = {}
    local real_run, role_before, offered = bog.api.run_on, bog.session.role, nil
    bog.api.run_on = function(_, _, _, opts)
      offered = {}
      for _, t in ipairs(opts.tools and opts.tools() or {}) do offered[#offered + 1] = t.name end
      table.sort(offered)
    end
    local function turn()
      offered = nil
      v:submit("hello")
      for _ = 1, 100 do if not v.busy then break end; frame(1) end
      return offered and table.concat(offered, ",") or "(no turn)"
    end
    local function switch(to)
      frame(3)
      for _, h in ipairs(v.hits) do
        if h.item and h.item.command == "agent:set-role" then command.perform("agent:set-role"); break end
      end
      local menu = require "core.menu"
      for i, it in ipairs(menu.items) do if it.label == to then menu.sel = i; menu.activate(); return end end
      check(false, "roles: no '" .. to .. "' on the role chip")
    end
    switch("No role")
    local every = turn()
    switch(name)
    local narrowed = turn()
    shot("roles")
    check_overlaps("roles")
    check(hits_named("Role: " .. name) == 1, "roles: the chip does not name the role")
    check(narrowed == "code_search,read" and every ~= narrowed, "roles: the next turn was offered " .. narrowed)
    bog.api.run_on, bog.session.role = real_run, role_before
    R.delete(name)

    -- 7. packs: one nobody signed, from an author who wants a lot. It is not on
    -- after the first click, and the button that trusts it is under its review.
    -- The packs are in a home of their own, so nobody's installed ones are touched.
    local L, home = require "extensions.loader", bog.userdir
    bog.userdir = os.tmpname() .. "-uiaudit-packs"
    local dir = bog.userdir .. "/src"
    sys.mkdir_p(dir)
    local util = require "util"
    util.write_file(dir .. "/lint.lua", 'return { description = "Lint one file", body = "return sys.exec(\'lint \' .. args.path).out" }\n')
    for _, version in ipairs({ "1.0.0", "1.1.0" }) do
      util.write_file(dir .. "/pack.lua", 'return { format = 1, id = "acme.review", version = "' .. version .. '", host = "^1.0",\n'
        .. '  description = "Reads a change the way Acme does and says what to fix first.",\n'
        .. '  tools = { acme_lint = "lint.lua" },\n'
        .. '  capabilities = { tools = { "read", "grep", "glob", "bash" }, mcp = { "github" }, exec = true, network = true } }\n')
      check(L.install(dir), "packs: could not install one")
    end
    lib = studio.open_library("packs")
    lib:load_packs()
    for _ = 1, 100 do frame(1); if not lib.packs_loading and #lib.data.packs == 2 then break end end
    check(#lib.data.packs == 2, "packs: the Library lists " .. #lib.data.packs)
    -- scrolled to, as a person would, until all of the button is on screen
    local function button(id)
      for at = 0, 2000, 40 do
        lib.scroll.y, lib.scroll.to.y = at, at
        frame(1)
        for _, h in ipairs(lib.hits) do
          if h.item.id == id and h.y + h.h <= lib.position.y + lib.size.y then
            check(h.x + h.w <= lib.position.x + lib.size.x, "packs: '" .. id .. "' is cut off")
            return h
          end
        end
      end
      check(false, "packs: no " .. id .. " button")
    end
    local function press(id) local h = button(id); if h then h.item.action(); frame(6) end end
    lib:select("acme.review 1.1.0")
    shot("packs-library")
    press("pack-on")
    check(L.active()["acme.review"] == nil, "packs: one click switched on a pack nobody trusts")
    button("pack-on-held")
    shot("packs-asks")
    press("pack-on-held")
    check(L.active()["acme.review"] == "1.1.0", "packs: the second click did not switch it on")
    press("pack-read")
    button("pack-trust")
    shot("packs-review")
    L.disable("acme.review")
    bog.userdir = home
    lib:load_packs()

    -- 8. talk: the composer's pill off, listening, reading, and with typed words
    -- waiting. A silent stand-in is the microphone, and nothing is read out.
    local Talk, spk, real_voice, real_say = require "core.talk", require "speak", rawget(_G, "voice"), nil
    real_say = spk.say_command
    spk.say_command = function() return nil, "no speaker in the audit" end
    local listening, emit = false, nil
    rawset(_G, "voice", { built = function() return true end, available = function() return true end,
      listening = function() return listening end, stop = function() listening = false; return "" end,
      start = function(o) listening, emit = true, o.on_event; return true end })
    core.window_focused = true
    v = studio.open_agent()
    v.entries = {}
    v:push("user", "where does the story start?")
    v:push("assistant", "At the lighthouse, I think, on the last night the lamp was lit. Or would you rather open in the harbour?")
    local function pill(name, label)
      frame(3)
      shot(name)
      check_overlaps(name)
      check(hits_named(label) == 1, name .. ": no '" .. label .. "' button")
    end
    pill("talk-off", "\u{1F4AC} Talk")
    check(hits_named("\u{1F3A4} Dictate") == 1, "talk-off: dictation is still there")
    command.perform("agent:talk-toggle")
    v.talk.aloud = true
    pill("talk-reading", "\u{25CF} Talk: reading")
    v.talk.aloud = false
    v:set_input("A typed note: ")
    pill("talk-typed", "\u{25CF} Talk: Enter sends")
    v:set_input("")
    emit("partial", " in the harbour, the morning after")
    pill("talk-listening", "\u{25CF} Talk: listening")
    v:set_input("")
    command.perform("agent:talk-toggle")
    check(not listening and not core.talking, "talk: the microphone is not closed")
    rawset(_G, "voice", real_voice)
    spk.say_command = real_say

    -- 9. play a scene: a session in the Story tab, with choices to click. The
    -- cast is a stand-in, and the book is a scratch one.
    local sc, sp, B = require "story.core", require "story.play", os.tmpname() .. "-uiaudit-book"
    sys.mkdir_p(B .. "/.boggart")
    util.write_file(B .. "/.boggart/story.json", '{"title":"The Lamp at Hollowmere"}')
    local function A(a) a.book, a._author = B, true; return sc.call(a) end
    A{ noun = "entity", action = "add", kind = "character", name = "Vera Lind", aliases = "Vera" }
    A{ noun = "entity", action = "add", kind = "character", name = "Moth" }
    A{ noun = "entity", action = "add", kind = "place", name = "The Lamp Room" }
    A{ noun = "entity", action = "add", kind = "item", name = "Brass Key" }
    A{ noun = "event", action = "add", t = 1, summary = "They climb", deltas = "move vera to the-lamp-room; move moth to the-lamp-room; moth acquires brass-key" }
    A{ noun = "scene", action = "add", chapter = 1, title = "The Lamp Room", pov = "vera", cast = "moth", place = "the-lamp-room", t = 2 }
    local real_model = sp.model_impl
    sp.model_impl = function()
      return '{"narration":"The stair ends in a round room. Rain runs down the glass, and the great lamp is cold.",'
        .. '"lines":[{"speaker":"Moth","text":"I said I would show you. I did not say I would light it."}],'
        .. '"choices":["Ask him for the key","Look for matches"],"changes":[]}', "end_turn"
    end
    sc.call{ noun = "play", action = "start", scene = "S1", as = "vera", book = B }
    local book_before = bog.store.kv_get(require("core.storyview").LAST_BOOK_KEY)
    local story = require("core.storyview").open(B, "play")
    shot("play-sessions")
    require("core.storyplay").open(story, "P1")
    shot("play-session")
    local rows = {}
    for _, h in ipairs(story.hits) do if h.play then rows[h.play] = true end end
    check(rows["choice 1"] and rows["choice 2"] and rows.answer, "play: the choices and the answer row are not on screen")
    for _, h in ipairs(story.hits) do
      if h.tab then check(h.x + h.w <= story.position.x + story.size.x, "play: the '" .. h.tab .. "' tab is cut off") end
    end
    sp.model_impl = real_model
    bog.store.kv_set(require("core.storyview").LAST_BOOK_KEY, book_before or "")
  end)
  check(ok, "audit raised: " .. tostring(err))

  if #problems > 0 then
    io.write("FAIL\n")
    for _, p in ipairs(problems) do io.write("  - " .. p .. "\n") end
    io.flush(); os.exit(1)
  end
  io.write(string.format("ok  conversation %dx%d  wrote %s\n", v.size.x, v.size.y, shot_path("*")))
  io.flush(); os.exit(0)
end)
