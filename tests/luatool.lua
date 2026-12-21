-- luatool.lua -- the Lua-native answer to shelling out to python: the C-backed
-- regex/glob primitives (sys.re_find/re_gsub/glob), their gold wrappers
-- (gold.re, gold.fs.glob/find), and the `lua` eval tool that ties them together.
local tools = require("tools")
local gold = require("gold")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- ---- C primitives: sys.re_find / re_gsub -----------------------------------
do
  local s, e, c1, c2 = sys.re_find("hello world 42", "([a-z]+) ([a-z]+)")
  eq(s, 1, "re_find start offset")
  eq(e, 11, "re_find end offset (inclusive)")
  eq(c1, "hello", "re_find capture 1")
  eq(c2, "world", "re_find capture 2")

  ok(sys.re_find("HELLO", "hello", "i"), "re_find case-insensitive flag")
  ok(not sys.re_find("HELLO", "hello"), "re_find is case-sensitive by default")

  local s2 = sys.re_find("abc 123 def 456", "[0-9]+", "", 8)
  eq(s2, 13, "re_find resumes from init (finds the second run of digits)")

  local nofind, err = sys.re_find("x", "[unclosed")
  eq(nofind, nil, "re_find nil on bad pattern")
  ok(type(err) == "string", "re_find returns an error message on bad pattern")
end
do
  local out, n = sys.re_gsub("a1b2c3", "[0-9]", "#")
  eq(out, "a#b#c#", "re_gsub replaces all")
  eq(n, 3, "re_gsub returns the count")

  local swapped = sys.re_gsub("John Smith", "([A-Za-z]+) ([A-Za-z]+)", "\\2 \\1")
  eq(swapped, "Smith John", "re_gsub backreferences")

  local once = sys.re_gsub("aaa", "a", "b", "", 1)
  eq(once, "baa", "re_gsub honours max count")
end

