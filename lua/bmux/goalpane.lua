-- goalpane.lua -- the goal navigator both bmux and Studio draw (BSWARM-15).
--
-- The selection is not kept here. It belongs to the goal on the serve
-- (lua/goalnav.lua, GET/POST /goals/:id/nav), so the cTUI, Studio and the
-- REPL's /goal nav all show and move the same one. This holds only the last
-- answer, turns a key or a click into the op the serve applies, and re-reads
-- while it is open so a move made on another surface shows up here.
--
--   P = goalpane.new{client = threadclient, surface = 'bmux'|'studio', on_change = fn}
--   P:load_goals()              GET /goals
--   P:open(goal_id)             GET /goals/:id/nav
--   P:key(name) -> handled      j/k/up/down move, a jump to the next input
--                               needed, b back to its review evidence,
--                               R re-read
--   P:click(index)              select the row drawn at index (pointer)
--   P:tick(now)                 re-read every POLL seconds while open
--   P.goals, P.nav, P.error     what to draw
local M = {}; local P = {}; P.__index = P
M.POLL = 2.0

function M.new(o)
  return setmetatable({ client = o.client, surface = o.surface or 'bmux', on_change = o.on_change or function() end,
    goals = {}, nav = nil, goal_id = nil, error = nil, stamp = -math.huge }, P)
end

local function problem(why)
  if type(why) ~= 'table' then return tostring(why) end
  return tostring(why.message or why.code or why.kind or 'request failed')
end

function P:changed() self.on_change(self) end

function P:load_goals(cb)
  if not self.client then return end
  self.client:goals(function(why, value)
    if why then self.error = problem(why)
    else self.error = nil; self.goals = type(value) == 'table' and type(value.goals) == 'table' and value.goals or {} end
    self:changed(); if cb then cb(why) end
  end)
end

-- A reply carries the whole state: rows and the shared selection.
function P:take(why, value, cb)
  if why then self.error = problem(why)
  else
    self.error = nil
    local nav = type(value) == 'table' and value.nav or nil
    if type(nav) == 'table' and nav.goal_id == self.goal_id then self.nav = nav end
  end
  self:changed(); if cb then cb(why) end
end

function P:open(goal_id, cb)
  self.goal_id, self.nav, self.error = goal_id, nil, nil
  self:refresh(cb)
end

function P:refresh(cb, now)
  if not (self.client and self.goal_id) then return end
  self.stamp = now or self.stamp
  self.client:goal_nav(self.goal_id, function(why, value) self:take(why, value, cb) end)
end

function P:op(op, cb)
  if not (self.client and self.goal_id) then return end
  op.surface = self.surface
  self.client:goal_nav_op(self.goal_id, op, function(why, value) self:take(why, value, cb) end)
end

function P:rows() return self.nav and self.nav.rows or {} end
function P:selected()
  local nav = self.nav
  if not nav then return nil end
  for _, r in ipairs(nav.rows or {}) do if r.key == nav.selected then return r end end
end

function P:key(name, cb)
  if name == 'j' or name == 'down' then self:op({ op = 'move', delta = 1 }, cb)
  elseif name == 'k' or name == 'up' then self:op({ op = 'move', delta = -1 }, cb)
  elseif name == 'a' then self:op({ op = 'jump' }, cb)
  elseif name == 'b' then self:op({ op = 'back' }, cb)
  elseif name == 'R' then self:refresh(cb)
  else return false end
  return true
end

function P:click(index, cb)
  local r = self:rows()[index]
  if not r then return false end
  self:op({ op = 'select', key = r.key }, cb)
  return true
end

function P:tick(now)
  if self.goal_id and now - self.stamp >= M.POLL then self:refresh(nil, now) end
end

return M
