-- One case waits for a callback that never comes (tests/testkit.lua).
local t = bog.test
t.it("waits for ever", function() t.await(function() end) end)
return t.finish()
