-- Thread view model for every surface that lists threads (BMUX-43, BMUX-149,
-- BMUX-192). Pure functions over the threads/1 JSON (docs/serve-threads-api.md):
-- no terminal, no transport, no clock. The bmux cTUI paints these rows and
-- lines; Studio can paint the same ones, so the two cannot drift.
--
--   rows(threads)              sidebar rows with their badges
--   row_text(row, width)       one sidebar line, never wider than width cells
--   parse_patch(patch)         files with their hunks, from a unified diff
--   diff_lines(diff)           the diff panel: file list, then every hunk
--                              (branch, uncommitted, turn or commit diffs)
--   hunk_at(lines, i)          the hunk (file, header) a diff line belongs to
--   turn_lines(log)            the live turn pane from thread events
--   turn_list_lines(turns, i)  the turn list (checkpoints) with a cursor
local M = {}

local function cells(s) return sys.cell_width(s) end
local function take(s, w) if w <= 0 then return "" end return sys.cell_take(s, w) end
local function str(v) return type(v) == "string" and v or nil end
local function num(v) return type(v) == "number" and v or nil end
-- Control bytes never reach the canvas from server text.
-- C0 and DEL, C1 as UTF-8 (a CSI is U+009B) and the bidi overrides/isolates
local function clean(s)
  return (tostring(s or ""):gsub("[%z\1-\8\11-\31\127]", "?"):gsub("\xC2[\x80-\x9F]", "?")
    :gsub("\xE2\x80[\xAA-\xAE]", ""):gsub("\xE2\x81[\xA6-\xA9]", ""))
end
-- text from the server (a ticket title, a key) made safe to paint: one line,
-- no control bytes (BMUX-167)
function M.clean_text(s) return (clean(type(s) == "string" and s or ""):gsub("\n", " ")) end

