-- threadpr.lua -- a thread's pull request after it is opened: its state, review
-- decision, mergeability and CI checks through the gh CLI, a poll that watches
-- them, the failing-check follow-up for the agent, and the merge
-- (BMUX-46, BMUX-199, BMUX-201).
--
-- gh owns GitHub auth (keyring, GH_TOKEN, Enterprise hosts). Every gh call is
-- a proc child with an argv (no shell), stdin closed and a deadline; under a
-- coroutine it yields, so a serve never waits on GitHub on its loop. Nothing
-- here puts a credential in an argument, and anything gh prints that reaches a
-- response, an event or a prompt is passed through redact() first.
--
--   status(row, {target?})  -> st | nil, code, why  one `gh pr view --json`
--   checks_of(rollup)       -> checks, summary      gh's statusCheckRollup
--   failed_logs(row, st)    -> {{name, url, excerpt}}  `gh run view --log-failed`
--   fix_prompt(st, logs)    -> text                 the follow-up turn's prompt
--   merge_refusal(st, o)    -> nil | code, why      the guards before a merge
--   merge(row, o)           -> result | nil, code, why  `gh pr merge
--                                                   --match-head-commit`
--   save(id, st)            the status on the row (meta.pr_status), so a
--                           restarted serve and every surface have it
--
-- Review feedback (BMUX-333): the same `gh pr view` carries the PR's
-- conversation comments and reviews (st.feedback); ingest(id, st) marks the
-- ones the thread has not seen and returns them, so the serve shows each in
-- the thread (thread:pr_comment) and, with the watch on, hands them to the
-- agent as a turn. The agent reads and answers them with two tools
-- (tools.lua: pr_comments, pr_reply):
--   comments(row)           -> {feedback, inline} | nil, code, why  the
--                           conversation and the line comments on the diff
--   reply(row, {body, to?}) -> {url, to?} | nil, code, why  a reply to a line
--                           comment (to = its id), else a PR comment
-- What the agent posts carries REPLY_MARK, so its own replies are never read
-- back as new feedback.
--
-- The poll (Poller below) runs in `boggart serve`: one timer, at most one gh
-- call in flight per PR, a global budget of CALLS_PER_MIN, backoff while
-- nothing changes, and a deadline after which an idle PR is no longer polled
-- (every wait has a deadline: the Venus parking ruling ben-2026-11-25-1).
local json = require("json")
local M = {}

M.GH_TIMEOUT = 30             -- seconds before an unfinished gh is killed
M.MERGE_TIMEOUT = 120         -- gh pr merge
M.POLL_MIN_S = 30             -- first interval, and the interval after a change
M.POLL_PENDING_MAX_S = 120    -- longest interval while checks are pending
M.POLL_MAX_S = 600            -- longest interval otherwise
M.WATCH_DEADLINE_S = 24 * 3600 -- no change for this long: stop polling the PR
M.CALLS_PER_MIN = 30          -- gh calls the poll and manual refreshes may make in any 60 s
M.REFRESH_TTL_S = 10          -- a manual refresh this soon after a read answers from it
M.LOOKUPS_PER_TICK = 4        -- threads with no PR whose branch one tick looks up
M.UNLINKED_KEPT = 50          -- unlinked PR urls remembered per thread
M.CHECKS_KEPT = 50            -- checks kept on a status
M.EXCERPT_MAX = 4000          -- bytes of failed log per check
M.EXCERPT_LINES = 60
M.FIX_CHECKS_MAX = 3          -- failing checks whose logs go into one prompt
M.METHODS = { squash = true, merge = true, rebase = true }

M.FIELDS = "number,url,state,isDraft,reviewDecision,mergeable,mergeStateStatus,"
  .. "headRefName,headRefOid,baseRefName,statusCheckRollup,comments,reviews"
M.FEEDBACK_KEPT = 30          -- newest conversation items kept on a status
M.FEEDBACK_BODY_MAX = 4000    -- bytes of one comment kept
M.SEEN_KEPT = 300             -- feedback ids remembered as already shown
M.INLINE_KEPT = 100           -- line comments one pr_comments call returns
M.REPLY_MAX = 20000           -- bytes of a reply the agent may post
M.REPLY_MARK = "<!-- boggart-thread -->"

local function gh_bin() return require("threadops").gh_bin() end
local function TS() return require("threadstore") end

