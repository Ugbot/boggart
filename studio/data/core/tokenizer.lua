local config = require "core.config"

local tokenizer = {}


local function push_token(t, type, text)
  local prev_type = t[#t-1]
  local prev_text = t[#t]
  if prev_type and (prev_type == type or prev_text:find("^%s*$")) then
    t[#t-1] = type
    t[#t] = prev_text .. text
  else
    table.insert(t, type)
    table.insert(t, text)
  end
end


local function is_escaped(text, idx, esc)
  local byte = esc:byte()
  local count = 0
  for i = idx - 1, 1, -1 do
    if text:byte(i) ~= byte then break end
    count = count + 1
  end
  return count % 2 == 1
end


local function find_non_escaped(text, pattern, offset, esc)
  while true do
    local s, e = text:find(pattern, offset)
    if not s then break end
    if esc and is_escaped(text, s, esc) then
      offset = e + 1
    else
      return s, e
    end
  end
end


-- Subsyntax: a pair may carry `syntax`, naming the language its body is
-- written in. A fenced ```lua block inside markdown is the case that matters:
-- the fence is markdown, the lines between are Lua, and they should look like
-- Lua. `syntax` is either a filename for syntax.get (".lua" style, as lite-xl
-- spells it) or a function of the opening delimiter's text that returns one, so
-- a single fence pattern can serve every language the info string names.
--
-- The state handed back to the caller has to say which language is open and
-- where that language's own pair state is, and it has to compare equal by value:
-- the highlighter decides whether a line needs retokenizing with `~=` on the
-- previous line's state, so a fresh table per line would retokenize the whole
-- document forever. A plain pair stays a number, exactly as before; an open
-- subsyntax is a string "n<US>file<US>inner" where inner is the embedded
-- language's own state, encoded the same way, so nesting composes.
local SEP = "\31"

local function encode(n, file, inner)
  local rest = inner == nil and "" or (type(inner) == "number" and "n" .. inner or "s" .. inner)
  return n .. SEP .. file .. SEP .. rest
end

local function decode(state)
  if type(state) ~= "string" then return state end
  local n, file, rest = state:match("^(%d+)\31([^\31]*)\31(.*)$")
  if not n then return nil end
  local inner
  if rest:sub(1, 1) == "n" then inner = tonumber(rest:sub(2))
  elseif rest:sub(1, 1) == "s" then inner = rest:sub(2) end
  return tonumber(n), file, inner
end

-- The file to tokenize a pair's body as, or nil when the body is plain (no
-- `syntax`, an info string naming nothing, or a language with no highlighter).
-- Resolved through syntax.get so a language added later by a plugin is picked
-- up without this module knowing it exists.
local function sub_file(p, open_text)
  local file = p.syntax
  if type(file) == "function" then file = file(open_text) end
  if type(file) ~= "string" or file == "" or file:find(SEP, 1, true) then return nil end
  local syn = require("core.syntax").get(file)
  if not syn or not syn.patterns or #syn.patterns == 0 then return nil end
  return file, syn
end

local tokenize

-- Tokenize `text` from byte `i` inside the subsyntax opened by pair `n`.
-- Returns the byte to continue at and the new state: nil once the pair closes,
-- otherwise the encoded state carrying the embedded language's own state.
-- The closing delimiter is looked for first and the embedded language only
-- sees what lies before it, which is what lets "```" end a block even when the
-- language inside thinks it is in the middle of a string.
local function run_sub(syntax, res, text, i, n, file, inner)
  local p = syntax.patterns[n]
  local sub = require("core.syntax").get(file)
  local s, e = find_non_escaped(text, p.pattern[2], i, p.pattern[3])
  local body = text:sub(i, s and s - 1 or #text)
  local state = inner
  if #body > 0 then
    local toks
    toks, state = tokenize(sub, body, inner)
    for _, tp, tx in tokenizer.each_token(toks) do push_token(res, tp, tx) end
  end
  if s then
    push_token(res, p.type, text:sub(s, e))
    return e + 1, nil
  end
  return #text + 1, encode(n, file, state)
end


-- Returns tokens, state, resume.
--
-- `resume`, when returned, means this line was abandoned part way through
-- because it had already used more than its share of the frame, and carries
-- everything needed to pick it up again: the tokens produced so far, the byte to
-- restart at, and the pair state at that byte. Pass it back as the fourth
-- argument to continue.
--
-- Without this, one line is one unit of work, and a single pathological line --
-- minified JavaScript, a base64 blob, a 200KB JSON array on one line -- costs
-- however long it costs, every time it is retokenized, in the middle of a frame.
-- The editor stops responding for exactly as long as that takes and there is
-- nothing the scheduler above can do about it.
--
-- An embedded language's lines are tokenized whole, without the budget: the
-- budget exists for pathological single lines, and a fenced code block is
-- ordinary lines of ordinary code.
function tokenize(syntax, text, state, resume)
  local res = {}
  local i = 1

  if #syntax.patterns == 0 then
    return { "normal", text }
  end

  if resume then
    res = resume.res
    -- Drop the placeholder that stood in for the untokenized tail.
    for k = #res, resume.n + 1, -1 do res[k] = nil end
    i = resume.i
    state = resume.state
  end

  local start_time = system.get_time()
  local checked_at = i

  while i <= #text do
    -- Checking the clock costs more than tokenizing a character, so only look
    -- every 64 bytes. Half a frame is the budget: the caller still has to draw.
    --
    -- lite-xl checks every 200. That is too coarse here because a pattern like
    -- language_lua's "%-%-.-\n" backtracks over everything left on the line
    -- before failing, so on a very long line the cost of 200 bytes of progress
    -- is itself several frames.
    if i - checked_at > 64 then
      checked_at = i
      if system.get_time() - start_time > 0.5 / config.fps then
        local n = #res
        -- Deliberately not push_token: that merges into the previous token, and
        -- the resume path has to be able to drop this one cleanly. The tail is
        -- typed "normal" so it draws as plain text until the rest arrives,
        -- rather than needing a style nothing defines.
        res[n + 1], res[n + 2] = "normal", text:sub(i)
        return res, nil, { res = res, i = i, state = state, n = n }
      end
    end
    -- inside an embedded language: hand the line to it up to the close
    if type(state) == "string" then
      local n, file, inner = decode(state)
      if not n or not syntax.patterns[n] then
        state = nil
      else
        i, state = run_sub(syntax, res, text, i, n, file, inner)
        if state then break end
      end
    end
    -- continue trying to match the end pattern of a pair if we have a state set
    if type(state) == "number" then
      local p = syntax.patterns[state]
      local s, e = find_non_escaped(text, p.pattern[2], i, p.pattern[3])

      if s then
        push_token(res, p.type, text:sub(i, e))
        state = nil
        i = e + 1
      else
        push_token(res, p.type, text:sub(i))
        break
      end
    end
    if i > #text then break end

    -- find matching pattern
    local matched = false
    for n, p in ipairs(syntax.patterns) do
      local pattern = (type(p.pattern) == "table") and p.pattern[1] or p.pattern
      local s, e = text:find("^" .. pattern, i)

      if s then
        -- matched pattern; make and add token
        local t = text:sub(s, e)
        push_token(res, syntax.symbols[t] or p.type, t)

        -- update state if this was a start|end pattern pair
        if type(p.pattern) == "table" then
          local file = p.syntax and sub_file(p, t)
          state = file and encode(n, file, nil) or n
        end

        -- move cursor past this token
        i = e + 1
        matched = true
        break
      end
    end

    -- consume character if we didn't match
    if not matched then
      push_token(res, "normal", text:sub(i, i))
      i = i + 1
    end
  end

  return res, state
end
tokenizer.tokenize = tokenize


local function iter(t, i)
  i = i + 2
  local type, text = t[i], t[i+1]
  if type then
    return i, type, text
  end
end

function tokenizer.each_token(t)
  return iter, t, -1
end


return tokenizer