-- call_lines(item, width) -> what an approval item says about its call beyond
-- the summary and the hunk (BBONE-171): the server account it goes out as, the
-- project and run it belongs to, its arguments and the code-mode program it
-- came from. Each string is one line of at most width cells; a long value
-- wraps, and says when the rest is left out.
M.CALL_ROWS, M.PROGRAM_ROWS = 8, 20
local SHOWN_BY_HUNK = { path = true, content = true, old = true, new = true, edits = true, patch = true }
function M.call_lines(item, width)
  local out = {}
  width = math.max(20, width or 160)
  local function add(text, rows, indent)
    text = clean(text)
    local n = 0
    for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
      local rest = raw:gsub("\t", "  ")
      repeat
        if n >= rows then out[#out + 1] = indent .. "..."; return end
        local part = take(rest, width - #indent)
        if part == "" then part = rest end -- a character wider than the line
        out[#out + 1] = (n == 0 and "" or indent) .. part
        rest, n = rest:sub(#part + 1), n + 1
      until rest == ""
    end
  end
  if str(item.credential) then add("as: " .. item.credential, 2, "  ") end
  local where = {}
  if str(item.scope) then where[#where + 1] = "project: " .. item.scope end
  if str(item.run_id) then where[#where + 1] = "run: " .. item.run_id end
  if #where > 0 then add(table.concat(where, "  "), 2, "  ") end
  local hunk = type(item.diff) == "table" and type(item.diff.hunk) == "table"
  local keys = {}
  for k in pairs(type(item.args) == "table" and item.args or {}) do
    if type(k) == "string" and not (hunk and SHOWN_BY_HUNK[k]) then keys[#keys + 1] = k end
  end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local v = item.args[k]
    if k == "..." then add("(more arguments not shown)", 1, "")
    elseif type(v) ~= "table" then add(k .. ": " .. tostring(v), M.CALL_ROWS, "  ") end
  end
  if str(item.program) then add("program:\n" .. item.program, M.PROGRAM_ROWS, "  ") end
  return out
end

M.GLYPH = { draft = ".", running = "*", idle = " ", waiting = "?", done = "=", archived = "a", removed = "x",
  landed = "L", setup_failed = "!", moved = ">" }

-- pr_of(status, link) -> {number, url, state, review, mergeable, checks =
-- {state, failed, pending, passed, total}} | nil. The serve's last read of the
-- PR (BMUX-46) when there is one, else the link the thread keeps.
function M.pr_of(st, link)
  if type(st) == "table" and num(st.number) then
    local c = type(st.checks) == "table" and st.checks or {}
    return { number = math.tointeger(num(st.number)), url = str(st.url) and M.clean_text(st.url), state = str(st.state),
      draft = st.draft == true, review = str(st.review), mergeable = str(st.mergeable), merge = str(st.merge),
      checks = { state = str(c.state) or "none", failed = math.tointeger(num(c.failed) or 0) or 0,
        pending = math.tointeger(num(c.pending) or 0) or 0, passed = math.tointeger(num(c.passed) or 0) or 0,
        total = math.tointeger(num(c.total) or 0) or 0 } }
  end
  if type(link) == "table" then
    return { number = math.tointeger(num(link.number)), url = str(link.url) and M.clean_text(link.url), state = str(link.state) }
  end
  return nil
end

-- pr_badge(pr) -> "#7", "#7 ok", "#7 x2" (two checks failing), "#7 ..",
-- "#7 merged", "#7 closed"
function M.pr_badge(pr)
  local b = "#" .. tostring(pr.number)
  if pr.state == "merged" or pr.state == "closed" then return b .. " " .. pr.state end
  local c = pr.checks
  if not c then return b end
  if c.state == "failure" then return b .. " x" .. c.failed end
  if c.state == "pending" then return b .. " .." end
  if c.state == "success" then return b .. " ok" end
  return b
end

-- pr_text(pr) -> "PR #7 open  checks 1 failed, 2 passed  review approved  mergeable"
function M.pr_text(pr)
  if not pr or not pr.number then return nil end
  local s = "PR #" .. pr.number .. " " .. tostring(pr.state or "?") .. (pr.draft and " (draft)" or "")
    .. (pr.merge == "queued" and " (merge queued)" or pr.merge == "unknown" and " (merge sent, outcome unknown)" or "")
  local c = pr.checks
  if c and c.total > 0 then
    local parts = {}
    if c.failed > 0 then parts[#parts + 1] = c.failed .. " failed" end
    if c.pending > 0 then parts[#parts + 1] = c.pending .. " pending" end
    if c.passed > 0 then parts[#parts + 1] = c.passed .. " passed" end
    s = s .. "  checks " .. table.concat(parts, ", ")
  end
  if pr.review and pr.review ~= "none" then s = s .. "  review " .. pr.review:gsub("_", " ") end
  if pr.mergeable and pr.mergeable ~= "unknown" and pr.state == "open" then s = s .. "  " .. pr.mergeable end
  return s
end

-- age(since, now) -> "12s", "5m", "3h", "2d": how long ago, in one unit
function M.age(since, now)
  local s = math.max(0, math.floor((now or os.time()) - since))
  if s < 60 then return s .. "s" end
  if s < 3600 then return s // 60 .. "m" end
  if s < 86400 then return s // 3600 .. "h" end
  return s // 86400 .. "d"
end
-- wait_text(wait, now) -> "interrupted (crash) 5m", "waits on approval 2m":
-- one line for a stopped thread, the same in every list (BSWARM-45). wait is
-- {kind, since, reason?}: a Fleet row's `wait`, or a thread row's.
function M.wait_text(w, now)
  if type(w) ~= "table" or not str(w.kind) then return nil end
  local kind = clean(w.kind):sub(1, 32)
  local s = kind == "interrupted" and "interrupted" .. (str(w.reason) and " (" .. clean(w.reason):sub(1, 32) .. ")" or "")
    or "waits on " .. kind
  return s .. (num(w.since) and " " .. M.age(w.since, now) or "")
end

-- rows(threads) -> {{id, title, state, branch, glyph, badges = {...}, ...}}
-- Badges, in order: running turn, pending approvals, diff stat, dirty, PR.
-- The open terminals a thread row lists, newest last: {id, generation, busy}.
function M.terminals_of(list)
  local out = {}
  for _, t in ipairs(type(list) == "table" and list or {}) do
    if type(t) == "table" and type(t.id) == "string" and #t.id <= 80 and t.id:match("^term%-[%w_-]+$")
      and math.tointeger(num(t.generation)) and t.closed ~= true and (t.state == nil or t.state == "alive") then
      out[#out + 1] = { id = t.id, generation = math.tointeger(num(t.generation)), busy = t.busy == true }
    end
  end
  return out
end

-- ship_text(event, result) -> "committed <sha> on <branch>", or for a
-- multi-repo thread one entry per repository ("in app, lib")
function M.ship_text(name, r)
  local per = {}
  for _, e in ipairs(type(r.repos) == "table" and r.repos or {}) do
    if type(e) == "table" and str(e.name) then
      per[#per + 1] = clean(e.name) .. (e.error and " FAILED" or e.nothing and " (nothing)" or "")
    end
  end
  local where = #per > 0 and ("; " .. table.concat(per, ", ")) or ""
  if name == "thread:committed" then
    return "committed " .. tostring(r.sha or ""):sub(1, 12) .. " on " .. clean(tostring(r.branch or "")) .. where
  elseif name == "thread:pushed" then
    return "pushed " .. clean(tostring(r.branch or "")) .. " to " .. clean(tostring(r.remote or "")) .. where
  end
  return "pull request " .. clean(tostring(r.url or "")) .. where
end

-- repo_names(list) -> the names of a multi-repo thread's repositories,
-- primary first; nil for a thread in one repository. Only plain names.
function M.repo_names(list)
  if type(list) ~= "table" or #list < 2 then return nil end
  local out = {}
  for _, e in ipairs(list) do
    if type(e) == "table" and type(e.name) == "string" and #e.name <= 80 and e.name:match("^[%w._-]+$") then
      out[#out + 1] = e.name
    end
  end
  return #out > 1 and out or nil
end

function M.rows(threads)
  local out = {}
  for _, t in ipairs(type(threads) == "table" and threads or {}) do
    if type(t) == "table" and str(t.id) then
      local turn = type(t.active_turn) == "table" and t.active_turn or nil
      local diff = type(t.diff) == "table" and t.diff or nil
      local prs = type(t.prs) == "table" and t.prs or {}
      local pr = prs[#prs]
      local row = {
        id = t.id, title = clean(str(t.title) or t.id), state = str(t.state) or "?",
        branch = clean(str(t.branch) or ""), repo = str(t.repo), cwd = str(t.cwd), sid = t.sid,
        pinned = t.pinned == true, dirty = t.dirty == true, dirty_known = type(t.dirty) == "boolean",
        pending = math.tointeger(num(t.pending_approvals) or 0) or 0,
        turn = turn and str(turn.state) or nil,
        op = type(t.op) == "table" and str(t.op.kind) or nil,
        files = diff and math.tointeger(num(diff.files)), added = diff and math.tointeger(num(diff.added)),
        removed = diff and math.tointeger(num(diff.removed)),
        pr = M.pr_of(t.pr, pr),
        watch = t.pr_watch == true, base = str(t.base),
        prs = #prs,
        -- BMUX-194/195/197: the thread's own mode (nil: the serve's), the mode
        -- its turns run in, its plan's state, its open questions
        mode = str(t.perm_mode), effective_mode = str(t.effective_mode),
        -- its own sandbox (nil: the serve's)
        sandbox = type(t.sandbox) == "table" and str(t.sandbox.mode) and clean(t.sandbox.mode):sub(1, 20) or nil,
        -- BMUX-204: the thread's own model (nil: the serve's), and the one
        -- its turns run on
        model = str(t.model) and clean(str(t.provider) and (t.provider .. "/" .. t.model) or t.model):sub(1, 48) or nil,
        effective_model = str(t.effective_model) and clean(t.effective_model):sub(1, 48) or nil,
        plan = type(t.plan) == "table" and str(t.plan.state) or nil,
        questions = math.tointeger(num(t.pending_questions) or 0) or 0,
        -- open handoffs pointing at it, waiting to be taken (BTEAM-20)
        handoffs = math.tointeger(num(t.handoffs) or 0) or 0,
        -- the ticket the thread started from (BMUX-167), its issue (BMUX-202)
        task_key = str(t.task_key) and clean(t.task_key):sub(1, 32) or nil,
        issue = type(t.issue) == "table" and math.tointeger(num(t.issue.number)) or nil,
        -- its open server terminals (BMUX-203): only well-formed ids, so a
        -- hostile server cannot smuggle control bytes into the layout
        terminals = M.terminals_of(t.terminals),
        -- a child thread (BMUX-206): its parent, and the name it was spawned as
        parent = str(t.parent_thread),
        child_name = type(t.child) == "table" and str(t.child.name) and clean(t.child.name):sub(1, 48) or nil,
        -- follow-ups held for its next turns (BMUX-196)
        queued = math.tointeger(num(t.queued) or 0) or 0,
        -- a multi-repo thread's repository names, primary first (BMUX-221)
        repos = M.repo_names(t.repos),
        -- its turn was cut off, or it waits on an answer: {kind, since, reason?}
        -- (BSWARM-45). A thread with a turn queued or running is not cut off.
        wait = type(t.waiting) == "table" and str(t.waiting.kind) and { kind = str(t.waiting.kind), since = num(t.waiting.since) }
          or not (turn and str(turn.state)) and type(t.interrupted) == "table" and str(t.interrupted.reason)
            and { kind = "interrupted", since = num(t.interrupted.at), reason = str(t.interrupted.reason) } or nil,
        -- a live owner lease (BSTUD-87): some process drives its session. A
        -- JSON null is an empty table (json.null): nobody does (BSTUD-84)
        leased = type(t.leased) == "table" and next(t.leased) ~= nil
          and (math.tointeger(num(t.leased.pid)) or true) or nil,
      }
      local state = row.turn == "running" and "running" or row.turn == "queued" and "queued" or row.state
      row.glyph = M.GLYPH[state] or (state == "queued" and "~") or " "
      local b = {}
      if row.task_key then b[#b + 1] = row.task_key end
      if row.issue then b[#b + 1] = "#" .. row.issue end
      if row.turn then b[#b + 1] = row.turn end
      if row.op then b[#b + 1] = row.op .. "..." end
      if row.wait then b[#b + 1] = M.wait_text(row.wait) end
      if row.pending > 0 then b[#b + 1] = "!" .. row.pending end
      if row.questions > 0 then b[#b + 1] = "?" .. row.questions end
      if row.queued > 0 then b[#b + 1] = "q" .. row.queued end
      if row.handoffs > 0 then b[#b + 1] = "h" .. row.handoffs end
      if row.plan == "proposed" then b[#b + 1] = "plan" end
      if row.files then b[#b + 1] = "+" .. (row.added or 0) .. " -" .. (row.removed or 0) end
      if row.dirty then b[#b + 1] = "*" end
      if #row.terminals > 0 then b[#b + 1] = ">_" .. (#row.terminals > 1 and #row.terminals or "") end
      if row.pr and row.pr.number then b[#b + 1] = M.pr_badge(row.pr) end
      row.badges = b
      out[#out + 1] = row
    end
  end
  return M.nest(out)
end

-- nest(rows) -> rows: each child thread right under its parent (depth 1),
-- in the order the server listed them; a child whose parent is not listed
-- stays where it was, at the top level (BMUX-206)
function M.nest(rows)
  local listed, kids = {}, {}
  for _, r in ipairs(rows) do listed[r.id] = true end
  for _, r in ipairs(rows) do
    if r.parent and listed[r.parent] and r.parent ~= r.id then
      kids[r.parent] = kids[r.parent] or {}
      kids[r.parent][#kids[r.parent] + 1] = r
    end
  end
  local out = {}
  for _, r in ipairs(rows) do
    if not (r.parent and listed[r.parent] and r.parent ~= r.id) then
      r.depth = 0
      out[#out + 1] = r
      for _, c in ipairs(kids[r.id] or {}) do c.depth = 1; out[#out + 1] = c end
    end
  end
  return out
end

-- row_text(row, width) -> text. The title gives way first; the badges stay
-- while they fit, so a narrow sidebar still shows approvals and the diff.
function M.row_text(row, width)
  if width <= 0 then return "" end
  local badges = table.concat(row.badges or {}, " ")
  local head = (row.depth == 1 and " \u{2514}" or "") .. row.glyph .. (row.pinned and "^" or " ")
  local room = width - cells(head)
  if room <= 0 then return take(head, width) end
  local tail = badges ~= "" and (" " .. badges) or ""
  if cells(tail) > room - 4 then tail = take(tail, math.max(0, room - 4)) end
  local name = row.depth == 1 and row.child_name and (row.child_name .. ": " .. row.title) or row.title
  local title = take(name, room - cells(tail))
  return head .. title .. string.rep(" ", math.max(0, room - cells(title) - cells(tail))) .. tail
end

-- detail_text(row, width): the second line, branch, state, mode, the thread's
-- own sandbox, and model (the serve's mode or model in parentheses when the
-- thread has none of its own).
function M.detail_text(row, width)
  local mode = row.mode or (row.effective_mode and ("(" .. row.effective_mode .. ")"))
  local model = row.model or (row.effective_model and ("(" .. row.effective_model .. ")"))
  local prt = M.pr_text(row.pr)
  local s = "  " .. row.branch .. "  " .. row.state .. (mode and ("  " .. mode) or "")
    .. (row.sandbox and ("  sandbox " .. row.sandbox) or "")
    .. (model and ("  " .. model) or "") .. (prt and ("  " .. prt) or "")
  return take(s, width)
end

-- parse_patch(patch) -> {{path, header = {...}, hunks = {{header, lines}}}}
function M.parse_patch(patch)
  local files, file, hunk = {}, nil, nil
  for line in (tostring(patch or "") .. "\n"):gmatch("(.-)\r?\n") do
    local a, b = line:match("^diff %-%-git a/(.-) b/(.+)$")
    if a then
      file = { path = b, old_path = a ~= b and a or nil, header = { line }, hunks = {} }
      files[#files + 1] = file; hunk = nil
    elseif file and line:match("^@@ ") then
      hunk = { header = line, lines = {} }
      file.hunks[#file.hunks + 1] = hunk
    elseif hunk then
      hunk.lines[#hunk.lines + 1] = line
    elseif file then
      file.header[#file.header + 1] = line
    end
  end
  -- a trailing empty context line is the split's artefact, not the patch's
  for _, f in ipairs(files) do
    local h = f.hunks[#f.hunks]
    if h and h.lines[#h.lines] == "" then h.lines[#h.lines] = nil end
  end
  return files
end

-- diff_lines(diff) -> lines, index
-- diff is a GET /threads/:id/diff body. lines are {text, kind, file} with
-- kind file|meta|hunk|add|del|ctx|note; index.files[i] is the first line of
-- file i's hunks, so [ and ] can jump between files.
function M.diff_lines(diff)
  local lines, index = {}, { files = {}, list = {} }
  local function add(text, kind, file) lines[#lines + 1] = { text = clean(text), kind = kind, file = file } end
  if type(diff) ~= "table" then add("No diff loaded.", "note"); return lines, index end
  local files = type(diff.files) == "table" and diff.files or {}
  local stat = string.format("%d file%s  +%d -%d", #files, #files == 1 and "" or "s",
    math.tointeger(num(diff.added) or 0) or 0, math.tointeger(num(diff.removed) or 0) or 0)
  local what, none
  if num(diff.turn) then
    what = string.format("turn %d: %s  checkpoint %s..%s", math.tointeger(diff.turn) or 0, stat,
      tostring(str(diff.from) or "?"):sub(1, 12), tostring(str(diff.to) or "?"):sub(1, 12))
    none = "  this turn changed nothing"
  elseif str(diff.sha) and diff.mode == "commit" then
    what = string.format("commit %s %s: %s", diff.sha:sub(1, 12), str(diff.subject) or "", stat)
    none = "  this commit changed no files"
  elseif diff.mode == "uncommitted" then
    what = stat .. "  uncommitted, against HEAD " .. tostring(str(diff.head_sha) or "?"):sub(1, 12)
    none = "  nothing uncommitted"
  else
    what = stat .. "  against " .. tostring(str(diff.merge_base) or "?"):sub(1, 12)
    none = "  no changes against the base"
  end
  add(what, "meta")
  for i, f in ipairs(files) do
    index.list[i] = #lines + 1
    add(string.format("  %s %s%s  +%s -%s", str(f.status) or "?", str(f.path) or "?",
      f.old_path and (" (from " .. f.old_path .. ")") or "", tostring(f.added or 0), tostring(f.removed or 0)), "file", i)
  end
  if #files == 0 then add(none, "note") end
  local parsed = M.parse_patch(diff.patch)
  local order = {}
  for i, f in ipairs(files) do order[str(f.path) or ""] = i end
  for _, pf in ipairs(parsed) do
    local fi = order[pf.path]
    add("", "ctx")
    index.files[#index.files + 1] = #lines + 1
    add("== " .. pf.path, "file", fi)
    if #pf.hunks == 0 then add("  (binary or mode change)", "note", fi) end
    for _, h in ipairs(pf.hunks) do
      add(h.header, "hunk", fi)
      lines[#lines].hunk = h
      for _, l in ipairs(h.lines) do
        local c = l:sub(1, 1)
        add(l, c == "+" and "add" or c == "-" and "del" or c == "\\" and "note" or "ctx", fi)
      end
    end
  end
  if diff.truncated then
    -- the last hunk is cut short: it is not the server's, so it is not named
    for i = #lines, 1, -1 do if lines[i].hunk then lines[i].hunk = nil; break end end
    add("... patch truncated (max_bytes)", "note")
  end
  return lines, index
end

-- hunk_at(lines, i) -> file path, hunk header, header line index (or nil)
-- of the diff line i
function M.hunk_at(lines, i)
  local header, path, at
  for k = math.min(i, #lines), 1, -1 do
    local l = lines[k]
    if not header and l.kind == "hunk" then header, at = l.text, k end
    if l.kind == "file" and l.text:sub(1, 3) == "== " then path = l.text:sub(4); break end
  end
  return path, header, at
end

-- hunk_expect(lines, i) -> digest | nil: the hunk diff line i is in, as the
-- server sent it (`expect` in POST /threads/:id/reject, BMUX-298)
function M.hunk_expect(lines, i)
  local _, _, at = M.hunk_at(lines, i)
  local h = at and lines[at].hunk
  return h and require("review").hunk_digest(h.header .. "\n" .. table.concat(h.lines, "\n")) or nil
end

-- line_at(lines, i) -> {path, hunk, side, line, kind} | nil
-- What diff line i anchors to, for a review comment or a discard (BMUX-160,
-- BMUX-211): the file, the hunk's number within that file (from 1), and for a
-- line inside a hunk its side ("new" for an added or context line, "old" for
-- a removed one) and line number on that side. A hunk header gives the hunk
-- and its first new line; a "== path" header gives the file alone.
function M.line_at(lines, i)
  if type(lines) ~= "table" or not lines[i] then return nil end
  local fstart, path
  for k = i, 1, -1 do
    local l = lines[k]
    if l.kind == "file" and l.text:sub(1, 3) == "== " then fstart, path = k, l.text:sub(4); break end
  end
  if not path then return nil end
  if i == fstart then return { path = path, kind = "file" } end
  local hunk, oldn, newn = 0, nil, nil
  for k = fstart + 1, i do
    local l = lines[k]
    if l.kind == "hunk" then
      hunk = hunk + 1
      local o, n = l.text:match("^@@ %-(%d+)[,%d]* %+(%d+)")
      oldn, newn = tonumber(o), tonumber(n)
      if k == i then
        return { path = path, hunk = hunk, side = "new", line = math.max(1, newn or 1), kind = "hunk" }
      end
      oldn, newn = (oldn or 1) - 1, (newn or 1) - 1
    elseif oldn then
      local c = l.text:sub(1, 1)
      if c == "+" then newn = newn + 1
      elseif c == "-" then oldn = oldn + 1
      elseif c ~= "\\" then oldn, newn = oldn + 1, newn + 1 end
      if k == i then
        if c == "\\" then return { path = path, hunk = hunk, kind = "hunk" } end
        if c == "-" then return { path = path, hunk = hunk, side = "old", line = oldn, kind = "line" } end
        return { path = path, hunk = hunk, side = "new", line = newn, kind = "line" }
      end
    end
  end
  return { path = path, kind = "file" }
end

-- find(lines, text, from) -> index of the next line containing text, wrapping
function M.find(lines, text, from)
  if type(text) ~= "string" or text == "" or #lines == 0 then return nil end
  from = from or 0
  for k = 1, #lines do
    local i = (from + k - 1) % #lines + 1
    if lines[i].text:find(text, 1, true) then return i end
  end
  return nil
end

-- turn_lines(log) -> {{text, kind}}
-- log is a list of event envelopes ({event, data}) plus local entries
-- ({event = "local:prompt", data = {text}}), oldest first. Streamed text is
-- joined into paragraphs and split on newlines.
local function summary(input)
  if type(input) ~= "table" then return "" end
  local v = input.path or input.file_path or input.command or input.pattern or input.url
  return v and clean(tostring(v)):sub(1, 200) or ""
end
-- The tool-call filter (BMUX-223): every call, the calls that did not
-- succeed (and those still running), or none.
M.TOOL_FILTERS = { "all", "hide_ok", "hide_tools" }
M.TOOL_FILTER_TEXT = { all = "show all", hide_ok = "hide successful", hide_tools = "hide tool calls" }
M.EXPAND_LINES = 200

local function pretty_input(input)
  if type(input) ~= "table" then return {} end
  local keys = {}
  for k in pairs(input) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  local out = {}
  for _, k in ipairs(keys) do
    local v = input[k]
    if v == nil then v = input[tonumber(k)] end
    local text = type(v) == "string" and v or (function()
      local ok, s = pcall(require("json").encode, v); return ok and s or tostring(v)
    end)()
    local first = true
    for piece in (tostring(text) .. "\n"):gmatch("(.-)\n") do
      out[#out + 1] = (first and (k .. ": ") or (string.rep(" ", #k + 2))) .. piece
      first = false
    end
  end
  return out
end

-- one tool call's lines: the header, its result line, and when expanded its
-- input, exit code and output (streamed while it ran, else the result preview)
local function tool_block(t, opts, push)
  local sel = opts.selected ~= nil and opts.selected == t.key
  local mark = sel and "> " or "  "
  push(mark .. "tool " .. tostring(t.name or "?") .. " " .. summary(t.input)
    .. (t.done and "" or "  (running)"), "tool", t.key)
  if t.refused then push("    refused: " .. t.refused:gsub("\n", " "):sub(1, 160), "error", t.key) end
  if t.done then
    push("    " .. (t.ok == false and "error " or "ok ") .. (t.exit ~= nil and ("[exit " .. t.exit .. "] ") or "")
      .. tostring(t.preview or ""):gsub("\n", " "):sub(1, 160), t.ok == false and "error" or "tool", t.key)
  end
  if not (opts.expanded and opts.expanded[t.key]) then return end
  push("    -- input", "meta", t.key)
  for _, l in ipairs(pretty_input(t.input)) do push("      " .. l, "ctx", t.key) end
  if t.exit ~= nil then push("    -- exit code " .. t.exit, t.exit == 0 and "meta" or "error", t.key) end
  local text = #t.output > 0 and table.concat(t.output) or t.preview
  push("    -- " .. (#t.output > 0 and "output" or "result"), "meta", t.key)
  local lines = {}
  for piece in (clean((tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"))) .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = piece
  end
  if lines[#lines] == "" then lines[#lines] = nil end
  local from = math.max(1, #lines - M.EXPAND_LINES + 1)
  if from > 1 then push("      (" .. (from - 1) .. " earlier lines not shown)", "meta", t.key) end
  for i = from, #lines do push("      " .. lines[i], "ctx", t.key) end
end

-- tool_keys(lines) -> the tool calls in a turn pane, in order: what [ and ]
-- step through (BMUX-223)
function M.tool_keys(lines)
  local keys, seen = {}, {}
  for i, l in ipairs(lines or {}) do
    if l.tool and not seen[l.tool] then seen[l.tool] = true; keys[#keys + 1] = { key = l.tool, line = i } end
  end
  return keys
end

-- turn_lines(log, opts) -> lines. opts = {filter = "all"|"hide_ok"|"hide_tools",
-- expanded = {[key] = true}, selected = key}: the tool-call filter and the
-- calls shown expanded (BMUX-223). A line of a tool call carries tool = key.
function M.turn_lines(log, opts)
  opts = type(opts) == "table" and opts or {}
  local filter = opts.filter or "all"
  local out, para = {}, nil
  local function push(text, kind)
    para = nil
    for piece in (clean(text) .. "\n"):gmatch("(.-)\n") do out[#out + 1] = { text = piece, kind = kind } end
  end
  local tools, open, nth = {}, nil, 0
  local function tool_of(d)
    local id = d.invocation_id
    if id ~= nil and tools[tostring(id)] then return tools[tostring(id)] end
    return open
  end
  for _, e in ipairs(type(log) == "table" and log or {}) do
    local name, d = e.event, type(e.data) == "table" and e.data or {}
    if name == "turn:text" and type(d.text) == "string" then
      local text = d.text:gsub("[%z\1-\8\11-\31\127]", "?")
      if not para then para = { text = "", kind = "text" }; out[#out + 1] = para end
      local first, rest = text:match("^([^\n]*)\n?(.*)$")
      para.text = para.text .. first
      if text:find("\n") then
        for piece in (rest .. "\n"):gmatch("(.-)\n") do para = { text = piece, kind = "text" }; out[#out + 1] = para end
      end
    elseif name == "local:prompt" then push("> " .. tostring(d.text or ""), "prompt")
    elseif name == "thread:turn_queued" then push("-- turn queued", "meta")
    elseif name == "thread:turn_start" then push("-- turn started", "meta")
    elseif name == "thread:turn_end" then
      local t = type(d.turn) == "table" and d.turn or {}
      push("-- turn " .. tostring(t.state or "ended") .. (t.error and (": " .. tostring(t.error)) or ""), "meta")
    elseif name == "tool:before" then
      nth = nth + 1
      local key = d.invocation_id ~= nil and tostring(d.invocation_id) or ("#" .. nth)
      local t = { key = key, name = d.name, input = d.input, output = {}, bytes = 0 }
      tools[key] = t; open = t
      para = nil; out[#out + 1] = { tool_block = t }
    elseif name == "tool:output" and type(d.text) == "string" then
      -- the call it names; a server that names none means the open one
      local t = open
      if d.invocation_id ~= nil then t = tools[tostring(d.invocation_id)] end
      if t and not t.done and t.bytes < 256 * 1024 then t.output[#t.output + 1] = d.text; t.bytes = t.bytes + #d.text end
    elseif name == "tool:result" then
      local t = tool_of(d)
      if t and not t.done then
        t.exit = math.tointeger(num(d.exit_code))
        -- a command that exited non-zero did not succeed, whatever the tool says
        t.done, t.ok, t.preview = true, d.ok ~= false and (t.exit == nil or t.exit == 0), tostring(d.preview or "")
        if open == t then open = nil end
      else
        push("    " .. (d.ok == false and "error " or "ok ") .. tostring(d.preview or ""):gsub("\n", " "):sub(1, 160), d.ok == false and "error" or "tool")
      end
    elseif name == "tool:refused" then
      local t = open
      if t and not t.done and t.name == d.name then
        t.done, t.ok, t.refused, t.preview = true, false, tostring(d.reason or ""), "refused"
        open = nil
      else push("    refused: " .. tostring(d.reason or ""):gsub("\n", " "):sub(1, 160), "error") end
    elseif name == "permission:ask" then
      push("! approval needed: " .. tostring(d.tool or "?") .. " " .. tostring(d.summary or summary(d.input)) .. "  (a approve, r deny)", "ask")
    elseif name == "permission:resolved" then
      push("  approval " .. tostring(d.decision or "?") .. (d.reason and (" (" .. tostring(d.reason) .. ")") or ""), "meta")
    elseif name == "thread:approval_expired" then push("  approval expired: " .. tostring(d.reason or ""), "error")
    elseif name == "question:asked" then
      push("? " .. tostring(d.prompt or "question") .. "  (? answers)", "ask")
      for _, o in ipairs(type(d.options) == "table" and d.options or {}) do
        push("    " .. tostring(o.key or "?") .. ") " .. tostring(o.label or ""), "ask")
      end
    elseif name == "question:answered" then
      local a = type(d.answer) == "table" and (tostring(d.answer.key) .. ") " .. tostring(d.answer.label))
        or (str(d.text) and ("\"" .. d.text .. "\"")) or "dismissed"
      push("  answered: " .. a, "meta")
    elseif name == "question:expired" then push("  question expired: " .. tostring(d.reason or ""), "error")
    elseif name == "thread:mode" then
      push("-- mode " .. tostring(str(d.mode) or ("serve " .. tostring(d.effective or "?")))
        .. (str(d.why) and (" (" .. d.why .. ")") or ""), "meta")
    elseif name == "thread:plan" then
      if d.state == "proposed" then
        push("-- plan proposed  (y accepts, N rejects)", "git")
      else push("-- plan " .. tostring(d.state or "?"), "meta") end
    elseif name == "thread:committed" or name == "thread:pushed" or name == "thread:pr_opened" then
      local r = type(d.result) == "table" and d.result or {}
      push("-- " .. M.ship_text(name, r), "git")
      -- a multi-repo op that failed in one repository says so (BMUX-221)
      if str(r.warning) then push("   warning: " .. clean(r.warning), "error") end
    elseif name == "thread:pr_status" then
      local p = M.pr_of(d.pr)
      local failing = type(d.failing) == "table" and d.failing or {}
      push("-- " .. tostring(p and M.pr_text(p) or "PR status")
        .. (#failing > 0 and ("  failing: " .. table.concat(failing, ", ")) or ""), #failing > 0 and "error" or "git")
    elseif name == "thread:pr_merged" then
      push("-- PR #" .. tostring(d.number or "?") .. " merged", "git")
    elseif name == "thread:merged" then
      local r = type(d.result) == "table" and d.result or {}
      push("-- " .. (r.merged and "merged" or "merge queued") .. " #" .. tostring(r.number or "?")
        .. " (" .. tostring(r.method or "") .. ")", "git")
    elseif name == "thread:pr_fix_sent" then
      local r = type(d.result) == "table" and d.result or {}
      push("-- failing checks sent to the agent: " .. table.concat(type(r.checks) == "table" and r.checks or {}, ", ")
        .. (d.auto and " (watch)" or ""), "git")
    elseif name == "thread:op_failed" then
      push("-- " .. tostring(d.kind or "op") .. " failed: " .. tostring(d.error or d.code or ""), "error")
    elseif name == "turn:error" then push("  error: " .. tostring(d.error or d.message or ""), "error")
    elseif name == "thread:reverted" then
      push("-- reverted to turn " .. tostring(d.turn or "?") .. " (" .. tostring(d.messages or 0) .. " messages kept)", "git")
    end
  end
  -- the tool calls, now that each one's outcome is known: filtered, expanded
  local final = {}
  local function emit(text, kind, key)
    for piece in (clean(text) .. "\n"):gmatch("(.-)\n") do final[#final + 1] = { text = piece, kind = kind, tool = key } end
  end
  for _, l in ipairs(out) do
    local t = l.tool_block
    if not t then final[#final + 1] = l
    elseif filter == "hide_tools" then -- leave it out
    elseif filter == "hide_ok" and t.done and t.ok then -- a success: left out
    else tool_block(t, opts, emit) end
  end
  return final
end

-- history_trim(h, log) -> h, trimmed
-- BMUX-238 (4): the stored history is fetched when this client has seen no
-- turn of a thread. A prompt sent while that request is in flight starts a
-- turn the live log shows from its first event; if the server had already
-- started it when it built the history, the history holds its prompt (and
-- whatever was saved) too, and the turn would show twice. h.seq is the
-- server's event seq at that moment: every thread:turn_start in the log with
-- seq <= h.seq is such a turn. The history is cut at the first of them -- its
-- prompt, matched by text when this client sent it, else counted back over
-- the user messages -- and the live log shows the rest. A history built
-- before the turn started (no such event) is returned whole. seq restarts
-- with each serve, so a turn_start of another epoch does not count.
function M.history_trim(h, log)
  if type(h) ~= "table" or not num(h.seq) or type(h.items) ~= "table" then return h, false end
  local started, prompt = 0, nil
  for _, e in ipairs(type(log) == "table" and log or {}) do
    if type(e) == "table" then
      if e.event == "thread:turn_start" and num(e.seq) and e.seq <= h.seq
        and (e.epoch == nil or h.epoch == nil or e.epoch == h.epoch) then started = started + 1 end
      if e.event == "local:prompt" and not prompt and type(e.data) == "table" then prompt = str(e.data.text) end
    end
  end
  if started == 0 then return h, false end
  -- the user messages (by message index), newest last
  local users, seen = {}, {}
  for _, it in ipairs(h.items) do
    if type(it) == "table" and it.kind == "user" and num(it.index) and not seen[it.index] then
      seen[it.index] = true
      users[#users + 1] = it
    end
  end
  if #users == 0 then return h, false end
  local cut
  if prompt then
    -- the newest of the last `started` user messages that is this prompt
    for i = #users, math.max(1, #users - started + 1), -1 do
      if users[i].text == prompt or users[i].text == prompt:gsub("^%[plan%] ", "") then cut = users[i].index; break end
    end
    if not cut then return h, false end   -- not stored yet: nothing doubled
  else
    cut = users[math.max(1, #users - started + 1)].index
  end
  local out = {}
  for k, v in pairs(h) do out[k] = v end
  out.items = {}
  for _, it in ipairs(h.items) do
    if not (type(it) == "table" and num(it.index) and it.index >= cut) then out.items[#out.items + 1] = it end
  end
  return out, true
end

-- history_lines(history, turns, opts) -> {{text, kind}}
-- A thread's stored transcript (GET /threads/:id/history: items, newest last)
-- in the turn pane's line kinds, for a thread with no live turn in this
-- client: after a restart of serve or bmux the live feed starts empty
-- (BMUX-234). `turns` (recent_turns from GET /threads/:id) adds the last
-- turn's state at the end.
function M.history_lines(h, turns, opts)
  opts = type(opts) == "table" and opts or {}
  local filter = opts.filter or "all"
  local out = {}
  local function push(text, kind, key)
    for piece in (clean(text) .. "\n"):gmatch("(.-)\n") do out[#out + 1] = { text = piece, kind = kind, tool = key } end
  end
  -- a stored tool call and its result are one block, like a live one
  local pending, blocks = {}, {}
  h = type(h) == "table" and h or {}
  local items = type(h.items) == "table" and h.items or {}
  if #items == 0 then return out end
  if h.more and num(h.first) and h.first > 1 then
    push("-- " .. math.tointeger(h.first - 1) .. " earlier message" .. (h.first == 2 and "" or "s") .. " not shown", "meta")
  end
  for _, it in ipairs(items) do
    local k = it.kind
    if k == "user" then push("> " .. tostring(it.text or ""), "prompt")
    elseif k == "text" then push(tostring(it.text or ""), "text")
    elseif k == "tool" then
      local t = { key = "h" .. (#blocks + 1), name = it.name, input = it.input, output = {} }
      blocks[#blocks + 1] = t; pending[#pending + 1] = t
      out[#out + 1] = { tool_block = t }
    elseif k == "tool_result" then
      local t = table.remove(pending, 1)
      if t then
        t.preview = tostring(it.preview or "")
        t.exit = math.tointeger(tonumber(t.preview:match("^%[exit=(%-?%d+)") or ""))
        t.done, t.ok = true, it.ok ~= false and (t.exit == nil or t.exit == 0)
      else
        push("    " .. (it.ok == false and "error " or "ok ") .. tostring(it.preview or ""):gsub("\n", " "):sub(1, 160),
          it.ok == false and "error" or "tool")
      end
    end
  end
  local final = {}
  for _, l in ipairs(out) do
    local t = l.tool_block
    if not t then final[#final + 1] = l
    elseif filter == "hide_tools" or (filter == "hide_ok" and t.done and t.ok) then -- left out
    else
      t.done = true -- a stored call ran to its end, whatever the transcript kept
      tool_block(t, opts, function(text, kind, key)
        for piece in (clean(text) .. "\n"):gmatch("(.-)\n") do final[#final + 1] = { text = piece, kind = kind, tool = key } end
      end)
    end
  end
  out = final
  local last = type(turns) == "table" and turns[#turns]
  if type(last) == "table" and last.state then
    push("-- turn " .. tostring(last.state) .. (str(last.error) and (": " .. last.error) or ""), "meta")
  end
  return out
end

-- turn_list_lines(turns, cursor) -> {{text, kind, n}}
-- turns is a GET /threads/:id/turns list (turn 0 first). The cursor row is
-- marked; the newest turn is the current state.
function M.turn_list_lines(turns, cursor)
  local out = {}
  turns = type(turns) == "table" and turns or {}
  if #turns == 0 then return { { text = "No checkpoints yet.", kind = "note" } } end
  out[1] = { text = "turn  checkpoint    messages   ([ ] select, R revert)", kind = "meta" }
  for i, t in ipairs(turns) do
    local n = math.tointeger(num(t.n)) or (i - 1)
    local text = string.format("%s %3d  %-12s  %5d  %s", i == cursor and ">" or " ", n,
      clean(str(t.sha) or "?"):sub(1, 12), math.tointeger(num(t.messages) or 0) or 0,
      n == 0 and "start" or (i == #turns and "current" or ""))
    out[#out + 1] = { text = text, kind = i == cursor and "file" or "ctx", n = n }
  end
  return out
end

return M