-- ---- redaction ----------------------------------------------------------------
-- Tokens a log or an error could carry: GitHub's own prefixes, bearer and
-- basic headers, credentials in a URL, and KEY=value lines whose name says
-- secret. CI logs are masked by GitHub already; this is the second fence.
function M.redact(s)
  s = tostring(s or "")
  s = s:gsub("gh[pousr]_[%w]+", "[redacted]")
  s = s:gsub("github_pat_[%w_]+", "[redacted]")
  s = s:gsub("([Bb]earer%s+)[%w%._~%+/=-]+", "%1[redacted]")
  s = s:gsub("([Bb]asic%s+)[%w%+/=]+", "%1[redacted]")
  s = s:gsub("(://)[^/%s:@]+:[^/%s@]+@", "%1[redacted]@")
  s = s:gsub("([%w_]*[Tt][Oo][Kk][Ee][Nn][%w_]*%s*[=:]%s*)[^%s\"']+", "%1[redacted]")
  s = s:gsub("([%w_]*[Ss][Ee][Cc][Rr][Ee][Tt][%w_]*%s*[=:]%s*)[^%s\"']+", "%1[redacted]")
  s = s:gsub("([%w_]*[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd][%w_]*%s*[=:]%s*)[^%s\"']+", "%1[redacted]")
  return s
end

-- control bytes and escape sequences (CSI, OSC, C1) never reach a client, a
-- terminal or a prompt: a CI log, a check's URL, a branch name (BMUX-273)
local function clean(s) return require("threadsource").clean(s) end
-- a one-line field (a name, a URL), at most max bytes
local function field(s, max) return (clean(s):gsub("[\t\n]+", " "):gsub("%s+$", ""):sub(1, max)) end
-- what gh printed, as an error may carry it
local function said(out, max) return M.redact(clean(tostring(out or ""):sub(1, max))) end

-- ---- normalising gh's answer ------------------------------------------------------
local FAIL = { FAILURE = true, CANCELLED = true, TIMED_OUT = true, ACTION_REQUIRED = true,
  STARTUP_FAILURE = true, STALE = true, ERROR = true }

-- one entry of statusCheckRollup (a CheckRun or a StatusContext) ->
-- {name, state = pass|fail|pending|skipped, conclusion, url, workflow}
local function check_of(c)
  if type(c) ~= "table" then return nil end
  local name = c.name or c.context
  if type(name) ~= "string" then return nil end
  local state
  if c.context ~= nil and c.name == nil then            -- a commit status
    local s = field(c.state or "", 100)
    state = s == "SUCCESS" and "pass" or FAIL[s] and "fail" or "pending"
  else
    local st, con = field(c.status or "", 100), field(c.conclusion or "", 100)
    if st ~= "COMPLETED" and con == "" then state = "pending"
    elseif con == "SUCCESS" or con == "NEUTRAL" then state = "pass"
    elseif con == "SKIPPED" then state = "skipped"
    elseif FAIL[con] then state = "fail"
    else state = "pending" end
  end
  local url = c.detailsUrl or c.targetUrl
  return { name = field(name, 200), state = state,
    conclusion = (c.conclusion or c.state) and field(c.conclusion or c.state, 100) or nil,
    url = type(url) == "string" and field(url, 500) or nil,
    workflow = type(c.workflowName) == "string" and field(c.workflowName, 200) or nil }
end

