-- hash_c.lua -- SHA-256 in C (src/lhash.c, BOG-14) against the pure-Lua
-- workflow.hash: known vectors, every length across the padding boundaries,
-- random data, and the speed target (1 MiB in under 5 ms where the processor
-- hashes, on Apple Silicon, and 20 ms elsewhere).
local wf = require("workflow")
local c = require("hash_c")
local passed, failed = 0, 0
local function ok(cnd, n) if cnd then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
ok(wf.hash ~= wf.lua_hash, "workflow.hash uses the C version")
local vectors = {
  [""] = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  ["abc"] = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  ["abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"] = "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
}
for s, want in pairs(vectors) do
  ok(c.sha256(s) == want and c.sha256_portable(s) == want and wf.lua_hash(s) == want, "vector " .. #s .. " bytes")
end
local same = true
for n = 0, 200 do                      -- every padding case: <56, =56..63, 64, two blocks...
  local s = string.rep("x", n)
  if c.sha256(s) ~= wf.lua_hash(s) or c.sha256_portable(s) ~= wf.lua_hash(s) then same = false; io.write("  len ", n, "\n"); break end
end
ok(same, "identical to the Lua digest for every length 0..200")
math.randomseed(7)
local rs = {}
for i = 1, 70000 do rs[i] = string.char(math.random(0, 255)) end
local r = table.concat(rs)
ok(c.sha256(r) == wf.lua_hash(r) and c.sha256_portable(r) == wf.lua_hash(r), "identical on 70 KB of random bytes")
local mb = string.rep("0123456789abcdef", 65536)   -- 1 MiB
local t0 = os.clock(); for _ = 1, 10 do c.sha256(mb) end; local tc = (os.clock() - t0) / 10
local t1 = os.clock(); wf.lua_hash(mb); local tl = os.clock() - t1
io.write(string.format("  1 MiB: C %.2f ms, Lua %.0f ms (x%.0f)\n", tc * 1000, tl * 1000, tl / tc))
-- macOS hashes with CommonCrypto, which uses the processor's SHA instructions
-- where there are any: a Mac Pro of 2013 has none and takes 4 to 7 ms. Elsewhere
-- it is the portable C, which runs about 6 ms per MiB on an arm64 core.
local host = require("uv").os_uname()
local limit = host.sysname == "Darwin" and host.machine == "arm64" and 5 or 20
ok(tc * 1000 < limit, "1 MiB in under " .. limit .. " ms")
ok(not pcall(wf.hash, 42), "non-strings still refused")
-- base64 (BMUX-300): the C and the Lua agree on every length, on bad input,
-- and on every byte in each place of a group
do
  local b64 = require("b64")
  ok(b64.encode == c.b64encode and b64.decode == c.b64decode, "b64 uses the C version")
  local agree = true
  local function both(s)
    local v, why = c.b64decode(s); local lv, lwhy = b64.lua_decode(s)
    if v ~= lv or why ~= lwhy then
      agree = false; io.write(string.format("  decode %q: C %q %s, Lua %q %s\n", s, tostring(v), tostring(why), tostring(lv), tostring(lwhy)))
    end
  end
  for n = 0, 200 do
    local s = r:sub(n * 211 + 1, n * 212)
    local e = c.b64encode(s)
    if e ~= b64.lua_encode(s) or c.b64decode(e) ~= s then agree = false; io.write("  encode len ", #s, "\n") end
    both(e); both((e:gsub("....", "%0\r\n "))); both(e:sub(1, -2)); both(e .. "=")
  end
  for i = 0, 255 do
    local ch = string.char(i)
    for _, s in ipairs({ ch .. "AAA", "A" .. ch .. "AA", "AA" .. ch .. "A", "AAA" .. ch, "AA" .. ch .. "=", "QUJD" .. ch .. "===", ch .. "===QUJD" }) do both(s) end
  end
  for _, s in ipairs({ "", " ", "====", "=", "A===", "AA=A", "AA==QUJD", "QUI=QUJD", "AB==", "ABC=", "QUJD\0", "QUJ\0" }) do both(s) end
  both(42); both(nil)
  ok(agree, "base64: C and Lua agree")
  local big = string.rep(r:sub(1, 65536), 80)          -- 5 MiB
  local t = os.clock(); local e = c.b64encode(big); local d = c.b64decode(e); t = os.clock() - t
  ok(d == big and t < 0.25, string.format("5 MiB there and back in under 250 ms (%.0f ms)", t * 1000))
end
io.write(string.format("hash_c: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
