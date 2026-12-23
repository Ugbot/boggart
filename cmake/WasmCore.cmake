# WasmCore.cmake -- the step core (lua/stepcore.lua) built as a WASI reactor
# module, boggart-core.wasm, for hosts with no machine of their own
# (docs/wasm-core.md).
#
# This is a second target architecture inside a native build, so it does not
# go through the project's compiler: one custom command drives a wasm-capable
# clang against a WASI sysroot. Both are optional on a developer machine.
#
#   BOGGART_WASM          AUTO (default): build it when the toolchain is found
#                         ON: fail configure when it is not (CI on Linux,
#                         via the BOGGART_WASM environment variable)
#                         OFF: never
#   BOGGART_WASM_CC       a clang that targets wasm32-wasip1
#   BOGGART_WASI_SYSROOT  a WASI sysroot (wasi-sdk's share/wasi-sysroot,
#                         or a distro's wasi-libc)
#
# WASI_SDK_PATH and BOGGART_WASM in the environment override the cache, so a
# CI build restored from an older cache still uses the toolchain it installed
# rather than whatever an earlier configure found. Sets BOGGART_WASM_CORE to
# the .wasm path when the target exists, empty otherwise.
set(BOGGART_WASM AUTO CACHE STRING "Build the WASM step core: AUTO, ON or OFF")
set_property(CACHE BOGGART_WASM PROPERTY STRINGS AUTO ON OFF)
if(DEFINED ENV{BOGGART_WASM})
  set(BOGGART_WASM "$ENV{BOGGART_WASM}" CACHE STRING "Build the WASM step core: AUTO, ON or OFF" FORCE)
endif()
set(BOGGART_WASM_CORE "")

if(BOGGART_WASM STREQUAL "OFF")
  return()
endif()

set(_wasi_sdk "$ENV{WASI_SDK_PATH}")
if(_wasi_sdk AND EXISTS "${_wasi_sdk}/bin/clang" AND EXISTS "${_wasi_sdk}/share/wasi-sysroot")
  set(BOGGART_WASM_CC "${_wasi_sdk}/bin/clang" CACHE FILEPATH "clang targeting wasm32-wasip1" FORCE)
  set(BOGGART_WASI_SYSROOT "${_wasi_sdk}/share/wasi-sysroot" CACHE PATH "WASI sysroot" FORCE)
endif()
find_program(BOGGART_WASM_CC NAMES clang
  HINTS /opt/homebrew/opt/llvm/bin /usr/local/opt/llvm/bin
  NO_DEFAULT_PATH)
if(NOT BOGGART_WASM_CC)
  find_program(BOGGART_WASM_CC NAMES clang)
endif()
find_path(BOGGART_WASI_SYSROOT NAMES include/wasm32-wasip1/stdio.h include/stdio.h
  PATHS /opt/homebrew/share/wasi-sysroot /usr/local/share/wasi-sysroot
        /usr/share/wasi-sysroot /opt/wasi-sdk/share/wasi-sysroot
  NO_DEFAULT_PATH NO_CMAKE_FIND_ROOT_PATH)

# setjmp/longjmp carry Lua's errors, so the probe checks they lower to wasm
# exception handling and link (-lsetjmp), not only that a file compiles: a
# sysroot without libsetjmp or a clang without the wasm backend fails here.
set(_wasm_flags --target=wasm32-wasip1 -O2 -mllvm -wasm-enable-sjlj)
set(_wasm_ok FALSE)
set(_wasm_why "")
if(NOT BOGGART_WASM_CC)
  set(_wasm_why "no clang found (set BOGGART_WASM_CC or WASI_SDK_PATH)")
elseif(NOT BOGGART_WASI_SYSROOT)
  set(_wasm_why "no WASI sysroot found (set BOGGART_WASI_SYSROOT or WASI_SDK_PATH)")
else()
  set(_probe_dir ${CMAKE_CURRENT_BINARY_DIR}/wasm-probe)
  file(MAKE_DIRECTORY ${_probe_dir})
  file(WRITE ${_probe_dir}/probe.c
    "#include <setjmp.h>\n#include <stdio.h>\n#include <math.h>\n"
    "static jmp_buf b;\n"
    "__attribute__((export_name(\"f\"))) double f(double x) {\n"
    "  if (setjmp(b) == 0) longjmp(b, 1);\n  return fmod(x, 3.0) + (double)(long long)x;\n}\n")
  execute_process(
    COMMAND ${BOGGART_WASM_CC} ${_wasm_flags} --sysroot=${BOGGART_WASI_SYSROOT}
      -mexec-model=reactor ${_probe_dir}/probe.c -lsetjmp -o ${_probe_dir}/probe.wasm
    RESULT_VARIABLE _rc OUTPUT_VARIABLE _out ERROR_VARIABLE _out)
  if(_rc EQUAL 0)
    set(_wasm_ok TRUE)
  else()
    string(REGEX REPLACE "\n.*" "" _first "${_out}")
    set(_wasm_why "${BOGGART_WASM_CC} cannot build a wasm32-wasip1 reactor against ${BOGGART_WASI_SYSROOT}: ${_first}")
  endif()