-- checks_of(rollup) -> checks, summary {state = success|failure|pending|none,
-- total, passed, failed, pending, skipped, failing = {names}}
function M.checks_of(rollup)
  local checks = {}
  local s = { total = 0, passed = 0, failed = 0, pending = 0, skipped = 0, failing = {} }
  for _, c in ipairs(type(rollup) == "table" and rollup or {}) do
    local k = check_of(c)
    if k then
      s.total = s.total + 1
      if k.state == "pass" then s.passed = s.passed + 1
      elseif k.state == "fail" then s.failed = s.failed + 1; s.failing[#s.failing + 1] = k.name
      elseif k.state == "skipped" then s.skipped = s.skipped + 1
      else s.pending = s.pending + 1 end
      if #checks < M.CHECKS_KEPT then checks[#checks + 1] = k end
    end
  end
  s.state = s.failed > 0 and "failure" or s.pending > 0 and "pending" or s.total > 0 and "success" or "none"
  return checks, s
end

local function lower(v) return type(v) == "string" and v ~= "" and field(v, 100):lower() or nil end

-- one comment's text as it may reach a client and a prompt: escape codes and
-- control bytes out, tokens redacted, capped
local function body_of(s)
  s = M.redact(clean((tostring(s or ""):gsub("\r", ""))))
  if #s > M.FEEDBACK_BODY_MAX then s = s:sub(1, M.FEEDBACK_BODY_MAX) .. "\n[... cut]" end
  return s
end
local function login(a) return type(a) == "table" and type(a.login) == "string" and field(a.login, 100) or "someone" end

-- feedback_of(comments, reviews) -> {{id, kind = comment|review, author,
-- body, state?, at, url?}}, oldest first, the newest FEEDBACK_KEPT. A review
-- with no text is left out unless it asks for changes; anything carrying
-- REPLY_MARK is the agent's own and left out.
function M.feedback_of(comments, reviews)
  local out = {}
  for _, c in ipairs(type(comments) == "table" and comments or {}) do
    if type(c) == "table" and type(c.body) == "string" and c.body:find("%S")
      and not c.body:find(M.REPLY_MARK, 1, true) then
      out[#out + 1] = { id = tostring(c.id or c.url or ""), kind = "comment", author = login(c.author),
        body = body_of(c.body), at = type(c.createdAt) == "string" and c.createdAt or nil,
        url = type(c.url) == "string" and field(c.url, 500) or nil }
    end
  end
  for _, r in ipairs(type(reviews) == "table" and reviews or {}) do
    if type(r) == "table" then
      local body = type(r.body) == "string" and r.body or ""
      local st = lower(r.state)
      if (body:find("%S") or st == "changes_requested") and not body:find(M.REPLY_MARK, 1, true) then
        out[#out + 1] = { id = tostring(r.id or ""), kind = "review", author = login(r.author),
          body = body_of(body), state = st, at = type(r.submittedAt) == "string" and r.submittedAt or nil }
      end
    end
  end
  for i = #out, 1, -1 do if out[i].id == "" then table.remove(out, i) end end
  -- ISO-8601 times sort as text; an item with none goes first
  table.sort(out, function(a, b) return (a.at or "") < (b.at or "") end)
  while #out > M.FEEDBACK_KEPT do table.remove(out, 1) end
  return out
end

-- normalize(gh json) -> status
function M.normalize(v)
  local checks, summary = M.checks_of(v.statusCheckRollup)
  local url = type(v.url) == "string" and field(v.url, 500) or nil
  return {
    number = math.tointeger(tonumber(v.number)) or (url and math.tointeger(tonumber(url:match("/pull/(%d+)")))),
    url = url, state = lower(v.state) or "unknown", draft = v.isDraft == true,
    review = lower(v.reviewDecision) or "none",
    mergeable = lower(v.mergeable) or "unknown",
    merge_state = lower(v.mergeStateStatus),
    head = type(v.headRefName) == "string" and field(v.headRefName, 255) or nil,
    head_sha = type(v.headRefOid) == "string" and v.headRefOid:match("^%x+$") and v.headRefOid or nil,
    base = type(v.baseRefName) == "string" and field(v.baseRefName, 255) or nil,
    checks = checks, summary = summary, at = os.time(),
    feedback = M.feedback_of(v.comments, v.reviews),
  }
end

-- What a change is: the fields a client cares about, checks by name.
function M.fingerprint(st)
  if type(st) ~= "table" then return "" end
  local parts = { tostring(st.state), tostring(st.review), tostring(st.mergeable), tostring(st.head_sha),
    tostring(st.draft), st.merge and ("merge:" .. tostring(st.merge)) or nil }
  for _, c in ipairs(st.checks or {}) do parts[#parts + 1] = c.name .. "=" .. c.state end
  -- a new review or comment is a change too (BMUX-333)
  for _, f in ipairs(type(st.feedback) == "table" and st.feedback or {}) do parts[#parts + 1] = "f:" .. tostring(f.id) end
  return table.concat(parts, "|")
end

-- the compact form carried on every thread view
function M.brief(st)
  if type(st) ~= "table" then return nil end
  local s = type(st.summary) == "table" and st.summary or {}
  return { number = st.number, url = st.url, state = st.state, draft = st.draft, review = st.review,
    mergeable = st.mergeable, head_sha = st.head_sha, merge = st.merge, at = st.at,
    checks = { state = s.state or "none", total = s.total or 0, passed = s.passed or 0,
      failed = s.failed or 0, pending = s.pending or 0 } }
end

-- ---- gh ----------------------------------------------------------------------------
local function gh(row, args, timeout)
  local argv = { gh_bin() }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  -- the scrubbed environment (no GIT_DIR redirect, no prompt): gh reads the
  -- thread's own remote (BMUX-252)
  local okr, r = pcall(require("proc").run, { argv = argv, cwd = row.cwd and sys.stat(row.cwd) == "dir" and row.cwd
    or row.repo, env = require("ship").net_env(nil), timeout_s = timeout or M.GH_TIMEOUT,
    tag = "threadpr:" .. tostring(row.id) })
  if not okr then return nil, "unavailable", "gh could not start: " .. M.redact(r) end
  if type(r) ~= "table" then return nil, "internal", "gh: no result" end
  if r.timed_out then return nil, "timeout", "gh " .. args[1] .. " " .. (args[2] or "") .. " timed out (killed)" end
  return r
end

-- the PR this thread is about: its newest link, else its branch
function M.target(row)
  local prs = require("threadops").prs(row)
  if #prs > 0 then return prs[#prs].url, prs[#prs] end
  return row.branch, nil
end

-- status(row, {target?}) -> status | nil, code, why
function M.status(row, opts)
  opts = opts or {}
  local target = opts.target or M.target(row)
  if type(target) ~= "string" or target == "" then return nil, "not_found", "the thread has no pull request" end
  local r, code, why = gh(row, { "pr", "view", target, "--json", M.FIELDS })
  if not r then return nil, code, why end
  local out = tostring(r.out or "")
  if r.code ~= 0 then
    if out:find("no pull requests? found") or out:find("Could not resolve") then
      return nil, "not_found", "no pull request for " .. target
    end
    return nil, "gh_failed", "gh pr view failed: " .. said(out, 500)
  end
  local okj, v = pcall(json.decode, out)
  if not okj or type(v) ~= "table" then return nil, "gh_failed", "gh pr view printed no JSON" end
  local st = M.normalize(v)
  if opts.target == nil and M.unlinked(row, st.url) then
    return nil, "not_found", "pull request #" .. tostring(st.number) .. " was unlinked from this thread"
  end
  return st
end

-- unlinked(row, url) -> true when a person took that PR off the thread: a
-- read by branch does not put it back
function M.unlinked(row, url)
  local meta = type(row) == "table" and type(row.meta) == "table" and row.meta or {}
  for _, u in ipairs(type(meta.prs_unlinked) == "table" and meta.prs_unlinked or {}) do
    if u == url then return true end
  end
  return false
end

-- unlink(id, {url} | {number}) -> row, link | nil, code, why: the PR off the
-- thread, its status too, and remembered so the poll does not link it again.
-- Nothing changes on GitHub. threadops.link_pr (a PR opened here) links it again.
function M.unlink(id, o)
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  local meta = type(row.meta) == "table" and row.meta or {}
  local keep, gone = {}, nil
  for _, p in ipairs(type(meta.prs) == "table" and meta.prs or {}) do
    if type(p) == "table" and not gone and (o.url ~= nil and p.url == o.url or o.url == nil and p.number == o.number) then
      gone = p
    else keep[#keep + 1] = p end
  end
  if not gone then return nil, "not_found", "that pull request is not linked to this thread" end
  meta.prs = keep
  local list = type(meta.prs_unlinked) == "table" and meta.prs_unlinked or {}
  list[#list + 1] = gone.url
  while #list > M.UNLINKED_KEPT do table.remove(list, 1) end
  meta.prs_unlinked = list
  if type(meta.pr_status) == "table" and meta.pr_status.url == gone.url then meta.pr_status = nil end
  local new, why = TS().set(id, { meta = meta })
  if not new then return nil, "internal", tostring(why) end
  return new, gone
end

-- lookup(row, take) -> status | nil, code, why: a PR opened outside Boggart
-- on the branch of a thread that has none (BMUX-198). gh is asked only for a
-- branch some remote has, and take() counts that call. A PR that is already
-- merged or closed is this thread's only when its head is the worktree's.
function M.lookup(row, take)
  local cwd, branch = row.cwd, row.branch
  if not cwd or sys.stat(cwd) ~= "dir" then return nil, "not_found", "no worktree" end
  local ship = require("ship")
  local out, c = ship.git_any(cwd, { "for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes/*/" .. branch })
  if c ~= 0 or not tostring(out):find("%S") then return nil, "not_found", "the branch is on no remote" end
  if branch == row.base or branch == require("threadops").default_branch(cwd) then
    return nil, "not_found", "a base branch has no pull request of its own"
  end
  if take and not take() then return nil, "rate_limited", "the gh call budget is spent" end
  local st, code, why = M.status(row)
  if st and st.head and st.head ~= branch then return nil, "not_found", "a pull request from another branch" end
  if st and st.state ~= "open" then
    local head, hc = ship.git_any(cwd, { "rev-parse", "HEAD" })
    if hc ~= 0 or st.head_sha ~= tostring(head):match("%x+") then
      return nil, "not_found", "an earlier pull request on this branch"
    end
  end
  return st, code, why
end

-- save(id, status): the status on the row, and the link's state kept current
function M.save(id, st)
  local row = TS().get(id)
  if not row then return nil end
  if M.unlinked(row, st.url) then return row end    -- unlinked while it was being read
  local meta = type(row.meta) == "table" and row.meta or {}
  meta.pr_status = st
  if type(meta.prs) ~= "table" then meta.prs = {} end
  local found = false
  for _, p in ipairs(meta.prs) do
    if type(p) == "table" and p.url == st.url then p.state = st.state; found = true end
  end
  if not found and st.url then
    -- a PR found on the thread's branch (opened elsewhere): link it
    meta.prs[#meta.prs + 1] = { number = st.number, url = st.url, state = st.state, head = st.head,
      base = st.base, at = os.time() }
  end
  local new = TS().set(id, { meta = meta })
  return new
end

function M.saved(row)
  local meta = type(row) == "table" and type(row.meta) == "table" and row.meta or {}
  return type(meta.pr_status) == "table" and meta.pr_status or nil
end

function M.watching(row)
  local meta = type(row) == "table" and type(row.meta) == "table" and row.meta or {}
  return meta.pr_watch == true
end

function M.set_watch(id, on)
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  local meta = type(row.meta) == "table" and row.meta or {}
  meta.pr_watch = on and true or nil
  if not on then meta.pr_fixed = nil end
  return TS().set(id, { meta = meta })
end

-- ---- review feedback (BMUX-333) ------------------------------------------------------
-- ingest(id, st) -> {new items}: the feedback on `st` the thread has not shown
-- yet, now marked seen (meta.pr_feedback_seen, the newest SEEN_KEPT ids).
function M.ingest(id, st)
  local fb = type(st) == "table" and type(st.feedback) == "table" and st.feedback or {}
  if #fb == 0 then return {} end
  local row = TS().get(id)
  if not row then return {} end
  local meta = type(row.meta) == "table" and row.meta or {}
  local seen_list = type(meta.pr_feedback_seen) == "table" and meta.pr_feedback_seen or {}
  local seen = {}
  for _, k in ipairs(seen_list) do seen[k] = true end
  local new = {}
  for _, f in ipairs(fb) do
    if not seen[f.id] then
      new[#new + 1] = f
      seen[f.id] = true
      seen_list[#seen_list + 1] = f.id
    end
  end
  if #new == 0 then return new end
  while #seen_list > M.SEEN_KEPT do table.remove(seen_list, 1) end
  meta.pr_feedback_seen = seen_list
  TS().set(id, { meta = meta })
  return new
end

-- feedback_prompt(st, items) -> the turn that hands new review feedback to the agent
function M.feedback_prompt(st, items)
  local b = { string.format("New review feedback on pull request #%s (%s):",
    tostring(st.number or "?"), tostring(st.url or "")) }
  for _, f in ipairs(items) do
    b[#b + 1] = string.format("\n## %s by %s%s%s", f.kind, tostring(f.author),
      f.state and (" (" .. f.state .. ")") or "", f.at and (" at " .. f.at) or "")
    b[#b + 1] = f.body ~= "" and f.body or "(no text)"
  end
  b[#b + 1] = "\nRead the line comments on the diff too with the pr_comments tool. Make the changes "
    .. "asked for in this worktree, then answer each point with the pr_reply tool (`to` = a line "
    .. "comment's id to reply in its thread). Do not push; the person reviews and pushes."
  return table.concat(b, "\n")
end

local function pr_number(row)
  local st = M.saved(row)
  if type(st) == "table" and math.tointeger(st.number) then return math.tointeger(st.number) end
  local _, link = M.target(row)
  return link and math.tointeger(link.number) or nil
end

-- comments(row) -> {number, url, feedback, inline} | nil, code, why: the PR's
-- conversation (one `gh pr view`) and its line comments
-- (`gh api repos/{owner}/{repo}/pulls/N/comments`), both read now
function M.comments(row)
  local st, code, why = M.status(row)
  if not st then return nil, code, why end
  local inline, ierr = {}, nil
  if math.tointeger(st.number) then
    local r, c2, w2 = gh(row, { "api", string.format("repos/{owner}/{repo}/pulls/%d/comments?per_page=%d",
      st.number, M.INLINE_KEPT) })
    if not r then ierr = tostring(w2 or c2)
    elseif r.code ~= 0 then ierr = "gh api failed: " .. said(r.out, 300)
    else
      local okj, list = pcall(json.decode, tostring(r.out or ""))
      for _, c in ipairs(okj and type(list) == "table" and list or {}) do
        if type(c) == "table" and type(c.body) == "string" and not c.body:find(M.REPLY_MARK, 1, true) then
          inline[#inline + 1] = { id = math.tointeger(tonumber(c.id)), kind = "inline", author = login(c.user),
            body = body_of(c.body), path = type(c.path) == "string" and field(c.path, 500) or nil,
            line = math.tointeger(tonumber(c.line or c.original_line)),
            in_reply_to = math.tointeger(tonumber(c.in_reply_to_id)),
            at = type(c.created_at) == "string" and c.created_at or nil,
            url = type(c.html_url) == "string" and field(c.html_url, 500) or nil }
        end
      end
    end
  end
  return { number = st.number, url = st.url, review = st.review, feedback = st.feedback or {}, inline = inline,
    inline_error = ierr, status = st }
end

-- reply(row, {body, to?}) -> {url, to?} | nil, code, why. `to` (a line
-- comment's numeric id) replies in that comment's thread on the diff;
-- without it the reply is a comment on the pull request. The body is sent as
-- one argv entry (no shell) with REPLY_MARK appended.
function M.reply(row, o)
  o = o or {}
  if type(o.body) ~= "string" or not o.body:find("%S") then return nil, "bad_request", "a reply needs a body" end
  if #o.body > M.REPLY_MAX then return nil, "bad_request", "reply too long" end
  local to = o.to
  if to ~= nil then
    to = math.tointeger(tonumber(to))
    if not to or to < 1 then return nil, "bad_request", "`to` must be a line comment's numeric id" end
  end
  local body = clean(o.body:gsub("\r", "")) .. "\n\n" .. M.REPLY_MARK
  local target, link = M.target(row)
  if not link then return nil, "not_found", "the thread has no pull request" end
  if to then
    local n = pr_number(row)
    if not n then return nil, "not_found", "the pull request's number is not known yet" end
    local r, c, w = gh(row, { "api", "--method", "POST",
      string.format("repos/{owner}/{repo}/pulls/%d/comments/%d/replies", n, to), "-f", "body=" .. body })
    if not r then return nil, c, w end
    if r.code ~= 0 then return nil, "gh_failed", "gh api failed: " .. said(r.out, 500) end
    local okj, v = pcall(json.decode, tostring(r.out or ""))
    return { url = okj and type(v) == "table" and type(v.html_url) == "string" and v.html_url or nil, to = to,
      id = okj and type(v) == "table" and math.tointeger(tonumber(v.id)) or nil }
  end
  local r, c, w = gh(row, { "pr", "comment", target, "--body", body })
  if not r then return nil, c, w end
  if r.code ~= 0 then return nil, "gh_failed", "gh pr comment failed: " .. said(r.out, 500) end
  return { url = tostring(r.out or ""):match("(https?://%S+)") }
end

-- ---- failing checks -> the agent ------------------------------------------------------
local function tail(s, lines, bytes)
  local all = {}
  for line in (s .. "\n"):gmatch("([^\n]*)\n") do all[#all + 1] = line end
  while #all > 0 and all[#all] == "" do all[#all] = nil end
  local from = math.max(1, #all - lines + 1)
  local t = table.concat(all, "\n", from)
  if #t > bytes then t = t:sub(#t - bytes + 1) end
  return t
end

-- failed_logs(row, status, names?) -> {{name, url, excerpt}}: the tail of each
-- failing check's failed-step log (GitHub Actions, through `gh run view
-- --log-failed`); a check from another CI keeps its url and no excerpt.
function M.failed_logs(row, st, names)
  local want
  if type(names) == "table" and #names > 0 then
    want = {}
    for _, n in ipairs(names) do want[n] = true end
  end
  local out = {}
  for _, c in ipairs(type(st) == "table" and st.checks or {}) do
    if c.state == "fail" and (not want or want[c.name]) and #out < M.FIX_CHECKS_MAX then
      local e = { name = c.name, url = c.url, workflow = c.workflow }
      local run = c.url and c.url:match("/actions/runs/(%d+)")
      local job = c.url and c.url:match("/job/(%d+)")
      if run or job then
        local args = job and { "run", "view", "--job", job, "--log-failed" } or { "run", "view", run, "--log-failed" }
        local r = gh(row, args)
        if r and r.code == 0 then
          e.excerpt = M.redact(clean(tail(tostring(r.out or ""), M.EXCERPT_LINES, M.EXCERPT_MAX)))
        elseif r then
          e.log_error = said(r.out, 300)
        end
      end
      out[#out + 1] = e
    end
  end
  return out
end

-- fix_prompt(status, logs) -> the follow-up turn that hands the failure to the agent
function M.fix_prompt(st, logs)
  local names = {}
  for _, l in ipairs(logs) do names[#names + 1] = l.name end
  local b = { string.format("CI failed on pull request #%s (%s) at %s: %s.",
    tostring(st.number or "?"), tostring(st.url or ""), tostring(st.head_sha or "?"):sub(1, 12),
    table.concat(names, ", ")) }
  for _, l in ipairs(logs) do
    b[#b + 1] = "\n## " .. l.name .. (l.url and (" (" .. l.url .. ")") or "")
    if l.excerpt and l.excerpt ~= "" then
      b[#b + 1] = "Failed log, last lines:\n```\n" .. l.excerpt .. "\n```"
    else
      b[#b + 1] = "(no log excerpt" .. (l.log_error and (": " .. l.log_error) or "") .. ")"
    end
  end
  b[#b + 1] = "\nFind the cause, fix it in this worktree and run the failing check locally where you can. "
    .. "Do not push; the person reviews and pushes."
  return table.concat(b, "\n")
end

-- the failing set a watch has already sent for this head
function M.fail_sig(st)
  local s = type(st) == "table" and type(st.summary) == "table" and st.summary.failing or {}
  if #s == 0 then return nil end
  local names = {}
  for _, n in ipairs(s) do names[#names + 1] = n end
  table.sort(names)
  return tostring(st.head_sha) .. ":" .. table.concat(names, ",")
end

-- ---- merge ------------------------------------------------------------------------------
-- merge_refusal(status, {force}) -> nil | code, why. Never overridden: a PR
-- that is not open, or one GitHub says conflicts. Overridden by force: a draft,
-- failing or pending checks, changes requested, mergeability not yet known.
function M.merge_refusal(st, o)
  o = o or {}
  if st.state == "merged" then return "conflict", "pull request #" .. tostring(st.number) .. " is already merged" end
  if st.state ~= "open" then return "conflict", "pull request #" .. tostring(st.number) .. " is " .. tostring(st.state) end
  if st.mergeable == "conflicting" then
    return "not_mergeable", "pull request #" .. tostring(st.number) .. " conflicts with " .. tostring(st.base)
  end
  if o.force then return nil end
  if st.draft then return "not_mergeable", "pull request #" .. tostring(st.number) .. " is a draft (force to merge anyway)" end
  local s = st.summary or {}
  if (s.failed or 0) > 0 then
    return "checks_failed", "checks failing: " .. table.concat(s.failing or {}, ", ") .. " (force to merge anyway)"
  end
  if (s.pending or 0) > 0 then return "checks_pending", (s.pending) .. " check(s) still running (force to merge anyway)" end
  if st.review == "changes_requested" then return "changes_requested", "a reviewer requested changes (force to merge anyway)" end
  if st.mergeable ~= "mergeable" then
    return "not_mergeable", "GitHub has not said the pull request is mergeable (" .. tostring(st.mergeable)
      .. "; force to merge anyway)"
  end
  return nil
end

-- the command a merge amounts to, as perm judges it (BMUX-201)
function M.merge_command(number, method)
  return "gh pr merge " .. tostring(number) .. " --" .. method
end

-- merge(row, {method, force, sha}) -> {merged, queued?, unknown?, number, url, method, sha, status}, nil, nil,
-- full status | nil, code, why[, status]. The caller saves the status. Runs in an actor (it waits on gh). The head guard: the
-- reviewed sha is `sha` when given, else the worktree's HEAD; the remote head
-- must be that sha, and gh is told so (--match-head-commit), so a push that
-- lands between the check and the merge also refuses.
function M.merge(row, o)
  o = o or {}
  local method = o.method or "squash"
  if not M.METHODS[method] then return nil, "bad_request", "method must be squash, merge or rebase" end
  local st, code, why = M.status(row)
  if not st then return nil, code, why end
  local rcode, rwhy = M.merge_refusal(st, o)
  if rcode then return nil, rcode, rwhy, st end
  local want = o.sha
  if not want and row.cwd and sys.stat(row.cwd) == "dir" then
    local out, c = require("ship").git_any(row.cwd, { "rev-parse", "HEAD" })
    if c == 0 and type(out) == "string" then want = out:match("^%s*(%x+)") end
  end
  if not want then return nil, "conflict", "no reviewed commit: pass `sha`" end
  if not st.head_sha then return nil, "conflict", "gh did not report the pull request's head commit" end
  if st.head_sha ~= want and st.head_sha:sub(1, #want) ~= want then
    return nil, "head_moved", "the pull request's head is " .. st.head_sha:sub(1, 12) .. ", not the reviewed "
      .. want:sub(1, 12) .. " (push or review again)", st
  end
  local r, gcode, gwhy = gh(row, { "pr", "merge", st.url or tostring(st.number), "--" .. method,
    "--match-head-commit", st.head_sha }, M.MERGE_TIMEOUT)
  if not r then return nil, gcode, gwhy end
  if r.code ~= 0 then
    local out = tostring(r.out or "")
    local c = (out:find("[Hh]ead branch was modified") or out:find("match%-head%-commit") or out:find("expected head sha"))
      and "head_moved" or out:find("not mergeable") and "not_mergeable" or "gh_failed"
    return nil, c, "gh pr merge failed: " .. said(out, 1000)
  end
  -- What GitHub says now: exit 0 also means "added to the merge queue". Still
  -- open is queued; a read that fails says nothing, so the outcome is unknown
  -- and never called merged (BMUX-277). `merge` on the status is dropped by
  -- the next read, which knows.
  local after = M.status(row)
  local merge = not after and "unknown" or after.state == "open" and "queued" or nil
  after = after or st
  after.merge = merge
  return { merged = after.state == "merged", queued = merge == "queued" or nil, unknown = merge == "unknown" or nil,
    number = st.number, url = st.url, method = method, sha = st.head_sha, status = M.brief(after) }, nil, nil, after
end

-- ---- the poll ----------------------------------------------------------------------------
-- Poller.new{list = fn() -> rows, busy = fn(id), on_status = fn(id, st, prev, changed),
--   on_error = fn(id, code, why), now = fn() -> seconds, spawn = fn(work, done)}
-- A row with pr_lookup = true has no PR yet: its branch is looked up instead
-- (lookup), and finding none only backs off, with no deadline. List those after the linked ones.
-- tick() starts the polls that are due. Each PR has {interval, next_at,
-- last_change, inflight, state}; a PR that is merged or closed, or has not
-- changed for WATCH_DEADLINE_S, is no longer polled (state stopped|expired)
-- until something wakes it (a refresh, a new PR, a watch turned on).
local Poller = {}
Poller.__index = Poller
M.Poller = Poller

function Poller.new(o)
  local p = setmetatable({ o = o, w = {}, calls = {} }, Poller)
  return p
end

function Poller:now() return self.o.now and self.o.now() or os.time() end

function Poller:budget()
  local now = self:now()
  local keep = {}
  for _, t in ipairs(self.calls) do if now - t < 60 then keep[#keep + 1] = t end end
  self.calls = keep
  return #keep < M.CALLS_PER_MIN
end

-- take() -> true when a gh call may be made now, and it is counted
function Poller:take()
  if not self:budget() then return false end
  self.calls[#self.calls + 1] = self:now()
  return true
end

-- fresh(id) -> the last status, when it was read within REFRESH_TTL_S and
-- nothing has woken the poll since
function Poller:fresh(id)
  local e = self.w[id]
  if e and e.last and e.read_at and self:now() - e.read_at < M.REFRESH_TTL_S then return e.last end
  return nil
end

function Poller:entry(id)
  local e = self.w[id]
  if not e then
    e = { interval = M.POLL_MIN_S, next_at = self:now(), last_change = self:now(), state = "polling" }
    self.w[id] = e
  end
  return e
end

-- wake(id): poll this PR on the next tick, from the shortest interval
function Poller:wake(id)
  local e = self:entry(id)
  e.interval, e.next_at, e.last_change, e.state = M.POLL_MIN_S, self:now(), self:now(), "polling"
  e.read_at = nil
  e.again = e.inflight       -- a read in flight began before this: read once more
  return e
end

-- forget(id): its PR was unlinked; what is on the branch now is looked up anew
function Poller:forget(id) self.w[id] = nil end

function Poller:view(id)
  local e = self.w[id]
  if not e then return nil end
  return { state = e.state, interval = e.interval, next_at = e.next_at, last_change = e.last_change,
    polled_at = e.polled_at, error = e.error, calls = e.calls or 0 }
end

-- observe(id, status): a status read elsewhere (a refresh, a merge) counts as a poll
function Poller:observe(id, st)
  local e = self:entry(id)
  local now = self:now()
  if M.fingerprint(e.last) ~= M.fingerprint(st) then e.last_change, e.interval = now, M.POLL_MIN_S end
  e.last, e.read_at = st, now
  e.state = (st.state == "merged" or st.state == "closed") and "stopped" or "polling"
  e.next_at = now + e.interval
end

-- one PR's poll finished
function Poller:done(id, st, code, why, lookup)
  local e = self:entry(id)
  e.inflight = nil
  e.polled_at = self:now()
  e.calls = (e.calls or 0) + 1
  local now = self:now()
  if not st then
    -- a lookup that finds no PR on the branch is the usual answer, no error,
    -- and one held back by the budget goes again at the same interval
    e.error = not (lookup and (code == "not_found" or code == "rate_limited")) and { code = code, why = why } or nil
    if code ~= "rate_limited" then e.interval = math.min(e.interval * 2, M.POLL_MAX_S) end
    if code == "not_found" and not lookup then e.state = "stopped" end
    if self.o.on_error and e.error then pcall(self.o.on_error, id, code, why) end
  else
    e.error = nil
    local prev = e.last
    local changed = M.fingerprint(prev) ~= M.fingerprint(st)
    e.last, e.read_at = st, now
    if changed then e.last_change, e.interval = now, M.POLL_MIN_S
    else
      local cap = (st.summary and st.summary.pending or 0) > 0 and M.POLL_PENDING_MAX_S or M.POLL_MAX_S
      e.interval = math.min(e.interval * 2, cap)
    end
    if st.state == "merged" or st.state == "closed" then e.state = "stopped" end
    if self.o.on_status then pcall(self.o.on_status, id, st, prev, changed) end
  end
  -- a thread with no PR yet has nothing that could change: it is looked up,
  -- at the longest interval, for as long as it is listed
  if not lookup and e.state == "polling" and now - e.last_change >= M.WATCH_DEADLINE_S then e.state = "expired" end
  e.next_at = now + e.interval
  if e.again then e.again = nil; self:wake(id) end
end

-- tick() -> number of polls started
function Poller:tick()
  local now, started, lookups = self:now(), 0, 0
  for _, row in ipairs(self.o.list() or {}) do
    local e = self.w[row.id]
    if not e then
      -- first sight: a PR that is already merged or closed is not polled
      local saved = M.saved(row)
      e = self:entry(row.id)
      if saved then
        e.last = saved
        if saved.state == "merged" or saved.state == "closed" then e.state = "stopped" end
      end
    end
    if e.state == "polling" and not e.inflight and now >= e.next_at then
      local id = row.id
      local lookup = row.pr_lookup == true
      if lookup then
        -- lookup() asks git first and takes from the budget only for a gh call
        if not self:budget() or lookups >= M.LOOKUPS_PER_TICK then break end
        lookups = lookups + 1
      elseif not self:take() then break end
      e.inflight = true
      started = started + 1
      self.o.spawn(function()
        if lookup then return M.lookup(row, function() return self:take() end) end
        return M.status(row)
      end, function(st, code, why)
        -- forgotten meanwhile: that answer is about the PR that was unlinked
        if self.w[id] == e then self:done(id, st, code, why, lookup) end
      end)
    end
  end
  return started
end

return M
