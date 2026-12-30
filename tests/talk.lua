-- talk.lua -- telling a person's words from the reply being read aloud
-- (lua/talk.lua, BVOICE-15). Text only: the "heard" lines are what the
-- recogniser makes of a loudspeaker, a headset and somebody speaking over both.
local talk = require("talk")
local passed, failed = 0, 0
local function eq(got, want, what)
  if got == want then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", what, " -- got: ", tostring(got), "\n") end
end
local reading = "The lighthouse keeper\u{2019}s daughter has gone \u{2014} nobody saw her leave. "
  .. "Should it be the lighthouse, or the harbour?"
local read = talk.words(reading)
local function rest(heard) return (talk.rest(heard, read)) end

local w = talk.words("Don\u{2019}t stop\u{2014}42 Times")
eq(#w, 4, "a dash parts words, an apostrophe does not")
eq(w[1].w .. " " .. w[2].w .. " " .. w[3].w .. " " .. w[4].w, "dont stop 42 times", "words without case or marks")

-- nothing but the reading, heard through a loudspeaker
eq(rest("The lighthouse keeper's daughter has gone, nobody saw"), "", "the reading itself")
eq(rest("nobody saw her leave. Should it"), "", "a microphone that opened in the middle of it")
eq(rest("The lighthouse keeper's daugh"), "", "a word heard as far as it had got")
eq(rest("The light house keepers daughter has gone, nobody saw her leave"), "", "a misheard word or two")
eq(rest("The light house keepers"), "", "one word heard as two")
eq((talk.rest("the lighthouse keeper", talk.words("The light house keeper"))), "", "or two as one")
eq(rest("the lighthouse keeper's daughter has got nobody saw leave"), "", "and a missed one")

-- the person, over it or after it
eq(rest("The lighthouse keeper's daughter has gone no, wait, she is still there"), "no, wait, she is still there",
  "what somebody said over the reading")
eq(rest("Should it be the lighthouse no the harbour"), "no the harbour", "even in words the reading was about to use")
eq(rest("Should it be the lighthouse or the harbour? The harbour, I think."), "The harbour, I think.",
  "an answer in the reading's own words, after it")
eq(rest("I would rather set it in the winter"), "I would rather set it in the winter", "nothing of the reading: all theirs")
eq(rest("Yes"), "Yes", "one word that is not in it")
eq((talk.rest("anything at all", {})), "anything at all", "no reading, nothing to take away")
eq(rest(""), "", "nothing heard")

-- a word or two that does not fit is a mishearing, not a person
eq(talk.interrupts("lynd"), false, "one odd word")
eq(talk.interrupts("lynd here"), false, "two")
eq(talk.interrupts("make it winter"), true, "three words of one's own")
eq(talk.interrupts("Stop."), true, "or one that means it")
eq(talk.interrupts("No, no"), true, "said twice")
eq(talk.interrupts(""), false, "nothing")
eq(talk.interrupts("..."), false, "nor marks alone")

-- a long reading and a long utterance are quick
local many = {}
for i = 1, 6000 do many[i] = "word" .. (i % 50) end
local big = table.concat(many, " ")
local t0 = os.clock()
talk.rest(big, talk.words(big))
eq(os.clock() - t0 < 5, true, "a long reading does not hold up the window (" .. (os.clock() - t0) .. " s)")

-- the terminal says where it is
eq(require("voiceprefs").command("talk"):find("Studio", 1, true) ~= nil, true, "/voice talk in the terminal")

io.write(string.format("talk: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