endif()

if(NOT _wasm_ok)
  if(BOGGART_WASM STREQUAL "ON")
    message(FATAL_ERROR "BOGGART_WASM=ON but ${_wasm_why}")
  endif()
  message(STATUS "WASM step core: skipped (${_wasm_why})")
  return()
endif()

# The Lua the module carries. json is the real lua/json.lua, wired to the C
# codec the same way the native binary wires it.
set(_wasm_lua_modules
  "json=${CMAKE_CURRENT_SOURCE_DIR}/lua/json.lua"
  "b64=${CMAKE_CURRENT_SOURCE_DIR}/lua/b64.lua"
  "stepcore=${CMAKE_CURRENT_SOURCE_DIR}/lua/stepcore.lua")
set(_wasm_lua_files
  ${CMAKE_CURRENT_SOURCE_DIR}/lua/json.lua
  ${CMAKE_CURRENT_SOURCE_DIR}/lua/b64.lua
  ${CMAKE_CURRENT_SOURCE_DIR}/lua/stepcore.lua)
set(_wasm_embed_c ${CMAKE_CURRENT_BINARY_DIR}/wasm/stepcore_modules.c)
# '|' and not ';' between entries: a ';' in a custom command splits the shell line.
string(REPLACE ";" "|" _wasm_lua_spec "${_wasm_lua_modules}")
add_custom_command(OUTPUT ${_wasm_embed_c}
  COMMAND ${CMAKE_COMMAND} -DOUT=${_wasm_embed_c} "-DMODULES=${_wasm_lua_spec}"
    -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/EmbedLua.cmake
  DEPENDS ${_wasm_lua_files} ${CMAKE_CURRENT_SOURCE_DIR}/cmake/EmbedLua.cmake
  COMMENT "Embedding Lua for the WASM step core"
  VERBATIM)

# The interpreter and standalone tools are not part of a library build, and
# io/os/linit are replaced by stepcore_wasm.c (no files, no processes).
file(GLOB _wasm_lua_c CONFIGURE_DEPENDS ${LUA_SRC}/*.c)
list(FILTER _wasm_lua_c EXCLUDE REGEX "/(lua|luac|onelua|linit|liolib|loslib)\\.c$")
# A session's state is a SQLite image (lua/stepcore.lua), so the module
# carries the vendored SQLite and the same `db` binding as the native binary.
# SQLITE_OS_OTHER drops the unix VFS for the file-less one in
# sqlite_wasm_os.c; temp storage stays in memory for the same reason.
set(_wasm_sources ${_wasm_lua_c}
  ${VENDOR}/sqlite/sqlite3.c
  ${CMAKE_CURRENT_SOURCE_DIR}/src/ldb.c
  ${CMAKE_CURRENT_SOURCE_DIR}/src/wasm/sqlite_wasm_os.c
  ${CMAKE_CURRENT_SOURCE_DIR}/src/ljson.c
  ${CMAKE_CURRENT_SOURCE_DIR}/src/lhash.c
  ${CMAKE_CURRENT_SOURCE_DIR}/src/wasm/stepcore_wasm.c
  ${_wasm_embed_c})

# WASI has neither a process clock nor signals. The emulation libraries supply
# clock() for os.clock and the sig_atomic_t that lstate.h takes from signal.h.
set(BOGGART_WASM_CORE ${CMAKE_CURRENT_BINARY_DIR}/boggart-core.wasm)
add_custom_command(OUTPUT ${BOGGART_WASM_CORE}
  COMMAND ${BOGGART_WASM_CC} ${_wasm_flags} --sysroot=${BOGGART_WASI_SYSROOT}
    -mexec-model=reactor
    -D_WASI_EMULATED_PROCESS_CLOCKS -D_WASI_EMULATED_SIGNAL
    -DSQLITE_OS_OTHER=1 -DSQLITE_THREADSAFE=0 -DSQLITE_TEMP_STORE=3
    -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_OMIT_WAL -DSQLITE_DQS=0
    -I${LUA_SRC} -I${VENDOR}/sqlite -I${CMAKE_CURRENT_SOURCE_DIR}/src -w
    ${_wasm_sources}
    -lsetjmp -lwasi-emulated-process-clocks -lwasi-emulated-signal
    -Wl,--strip-debug
    -o ${BOGGART_WASM_CORE}
  DEPENDS ${_wasm_sources}
  COMMENT "Building the WASM step core (boggart-core.wasm)"
  VERBATIM)
add_custom_target(boggart_wasm_core ALL DEPENDS ${BOGGART_WASM_CORE})
message(STATUS "WASM step core: ${BOGGART_WASM_CORE} (${BOGGART_WASM_CC})")
