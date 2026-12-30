-- talk.lua -- in a spoken conversation, which of the words the microphone
-- heard are the person's, and which are the reply being read aloud.
--
-- The microphone stays open while a reply is read, so that speaking can stop
-- it. Through loudspeakers it then hears the reply as well. Nothing here looks
-- at sound: the recogniser's text is laid along the text that was read, in
-- order, and what does not fit is what the person said. The recogniser
-- mishears, so a word or two that does not fit is not yet somebody speaking.
--
-- Pure text in, text out; Studio's talk mode (studio/data/core/talk.lua) is
-- the caller.
local M = {}

-- How far the two texts may drift apart before they are no longer the same
-- words: heard words that were misheard, read words that were missed.
M.SKIP_HEARD, M.SKIP_READ = 2, 4
-- This many words of one's own are somebody speaking. One is enough when it is
-- a word people stop each other with.
M.OWN_WORDS = 3
M.STOP = {}
for w in ([[stop wait no yes yeah okay ok pause quiet enough sorry actually hang hold hey]]):gmatch("%a+") do M.STOP[w] = true end

-- "Don't stop, 42 times" -> { { w = "dont", at = 1 }, { w = "stop", at = 7 }, ... }
-- at = where the word starts in the text. Letters outside ASCII are kept as
-- they are; typographic marks other than the apostrophe part words.
function M.words(text)
  text = tostring(text or ""):gsub("\xE2\x80[\x80-\x98\x9A-\xBF]", "   ")
  local out = {}
  for at, w in text:gmatch("()([%w'\x80-\xFF]+)") do
    w = w:gsub("\xE2\x80\x99", ""):gsub("'", ""):lower()
    if w ~= "" then out[#out + 1] = { w = w, at = at } end
  end
  return out
end

-- "light house" where the other text has "lighthouse" is one word.
local function joined(list, other)
  local one, out, k = {}, {}, 1
  for _, x in ipairs(other) do one[x.w] = true end
  while list[k] do
    local x, y = list[k], list[k + 1]
    if y and one[x.w .. y.w] then out[#out + 1] = { w = x.w .. y.w, at = x.at }; k = k + 2
    else out[#out + 1] = x; k = k + 1 end
  end
  return out
end

-- The heard text without the part at its front that is the reading.
-- `read` is a list of words (M.words) in the order they were read; the
-- microphone may have opened anywhere in it. -> rest, number of words matched
function M.rest(heard, read)
  local h = M.words(heard)
  if #h == 0 or #read == 0 then return heard, 0 end
  h, read = joined(h, read), joined(read, h)
  local function run(i, j)
    local n = 0
    while h[i + n] and read[j + n] and h[i + n].w == read[j + n].w do n = n + 1 end
    return n
  end
  -- where it starts: the longest run of the same words, from the first word
  -- heard or the one after it; later only for a run no person's sentence would
  -- share with the reading by chance
  local best, i, j = 0, nil, nil
  for a = 1, math.min(M.SKIP_HEARD + 2, #h) do
    for b = 1, #read do
      local n = run(a, b)
      if n > best and (a <= 2 or n >= 4) then best, i, j = n, a, b end
    end
  end
  -- one word in common is a coincidence unless it is all there is
  if best == 0 or (best == 1 and #h > 1) then return heard, 0 end
  local matched, last = 0, 0
  while i do
    local n = run(i, j)
    matched, last = matched + n, i + n - 1
    i, j = i + n, j + n
    -- "the lighthouse NO the harbour": a word people stop each other with is
    -- never put down to the recogniser
    local most = 0
    while most < M.SKIP_HEARD and h[i + most] and not M.STOP[h[i + most].w] do most = most + 1 end
    local ni, nj
    for d = 1, M.SKIP_HEARD + M.SKIP_READ do
      for a = 0, math.min(d, most) do
        local b = d - a
        if not ni and b <= M.SKIP_READ and h[i + a] and read[j + b] and h[i + a].w == read[j + b].w
            -- "the" alone proves nothing: two in a row, or a longer word
            and (run(i + a, j + b) >= 2 or #h[i + a].w >= 5) then
          ni, nj = i + a, j + b
        end
      end
      if ni then break end
    end
    i, j = ni, nj or j
  end
  -- the word being read when the recogniser looked, heard as far as it had got
  local cut = h[last + 1]
  if cut and last + 1 == #h and read[j] and read[j].w:sub(1, #cut.w) == cut.w then last = last + 1 end
  return h[last + 1] and heard:sub(h[last + 1].at) or "", matched
end

-- Is this text somebody speaking over the reading?
function M.interrupts(text)
  local w = M.words(text)
  return #w >= M.OWN_WORDS or (w[1] ~= nil and M.STOP[w[1].w] == true)
end

return M
