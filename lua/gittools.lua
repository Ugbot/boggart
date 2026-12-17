-- gittools.lua -- the model-facing tools over the C `git` capability.
--
-- The git tooling itself is C (src/lgit.c, the `git` global): spawning git,
-- the refs/boggart/ ref policy, the untracked-safe checkpoint. These are the
-- thin Lua wrappers that put that capability in front of the MODEL as ordinary
-- tools (the model calls tools, not C functions), gated by the git_worktree
-- skill. Keep them thin: the policy lives in C, on purpose, where the agent
-- cannot rewrite the safety net.
local M = {}

-- boggart runs in the project directory, so "." is the repo. A future workspace
-- capability can widen this to an explicit root.
local function repo() return "." end

local function have_git()
  return type(_G.git) == "table" and type(_G.git.checkpoint) == "function"
end

local function sanitize(label)
  if type(label) ~= "string" or label == "" then return tostring(os.time()) end
  return (label:gsub("[^%w_%-%.]", "_"))
end

-- The default branch for a worktree at `path`: boggart/<its directory name>,
-- made ref-safe (no leading dots, no "..", no ".lock" suffix). git still has
-- the last word through check-ref-format in the C capability.
local function task_branch(path)
  local name = sanitize(tostring(path):gsub("/+$", ""):match("([^/]*)$"))
  name = name:gsub("%.%.+", "_"):gsub("^%.+", ""):gsub("%.lock$", "_lock"):gsub("%.$", "_")
  if name == "" then name = tostring(os.time()) end
  return "boggart/" .. name
end

