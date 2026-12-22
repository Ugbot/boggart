-- BMUX-332: sys.normalize (UAX #15) and sys.word_class from Lua. The forms
-- themselves are checked against all of NormalizationTest.txt in
-- tests/c/unicode.c; this covers the binding.
local passed = 0
local function check(value, name) assert(value, name); passed = passed + 1 end

local composed, decomposed = "caf\u{e9}", "cafe\u{301}"
check(composed ~= decomposed, "the two spellings differ as bytes")
check(sys.normalize(decomposed) == composed, "NFC is the default")
check(sys.normalize(composed, "NFD") == decomposed, "NFD")
check(sys.normalize("\u{fb01}x", "NFKC") == "fix" and sys.normalize("\u{fb01}x", "NFC") == "\u{fb01}x", "the fi ligature is a compatibility mapping")
check(sys.normalize("\u{2460}", "NFKD") == "1", "circled digit one under NFKD")
check(sys.normalize("\u{1100}\u{1161}\u{11a8}") == "\u{ac01}", "Hangul jamo compose")
check(sys.normalize("a\0b") == "a\0b" and sys.normalize("") == "", "NUL and empty strings pass through")
local none, why = sys.normalize("ok\xffno")
check(none == nil and why:find("byte 3", 1, true), "malformed UTF-8 is an error, not a replacement")
check(not pcall(sys.normalize, "x", "NFX"), "unknown forms are refused")

check(sys.word_class(string.byte("a")) == 2 and sys.word_class(0xe9) == 2, "letters are vim's word class")
check(sys.word_class(string.byte(",")) == 1 and sys.word_class(32) == 0, "punctuation and blank")
check(sys.word_class(0x1f642) == 3 and sys.word_class(0x65e5) == 0x4e00, "emoji and ideographs have their own")
check(sys.word_class(-1) == 1 and sys.word_class(0x110000) == 1, "out of range is punctuation, not an error")

io.write(string.format("unicode normalize: %d passed\n", passed))
