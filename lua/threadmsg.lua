-- threadmsg.lua -- the words a thread's commit and pull request carry when the
-- caller gives none (BMUX-193): a commit message written from the worktree's
-- diff, and a PR title and body written from the branch's commits, both by the
-- `utility` route (lua/route.lua: the cheap bookkeeping seat, else the
-- session's model) and in the repository's own style (its recent subjects,
-- its pull request template).
--
--   commit_message(cwd) -> message, meta | nil, why
--   pr_text(cwd, since, opts) -> {title, body}, meta | nil, why
--   fallback_commit(cwd) -> message     no model: a subject from the file list
--
-- The model is asked through M.chat_impl(system, user, route) -> text, a seam
-- tests replace (as judge.chat_impl). A model that fails, or answers with
-- nothing usable, is not an error the caller sees: threadops falls back to a
-- message built from the file list (commit) or the commit subjects and stat
-- (PR), so a commit or a PR never fails because a model was unavailable.
--
-- What reaches the model is the diff, capped at PATCH_MAX bytes, and the
-- subjects of recent commits; the text it returns is cut to one subject line
-- of at most SUBJECT_MAX characters, plus an optional body.
local M = {}

M.SUBJECT_MAX = 72
M.PATCH_MAX = 12 * 1024
M.BODY_MAX = 8 * 1024
M.STYLE_SUBJECTS = 12         -- recent subjects shown as the repository's style
M.TEMPLATE_MAX = 2048

local function git(cwd, args)
  local out, code = require("ship").git_any(cwd, args)
  if out == nil or code ~= 0 then return nil end
  return (tostring(out):gsub("%s+$", ""))
end

-- control bytes never go to a model or into a commit
local function clean(s) return (tostring(s or ""):gsub("\27%[[%d;?]*[%a]", ""):gsub("[%z\1-\8\11-\12\14-\31\127]", "")) end

local function cap(s, n)
  s = tostring(s or "")
  if #s <= n then return s end
  return s:sub(1, n) .. "\n[... cut at " .. n .. " bytes]"
end

-- Overridable: chat_impl(system, user, route) -> text
function M.chat_impl(system, user, route)
  local api = require("api")
  local msg = api.stream_async({
    model = route.model, max_tokens = 1024, system = system,
    messages = { { role = "user", content = user } }, stream = true,
  }, nil, nil, route)
  return api.msg_text(msg)
end

local function ask(system, user)
  local okr, route = pcall(function() return require("route").utility() end)
  if not okr or type(route) ~= "table" then return nil, "no model route: " .. tostring(route) end
  local ok, text = pcall(M.chat_impl, system, user, route)
  if not ok then return nil, "the model failed: " .. tostring(text) end
  if type(text) ~= "string" or not text:find("%S") then return nil, "the model wrote nothing" end
  return text, { model = route.model, route = route.name }
end

-- The repository's own style: its recent commit subjects, newest first.
function M.style(cwd)
  local s = git(cwd, { "log", "-n", tostring(M.STYLE_SUBJECTS), "--no-merges", "--format=%s" })
  return s and clean(s) or ""
end

-- subject(line) -> one line of at most SUBJECT_MAX characters, cut at a word
-- where it can be: quotes, backticks and a "Subject:" label a model adds are
-- dropped.
function M.subject(line)
  line = clean(line):gsub("^%s+", ""):gsub("%s+$", "")
  line = line:gsub("^[Ss]ubject:%s*", ""):gsub("^[Tt]itle:%s*", "")
  line = line:gsub("^#+%s*", ""):gsub("^[`\"']+", ""):gsub("[`\"']+$", "")
  line = line:gsub("%s+", " ")
  if #line > M.SUBJECT_MAX then
    local cut = line:sub(1, (utf8.offset(line, 0, M.SUBJECT_MAX + 1) or M.SUBJECT_MAX + 1) - 1)
    local at = cut:match("^.*()%s")
    line = (at and at > M.SUBJECT_MAX / 2) and cut:sub(1, at - 1) or cut
  end
  return (line:gsub("[%s.]+$", ""))
end

-- split(text) -> subject, body: the first non-empty line, then the rest
local function split(text)
  text = clean(text):gsub("\r", "")
  -- a model that fences its answer: keep what is inside the fence
  local inner = text:match("^%s*```[%w]*\n(.-)\n```%s*$")
  if inner then text = inner end
  local first, rest = text:match("^%s*([^\n]+)\n?(.*)$")
  if not first then return nil end
  local subj = M.subject(first)
  if subj == "" then return nil end
  rest = (rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  return subj, rest ~= "" and rest:sub(1, M.BODY_MAX) or nil
end
M._split = split

-- Names as they are: without these git writes one that is not ASCII as "\303\251".
local PLAIN = { "-c", "core.quotePath=false" }

-- the worktree's pending change: names (untracked included), stat and patch
local function pending(cwd)
  local names, from = {}, false
  local st = git(cwd, { "status", "--porcelain", "-z", "--untracked-files=all" }) or ""
  for rec in st:gmatch("[^%z]+") do
    if from then from = false      -- the old name of the rename before it
    else
      names[#names + 1] = rec:sub(4)
      from = rec:sub(1, 2):find("[RC]") ~= nil
    end
  end
  local stat = git(cwd, { PLAIN[1], PLAIN[2], "diff", "HEAD", "--stat" }) or ""
  local patch = git(cwd, { PLAIN[1], PLAIN[2], "diff", "HEAD" }) or ""
  return names, stat, patch
end

-- fallback_commit(cwd) -> message: a subject that names what changed, for
-- when no model answers.
function M.fallback_commit(cwd)
  local names = pending(cwd)
  if #names == 0 then return "Update files" end
  if #names == 1 then return M.subject("Update " .. names[1]) end
  if #names <= 3 then return M.subject("Update " .. table.concat(names, ", ")) end
  -- the directory they share, when they share one
  local dir = names[1]:match("^(.*)/")
  for _, n in ipairs(names) do
    if not dir or n:sub(1, #dir + 1) ~= dir .. "/" then dir = nil; break end
  end
  return M.subject("Update " .. #names .. " files" .. (dir and (" in " .. dir) or ""))
end

local COMMIT_SYSTEM = [[
You write git commit messages. Answer with the message only: a subject line of
at most 72 characters in the imperative mood ("Add", "Fix", not "Added"),
matching the style of the repository's recent subjects (prefixes such as
"area: " included when they use them), then optionally a blank line and a short
body that says why. No quotes, no code fences, no preamble.]]

-- commit_message(cwd) -> message, meta | nil, why
function M.commit_message(cwd)
  local names, stat, patch = pending(cwd)
  if #names == 0 then return nil, "nothing to commit" end
  -- new files are not in `git diff HEAD`: their first lines, as added lines,
  -- so the model sees what they are and not only their names
  local untracked = {}
  local st = git(cwd, { "ls-files", "-z", "--others", "--exclude-standard" }) or ""
  for n in st:gmatch("[^%z]+") do
    untracked[#untracked + 1] = n
    if #untracked <= 20 and #patch < M.PATCH_MAX then
      local f = io.open(cwd .. "/" .. n, "rb")
      local head = f and f:read(2048); if f then f:close() end
      if head and not head:find("%z") then
        patch = patch .. "\n--- /dev/null\n+++ b/" .. n .. "\n" .. head:gsub("[^\n]+", "+%0")
      end
    end
  end
  local user = "RECENT SUBJECTS IN THIS REPOSITORY:\n" .. M.style(cwd)
    .. "\n\nFILES CHANGED:\n" .. clean(table.concat(names, "\n"))
    .. (stat ~= "" and ("\n\nSTAT:\n" .. clean(stat)) or "")
    .. (#untracked > 0 and ("\n\nNEW FILES:\n" .. clean(table.concat(untracked, "\n"))) or "")
    .. "\n\nDIFF:\n" .. cap(clean(patch), M.PATCH_MAX)
  local text, meta = ask(COMMIT_SYSTEM, user)
  if not text then return nil, meta end
  local subj, body = split(text)
  if not subj then return nil, "the model wrote no subject" end
  return body and (subj .. "\n\n" .. body) or subj, meta
end

local PR_SYSTEM = [[
You write pull request descriptions. Answer with the title on the first line
(at most 72 characters, no prefix such as "Title:"), then a blank line, then
the body in Markdown: what changed and why, a short list of the main changes,
and how it was tested when the commits say. If the repository has a pull
request template, fill in its sections. No code fences around the answer.]]

-- the repository's pull request template, when it has one
local function template(cwd)
  for _, p in ipairs({ ".github/pull_request_template.md", ".github/PULL_REQUEST_TEMPLATE.md",
    "pull_request_template.md", "docs/pull_request_template.md" }) do
    local f = io.open(cwd .. "/" .. p, "rb")
    if f then
      local s = f:read(M.TEMPLATE_MAX); f:close()
      if s and s:find("%S") then return clean(s) end
    end
  end
  return nil
end

-- pr_text(cwd, since, {title?, thread_title?}) -> {title, body}, meta | nil, why
-- since: the commit the branch left its base at. opts.title, when given, is
-- kept and only the body is written.
function M.pr_text(cwd, since, opts)
  opts = opts or {}
  local log = git(cwd, { "log", "--reverse", "--format=%s%n%n%b%n---", since .. "..HEAD" }) or ""
  if log == "" then return nil, "no commits since " .. tostring(since) end
  local stat = git(cwd, { "diff", "--stat", since .. "..HEAD" }) or ""
  local patch = git(cwd, { "diff", since .. "..HEAD" }) or ""
  local tpl = template(cwd)
  local user = (opts.thread_title and ("THREAD: " .. clean(opts.thread_title) .. "\n\n") or "")
    .. (opts.title and ("THE TITLE IS FIXED: " .. clean(opts.title) .. "\n\n") or "")
    .. "COMMITS:\n" .. cap(clean(log), 4096)
    .. (stat ~= "" and ("\n\nSTAT:\n" .. clean(stat)) or "")
    .. (tpl and ("\n\nPULL REQUEST TEMPLATE:\n" .. tpl) or "")
    .. "\n\nDIFF:\n" .. cap(clean(patch), M.PATCH_MAX)
  local text, meta = ask(PR_SYSTEM, user)
  if not text then return nil, meta end
  local title, body = split(text)
  if not title then return nil, "the model wrote no title" end
  if opts.title then title = opts.title end
  return { title = title, body = body or "" }, meta
end

return M
