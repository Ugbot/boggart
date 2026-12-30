-- One case passes and one fails, on purpose (tests/testkit.lua).
local t = bog.test
t.describe("a file", function()
  t.it("passes", function() t.eq({ 1, { a = "x" } }, { 1, { a = "x" } }) end)
  t.it("fails on purpose", function() t.eq(1 + 1, 3, "a sum") end)
end)
return t.finish()