-- ---- gold.re wrappers ------------------------------------------------------
do
  ok(gold.re.test("foo123", "[0-9]+"), "gold.re.test true")
  ok(not gold.re.test("foo", "[0-9]+"), "gold.re.test false")
  eq(gold.re.match("key=value", "=([a-z]+)"), "value", "gold.re.match returns the capture")
  local all = gold.re.all("a1 b2 c33", "[0-9]+")
  eq(#all, 3, "gold.re.all count")
  eq(all[3], "33", "gold.re.all captured multi-digit")
  local joined = {}
  for k, v in gold.re.gmatch("x=1;y=2", "([a-z])=([0-9])") do joined[#joined + 1] = k .. v end
  eq(table.concat(joined, ","), "x1,y2", "gold.re.gmatch yields multiple captures")
end

-- ---- gold.fs.glob / find ---------------------------------------------------
do
  local g = gold.fs.glob("lua/gold/*.lua")
  ok(#g >= 5, "gold.fs.glob finds the gold modules (" .. #g .. ")")
  local hit = false
  for _, p in ipairs(g) do if p:find("re%.lua$") then hit = true end end
  ok(hit, "gold.fs.glob includes gold/re.lua")

  -- gold.fs.find's string form is a POSIX regex over the basename (ERE syntax)
  local found = gold.fs.find("lua/gold", "re\\.lua$")
  ok(#found >= 1, "gold.fs.find locates by basename regex")
end

-- ---- the `lua` tool --------------------------------------------------------
do
  eq(tools.run("lua", { code = "1 + 2 * 3" }), "7", "lua tool: expression form")
  eq(tools.run("lua", { code = "return 'hi'" }), "hi", "lua tool: explicit return")
  eq(tools.run("lua", { code = "print('a'); print('b')" }), "a\nb", "lua tool: captures print()")
  eq(tools.run("lua", { code = "return {'1','2'}" }), '["1","2"]',
     "lua tool: table result is JSON-encoded")
  ok(tools.run("lua", { code = "error('boom')" }):find("Tool error:"),
     "lua tool: runtime error surfaces as a tool error")
  ok(tools.run("lua", { code = "this is not lua(" }):find("compile"),
     "lua tool: compile error reported")
  ok(tools.run("lua", { code = "while true do end" }):find("budget"),
     "lua tool: runaway loop trips the instruction budget (no hang)")
  -- capable but isolated: it can read files (via gold.fs) yet cannot clobber a
  -- harness global (writes land in its own env, not _G)
  ok(tonumber(tools.run("lua", { code = "#gold.fs.read('lua/gold/re.lua')" })) > 100,
     "lua tool: can read files through gold.fs")
  tools.run("lua", { code = "bogus_global = 123" })
  eq(rawget(_G, "bogus_global"), nil, "lua tool: cannot leak into harness globals")

  -- A nested tool must restore, rather than clear, its caller's hook.
  local outer_ticks = 0
  local function outer() outer_ticks = outer_ticks + 1 end
  debug.sethook(outer, "", 1000)
  tools.run("lua", { code = "local x=0; for i=1,10000 do x=x+i end; return x" })
  local restored, _, restored_count = debug.gethook()
  debug.sethook()
  ok(restored == outer and restored_count == 1000 and outer_ticks > 0,
    "nested lua tool preserves and advances the enclosing instruction hook")

  debug.sethook(outer, "", 1000)
  local nested_error = tools.run("lua", { code = "error('nested failure')" })
  restored, _, restored_count = debug.gethook()
  debug.sethook()
  ok(nested_error:find("nested failure", 1, true) ~= nil and
     restored == outer and restored_count == 1000,
    "nested lua tool restores the enclosing hook after an error")

  -- sethook resets Lua's hidden count remainder. Many children that each run
  -- for less than the parent's interval must still exhaust the parent, and the
  -- nested tool's error shaping must not swallow that outer termination.
  local charges = 0
  local function finite_outer()
    charges = charges + 1
    if charges >= 5 then error("outer finite budget exhausted", 0) end
  end
  debug.sethook(finite_outer, "", 1000000000)
  local calls_ok, calls_err = pcall(function()
    for _ = 1, 20 do tools.run("lua", { code = "return 1" }) end
  end)
  restored, _, restored_count = debug.gethook()
  debug.sethook()
  ok(not calls_ok and tostring(calls_err):find("outer finite budget exhausted", 1, true),
    "many short nested tools consume and eventually exhaust the outer budget")
  ok(charges == 5 and restored == finite_outer and restored_count == 1000000000,
    "outer exhaustion escapes nested tool error conversion and restores its hook")

  local mid_ticks = 0
  local function mid_outer()
    mid_ticks = mid_ticks + 1
    if mid_ticks >= 3 then error("mid-body outer budget exhausted", 0) end
  end
  debug.sethook(mid_outer, "", 1000)
  local mid_ok, mid_err = pcall(tools.run, "lua", { code = [[
    local caught = pcall(function()
      local x = 0
      for i = 1, 100000 do x = x + i end
    end)
    return caught and "escaped" or "caught-and-tried-to-succeed"
  ]] })
  restored, _, restored_count = debug.gethook()
  debug.sethook()
  ok(not mid_ok and tostring(mid_err):find("mid-body outer budget exhausted", 1, true),
    "caught mid-body outer exhaustion remains a terminal nested-tool failure")
  ok(restored == mid_outer and restored_count == 1000,
    "mid-body outer exhaustion restores the enclosing hook")

  local child = tools.run("lua", { code = [[
    local co = coroutine.create(function() while true do end end)
    local ok, err = coroutine.resume(co)
    return ok and "escaped" or tostring(err)
  ]] })
  ok(child:find("budget", 1, true) ~= nil and child:find("escaped", 1, true) == nil,
    "sandbox coroutine inherits the instruction budget")
end

-- ---- fallback tools (prefer a rich impl, fall back to a built-in) ----------
do
  -- each target declares its effect: the fallback is mediated, so each is
  -- judged as itself, and an undeclared one would ask (BSWARM-27)
  tools.register("_fb_primary",   { effect = "read", description = "p", input_schema = { type = "object" },
    run = function(a) return "PRIMARY:" .. tostring(a.x) end })
  tools.register("_fb_secondary", { effect = "read", description = "s", input_schema = { type = "object" },
    run = function(a) return "SECONDARY:" .. tostring(a.y) end })

  -- skips an absent target, uses the first one that is registered
  tools.register_fallback("_fb_logical", "d", { type = "object" }, { "_fb_missing", "_fb_primary" })
  eq(tools.run("_fb_logical", { x = 1 }), "PRIMARY:1", "fallback: skips missing, uses first available")

  -- adapt remaps args when the fallback's schema differs
  tools.register_fallback("_fb_logical2", "d", { type = "object" }, {
    { tool = "_fb_missing" },
    { tool = "_fb_secondary", adapt = function(a) return { y = a.q } end },
  })
  eq(tools.run("_fb_logical2", { q = 9 }), "SECONDARY:9", "fallback: adapt remaps args")

  -- a present target that answers tool_not_found is treated as unavailable
  tools.register("_fb_deadmcp", { effect = "read", description = "x", input_schema = { type = "object" },
    run = function() return "Tool error: [tool_not_found] server gone" end })
  tools.register_fallback("_fb_logical3", "d", { type = "object" }, { "_fb_deadmcp", "_fb_primary" })
  eq(tools.run("_fb_logical3", { x = 2 }), "PRIMARY:2",
     "fallback: skips a registered target that reports tool_not_found")

  -- nothing available -> a clear tool_not_found
  tools.register_fallback("_fb_none", "d", { type = "object" }, { "_fb_missing", "_fb_gone" })
  ok(tools.run("_fb_none", {}):find("tool_not_found"), "fallback: all-missing reports tool_not_found")
end

-- Native work admission covers direct, method, tailcall and callback paths.
for _,code in ipairs({
  "return string.match(('a'):rep(1500), 'a*a*a*b')",
  "return (('a'):rep(1500)):match('a*a*a*b')",
  "local f=('').match; return f(('a'):rep(1500),'a*a*a*b')",
  "local f=('').match; pcall(f,('a'):rep(1500),'a*a*a*b'); return 'escaped'",
  "for _ in (('a'):rep(1500)):gmatch('a*a*a*b') do end; return 'escaped'",
  "return (('a'):rep(1500)):gsub('a-a-a-b','')",
  "return sys.re_find('aa','(a)\\\\1')",
  "return gold.re.match('aa','(a)\\\\1')",
  "return gold.re.gsub('aa','((((a{100}){100}){100}))','x')",
  "return string.dump(function()end)",
  "return table.move({},1,1000000000,1)",
  "local s=string.rep('a',8192);table.sort({s,s})",
  "local s=('a'):rep(1500); table.sort({2,1},function() return s:match('a*a*a*b') end)",
  "sys.setenv('BRAIN16_SHARED_ENV','escaped')",
  "math.randomseed(123); return 'escaped'",
  "return setmetatable({}, {__gc=function() while true do end end})",
  "return setmetatable({}, {__tostring=function() while true do end end})",
  "return function() return ('a'):rep(1000000000) end",
  "return {callback=function() while true do end end}",
}) do
  local result=tools.run("lua",{code=code})
  ok(result:find("Tool error:",1,true) and not result:find("escaped",1,true),"restricted native/callback refusal: "..code)
end
eq(tools.run("lua",{code="return ('abc'):find('b',1,true)"}),"2\t2","bounded plain string method works")
eq(tools.run("lua",{code="return ('a1'):match('%d')"}),"1","fixed-width bounded pattern works")
eq(('aaa'):match('a+'),"aaa","trusted host keeps ordinary patterns")
-- Quantified Lua patterns and POSIX regex work in the lua tool under the step
-- budget (they were refused outright, so the model could not do the text work
-- the prompt sends it here for).
eq(tools.run("lua",{code="return ('key = value'):match('^(%w+)%s*=%s*(.-)$')"}),"key\tvalue","quantified Lua pattern works")
eq(tools.run("lua",{code="local n=0; for w in ('a bb ccc'):gmatch('%a+') do n=n+1 end; return n"}),"3","quantified gmatch works")
eq(tools.run("lua",{code="return (('x  y   z'):gsub('%s+',' '))"}),"x y z","quantified gsub works")
eq(tools.run("lua",{code="return ('f(a(b)c)'):match('%b()')"}),"(a(b)c)","balanced %b works")
eq(tools.run("lua",{code="local s=('word '):rep(200000); local _,n=s:gsub('%a+','w'); return n"}),"200000","a 1 MB gsub fits the budget")
eq(tools.run("lua",{code="return gold.re.match('id: 2026-12-20','([0-9]{4})-([0-9]{2})-([0-9]{2})')"}),"2026\t12\t20","gold.re with intervals works")
eq(tools.run("lua",{code="return gold.re.gsub('John Smith','([A-Za-z]+) ([A-Za-z]+)','\\\\2 \\\\1')"}),"Smith John\t1","gold.re.gsub backreference in the replacement works")
eq(tools.run("lua",{code="return #gold.re.all('a1 b22 c333','[0-9]+|[a-z]')"}),"6","gold.re alternation works")
eq(tools.run("lua",{code="return #gold.re.all(('x1 '):rep(50),'[0-9]')"}),"50","many regex matches in one script do not trip the stuck-loop guard")
eq(tools.run("lua",{code="local n=0 for i=1,5 do n=n+#sys.cwd() end return n>0"}),"true","a pure sys primitive in a loop does not trip the stuck-loop guard")
eq(tools.run("lua",{code="return gold.re.test('abc','[[:alpha:]]+')"}),"true","gold.re bracket classes work")
do
  local t0=sys.clock and sys.clock() or os.clock()
  local r=tools.run("lua",{code="return (('a'):rep(3000)):match('a*a*a*b')"})
  local dt=(sys.clock and sys.clock() or os.clock())-t0
  ok(r:find("pattern step budget exceeded",1,true),"pathological pattern hits the step budget")
  ok(dt<5,"pathological pattern stops promptly ("..string.format("%.2f",dt).."s)")
end
local null_result=tools.run("lua",{code="local j=json.decode('null'); rawset(j,'brain16',true); return json.encode(j)"})
eq(null_result,"null","JSON sentinel is environment-local")
eq(require('json').null.brain16,nil,"restricted JSON cannot mutate shared sentinel")

-- A single native allocation is refused before commitment, even if caught.
do
  local old=tools.LIMITS.memory_kb
  tools.LIMITS.memory_kb=512
  local before=sys.membytes()
  local result=tools.run("lua",{code="return string.rep('x', 8*1024*1024)"})
  ok(result:find("allocation budget",1,true),"single native allocation rejected")
  local caught=tools.run("lua",{code="pcall(function() return ('x'):rep(8*1024*1024) end); return 'escaped'"})
  ok(caught:find("allocation budget",1,true) and not caught:find("escaped",1,true),"caught native allocation is sticky")
  local effects=0
  tools.register('_brain16_effect',{effect='write',run=function()effects=effects+1;return 'effect'end})
  local stopped=tools.run('lua',{code="pcall(function() return string.rep('x',8*1024*1024) end); return tools.call('_brain16_effect',{})"})
  eq(effects,0,"caught memory exhaustion cannot perform immediate effect")
  ok(stopped:find('allocation budget',1,true),"immediate effect sees sticky exhaustion")

  ok(sys.membytes()-before<4*1024*1024,"large allocation was not committed")
  tools.register('_brain16_larger_child',{effect='pure',run=function()
    tools.LIMITS.memory_kb=32*1024
    local result=tools.run('lua',{code="return string.rep('x',8*1024*1024)"})
    tools.LIMITS.memory_kb=512
    return result
  end})
  local nested=tools.run('lua',{code="pcall(function()tools.call('_brain16_larger_child',{})end);return 'escaped'"})
  ok(nested:find('allocation budget',1,true) and not nested:find('escaped',1,true),'larger nested ceiling cannot widen ancestor')
  tools.LIMITS.memory_kb=512

  local co=coroutine.create(function()
    return tools.run("lua",{code="local a=coroutine.yield('pause'); return a"})
  end)
  local success,value=coroutine.resume(co)
  ok(success and value=="pause","restricted source forwards yields")
  local host_string=string.rep("h",2*1024*1024)
  eq(#host_string,2*1024*1024,"suspended budget does not poison host allocation")
  success,value=coroutine.resume(co,"resumed")
  ok(success,"restricted resume remains protected after host growth")
  tools.LIMITS.memory_kb=old
  eq(tools.run("lua",{code="return 42"}),"42","host and future restricted calls remain live")
end

-- Independent worker allocators never silently borrow main-state ceilings.
if worker then
  local h=worker.spawn([[return require('tools').run('lua',{code="return 42"})]])
  local joined,result=worker.join(h)
  ok(joined and type(result)=='string' and result:find('restricted allocator unavailable',1,true),
    'unsupported worker allocator refuses restricted source')
end

io.write(string.format("luatool: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
