-- BMUX-332: sys.bidi (UAX #9) from Lua. The algorithm itself is checked
-- against every case of BidiTest.txt and BidiCharacterTest.txt in
-- tests/c/unicode.c; this covers the binding.
local passed = 0
local function check(value, name) assert(value, name); passed = passed + 1 end
local function same(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do if a[i] ~= b[i] then return false end end
  return true
end

local levels, order, para = sys.bidi("abc")
check(para == 0 and same(levels, { 0, 0, 0 }) and same(order, { 1, 2, 3 }), "plain Latin stays in logical order")

-- Hebrew alef, bet, gimel: auto direction finds a right-to-left paragraph.
levels, order, para = sys.bidi("\u{5d0}\u{5d1}\u{5d2}")
check(para == 1 and same(levels, { 1, 1, 1 }) and same(order, { 3, 2, 1 }), "Hebrew is drawn right to left")

-- Digits inside RTL text keep their own left-to-right order.
levels, order = sys.bidi("\u{5d0} 12", "rtl")
check(same(levels, { 1, 1, 2, 2 }) and same(order, { 3, 4, 2, 1 }), "European digits in RTL")

-- N0: the brackets follow the embedding direction of what they enclose.
levels = sys.bidi("a(\u{5d0})", "ltr")
check(same(levels, { 0, 0, 1, 0 }), "brackets around RTL text in an LTR paragraph")

-- An embedding (RLE ... PDF) is invisible: left out of the drawing order.
levels, order = sys.bidi("a\u{202b}b\u{202c}c", "ltr")
check(#levels == 5 and same(order, { 1, 3, 5 }), "X9-removed controls are not drawn")

levels, order, para = sys.bidi("abc", "rtl")
check(para == 1 and same(levels, { 2, 2, 2 }) and same(order, { 1, 2, 3 }), "forced RTL paragraph")
levels, order, para = sys.bidi("")
check(para == 0 and #levels == 0 and #order == 0, "empty text")
check(#sys.bidi("a\xffb") == 3, "malformed bytes are one scalar each")
check(not pcall(sys.bidi, "x", "sideways"), "unknown directions are refused")

io.write(string.format("unicode bidi: %d passed\n", passed))
