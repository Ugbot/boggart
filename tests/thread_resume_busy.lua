-- thread_resume_busy: POST /threads/:id/resume on one thread while another
-- thread's turn runs in the same serve. It answered 409 "a turn is running"
-- for every thread as long as any turn ran, so picking a second thread back up
-- meant waiting for the first to finish. Real HTTP against `boggart serve`,
-- the stand-in Messages API.
--
--   * an archived thread is unarchived, and its next prompt runs in its worktree
--   * a thread that has had no turn resumes too (it has no session yet)
--   * the running thread itself, and a child thread at work, answer 409
--   * the running turn keeps its session and its directory: what it writes
--     after the other thread was resumed lands in its own worktree
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("thread_resume_busy")
local ck, eq = F.ck, F.eq
local go = F.root .. "/go"

F.start_model({ routes = {
  { match = "HOLDER", replies = {
    { tool_use = { id = "toolu_h0", name = "spawn", input = { task = "KID stays", name = "kid" } } },
    { wait_file = go, tool_use = { id = "toolu_h1", name = "write", input = { path = "holder.txt", content = "h\n" } } },
    { text = "holder done" } } },
  { match = "KID", replies = { { hang = true } } },
  { match = "OTHER", replies = {
    { text = "other one" },
    { tool_use = { id = "toolu_o1", name = "write", input = { path = "other.txt", content = "o\n" } } },
    { text = "other two" } } },
} })
F.env = F.env .. " BOGGART_PERM_MODE=auto"

local function thread(id) local s, b = F.http("GET", "/threads/" .. id); return s == 200 and b.thread or {} end
local function idle(id)
  return F.wait_for(function() return thread(id).active_turn == json.null end, 600)
end
local function open(title)
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = title })
  eq(s, 201, "open " .. title)
  return b.thread
end
local function prompt(id, text) eq((F.http("POST", "/threads/" .. id .. "/prompt", { text = text })), 202, "prompt " .. text) end
local function resume(id) return F.http("POST", "/threads/" .. id .. "/resume", {}) end

F.finish(xpcall(function()
  if not F.start_serve() then return end
  local other, fresh, holder = open("other"), open("fresh"), open("holder")
  prompt(other.id, "OTHER")
  idle(other.id)
  local s, b = F.http("PATCH", "/threads/" .. other.id, { archived = true })
  eq(s, 200, "archive the finished thread")

  prompt(holder.id, "HOLDER")
  local kid = F.wait_for(function()
    local s2, c = F.http("GET", "/threads/" .. holder.id .. "/children")
    return s2 == 200 and c.children and c.children[1]
  end, 600)
  ck(kid, "the holder's turn runs, with a child thread")

  s, b = resume(other.id)
  eq(s, 200, "another thread resumes while it runs [" .. F.oneline(json.encode(b)) .. "]")
  eq(b.thread and b.thread.state, "idle", "it is unarchived")
  ck(type(b.sid) == "string" and #(b.turns or {}) == 2, "with its session and its turn")
  s, b = resume(fresh.id)
  eq(s, 200, "a thread with no turn yet resumes")
  eq(b.sid, json.null, "and has no session")
  s, b = resume(holder.id)
  eq(s, 409, "the running thread does not")
  eq(b.code, "turn_active", "because its turn is active")
  s, b = resume(kid.id)
  eq(s, 409, "nor does a child thread at work [" .. F.oneline(json.encode(b)) .. "]")

  prompt(other.id, "go on")
  F.write(go, "")
  idle(holder.id); idle(other.id)
  local h, o = thread(holder.id), thread(other.id)
  ck(F.read(h.cwd .. "/holder.txt") == "h\n", "the running turn went on in its own worktree")
  ck(F.read(o.cwd .. "/other.txt") == "o\n", "the resumed thread's turn ran in its own")
  ck(not F.read(o.cwd .. "/holder.txt") and not F.read(h.cwd .. "/other.txt"), "and neither in the other's")
  s, b = F.http("GET", "/threads/" .. other.id .. "/history")
  local seen = json.encode(b)
  ck(seen:find("other one", 1, true) and seen:find("other two", 1, true) and not seen:find("holder", 1, true),
    "on its own conversation [" .. F.oneline(seen) .. "]")
end, debug.traceback))
