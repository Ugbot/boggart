-- thread_bootstrap.lua -- worktree bootstrap (BMUX-152), against real
-- throwaway repos with a bare origin:
--   copy     ignored files are copied into a new worktree, never through a
--            symlink that leaves the source checkout or the worktree
--   setup    runs once, only when a person said yes (this run, or a
--            remembered yes for that exact command); a failing setup is
--            setup_failed with its stderr in setup.log
--   builds   a build tree is never copied (BMUX-239: copied CMake depfiles
--            and .ninja_deps point at the source checkout's headers, so a
--            header edited in the thread would not rebuild). Each thread
--            configures its own build dir; with ccache the second thread's
--            compiles are cache hits, and a header edited in the thread
--            rebuilds the object that includes it and changes the program.
--            Run for the Makefile generator and for Ninja when it is there.
-- Skips (77) when git is not on PATH; the build cases skip themselves when
-- cmake or cc is missing, and the ccache checks when ccache is missing.
local uv = require("uv")
local F = dofile("tests/thread_fixture.lua")("thread_bootstrap")
local ok, eq, sh, q, write, read = F.ok, F.eq, F.sh, F.q, F.write, F.read
local ts = require("threadstore")
local life = require("threadlife")
local json = require("json")

F.finish(xpcall(function()
  local brepo, BG = F.new_repo("r3")
  write(brepo .. "/.gitignore", ".env\nsecret-link\n.config/\nseed/\nsetup.out\n")
  sys.mkdir_p(brepo .. "/.boggart")
  local count = F.real .. "/setup-count"
  write(brepo .. "/.boggart/project.json", require("json").encode({ name = "r3", worktree = {
    copy = { ".env", "secret-link", ".config/*.json", "../escape", "/etc/hosts" },
    build_seed = "seed",   -- ignored: build trees are never copied (BMUX-239)
    setup = "echo ran >> " .. q(count) .. " && echo ok > setup.out",
  } }))
  sh(BG .. "add .gitignore .boggart/project.json"); sh(BG .. "commit -q -m bootstrap")
  write(brepo .. "/.env", "TOKEN=local\n")
  write(F.real .. "/outside-secret", "nope\n")
  assert(uv.fs_symlink(F.real .. "/outside-secret", brepo .. "/secret-link"))
  sys.mkdir_p(brepo .. "/.config"); write(brepo .. "/.config/a.json", "{}"); write(brepo .. "/.config/b.txt", "x")
  sys.mkdir_p(brepo .. "/seed/obj"); write(brepo .. "/seed/obj/x.o", "object")

  local T1 = assert(ts.create_worktree{ repo = brepo, title = "boot one" })
  eq(read(T1.cwd .. "/.env"), "TOKEN=local\n", "the ignored .env is copied into the worktree")
  eq(uv.fs_lstat(T1.cwd .. "/secret-link"), nil, "a symlinked file pointing outside the repo is not copied")
  eq(read(T1.cwd .. "/.config/a.json"), "{}", "a glob copies the matching ignored file")
  eq(uv.fs_lstat(T1.cwd .. "/.config/b.txt"), nil, "... and not the others")
  local b1 = ts.get(T1.id).meta.bootstrap
  local why_link
  for _, s in ipairs(b1.copy.skipped) do if s.path == "secret-link" then why_link = s.why end end
  ok(tostring(why_link):find("leaves") ~= nil, "the skip says why: " .. tostring(why_link))
  eq(b1.setup and b1.setup.state, "untrusted", "the setup command starts untrusted")
  ok(b1.pending == true, "setup is pending after create")
  ok(type(b1.ignored) == "table" and b1.ignored.build_seed ~= nil, "build_seed is reported as ignored")

  local res1 = assert(life.run_bootstrap(T1.id))
  eq(res1.setup.state, "untrusted", "an untrusted setup is not run")
  eq(read(count), nil, "... nothing ran")
  eq(uv.fs_lstat(T1.cwd .. "/seed"), nil, "the build_seed directory is not copied")
  local res2 = assert(life.run_bootstrap(T1.id, { confirmed = true, trust = true }))
  eq(res2.setup.state, "ok", "a confirmed setup runs")
  eq(read(T1.cwd .. "/setup.out"), "ok\n", "... in the worktree")
  local res3 = assert(life.run_bootstrap(T1.id, { confirmed = true }))
  eq(res3.setup.state, "done_before", "setup runs once")
  eq(read(count), "ran\n", "... exactly once")
  local T2 = assert(ts.create_worktree{ repo = brepo, title = "boot two" })
  eq(ts.get(T2.id).meta.bootstrap.setup.state, "trusted", "a remembered yes makes the next thread's setup trusted")
  assert(life.run_bootstrap(T2.id))
  eq(read(count), "ran\nran\n", "... and it runs without asking")
  ok(life.trusted(brepo, "something else") == false, "trust is for that exact command only")

  -- symlinks in the middle of a path, on either side (BMUX-152): the source
  -- must resolve inside the checkout through every component, the destination
  -- inside the worktree, or nothing is copied and nothing is written outside.
  sys.mkdir_p(F.real .. "/outdir"); write(F.real .. "/outdir/id_rsa", "TOPSECRET\n")
  assert(uv.fs_symlink(F.real .. "/outdir", brepo .. "/link"))
  assert(uv.fs_symlink("../outdir", brepo .. "/rellink"))
  assert(uv.fs_symlink(".config", brepo .. "/inlink"))
  sys.mkdir_p(brepo .. "/cfg"); write(brepo .. "/cfg/.env", "CFG=1\n")
  local wt = F.real .. "/fakewt"
  sys.mkdir_p(wt); sys.mkdir_p(F.real .. "/outdst")
  assert(uv.fs_symlink("../outdst", wt .. "/cfg"))
  local cp = life.copy_ignored(brepo, wt, { "link/id_rsa", "rellink/id_rsa", "link", "inlink/a.json", "cfg/.env" })
  local why = {}
  for _, s in ipairs(cp.skipped) do why[s.path] = s.why end
  eq(uv.fs_lstat(wt .. "/link"), nil, "link/id_rsa through a dir link leaving the repo is not copied")
  eq(uv.fs_lstat(wt .. "/rellink"), nil, "... nor through a relative one")
  ok(tostring(why["link/id_rsa"]):find("leaves") ~= nil, "the skip says why: " .. tostring(why["link/id_rsa"]))
  ok(tostring(why["rellink/id_rsa"]):find("leaves") ~= nil, "... for the relative link too")
  eq(read(wt .. "/inlink/a.json"), "{}", "a link that stays inside the repo is still followed")
  eq(read(F.real .. "/outdst/.env"), nil, "cfg/.env is not written through the worktree's cfg -> outside link")
  ok(tostring(why["cfg/.env"]):find("leaves the worktree") ~= nil, "the skip says why: " .. tostring(why["cfg/.env"]))

  -- a failing setup
  local frepo, FG = F.new_repo("r4")
  sys.mkdir_p(frepo .. "/.boggart")
  write(frepo .. "/.boggart/project.json", '{"worktree":{"setup":"echo setup-broke-here >&2; exit 3"}}')
  sh(FG .. "add .boggart/project.json"); sh(FG .. "commit -q -m failing")
  local TF = assert(ts.create_worktree{ repo = frepo, title = "boot fail" })
  local fr, fcode, fwhy = life.run_bootstrap(TF.id, { confirmed = true })
  eq(fr, nil, "a failing setup fails")
  ok(tostring(fwhy):find("exit 3") ~= nil, "... and says the exit code: " .. tostring(fwhy))
  eq(ts.get(TF.id).state, "setup_failed", "the thread is setup_failed")
  local flog = read(life.log_path(TF.id))
  ok(tostring(flog):find("setup-broke-here", 1, true) ~= nil, "stderr is in setup.log: " .. tostring(flog))
  local again = assert(life.run_bootstrap(TF.id, { confirmed = true }))
  eq(again.setup.state, "done_before", "a failed setup is not rerun on its own (retry is explicit)")


  -- ==== builds: own build dir per thread, ccache reuse, header edits rebuild ====
  if not (F.have("cmake") and F.have("cc")) then
    io.write("thread_bootstrap: cmake/cc missing, build cases skipped\n")
    return
  end
  local have_ccache = F.have("ccache")
  local function stats()
    local out = sh("ccache --print-stats")
    local hits = tonumber(out:match("direct_cache_hit%s+(%d+)") or "0") + tonumber(out:match("preprocessed_cache_hit%s+(%d+)") or "0")
    local miss = tonumber(out:match("cache_miss%s+(%d+)") or "0")
    return hits, miss
  end
  local function compiled(out, obj)
    local n = 0
    for line in out:gmatch("[^\n]+") do
      if line:find("Building C object", 1, true) and (not obj or line:find(obj, 1, true)) then n = n + 1 end
    end
    return n
  end
  local function run_prog(dir) return select(2, sh(q(dir .. "/build/p"))) end

  local gens = { { name = "Unix Makefiles", tag = "make" } }
  if F.have("ninja") then gens[#gens + 1] = { name = "Ninja", tag = "ninja" } end
  for _, gen in ipairs(gens) do
    local label = "[" .. gen.tag .. "] "
    local crepo, CG = F.new_repo("c_" .. gen.tag)
    write(crepo .. "/CMakeLists.txt", "cmake_minimum_required(VERSION 3.16)\nproject(p C)\n"
      .. "add_executable(p main.c util.c)\n")
    write(crepo .. "/val.h", "#define VAL 3\n")
    write(crepo .. "/main.c", "#include \"val.h\"\nint util(void);\nint main(void){return VAL + util();}\n")
    write(crepo .. "/util.c", "int util(void){return 0;}\n")
    write(crepo .. "/.gitignore", "build/\n")
    sys.mkdir_p(crepo .. "/.boggart")
    write(crepo .. "/.boggart/project.json", json.encode({ worktree = {
      ccache = true, build_seed = "build",
      setup = "cmake -S . -B build -G '" .. gen.name .. "' -DCMAKE_BUILD_TYPE=Release >/dev/null && cmake --build build" } }))
    sh(CG .. "add -A"); sh(CG .. "commit -q -m cmake")
    -- a built tree in the source checkout: the thing a seed would have copied
    local _, scode = sh("cd " .. q(crepo) .. " && env -u CMAKE_C_COMPILER_LAUNCHER cmake -S . -B build -G '"
      .. gen.name .. "' >/dev/null && cmake --build build")
    eq(scode, 0, label .. "the source checkout builds")
    eq(run_prog(crepo), 3, label .. "... and its program returns VAL")

    local cdir = F.real .. "/ccache-" .. gen.tag
    uv.os_setenv("CCACHE_DIR", cdir)
    if have_ccache then sh("ccache -z") end
    local C1 = assert(ts.create_worktree{ repo = crepo, title = "cc one " .. gen.tag })
    local c1 = assert(life.run_bootstrap(C1.id, { confirmed = true }))
    eq(c1.setup.state, "ok", label .. "thread 1's setup builds")
    ok(type(c1.ignored) == "table" and c1.ignored.build_seed ~= nil, label .. "build_seed is ignored and reported")
    eq(c1.ccache, have_ccache and "on" or "missing", label .. "the result says whether ccache was used")
    local cache1 = read(C1.cwd .. "/build/CMakeCache.txt") or ""
    ok(cache1:find("CMAKE_CACHEFILE_DIR:INTERNAL=" .. C1.cwd .. "/build", 1, true) ~= nil,
      label .. "thread 1 configured its own build dir")
    eq(cache1:find(crepo .. "/build", 1, true), nil, label .. "... with nothing from the source checkout's tree")
    local h1, m1 = 0, 0
    if have_ccache then h1, m1 = stats(); sh("ccache -z") end

    local C2 = assert(ts.create_worktree{ repo = crepo, title = "cc two " .. gen.tag })
    local c2 = assert(life.run_bootstrap(C2.id, { confirmed = true }))
    eq(c2.setup.state, "ok", label .. "thread 2's setup builds")
    eq(run_prog(C2.cwd), 3, label .. "thread 2's program returns VAL")
    if have_ccache then
      local h2, m2 = stats()
      io.write(string.format("thread_bootstrap: %s ccache thread1 hits=%d misses=%d (%.2fs); thread2 hits=%d misses=%d (%.2fs)\n",
        gen.tag, h1, m1, c1.setup.secs, h2, m2, c2.setup.secs))
      ok(m1 >= 2, label .. "thread 1 compiled every source (misses " .. m1 .. ")")
      -- BMUX-152 #5664, as measured: the build tool still runs every compile
      -- step in a fresh build dir (it has no objects yet), but none of them
      -- compiles for real: an unchanged tree is all ccache hits
      eq(m2, 0, label .. "thread 2 compiled nothing for real (misses " .. m2 .. ", thread 1 " .. m1 .. ")")
      eq(h2, m1, label .. "every compile thread 1 did is a cache hit in thread 2 (hits " .. h2 .. ")")
    end

    -- BMUX-239: a header edited in the thread rebuilds what includes it.
    -- The edit comes a moment after the build, as a person's or the model's
    -- would: make 3.81 compares whole seconds, so an object rebuilt in the
    -- same second as the program it links into would not relink.
    sh("sleep 1.2")
    write(C2.cwd .. "/val.h", "#define VAL 5\n")
    local fut = os.time() + 5
    assert(uv.fs_utime(C2.cwd .. "/val.h", fut, fut))
    local rb, rcode = sh("cmake --build " .. q(C2.cwd .. "/build"))
    eq(rcode, 0, label .. "the rebuild after a header edit succeeds")
    eq(compiled(rb, "main.c"), 1, label .. "the object that includes the header is rebuilt")
    eq(compiled(rb, "util.c"), 0, label .. "... and the one that does not is not")
    eq(run_prog(C2.cwd), 5, label .. "the rebuilt program sees the edited header")
    eq(run_prog(C1.cwd), 3, label .. "thread 1 is untouched")
    eq(run_prog(crepo), 3, label .. "the source checkout is untouched")
    -- and a header edited in the source checkout does not leak into a thread
    write(crepo .. "/val.h", "#define VAL 7\n")
    assert(uv.fs_utime(crepo .. "/val.h", fut + 5, fut + 5))
    local rb1 = sh("cmake --build " .. q(C1.cwd .. "/build"))
    eq(compiled(rb1), 0, label .. "a source-checkout header edit rebuilds nothing in a thread")
    eq(run_prog(C1.cwd), 3, label .. "... whose program is unchanged")
    uv.os_unsetenv("CCACHE_DIR")
  end
end, debug.traceback))