M.tools = {
  checkpoint = {
    description = "Snapshot the whole working tree (including new files) to a hidden "
      .. "git ref, so this point is restorable. Touches nothing else -- not HEAD, not "
      .. "your branch, not the index. Returns a sha. Take one before a risky edit and "
      .. "at the end of a turn.",
    input_schema = { type = "object",
      properties = { label = { type = "string", description = "a name for this checkpoint" } } },
    run = function(a)
      if not have_git() then return "Tool error: [host_capability_error] git capability unavailable" end
      local ref = "refs/boggart/checkpoints/" .. sanitize(a.label)
      local sha, err = git.checkpoint(repo(), ref)
      if not sha then return "Tool error: [host_capability_error] " .. tostring(err) end
      return string.format("checkpoint '%s' -> %s (%s)", sanitize(a.label), sha:sub(1, 12), ref)
    end,
  },

  restore = {
    description = "Undo: reset the working tree to a checkpoint sha (or any git ref) "
      .. "without rewriting history or moving your branch. Use checkpoint first, and "
      .. "git_diff to see what would change.",
    input_schema = { type = "object",
      properties = { sha = { type = "string", description = "a checkpoint sha or ref" } },
      required = { "sha" } },
    run = function(a)
      if not have_git() then return "Tool error: [host_capability_error] git capability unavailable" end
      if type(a.sha) ~= "string" then return "Tool error: [validation_error] restore requires 'sha'" end
      local ok, err = git.restore(repo(), a.sha)
      if not ok then return "Tool error: [host_capability_error] " .. tostring(err) end
      return "restored working tree to " .. a.sha:sub(1, 12)
    end,
  },

  git_diff = {
    description = "Show what changed in the working tree versus a checkpoint sha, a "
      .. "ref, or HEAD (the default).",
    input_schema = { type = "object",
      properties = { ref = { type = "string", description = "sha/ref to diff against (default HEAD)" } } },
    run = function(a)
      if not have_git() then return "Tool error: [host_capability_error] git capability unavailable" end
      local out, code = git.diff(repo(), a.ref)
      if out == nil then return "Tool error: [host_capability_error] " .. tostring(code) end
      return out ~= "" and out or "(no differences)"
    end,
  },

  worktree = {
    description = "Isolate parallel work: op=add makes a separate checkout at 'path' "
      .. "(from 'ref', default HEAD) that cannot collide with other agents, on a NEW "
      .. "task branch ('branch', default boggart/<directory name>) so its commits can "
      .. "be pushed and reviewed as they are; an existing branch is refused, never "
      .. "reset. detach=true creates no branch (a plain checkout of ref, detached at "
      .. "HEAD by default) for read-only looks. "
      .. "op=remove tears one down (always remove what you add; the branch stays); "
      .. "op=list shows current worktrees.",
    input_schema = { type = "object",
      properties = {
        op = { type = "string", description = "add | remove | list" },
        path = { type = "string" },
        ref = { type = "string", description = "start point (default HEAD)" },
        branch = { type = "string",
          description = "add: the new branch to create (default boggart/<basename of path>)" },
        detach = { type = "boolean",
          description = "add: create no branch; a plain checkout of ref (detached for HEAD or a sha)" },
      }, required = { "op" } },
    run = function(a)
      if not have_git() then return "Tool error: [host_capability_error] git capability unavailable" end
      if a.op == "list" then
        local out, code = git.worktree_list(repo())
        if out == nil then return "Tool error: [host_capability_error] " .. tostring(code) end
        return out ~= "" and out or "(no worktrees)"
      elseif a.op == "add" then
        if type(a.path) ~= "string" then return "Tool error: [validation_error] add needs 'path'" end
        if a.branch ~= nil and type(a.branch) ~= "string" then
          return "Tool error: [validation_error] 'branch' must be a string"
        end
        if a.detach and a.branch then
          return "Tool error: [validation_error] give 'branch' or detach=true, not both"
        end
        local okp, proj = pcall(require, "project")
        if not (okp and type(proj) == "table") then proj = nil end
        local function root_note(path)
          if proj and proj.is_global and not proj.is_global() and proj.owns
            and proj.owns(path) then
            return "  (now a root of project '" .. proj.current() .. "')"
          end
          return ""
        end
        if not a.detach then
          -- A branch worktree is a managed thread: a new branch, a thread row,
          -- a turn-0 checkpoint and a project root, made (or rolled back)
          -- together by threadstore, which also stores the path canonical.
          local name = a.path:gsub("/+$", ""):match("([^/]+)$") or a.path
          local branch = a.branch or task_branch(a.path)
          local t, err = require("threadstore").create_worktree{
            repo = repo(), path = a.path, base = a.ref or "HEAD", branch = branch, title = name,
          }
          if not t then
            err = tostring(err)
            -- policy refusals are the caller's to fix
            if err:find("^invalid branch name:") or err:find("^branch exists:")
              or err:find("^base does not resolve:") or err:find("^path exists:") then
              return "Tool error: [validation_error] " .. err
            end
            return "Tool error: [host_capability_error] " .. err
          end
          local note = root_note(t.cwd)
          if err then note = note .. "\nwarning: " .. tostring(err) end
          return "worktree added at " .. a.path .. " on branch " .. t.branch
            .. " (thread " .. t.id .. ")" .. note
        end
        local ok, err = git.worktree_add(repo(), a.path, a.ref or "HEAD", nil)
        if not ok then return "Tool error: [host_capability_error] " .. tostring(err) end
        -- A detached checkout is no thread, but it is still a directory this
        -- project works in, so it joins the project's roots the same way.
        if proj and proj.attach_root then pcall(proj.attach_root, a.path) end
        return "worktree added at " .. a.path .. " (detached at " .. (a.ref or "HEAD") .. ")"
          .. root_note(a.path)
      elseif a.op == "remove" then
        if type(a.path) ~= "string" then return "Tool error: [validation_error] remove needs 'path'" end
        -- Resolve the path while it still exists: roots and thread rows are
        -- stored canonical (project.canon), so /tmp/x and /private/tmp/x, or
        -- a path through a symlink, all name the same worktree.
        local okp, proj = pcall(require, "project")
        if not (okp and type(proj) == "table") then proj = nil end
        local path = (proj and proj.canon and proj.canon(a.path)) or a.path
        -- a thread's worktree is checkpointed first (BMUX-139): whatever the
        -- tree held, untracked files too, stays at refs/boggart/<id>/final
        pcall(function()
          for _, t in ipairs(require("threadstore").by_cwd(path)) do
            if t.managed and t.state ~= "removed" then
              git.checkpoint(path, "refs/boggart/" .. t.id .. "/final")
            end
          end
        end)
        local ok, err = git.worktree_remove(repo(), a.path)
        if not ok then return "Tool error: [host_capability_error] " .. tostring(err) end
        -- ...and stops being a root when it is torn down, so a project's roots
        -- never point at a directory that is no longer there.
        if proj and proj.detach_root then pcall(proj.detach_root, path) end
        pcall(function() require("threadstore").mark_removed(path) end)
        return "worktree removed at " .. a.path
      end
      return "Tool error: [validation_error] op must be add | remove | list"
    end,
  },
}

return M
