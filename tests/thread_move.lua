-- thread_move.lua -- move a thread between two local serves with two homes
-- (BMUX-225), over the real daemons (TCP, stand-in model, process mode auto):
--
--   A. a thread with a turn, an unpushed commit and uncommitted edits (a
--      change, a delete, a new untracked file, a binary file) is moved with
--      `boggart thread move` to a serve whose home is another directory and
--      whose repo is another clone of the same origin. The target thread is on
--      the same branch at the same HEAD and its diff equals the source's,
--      byte for byte; its transcript has the source's messages and it takes a
--      prompt (#6273). The source is marked moved, names the target, and
--      refuses prompts, resume and unarchive (#6274). The bundle directory is
--      gone after the confirm and moves/ is 0700.
--   B. a target that cannot take the commits (a repo of another origin): the
--      move fails, the source is not marked moved and still runs a turn.
--   C. an export whose source changes before the confirm: the target imports
--      it, but the confirm is refused ("changed") and the source stays usable.
--      Its bundle holds neither serve's token; a bundle whose transcript was
--      edited is refused on import (hash_mismatch).
--   D. no shared filesystem (BMUX-315): a bundle carried over HTTP alone. A
--      thread with an unpushed commit and a binary file bigger than one chunk
--      is exported; its files are read from the source with GET
--      /threads/<id>/move/bundle and staged on the target with POST
--      /threads/import/upload, and the source's bundle directory is moved
--      away before the target imports, so the target cannot have read the
--      source's path. The import equals the source's diff and drops the
--      staged copy. An out-of-order chunk is refused (409) and a staged copy
--      with an altered byte is refused on import (hash_mismatch).
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("thread_move")
local G = dofile("tests/serve_fixture.lua")("thread_move_b")
local q = F.q

local function thread(S, id)
  local s, b = S.http("GET", "/threads/" .. id)
  return s == 200 and type(b) == "table" and b.thread or nil
end

local function wait_idle(S, id)
  return S.wait_for(function()
    local t = thread(S, id)
    return t and t.active_turn == json.null and (t.turns or 0) >= 1 and t
  end, 600)
end

local function prompt(S, id, text)
  local s, b = S.http("POST", "/threads/" .. id .. "/prompt", { text = text })
  return s, b
end

local function diff(S, id)
  local s, b = S.http("GET", "/threads/" .. id .. "/diff?max_bytes=1048576")
  return s == 200 and b or nil
end

-- a chunk is megabytes of base64: too long for a curl argument, so it goes from a file
local function upload(S, body)
  local path = S.root .. "/upload.json"
  S.write(path, json.encode(body))
  local raw = S.sh(string.format("curl -s --max-time 60 -X POST -H %s -H 'content-type: application/json' "
    .. "--data-binary @%s -w '\\n%%{http_code}' %s", q("Authorization: Bearer " .. tostring(S.token)), q(path),
    q(S.base .. "/threads/import/upload")))
  local text, code = raw:match("^(.*)\n(%d%d%d)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text
end

local function finish(okr, e)
  G.stop_serve()
  if G.fails == 0 and F.fails == 0 and okr then G.sh("rm -rf " .. q(G.root)) end
  F.fails = F.fails + G.fails
  F.finish(okr, e)
end

local function body()
  F.start_model({ default = { { text = "done" } } })
  F.env = F.env .. " BOGGART_PERM_MODE=auto"
  G.env = G.env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d BOGGART_PERM_MODE=auto", F.mport or 0)
  -- the target's clone of the same origin
  G.clone = G.root .. "/clone"
  G.sh("git clone -q " .. q(F.origin) .. " " .. q(G.clone))
  if not (F.start_serve() and G.start_serve()) then return end
  -- how one side likes its diffs shown is not how they are compared or applied
  F.sh("git -C " .. q(F.repo) .. " config diff.noprefix true")
  F.sh("git -C " .. q(F.repo) .. " config diff.algorithm patience")

  -- ---- A ----
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "move me" })
  F.eq(s, 201, "open A")
  local A = type(b) == "table" and b.thread and b.thread.id
  if not A then return end
  F.eq((prompt(F, A, "say hello")), 202, "prompt A")
  local ta = wait_idle(F, A)
  F.ck(ta, "A's turn finished")
  if not ta then return end
  local wt = ta.cwd
  local GW = "git -C " .. q(wt) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  F.write(wt .. "/b.txt", "committed on the branch\n")
  F.sh(GW .. "add b.txt && " .. GW .. "commit -q -m 'b: an unpushed commit'")
  F.write(wt .. "/a.txt", "one\ntwo (uncommitted)\n")
  sys.mkdir_p(wt .. "/new dir")
  F.write(wt .. "/new dir/c.txt", "untracked\n")
  F.write(wt .. "/d.bin", "\0\1\2binary\255\0")
  F.write(wt .. "/latin.txt", "caf\233\n\255\254\n")          -- text, but not UTF-8
  F.write(wt .. "/b2.txt", "staged then left\n"); F.sh(GW .. "add b2.txt")
  local before = diff(F, A)
  F.ck(before and before.patch and before.patch:find("untracked", 1, true), "A's diff shows the edits")
  local status_before = F.sh("git -C " .. q(wt) .. " status --porcelain")
  local hist_before = select(2, F.http("GET", "/threads/" .. A .. "/history?limit=500"))

  local errf = F.root .. "/move-a.err"
  local out, code = F.shout(string.format("(cd %q && %s BOGGART_THREAD_OP_WAIT=120 %q thread --url %q --token %q "
    .. "move %s --to-url %q --to-token %q --to-repo %q </dev/null 2>%q)",
    F.repo, F.env, F.bin, F.base, F.token, A, G.base, G.token, G.clone, errf))
  local aerr = F.read(errf) or ""
  F.eq(code, 0, "thread move exits 0 [" .. F.oneline(out) .. "]")
  local B = out:match("(t_[2-7a-z]+)")
  F.ck(B, "the move prints the target thread id")
  F.ck(aerr:find("sent %d+ byte%(s%) to"), "the bundle went to the target over HTTP [" .. F.oneline(aerr) .. "]")
  if not B then return end

  local tb = thread(G, B)
  F.ck(tb, "the target has the thread")
  if not tb then return end
  F.eq(tb.branch, ta.branch, "same branch on the target")
  F.eq(tb.state, "idle", "the target thread is idle")
  local after = diff(G, B)
  F.ck(after and before and after.patch == before.patch, "the target's diff equals the source's")
  F.eq(after and after.head_sha, before and before.head_sha, "same HEAD (the unpushed commit came along)")
  F.eq(after and after.merge_base, before and before.merge_base, "same merge base")
  F.eq(G.read(tb.cwd .. "/new dir/c.txt"), "untracked\n", "the untracked file came along")
  F.eq(G.read(tb.cwd .. "/d.bin"), "\0\1\2binary\255\0", "the binary file came along")
  F.eq(G.read(tb.cwd .. "/latin.txt"), "caf\233\n\255\254\n", "text that is not UTF-8 came along byte for byte")
  local _, hb = G.http("GET", "/threads/" .. B .. "/history?limit=500")
  local na = type(hist_before) == "table" and type(hist_before.items) == "table" and #hist_before.items or -1
  local nb = type(hb) == "table" and type(hb.items) == "table" and #hb.items or -2
  F.ck(na > 0 and na == nb, string.format("the transcript came along (%d vs %d items)", na, nb))

  local ra = thread(F, A)
  F.eq(ra and ra.state, "moved", "the source is marked moved")
  local s2, b2 = prompt(F, A, "more")
  F.eq(s2, 409, "a moved thread refuses a prompt")
  F.eq(type(b2) == "table" and b2.code, "moved", "refusal code moved")
  F.eq((F.http("POST", "/threads/" .. A .. "/resume", {})), 409, "a moved thread refuses resume")
  F.eq((F.http("PATCH", "/threads/" .. A, { archived = true })), 409, "a moved thread cannot be archived back to life")
  local s3, b3 = F.http("POST", "/prompt", { text = "more", thread = A })
  F.ck(s3 == 409 or s3 == 400, "POST /prompt {thread} refuses too (" .. tostring(s3) .. " " .. F.oneline(json.encode(b3)) .. ")")
  local mv = F.eval(string.format([[
local r = require("threadstore").get(%q)
io.write("MV", require("json").encode(r.meta.moved or {}), "\n")]], A))
  F.ck(mv:find(B, 1, true), "meta.moved names the target thread")
  F.eq(F.sh("ls -A " .. q(F.root .. "/bh/moves")):gsub("%s+$", ""), "", "the bundle is removed after the confirm")
  F.eq(F.sh("stat -c %a " .. q(F.root .. "/bh/moves") .. " 2>/dev/null || stat -f %Lp " .. q(F.root .. "/bh/moves")):gsub("%s+$", ""),
    "700", "moves/ is 0700")
  F.eq(F.sh("git -C " .. q(wt) .. " status --porcelain"), status_before, "the source worktree is kept as it was")

  F.eq((prompt(G, B, "continue there")), 202, "the target thread takes a prompt")
  F.ck(G.wait_for(function()
    local t = thread(G, B); return t and t.active_turn == json.null and (t.turns or 0) >= 1
  end, 600), "the target's turn finished")

  -- ---- B: the target cannot take it ----
  -- a repository of another history (the fixture's own repo could share the
  -- origin's first commit byte for byte)
  G.other = G.root .. "/other"
  G.sh("git init -q -b main " .. q(G.other) .. " && printf 'other\\n' > " .. q(G.other .. "/o.txt")
    .. " && git -C " .. q(G.other) .. " add -A && git -C " .. q(G.other)
    .. " -c user.name=o -c user.email=o@example.invalid -c commit.gpgsign=false commit -q -m other")
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "stays" })
  local C = type(b) == "table" and b.thread and b.thread.id
  if not C then F.ck(false, "open C"); return end
  F.eq((prompt(F, C, "hi")), 202, "prompt C")
  local tc = wait_idle(F, C)
  F.write(tc.cwd .. "/x.txt", "x\n")
  F.sh("git -C " .. q(tc.cwd) .. " -c user.name=t -c user.email=t@example.invalid add x.txt && git -C "
    .. q(tc.cwd) .. " -c user.name=t -c user.email=t@example.invalid commit -q -m x")
  out, code = F.shc(string.format("cd %q && %s BOGGART_THREAD_OP_WAIT=120 %q thread --url %q --token %q "
    .. "move %s --to-url %q --to-token %q --to-repo %q </dev/null",
    F.repo, F.env, F.bin, F.base, F.token, C, G.base, G.token, G.other))
  F.ck(code ~= 0, "a move to a repo of another origin fails [" .. F.oneline(out) .. "]")
  F.ck(out:find("merge base", 1, true), "it says the target lacks the merge base [" .. F.oneline(out) .. "]")
  local rc = thread(F, C)
  F.eq(rc and rc.state, "idle", "the source is not marked moved")
  F.eq((prompt(F, C, "still here")), 202, "the source still takes a prompt")

  -- ---- C: changed after the export ----
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "changes" })
  local D = type(b) == "table" and b.thread and b.thread.id
  if not D then F.ck(false, "open D"); return end
  F.eq((prompt(F, D, "hi")), 202, "prompt D")
  local td = wait_idle(F, D)
  F.write(td.cwd .. "/y.txt", "y\n")
  s, b = F.http("POST", "/threads/" .. D .. "/move", {})
  F.eq(s, 202, "export D")
  local op = type(b) == "table" and b.op and F.wait_op("/threads/" .. D .. "/ops/" .. b.op.id)
  F.eq(op and op.state, "done", "D's export finished [" .. F.oneline(op and op.error) .. "]")
  local ex = op and op.result or {}
  F.ck(type(ex.dir) == "string" and ex.dir:find(F.root .. "/bh/moves/", 1, true) == 1, "the bundle is under the source's home")
  local leaked = F.sh("grep -rl -e " .. q(F.token) .. " -e " .. q(G.token) .. " " .. q(ex.dir or "/nonexistent") .. " 2>/dev/null")
  F.eq(leaked:gsub("%s+$", ""), "", "no serve token in the bundle")
  s, b = G.http("POST", "/threads/import", { bundle = ex.dir, sha256 = ex.sha256, repo = G.clone, branch = "d-copy" })
  F.eq(s, 202, "import D on the target")
  local iop = type(b) == "table" and b.op and G.wait_op("/threads/open/" .. b.op.id)
  F.eq(iop and iop.state, "done", "D imported [" .. F.oneline(iop and iop.error) .. "]")
  F.write(td.cwd .. "/y.txt", "y changed after the export\n")
  s, b = F.http("POST", "/threads/" .. D .. "/move/confirm", { sha256 = ex.sha256,
    diff_sha256 = iop and iop.result and iop.result.diff_sha256 or "", to = { thread_id = "t_x" } })
  F.eq(s, 202, "confirm accepted as an op")
  local cop = type(b) == "table" and b.op and F.wait_op("/threads/" .. D .. "/ops/" .. b.op.id)
  F.eq(cop and cop.state, "failed", "the confirm fails")
  F.eq(cop and cop.code, "changed", "because the source changed")
  F.eq(thread(F, D).state ~= "moved", true, "D is not moved")
  -- bundles nobody confirmed, last written two days ago
  local stale = F.root .. "/bh/moves/t_gone-1"
  local stale_in = F.root .. "/bh/moves/in-" .. string.rep("a", 64)
  for _, d in ipairs({ stale, stale_in }) do
    sys.mkdir_p(d); F.write(d .. "/transcript.json", "[]")
    local old = os.date("%Y%m%d%H%M", os.time() - 2 * 86400)
    F.sh("touch -t " .. old .. " " .. q(d .. "/transcript.json") .. " && touch -t " .. old .. " " .. q(d))
  end
  -- a tampered bundle is refused
  local tpath = ex.dir .. "/transcript.json"
  F.write(tpath, (F.read(tpath) or "") .. " ")
  s, b = G.http("POST", "/threads/import", { bundle = ex.dir, sha256 = ex.sha256, repo = G.clone, branch = "d-two" })
  local top = type(b) == "table" and b.op and G.wait_op("/threads/open/" .. b.op.id)
  F.eq(top and top.code, "hash_mismatch", "an edited bundle is refused")

  -- ---- the mode a thread brings is capped at the target's own (BMUX-296) ----
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "auto there", mode = "auto" })
  local M1 = type(b) == "table" and b.thread and b.thread.id
  F.eq((prompt(F, M1, "hi")), 202, "prompt the auto thread")
  wait_idle(F, M1)
  s, b = F.http("POST", "/threads/" .. tostring(M1) .. "/move", {})
  local mop = type(b) == "table" and b.op and F.wait_op("/threads/" .. M1 .. "/ops/" .. b.op.id)
  local mex = mop and mop.result or {}
  -- the export also dropped what nobody confirmed for a day, and only that
  F.eq(sys.stat(stale), nil, "an unconfirmed bundle past the deadline is removed by the next export")
  F.eq(sys.stat(stale_in), nil, "and so is an old staged copy")
  F.eq(sys.stat(ex.dir), "dir", "a recent unconfirmed bundle is kept")
  F.eq((G.http("POST", "/permissions", { mode = "smart" })), 200, "the target serve goes to smart")
  s, b = G.http("POST", "/threads/import", { bundle = mex.dir, sha256 = mex.sha256, repo = G.clone, branch = "auto-copy" })
  F.eq(s, 202, "import the auto thread on the target [" .. F.oneline(json.encode(b)) .. "]")
  local miop = type(b) == "table" and b.op and G.wait_op("/threads/open/" .. b.op.id)
  F.eq(miop and miop.state, "done", "it imported [" .. F.oneline(miop and miop.error) .. "]")
  local got = miop and miop.result and miop.result.thread and miop.result.thread.id
  s, b = G.http("GET", "/permissions")
  local cap = type(b) == "table" and b.mode
  s, b = G.http("GET", "/threads/" .. tostring(got) .. "/mode")
  F.ck(cap and cap ~= "auto", "the target serve is narrower than auto (" .. tostring(cap) .. ")")
  F.eq(type(b) == "table" and b.effective, cap, "the thread runs at the target's mode [" .. F.oneline(json.encode(b)) .. "]")
  F.eq((G.http("POST", "/permissions", { mode = "auto" })), 200, "and back to auto for the rest")

  -- ---- D: carried over HTTP, no shared path ----
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "over http" })
  local E = type(b) == "table" and b.thread and b.thread.id
  if not E then F.ck(false, "open E"); return end
  F.eq((prompt(F, E, "hi")), 202, "prompt E")
  local te = wait_idle(F, E)
  if not F.ck(te, "E's turn finished") then return end
  local GE = "git -C " .. q(te.cwd) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  F.write(te.cwd .. "/e.txt", "unpushed on E\n")
  F.sh(GE .. "add e.txt && " .. GE .. "commit -q -m 'e: unpushed'")
  -- random bytes do not deflate, so the binary patch spans several chunks
  F.sh("head -c 6000000 /dev/urandom > " .. q(te.cwd .. "/big.bin"))
  local ebefore = diff(F, E)
  s, b = F.http("POST", "/threads/" .. E .. "/move", {})
  F.eq(s, 202, "export E")
  op = type(b) == "table" and b.op and F.wait_op("/threads/" .. E .. "/ops/" .. b.op.id)
  F.eq(op and op.state, "done", "E's export finished [" .. F.oneline(op and op.error) .. "]")
  local eex = op and op.result or {}
  if type(eex.dir) ~= "string" then return end

  local function carry(sha, tamper)
    local names = { "manifest.json" }
    for n in pairs(eex.manifest and eex.manifest.files or {}) do names[#names + 1] = n end
    local chunks = 0
    for _, name in ipairs(names) do
      local off = 0
      repeat
        local cs, cb = F.http("GET", "/threads/" .. E .. "/move/bundle?sha256=" .. sha .. "&file=" .. name
          .. "&offset=" .. off)
        if not F.eq(cs, 200, "read " .. name .. " at " .. off .. " [" .. F.oneline(json.encode(cb)) .. "]") then return end
        local data = cb.data_base64
        if tamper and name == "transcript.json" and off == 0 then
          local raw = require("b64").decode(data)
          data = require("b64").encode(raw:sub(1, -2) .. (raw:sub(-1) == " " and "\n" or " "))
        end
        local us, ub = upload(G, { sha256 = sha, file = name, offset = off, data_base64 = data })
        if not F.eq(us, 200, "stage " .. name .. " at " .. off .. " [" .. F.oneline(json.encode(ub)) .. "]") then return end
        off = ub.bytes
        chunks = chunks + 1
      until cb.eof == true
    end
    return chunks, #names
  end

  local chunks, nfiles = carry(eex.sha256)
  F.ck(chunks and chunks > nfiles, string.format("the big file took more than one chunk (%s chunks, %s files)",
    tostring(chunks), tostring(nfiles)))
  -- the source's copy is out of reach: only the staged one can be imported
  local hidden = eex.dir .. ".away"
  os.rename(eex.dir, hidden)
  s, b = G.http("POST", "/threads/import", { staged = true, sha256 = eex.sha256, repo = G.clone, branch = "e-http" })
  F.eq(s, 202, "import the staged E on the target [" .. F.oneline(json.encode(b)) .. "]")
  local eop = type(b) == "table" and b.op and G.wait_op("/threads/open/" .. b.op.id)
  F.eq(eop and eop.state, "done", "E imported from the staged copy [" .. F.oneline(eop and eop.error) .. "]")
  os.rename(hidden, eex.dir)
  local EB = eop and eop.result and eop.result.thread and eop.result.thread.id
  local eafter = EB and diff(G, EB)
  F.ck(eafter and ebefore and eafter.patch == ebefore.patch, "the target's diff equals the source's")
  F.eq(eafter and eafter.head_sha, ebefore and ebefore.head_sha, "the unpushed commit came along")
  F.eq(G.sh("ls -A " .. q(G.root .. "/bh/moves") .. " | grep '^in-' || true"):gsub("%s+$", ""), "",
    "the staged copy is dropped after the import")

  -- an out-of-order chunk is refused; a staged copy with a changed byte is refused on import
  s, b = G.http("POST", "/threads/import/upload", { sha256 = eex.sha256, file = "thread.json", offset = 5,
    data_base64 = require("b64").encode("x") })
  F.eq(s, 409, "a chunk past the staged end is refused [" .. F.oneline(json.encode(b)) .. "]")
  s, b = G.http("POST", "/threads/import/upload", { sha256 = eex.sha256, file = "../escape", offset = 0,
    data_base64 = "" })
  F.eq(s, 400, "a file outside the bundle is refused")
  F.ck(carry(eex.sha256, true), "stage a tampered copy")
  s, b = G.http("POST", "/threads/import", { staged = true, sha256 = eex.sha256, repo = G.clone, branch = "e-bad" })
  local bop = type(b) == "table" and b.op and G.wait_op("/threads/open/" .. b.op.id)
  F.eq(bop and bop.code, "hash_mismatch", "a tampered upload is refused on import")
  s, b = G.http("POST", "/threads/import", { staged = true, sha256 = eex.sha256, repo = G.clone, branch = "e-none" })
  local nop = type(b) == "table" and b.op and G.wait_op("/threads/open/" .. b.op.id)
  F.eq(nop and nop.code, "not_found", "nothing staged after the failed import either")
  s = F.http("GET", "/threads/" .. E .. "/move/bundle?sha256=" .. string.rep("0", 64) .. "&file=thread.json")
  F.eq(s, 409, "only the newest export is served")
end

finish(xpcall(body, debug.traceback))
