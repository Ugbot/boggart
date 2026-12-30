-- tests/connect.lua -- `boggart connect <url|socket> <verb>` (BTEAM-21).
--
--   * over a socket: prompt prints the stand-in model's reply, sessions lists
--     the session, --output-format json prints one result object (#6060)
--   * over TCP with no --token: the serve's token file is enough; a wrong
--     token exits 1 with "unauthorized" (#6061)
--   * model set, then a turn: the transcript shows the model; a hook delivered
--     through connect shows on `connect events` (#6062)
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("connect")
local ck, eq, q = F.ck, F.eq, F.q

local function body()
  F.start_model({ { text = "hello there" }, { text = "second answer" }, { text = "third answer" } })
  local root = F.root
  -- a client env: the same home (token files), no serve variables
  local function connect(args)
    return F.shc(string.format("cd %q && %s %q connect %s </dev/null", root, F.env, F.bin, args))
  end
  local function connect_out(args)
    return F.shout(string.format("cd %q && %s %q connect %s </dev/null", root, F.env, F.bin, args))
  end

  -- #6060: a socket serve
  local sock = root .. "/s.sock"
  local slog = root .. "/sserve.log"
  local p = io.popen(string.format("(cd %q && exec %s %q serve --socket %q --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, F.env:gsub("BOGGART_HOME=%S+", "BOGGART_HOME=" .. root .. "/bh2"), F.bin, sock, slog), "r")
  local spid = tonumber(p:read("l")); p:close()
  F.wait_for(function() return sys.stat(sock) end, 200)
  ck(sys.stat(sock) ~= nil, "socket serve came up [" .. F.oneline(F.read(slog)) .. "]")
  local ok_all = xpcall(function()
    local out, code = connect_out(q(sock) .. " prompt hi --timeout 120")
    eq(code, 0, "connect sock prompt exits 0 [" .. F.oneline(out) .. "]")
    ck(out:find("hello there", 1, true) ~= nil, "prompt prints the scripted reply")
    out, code = connect_out(q(sock) .. " --output-format json sessions")
    eq(code, 0, "sessions exits 0")
    local okj, s = pcall(json.decode, out)
    ck(okj and type(s) == "table" and type(s.sessions) == "table" and #s.sessions >= 1,
       "sessions lists the session [" .. F.oneline(out) .. "]")
    out, code = connect_out(q(sock) .. " --output-format json prompt again --timeout 120")
    eq(code, 0, "json prompt exits 0")
    local n = 0
    for _ in out:gmatch("[^\n]+") do n = n + 1 end
    eq(n, 1, "json prompt: one line [" .. F.oneline(out) .. "]")
    local okr, r = pcall(json.decode, out)
    ck(okr and type(r) == "table" and r.type == "result" and r.ok == true and r.answer == "second answer",
       "json prompt: a result object with the answer")
  end, debug.traceback)
  ck(ok_all, "socket section ran")
  os.execute(string.format("kill -TERM %d 2>/dev/null; sleep 1; kill -KILL %d 2>/dev/null", spid, spid))

  -- #6061: TCP, the token from the token file only
  ck(F.start_serve(), "TCP serve started")
  local out, code = connect_out(q(F.base) .. " --output-format json health")
  eq(code, 0, "TCP health with only the token file [" .. F.oneline(out) .. "]")
  local o2, c2 = connect(q(F.base) .. " --token wrongtoken health")
  eq(c2, 1, "a wrong token exits 1")
  ck(o2:find("unauthorized", 1, true) ~= nil, "a wrong token says unauthorized [" .. F.oneline(o2) .. "]")
  ck(not o2:find(F.token, 1, true), "the real token is never printed")
  ck(o2:find("visible to other local users", 1, true) ~= nil, "--token on argv warns [" .. F.oneline(o2) .. "]")
  -- BTEAM-65: the token from a file, not argv
  local good_tf, bad_tf = root .. "/good.token", root .. "/bad.token"
  local gf = assert(io.open(good_tf, "w")); gf:write(F.token, "\n"); gf:close()
  local wf = assert(io.open(bad_tf, "w")); wf:write("wrongtoken\n"); wf:close()
  local o5, c5 = connect(q(F.base) .. " --token-file " .. q(good_tf) .. " health")
  eq(c5, 0, "--token-file authenticates [" .. F.oneline(o5) .. "]")
  ck(not o5:find("warning", 1, true), "and does not warn")
  local o6, c6 = connect(q(F.base) .. " --token-file " .. q(bad_tf) .. " health")
  eq(c6, 1, "a wrong token in --token-file is used, not skipped for the serve's own file")
  ck(o6:find("unauthorized", 1, true) ~= nil, "and refused [" .. F.oneline(o6) .. "]")
  local o7, c7 = F.shc(string.format("cd %q && %s BOGGART_SERVE_TOKEN_FILE=%q %q connect %s health </dev/null",
    root, F.env, bad_tf, F.bin, q(F.base)))
  eq(c7, 1, "BOGGART_SERVE_TOKEN_FILE is read [" .. F.oneline(o7) .. "]")
  local o8, c8 = connect(q(F.base) .. " --token-file " .. q(root .. "/missing.token") .. " health")
  ck(c8 ~= 0 and o8:find("cannot read the token file", 1, true) ~= nil,
     "a named token file that cannot be read says so [" .. F.oneline(o8) .. "]")
  -- BMUX-316: a pairing link is redeemed here, and its token kept in a file
  do
    local link = F.shc(string.format("cd %q && %s %q serve pair --scope read --label laptop </dev/null", root, F.env, F.bin))
      :match("(http://127%.0%.0%.1:%d+/#pair=%x+)")
    ck(link ~= nil, "serve pair prints a link")
    link = link or ""
    local pcode = link:match("#pair=(%x+)") or "?"
    -- another machine's home: no token file of the serve's own there
    local far = F.env:gsub("BOGGART_HOME=%S+", "BOGGART_HOME=" .. root .. "/far")
    local function fcon(args)
      return F.shc(string.format("cd %q && %s %q connect %s </dev/null", root, far, F.bin, args))
    end
    local _, c = fcon(q(F.base) .. " health")
    eq(c, 1, "without a token the other home is refused")
    local out1
    out1, c = fcon("--pair " .. q(link))
    eq(c, 0, "connect --pair redeems the link [" .. F.oneline(out1) .. "]")
    ck(not out1:find(pcode, 1, true) and not out1:find("%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x"), "and prints neither the code nor the token")
    local files = sys.glob(root .. "/far/serve/remotes/*.token") or {}
    eq(#files, 1, "the token is kept in one file")
    local _, _, _, mode = sys.stat(files[1] or "")
    eq(mode, tonumber("600", 8), "which only its owner can read")
    out1, c = fcon(q(F.base) .. " health")
    eq(c, 0, "later calls to that serve use it [" .. F.oneline(out1) .. "]")
    out1, c = fcon("--pair " .. q(link))
    eq(c, 1, "a link works once [" .. F.oneline(out1) .. "]")
    out1, c = fcon(q(F.base) .. " health")
    eq(c, 0, "and the failed second try keeps the stored token")
    out1, c = fcon("--pair " .. q(F.base))
    eq(c, 2, "a URL with no code is a usage error")
  end
  local o3, c3 = connect("http://127.0.0.1:1 health")
  eq(c3, 1, "an unreachable serve exits 1 [" .. F.oneline(o3) .. "]")
  local _, c4 = connect(q(F.base) .. " frobnicate")
  eq(c4, 2, "an unknown verb exits 2")

  -- #6062: model set, then a turn, then the transcript shows it
  out, code = connect_out(q(F.base) .. " model claude-test-other")
  eq(code, 0, "model set exits 0 [" .. F.oneline(out) .. "]")
  out = connect_out(q(F.base) .. " model")
  ck(out:find("claude-test-other", 1, true) ~= nil, "model reads back [" .. F.oneline(out) .. "]")
  out, code = connect_out(q(F.base) .. " --output-format json prompt third --timeout 120")
  eq(code, 0, "TCP prompt after model set [" .. F.oneline(out) .. "]")
  local so = connect_out(q(F.base) .. " --output-format json sessions")
  local okj, s = pcall(json.decode, so)
  local sid = okj and type(s) == "table" and s.sessions and s.sessions[1] and s.sessions[1].id
  ck(sid ~= nil, "a session to read [" .. F.oneline(so) .. "]")
  out, code = connect_out(q(F.base) .. " --output-format json transcript " .. tostring(sid))
  eq(code, 0, "transcript exits 0 [" .. F.oneline(out) .. "]")
  local okt, t = pcall(json.decode, out)
  eq(okt and type(t) == "table" and t.model, "claude-test-other", "the transcript shows the model")
  ck(okt and type(t) == "table" and type(t.messages) == "table" and #t.messages >= 2, "the transcript has messages")
  -- the hook, seen on the event stream
  local evf = root .. "/events.out"
  local ep = io.popen(string.format("(cd %q && exec %s %q connect %s events --count 50 --timeout 15 >%q 2>&1 </dev/null) & echo $!",
    root, F.env, F.bin, q(F.base), evf), "r")
  local epid = tonumber(ep:read("l")); ep:close()
  F.sleep(1.5)
  out, code = connect_out(q(F.base) .. " hook ping '{\"n\":1}'")
  eq(code, 0, "hook ping delivered [" .. F.oneline(out) .. "]")
  local seen = F.wait_for(function() return (F.read(evf) or ""):find("hook:ping", 1, true) end, 100)
  ck(seen, "hook:ping is on connect events [" .. F.oneline(F.read(evf)) .. "]")
  os.execute(string.format("kill -TERM %d 2>/dev/null", epid or 0))
end

F.finish(xpcall(body, debug.traceback))
