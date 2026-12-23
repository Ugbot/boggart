-- The PTY host conformance programs run in (tools/conformance/host.lua): a
-- real program on the PTY asks the terminal who it is and reads the answers
-- the native core gives. `dd` blocks until every expected byte has come, so
-- nothing here depends on how long an answer takes.
if package.config:sub(1, 1) == '\\' then print 'conformance_host: skipped (POSIX shell)'; os.exit(77) end
local host = dofile 'tools/conformance/host.lua'
local passed = 0
local function check(ok, message) if not ok then error(message, 2) end passed = passed + 1 end

-- What `query` makes the terminal answer, as the program read it. The bytes
-- are shown in hex: the program could not print an escape without sending it.
local function ask(query, expected, before)
  local script = ('stty raw -echo; printf "%s"; printf "%s"; got=$(dd bs=1 count=%d 2>/dev/null | od -An -v -tx1 | tr -d " \\n"); '
    .. 'printf "\\033c%%s" "$got"'):format(before or '', query, #expected)
  local r = host.run { cmd = '/bin/sh', args = { '-c', script }, env = { 'PATH=/usr/bin:/bin' } }
  check(r.state.exit_status == 0, 'the program ran')
  local got = table.concat(r.lines):gsub('%x%x', function(h) return string.char(tonumber(h, 16)) end)
  check(got == expected, ('%s answered %q, expected %q'):format(query, got, expected))
end
ask('\\033[c', '\27[?62;4;22c')                                  -- DA1
ask('\\033Z', '\27[?62;4;22c')                                   -- DECID, its older form
ask('\\033[>c', '\27[>0;1;0c')                                   -- DA2
ask('\\033[5n', '\27[0n')                                        -- DSR: operating status
ask('\\033[6n', '\27[3;7R', '\\033[3;7H')                        -- DSR: cursor position
ask('\\033P\\044qm\\033\\\\', '\27P1$r0;1;4m\27\\', '\\033[1;4m')   -- DECRQSS: SGR
ask('\\033P\\044qr\\033\\\\', '\27P1$r4;9r\27\\', '\\033[4;9r')     -- DECRQSS: DECSTBM
ask('\\033P\\044qz\\033\\\\', '\27P0$r\27\\')                       -- DECRQSS: not a setting
ask('\\033[?45\\044p', '\27[?45;1$y', '\\033[?45h')               -- DECRQM: reverse wrap
ask('\\033[1;3;1;3;1;3*y', '\27P1!~0058\27\\', 'aaXaa\\033[1;1H\\033[1;3H') -- DECRQCRA: one cell, as its character
ask('\\033[14t', '\27[4;480;800t')                               -- XTWINOPS, from the host's cell size

-- A script waits for the screen, types, and the program sees the keys.
local seen
local r = host.run { cmd = '/bin/sh', env = { 'PATH=/usr/bin:/bin' },
  args = { '-c', 'printf "name? "; read n; printf "hello %s\\n" "$n"; read again' },
  script = function(s)
    s:wait 'name?'
    s:send 'pty\r'
    seen = s:wait 'hello pty'
  end }
check(seen and r.lines[2] == 'hello pty', 'a script drives the program')

-- A program that ends early is a failure with its screen, not a hang.
local ok, why = pcall(host.run, { cmd = '/bin/sh', args = { '-c', 'echo last words' },
  script = function(s) s:wait 'never printed' end })
check(not ok and why:find('exited while', 1, true) and why:find('last words', 1, true), 'an early exit is reported: ' .. tostring(why))
print(('conformance_host: %d checks passed'):format(passed))
