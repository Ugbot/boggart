-- The tool rules screen of bmux Threads (BBONE-177): the persisted per-tool
-- Allow/Ask/Block table (lua/toolpolicy.lua) as rows a person can change. A
-- client of GET and POST /permissions/tools like every other surface, so the
-- server judges each entry; nothing here decides a permission. Keys are
-- listed in docs/bmux-ctui.md.
local TP = require 'toolpolicy'
local M = {}

local VERDICT_KEYS = { a = 'allow', s = 'ask', b = 'block' }
local COLORS = { allow = '8ce99a', ask = 'ffa94d', block = 'ff8787' }

local function label(tc, x, y, text, width, fg, bg, attrs)
  if width > 0 then tc.puts(x, y, sys.cell_take(text, width), fg or 'e1e1e6', bg, attrs) end
end
local function clean(s) return (tostring(s or ''):gsub('%c', '?')) end
local function name_of(e) return clean(e.provider) .. '/' .. clean(e.tool) .. ' (' .. clean(e.scope) .. ')' end

-- parse('block mcp:github/delete_* in web') -> entry | nil, why
function M.parse(text)
  local verdict, target, rest = tostring(text or ''):match('^%s*(%S+)%s+(%S+)%s*(.-)%s*$')
  local scope = rest ~= '' and rest and rest:match('^in%s+(.+)$') or nil
  if not target or (rest ~= '' and not scope) then
    return nil, 'A rule reads: allow|ask|block [provider/]tool [in project]'
  end
  local provider, tool = TP.parse_target(target)
  return TP.normalize { scope = scope or TP.GLOBAL, provider = provider, tool = tool, verdict = verdict }
end

function M.install(UI)
  function UI:policy_answer(what)
    return function(why, value)
      if self.closed or not self.rules then return end
      self.rules.busy = nil
      if why then self:note('Tool rules: ' .. tostring(why.message or why.kind or 'request failed'))
      else
        self.rules.list = type(value) == 'table' and type(value.entries) == 'table' and value.entries or {}
        self.rules.index = math.max(1, math.min(self.rules.index, #self.rules.list))
        self.rules.loaded = true
        if what then self:note(what) end
      end
      self:dirty()
    end
  end

  function UI:open_rules()
    self.rules = { list = {}, index = 1 }; self.message = nil
    self:start()
    if self.client then self.rules.busy = true; self.client:tool_rules(self:policy_answer()) end
    self:dirty()
  end

  function UI:write_rule(entry, verdict)
    if not self.client or self.rules.busy then self:note('Still waiting for the last change'); return end
    self.rules.busy = true
    self.client:set_tool_rule({ scope = entry.scope, provider = entry.provider, tool = entry.tool, verdict = verdict },
      self:policy_answer((verdict == 'default' and 'Cleared ' or verdict .. ' ') .. name_of(entry)))
  end

  -- allow opens something, so it is confirmed; ask, block and clear are not
  function UI:change_rule(entry, verdict)
    if verdict == 'allow' then
      self:ask_confirm('Run ' .. name_of(entry) .. ' without asking?', function()
        self.confirm = nil; self:write_rule(entry, verdict)
      end)
    else self:write_rule(entry, verdict) end
  end

  function UI:rules_input(e)
    if e.type ~= 'key' then return end
    local r = self.rules
    if e.key == 'esc' or e.char == 'q' then self.rules = nil; self:dirty(); return end
    if e.key == 'up' or e.char == 'k' then r.index = math.max(1, r.index - 1); self:dirty(); return end
    if e.key == 'down' or e.char == 'j' then r.index = math.min(math.max(1, #r.list), r.index + 1); self:dirty(); return end
    if e.char == 'R' then self:open_rules(); return end
    if e.char == 'n' then
      self:edit('New rule: allow|ask|block [provider/]tool [in project]', function(text)
        local entry, why = M.parse(text)
        if not entry then self:note(why); return end
        self.editor = nil
        self:change_rule(entry, entry.verdict)
      end)
      return
    end
    local entry = r.list[r.index]
    if not entry then return end
    if e.char == 'x' then self:change_rule(entry, 'default'); return end
    local verdict = VERDICT_KEYS[e.char or '']
    if verdict and verdict ~= entry.verdict then self:change_rule(entry, verdict) end
  end

  function UI:draw_rules(tc, w, h)
    local r = self.rules
    label(tc, 0, 0, ' Bmux | Tool rules | ' .. #r.list, w, '93ddfa', nil, { bold = true })
    label(tc, 0, h - 1, self.confirm and self.confirm.text or self.message
      or 'j/k select | a allow | s ask | b block | x clear | n new | R refresh | q back', w, 'ffa94d')
    if #r.list == 0 then
      label(tc, 0, 2, r.loaded and 'No rules: every tool follows the mode.' or 'Loading...', w, '6b6b72')
      return
    end
    local room = math.max(1, h - 2)
    local first = math.max(1, r.index - room + 1)
    for i = first, math.min(#r.list, first + room - 1) do
      local e, y, sel = r.list[i], 1 + i - first, i == r.index
      label(tc, 0, y, string.format('%s %-5s  %s', sel and '>' or ' ', clean(e.verdict), name_of(e)), w,
        COLORS[e.verdict], sel and '1c2b36' or nil, sel and { bold = true } or nil)
    end
  end
end

return M
