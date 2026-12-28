-- skill: git_worktree -- isolate parallel agents in their own git worktrees, and
-- checkpoint every turn so any change is reversible.
--
-- The git *tooling* is the C `git` capability (src/lgit.c): checkpoints only ever
-- write hidden refs under refs/boggart/, and the worktree lifecycle is fixed
-- below the line the agent can rewrite -- a safety net the agent cannot cut. This
-- skill is the *policy* over that tooling, in Lua: when to branch work into a
-- worktree, and the discipline of always tearing one down.

-- worktrees() -> the checkouts there are, as { path, branch }, or nil
local function worktrees()
  local ok, text, code = pcall(function() return git.run(".", { "worktree", "list", "--porcelain" }) end)
  if not ok or type(text) ~= "string" or code ~= 0 then return nil end
  local list = {}
  for line in text:gmatch("[^\n]+") do
    local path, branch = line:match("^worktree (.+)$"), line:match("^branch refs/heads/(.+)$")
    if path then list[#list + 1] = { path = path }
    elseif branch and list[#list] then list[#list].branch = branch end
  end
  return list
end

return {
  description = "Run parallel work in isolated git worktrees, with per-turn checkpoints.",
  instructions = [[
Use this when several sub-agents will edit the same repository at once, or when a
change is risky and you want a clean undo.

Isolation (worktrees), via the `worktree` tool:
- Give each concurrent sub-agent its OWN worktree: `worktree op=add path=<dir>`
  makes a separate checkout that cannot collide with the main tree or another
  agent's. It is recorded as a managed thread (a row, a turn-0 checkpoint, a
  project root). Have the child work only inside its worktree.
- Each worktree is on its own NEW task branch (`branch=<name>`, default
  `boggart/<dir name>`), so the child's commits land on that branch and can be
  pushed or turned into a PR as they are; the user's branches do not move. A
  branch that already exists is refused, never reset: pick another name. Use
  `detach=true` only for a read-only look where no commits will be made.
- ALWAYS tear one down when the child is done or has failed: `worktree op=remove
  path=<dir>`. A leaked worktree is a mess for the user. If you added it, you
  remove it -- including on error. Removing the worktree keeps its branch, so
  committed work survives the teardown.
- `worktree op=list` shows what is checked out where.
- When agents must share ONE tree instead, coordinate with the claim/release
  tools (the shared edit blackboard) so two agents do not write one file at once.

Checkpoints (undo), via the `checkpoint` / `restore` / `git_diff` tools:
- Before a risky edit, and at the end of a turn, run `checkpoint label=<name>`.
  It snapshots the whole tree (including new files) to a hidden ref and touches
  nothing else -- not HEAD, not your branch, not the index -- and returns a sha.
- To undo, `restore sha=<sha>` resets the working tree to that checkpoint without
  rewriting history. `git_diff ref=<sha>` shows what changed since.
- Every turn end is checkpointed for you as well. `history` lists checkpoints
  newest first with the files each one changed; `history path=<file>` finds the
  ones that touched a file, so "put it back how it was" is history, then restore.
- Checkpoints live under refs/boggart/ and are invisible to `git branch`, so they
  never clutter the user's history.

Keep the user's own git workflow intact: do not commit to their branches, move
HEAD, or force-push as part of this skill; commit on the worktree's task branch. Checkpoints and worktrees are yours to
manage; the user's commits are theirs.
]],
  tools = {
    "checkpoint", "restore", "git_diff", "history", "worktree",
    "read", "write", "edit", "bash", "list",
    "claim", "release", "claims",
    "spawn", "await", "send",
  },

  -- before: the worktrees there already are, so finally names only the ones
  -- this run added.
  before = function()
    local list = worktrees()
    if not list then return {} end
    local had = {}
    for _, w in ipairs(list) do had[w.path] = true end
    return { set = { worktrees_before = had } }
  end,

  -- finally: the teardown discipline as code, not "the model remembered." A
  -- worktree leaked on error is a mess for the user, so on the way out this
  -- lists worktrees and warns about any this run left standing, on a branch or
  -- detached. It warns rather than auto-removing: a worktree may hold a
  -- child's unfinished work, and deleting that silently is worse than naming
  -- it. Always runs, even after a raise.
  finally = function(ctx, res)
    local had = type(ctx) == "table" and ctx.worktrees_before
    local list = had and type(res) == "string" and worktrees()
    if not list then return res end
    local left = {}
    for _, w in ipairs(list) do
      if not had[w.path] then left[#left + 1] = w.path .. (w.branch and " on " .. w.branch or " (detached)") end
    end
    if #left == 0 then return res end
    return res .. "\n\n(worktree note: " .. #left .. " extra worktree(s) still checked out; "
      .. "`worktree op=remove` each one that is finished with: " .. table.concat(left, ", ") .. ")"
  end,
}
