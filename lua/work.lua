-- work.lua -- blocking work off the loop thread (docs/async.md step 6).
--
-- The scheduler sleeps in one uv.run, so a synchronous file read, a hash of a
-- large file or a git run on that thread stops every agent, the TUI and the
-- serve until it returns. The C side (src/lwork.c, and git's ops in
-- src/lgit.c) can run such work on libuv's threadpool as a job; this module
-- decides when to, and waits for it the way the scheduler understands:
-- yield("io", job) until it is done.
--
--   sys.work(kind, ...)        read_file | write_file | sha256_file |
--                              json_decode_file; see src/lwork.c
--   work.offloop_ok()          may this caller yield for work right now?
--   work.await(job)            -> job:result(), yielding until it is done
--   work.atomic(fn, ...)       run fn with no off-loop yields in it
--
-- When work yields: only on a scheduler actor's own coroutine, resumed by
-- lua/sched.lua. A coroutine the actor made for itself (an iterator, a
-- generator) is resumed by its maker, which knows nothing of "io" yields, so
-- there the work runs inline as before; so does everything at the top level
-- (--eval, boot) and in a loop callback (a serve route), which cannot yield.
--
-- What a yield costs a caller: other actors run while it waits. Code that
-- relies on nothing else running between two steps (a turn's end marking the
-- thread idle around its checkpoint) wraps them in work.atomic.
local M = {}

local wc = package.loaded.work_c

-- coroutine -> depth of work.atomic sections it is inside
local atomic = setmetatable({}, { __mode = "k" })

function M.offloop_ok()
  if not wc then return false end
  local co, main = coroutine.running()
  if main or not coroutine.isyieldable() or atomic[co] then return false end
  local sched = package.loaded.sched
  local id = sched and sched.current()
  local a = id ~= nil and sched.by_id[id] or nil
  return a ~= nil and a.co == co
end

function M.await(job)
  -- "io": lua/sched.lua resumes io actors on each sweep and, with nothing
  -- runnable, sleeps in uv.run("once"); a threadpool completion wakes it.
  while not job:done() do coroutine.yield("io", job) end
  return job:result()
end

function M.atomic(fn, ...)
  local co, main = coroutine.running()
  if main then return fn(...) end
  atomic[co] = (atomic[co] or 0) + 1
  local res = table.pack(pcall(fn, ...))
  atomic[co] = atomic[co] - 1
  if atomic[co] == 0 then atomic[co] = nil end
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

local function c_work(kind, ...)
  if not wc then error("sys.work: the C work module is not loaded", 2) end
  if M.offloop_ok() then return M.await(wc.start(kind, ...)) end
  return wc.sync(kind, ...)
end

-- sys.work(kind, ...): the kind's results. json_decode_file reads on the
-- pool and decodes here (tables can only be made on the loop thread); a
-- missing file is nil, err and a bad document nil, "json decode error ...".
function M.run(kind, ...)
  if kind == "json_decode_file" then
    local data, err = c_work("read_file", ...)
    if not data then return nil, err end
    local ok, v = pcall(require("json").decode, data)
    if not ok then return nil, tostring(v) end
    return v
  end
  return c_work(kind, ...)
end

-- The git capability's ops that can run on the pool (src/lgit.c git.start).
-- On an actor each becomes start + await; anywhere else it is the C call as
-- it always was. Same arguments, same results, same errors.
M.GIT_OPS = { "run", "read", "snapshot", "checkpoint", "restore", "diff", "diff_stat",
  "is_repo", "current_branch", "worktree_add", "worktree_remove", "worktree_list" }

function M.wrap_git(g)
  if type(g) ~= "table" or type(g.start) ~= "function" or g._sync then return end
  local sync = {}
  for _, op in ipairs(M.GIT_OPS) do
    local f = g[op]
    if type(f) == "function" then
      sync[op] = f
      g[op] = function(...)
        if M.offloop_ok() then return M.await(g.start(op, ...)) end
        return f(...)
      end
    end
  end
  -- the C calls, for a caller that must not yield whatever it runs on
  g._sync = sync
end

return M
