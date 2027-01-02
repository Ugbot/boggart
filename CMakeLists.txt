# boggart -- single embedded exe: C core + embedded Lua 5.4 harness + libcurl.
#
# Configure with Ninja:
#   cmake -B build -G Ninja && cmake --build build && ctest --test-dir build
#
# The binary is written to the source root (./boggart) so the documented
# invocations keep working. Everything else stays in the build dir.
#
# Every third-party library is built from source and linked statically.
# Native Windows (MSVC / clang-cl -- never MinGW) uses Schannel; macOS/Linux
# use mbedTLS. libc and OS frameworks stay dynamic because they are the
# platform. See the curl block.
cmake_minimum_required(VERSION 3.24)
project(boggart C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE RelWithDebInfo CACHE STRING "" FORCE)
endif()

# Build identity: the core commit, dirty flag and store schema behind
# `boggart --version` (generated boggart-build.h; BMUX-169).
include(cmake/BuildIdentity.cmake)

# ---- MSVC global settings --------------------------------------------------
# Must come before add_subdirectory()/FetchContent so the vendored trees
# inherit them. `MSVC` is also true for clang-cl, which is what we want here:
# both take cl-style flags for these.
#
#   /utf-8  the sources are UTF-8 (lhttp.c, for one, has non-ASCII in
#           comments). Without it MSVC decodes them in the system ANSI code
#           page and emits C4819 on every such file.
#   _CRT_*  mute the "use strcpy_s instead" deprecation flood, which would
#           otherwise bury every real warning.
if(MSVC)
  add_compile_options(/utf-8)
  add_compile_definitions(_CRT_SECURE_NO_WARNINGS _CRT_NONSTDC_NO_WARNINGS)
endif()

# ---- warning policy --------------------------------------------------------
# Two levels, applied by linking one of these interface targets:
#
#   boggart_warnings  our own code, built warning-clean
#   boggart_quiet     vendored code, silenced
#
# MSVC spells both differently, hence the generator expressions. Note clang-cl
# reports C_COMPILER_ID=Clang and so takes the GCC-spelled branch -- that is
# correct rather than accidental, as clang-cl accepts -Wall/-Wextra/-w.
#
# CMP0092 is NEW at any minimum of 3.15 or later (ours is 3.24), so CMake does *not* put a
# default /W3 in CMAKE_C_FLAGS; there is nothing for /w to fight with.
add_library(boggart_warnings INTERFACE)
target_compile_options(boggart_warnings INTERFACE
  $<$<C_COMPILER_ID:MSVC>:/W3>
  $<$<NOT:$<C_COMPILER_ID:MSVC>>:-Wall>
  $<$<NOT:$<C_COMPILER_ID:MSVC>>:-Wextra>
  $<$<NOT:$<C_COMPILER_ID:MSVC>>:-Wno-unused-parameter>)

add_library(boggart_quiet INTERFACE)

# ---- sanitizers (BOG-10) --------------------------------------------------------
# BOGGART_SANITIZER=none|address|undefined|address,undefined|thread, applied PER
# TARGET by boggart_apply_sanitizer() -- never as a global flag (after Venus's
# venus_apply_sanitizer: a global -fsanitize also instruments build-time tools,
# which then crash mid-build). Use a separate build tree per sanitizer.
set(BOGGART_SANITIZER "none" CACHE STRING "none, address, undefined, address,undefined or thread")
set(BOG_SAN_FLAGS "")
if(NOT BOGGART_SANITIZER STREQUAL "none")
  if(MSVC)
    if(NOT BOGGART_SANITIZER STREQUAL "address")
      message(FATAL_ERROR "MSVC supports only BOGGART_SANITIZER=address")
    endif()
    set(BOG_SAN_FLAGS /fsanitize=address)
  else()
    if(NOT BOGGART_SANITIZER MATCHES "^(address|undefined|address,undefined|thread)$")
      message(FATAL_ERROR "unknown BOGGART_SANITIZER '${BOGGART_SANITIZER}'")
    endif()
    if(BOGGART_SANITIZER MATCHES "thread" AND BOGGART_SANITIZER MATCHES "address")
      message(FATAL_ERROR "thread and address sanitizers cannot be combined")
    endif()
    set(BOG_SAN_FLAGS -fsanitize=${BOGGART_SANITIZER} -fno-omit-frame-pointer -g)
    if(BOGGART_SANITIZER MATCHES "undefined")
      list(APPEND BOG_SAN_FLAGS -fno-sanitize-recover=undefined)   # UB fails the test, not a log line
    endif()
  endif()
  message(STATUS "boggart: sanitizer ${BOGGART_SANITIZER} on boggart's own targets")
  # The thread sanitizer follows setjmp/longjmp, but on macOS not _longjmp, which
  # Lua throws and yields with. Each one left entries on the sanitizer's own call
  # stack, and after some 20,000 it overwrote its memory: hangs and aborts in a
  # program without a fault.
  if(BOGGART_SANITIZER STREQUAL "thread")
    set(BOG_TSAN_LUA "-DLUAI_THROW(L,c)=longjmp((c)->b, 1)"
      "-DLUAI_TRY(L,c,f,ud)=if (setjmp((c)->b) == 0) ((f)(L, ud))")
  endif()
endif()
function(boggart_apply_sanitizer)
  if(BOG_SAN_FLAGS)
    foreach(t ${ARGN})
      if(TARGET ${t})
        target_compile_options(${t} PRIVATE ${BOG_SAN_FLAGS})
        if(NOT MSVC)
          target_link_options(${t} PRIVATE ${BOG_SAN_FLAGS})
        endif()
      endif()
    endforeach()
  endif()
endfunction()
target_compile_options(boggart_quiet INTERFACE
  $<$<C_COMPILER_ID:MSVC>:/w>
  $<$<NOT:$<C_COMPILER_ID:MSVC>>:-w>)

# ---- fully static build (Linux) ---------------------------------------------
# BOGGART_STATIC=ON links the boggart CLI with -static, libc included, so the
# binary runs on any Linux kernel of the same architecture whatever libc (or
# none) the machine has. Meant for musl (Alpine): a static glibc binary still
# dlopens NSS modules for getpwnam/getaddrinfo, and glibc warns about exactly
# that at link time. See docs/static-build.md.
#
# The studio is not part of it: it needs the machine's X11/Wayland/GL, which
# are dynamic by nature, so BOGGART_STATIC turns BOGGART_BUILD_APP off.
# Only the boggart executable is linked statically; the C test programs keep
# the default link, since ctest runs them on the build machine.
option(BOGGART_STATIC "Link the boggart CLI fully statically, libc included (Linux, musl)" OFF)
if(BOGGART_STATIC)
  if(APPLE OR WIN32)
    message(FATAL_ERROR "BOGGART_STATIC is Linux-only: macOS and Windows have no static libc to link")
  endif()
  set(BOGGART_BUILD_APP OFF CACHE BOOL "Build the boggart-studio desktop app" FORCE)
  include(CheckCSourceCompiles)
  check_c_source_compiles("#include <stddef.h>
#include <limits.h>
#ifdef __GLIBC__
#error glibc
#endif
int main(void) { return 0; }" BOGGART_LIBC_NOT_GLIBC)
  if(NOT BOGGART_LIBC_NOT_GLIBC)
    message(WARNING "BOGGART_STATIC with glibc: the binary links, but user/host lookups "
      "still need the build machine's glibc at run time. Build against musl (Alpine) instead.")
  endif()
  message(STATUS "boggart: fully static CLI (BOGGART_STATIC=ON), studio off")
endif()

# ---- libcurl ---------------------------------------------------------------
# Built from source and linked statically on every platform, so neither
# binary dlopens a Cellar or distro libcurl. Same FetchContent pin as SDL.
#
# TLS is the OS store where the OS has one that speaks TLS 1.3 (Schannel on
# Windows). Apple's Secure Transport does not, so macOS and Linux use a
# pinned mbedTLS -- small, CMake-native, no OpenSSL/Perl/NASM. Optional
# curl features stay off so the fetch has no other transitive dependencies.
#
# curl's own lib/CMakeLists.txt defines the CURL::libcurl alias in-tree and
# puts CURL_STATICLIB in the static target's INTERFACE_COMPILE_DEFINITIONS, so
# the link line below is identical on all three platforms.
#
# Not below 8.21: 8.20 never reads the socket its resolver thread wakes it on,
# so an event loop turns without a pause for as long as a transfer runs
# (tests/stream_idle.lua).
set(BOGGART_CURL_VERSION 8.24.0)
set(BOGGART_CURL_SHA256 fc2186817a3966cc99567da5d7284bcd5ed0538d654a634f666ebeeeebe4b174)

set(BUILD_CURL_EXE     OFF CACHE BOOL "" FORCE)
set(BUILD_SHARED_LIBS  OFF CACHE BOOL "" FORCE)
set(BUILD_STATIC_LIBS  ON  CACHE BOOL "" FORCE)
set(BUILD_TESTING      OFF CACHE BOOL "" FORCE)
set(BUILD_LIBCURL_DOCS OFF CACHE BOOL "" FORCE)
set(ENABLE_CURL_MANUAL OFF CACHE BOOL "" FORCE)
set(CURL_USE_LIBPSL    OFF CACHE BOOL "" FORCE)
set(USE_LIBIDN2        OFF CACHE BOOL "" FORCE)
set(USE_NGHTTP2        OFF CACHE BOOL "" FORCE)
# http and https only: a URL may come from a model. A scheme curl adds later
# has to be named here; tests/stream_idle.lua lists what the build answers to.
foreach(_proto DICT FILE FTP GOPHER IMAP IPFS LDAP LDAPS MQTT POP3 RTSP SMTP TELNET TFTP WEBSOCKETS)
  set(CURL_DISABLE_${_proto} ON CACHE BOOL "" FORCE)
endforeach()
# curl looks for libssh2 by itself: on a Mac with Homebrew that added scp and
# sftp, and a binary that only starts where Homebrew's copy is.
set(CURL_USE_LIBSSH2   OFF CACHE BOOL "" FORCE)
set(CURL_USE_LIBSSH    OFF CACHE BOOL "" FORCE)
set(CURL_USE_PKGCONFIG OFF CACHE BOOL "" FORCE)
set(CURL_USE_CMAKECONFIG OFF CACHE BOOL "" FORCE)
set(CURL_ZLIB          OFF CACHE STRING "" FORCE)
set(CURL_BROTLI        OFF CACHE STRING "" FORCE)
set(CURL_ZSTD          OFF CACHE STRING "" FORCE)

include(FetchContent)
if(WIN32)
  set(CURL_USE_SCHANNEL ON  CACHE BOOL "" FORCE)
  set(CURL_USE_OPENSSL  OFF CACHE BOOL "" FORCE)
  set(CURL_USE_MBEDTLS  OFF CACHE BOOL "" FORCE)
  set(CURL_CA_BUNDLE    "none" CACHE STRING "" FORCE)
else()
  # Official release tarball (not GitHub's auto source.zip): that one ships
  # the generated files, so the fetch does not need Python.
  set(BOGGART_MBEDTLS_VERSION 3.6.4)
  set(BOGGART_MBEDTLS_SHA256 ec35b18a6c593cf98c3e30db8b98ff93e8940a8c4e690e66b41dfc011d678110)
  set(ENABLE_PROGRAMS OFF CACHE BOOL "" FORCE)
  set(ENABLE_TESTING  OFF CACHE BOOL "" FORCE)
  set(GEN_FILES       OFF CACHE BOOL "" FORCE)
  set(USE_STATIC_MBEDTLS_LIBRARY ON  CACHE BOOL "" FORCE)
  set(USE_SHARED_MBEDTLS_LIBRARY OFF CACHE BOOL "" FORCE)
  set(DISABLE_PACKAGE_CONFIG_AND_INSTALL ON CACHE BOOL "" FORCE)
  # mbedTLS builds itself with -Werror. GCC 12 and later report a false
  # -Warray-bounds in mbedtls_xor (library/common.h, inlined from ctr_drbg.c),
  # which stops the build on newer distributions (Alpine 3.22 among them). The
  # warning is in vendored code we do not patch, so on GCC its warnings stay
  # warnings; clang (macOS, the release builds' other compilers) is unchanged.
  if(CMAKE_C_COMPILER_ID STREQUAL "GNU")
    set(MBEDTLS_FATAL_WARNINGS OFF CACHE BOOL "" FORCE)
  endif()
  FetchContent_Declare(mbedtls
    URL https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-${BOGGART_MBEDTLS_VERSION}/mbedtls-${BOGGART_MBEDTLS_VERSION}.tar.bz2
    URL_HASH SHA256=${BOGGART_MBEDTLS_SHA256}
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
  FetchContent_MakeAvailable(mbedtls)
  # Point curl's FindMbedTLS at the in-tree targets before it configures.
  # The .a files do not exist yet; the target names resolve at link time.
  FetchContent_GetProperties(mbedtls SOURCE_DIR mbedtls_SOURCE_DIR)
  set(MBEDTLS_INCLUDE_DIR "${mbedtls_SOURCE_DIR}/include" CACHE PATH "" FORCE)
  set(MBEDTLS_LIBRARY     mbedtls   CACHE FILEPATH "" FORCE)
  set(MBEDX509_LIBRARY    mbedx509  CACHE FILEPATH "" FORCE)
  set(MBEDCRYPTO_LIBRARY  mbedcrypto CACHE FILEPATH "" FORCE)
  set(CURL_USE_MBEDTLS ON  CACHE BOOL "" FORCE)
  set(CURL_USE_OPENSSL OFF CACHE BOOL "" FORCE)
  set(CURL_USE_SCHANNEL OFF CACHE BOOL "" FORCE)
  # Bake the platform CA path if cmake finds one; HTTPS still works when
  # copied to another Unix box that keeps certs in the usual places.
endif()

string(REPLACE "." "_" _curl_tag "curl-${BOGGART_CURL_VERSION}")
FetchContent_Declare(curl
  URL https://github.com/curl/curl/releases/download/${_curl_tag}/curl-${BOGGART_CURL_VERSION}.tar.xz
  URL_HASH SHA256=${BOGGART_CURL_SHA256}
  DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
FetchContent_MakeAvailable(curl)

set(VENDOR ${CMAKE_CURRENT_SOURCE_DIR}/src/vendor)
set(LUA_SRC ${VENDOR}/lua/src)
# BBONE-192: the step core as a WASI module, when a wasm toolchain is present.
include(${CMAKE_CURRENT_SOURCE_DIR}/cmake/WasmCore.cmake)

# Lua's platform define: dlopen/popen support.
#
# Windows deliberately gets *no* define. luaconf.h already derives
# LUA_USE_WINDOWS from _WIN32 on its own, and the guard it uses is
# `#if !defined(LUA_USE_C89) && defined(_WIN32)` -- so passing LUA_USE_C89
# here (the old else-branch) would suppress it and cost us LUA_DL_DLL,
# popen/pclose and the Windows-specific lua_writeline/`system` paths.
if(APPLE)
  set(LUA_PLAT LUA_USE_MACOSX)
elseif(WIN32)
  set(LUA_PLAT "")
elseif(UNIX)
  set(LUA_PLAT LUA_USE_LINUX)
else()
  set(LUA_PLAT LUA_USE_C89)
endif()

# ---- vendored Lua 5.4 (minus the two files that define main()) --------------
file(GLOB LUA_SOURCES CONFIGURE_DEPENDS ${LUA_SRC}/*.c)
list(FILTER LUA_SOURCES EXCLUDE REGEX "/(lua|luac)\\.c$")

add_library(lua_vendor STATIC ${LUA_SOURCES})
if(LUA_PLAT)
  target_compile_definitions(lua_vendor PUBLIC ${LUA_PLAT})
endif()
target_include_directories(lua_vendor PUBLIC ${LUA_SRC})
target_link_libraries(lua_vendor PRIVATE boggart_warnings)
# LUA_USE_LINUX implies LUA_USE_DLOPEN, and Lua's math library needs libm.
# Both are folded into libc on glibc >= 2.34, but not on musl or older glibc.
# macOS needs neither; Windows needs neither.
if(UNIX AND NOT APPLE)
  target_link_libraries(lua_vendor PUBLIC m ${CMAKE_DL_LIBS})
endif()

# ---- vendored SQLite (FTS5, R*Tree + Geopoly, single-threaded, no loadable extensions) --------
# Upstream code: warnings suppressed, as in the Makefile.
add_library(sqlite_vendor STATIC ${VENDOR}/sqlite/sqlite3.c)
# SQLITE_THREADSAFE=2 ("multi-thread"), not 0.
#
# 0 compiles SQLite with no mutexes whatsoever: correct only while exactly one
# thread ever touches it, and undefined behaviour with no diagnostic the moment
# that stops being true. Since the bus journals a row on every send/publish,
# any second thread makes that a live hazard.
#
# 2 is safe to use from multiple threads provided a single *connection* is not
# used by two threads at once -- which is the discipline we want anyway: the
# Lua thread owns bog.db, and any worker thread that needs the store opens its
# own connection. It costs mutexes only around shared global structures, not
# per-connection, so it is materially cheaper than 1 (fully serialized).
target_compile_definitions(sqlite_vendor PRIVATE
  SQLITE_ENABLE_FTS5 SQLITE_ENABLE_RTREE SQLITE_ENABLE_GEOPOLY
  SQLITE_THREADSAFE=2 SQLITE_OMIT_LOAD_EXTENSION)
target_include_directories(sqlite_vendor PUBLIC ${VENDOR}/sqlite)
target_link_libraries(sqlite_vendor PRIVATE boggart_quiet)

# ---- vendored cJSON (for the C MCP client) ---------------------------------
add_library(cjson_vendor STATIC ${VENDOR}/cjson/cJSON.c)
target_include_directories(cjson_vendor PUBLIC ${VENDOR}/cjson)
target_link_libraries(cjson_vendor PRIVATE boggart_quiet)

# ---- isocline: the line editor (MIT, Daan Leijen) ---------------------------
# Replaces linenoise, which was termios/ioctl to the core with no Windows port
# -- so on Windows the REPL previously had no line editor at all. isocline
# carries a console-API backend alongside the POSIX one, and keeps history,
# completion, multi-line editing and UTF-8.
#
# Single translation unit: src/isocline.c #includes the other .c files unless
# IC_SEPARATE_OBJS is set, which we leave off so no internal symbols escape.
add_library(isocline_vendor STATIC ${VENDOR}/isocline/src/isocline.c)
target_include_directories(isocline_vendor PUBLIC ${VENDOR}/isocline/include)
target_link_libraries(isocline_vendor PRIVATE boggart_quiet)

# ---- libuv (MIT) -----------------------------------------------------------
# Vendored for the cross-platform primitives the C stdlib lacks: process spawn
# with piped stdio, non-blocking pipe reads, and the filesystem calls. In C
# (unlike C++ with std::filesystem) it covers all of them, and uv_pipe_t hides
# the overlapped-named-pipe dance that IOCP requires on Windows.
#
# Static only, and EXCLUDE_FROM_ALL so nothing builds unless we link it.
set(LIBUV_BUILD_SHARED OFF CACHE BOOL "" FORCE)
set(LIBUV_BUILD_TESTS  OFF CACHE BOOL "" FORCE)
set(LIBUV_BUILD_BENCH  OFF CACHE BOOL "" FORCE)
add_subdirectory(${VENDOR}/libuv ${CMAKE_CURRENT_BINARY_DIR}/libuv EXCLUDE_FROM_ALL)

# ---- luv: libuv bindings for Lua (Apache-2.0, luvit) -----------------------
# Rather than hand-writing C bindings for the slice of libuv we happen to need,
# vendor the complete ones. This is the same binding Neovim ships as vim.uv, so
# it is well travelled, and it puts the whole event loop -- spawn, pipes,
# timers, async -- in Lua where the agent can rewrite it. Hand-rolled C
# bindings would have locked the interesting parts away from the model, which
# is precisely backwards for this project.
#
# luv is a single translation unit: src/luv.c #includes the other .c files, so
# only luv.c is compiled here. compat-5.3.h is vendored alongside (it is a
# submodule upstream, hence absent from release tarballs); on Lua 5.4 it is
# very nearly a no-op, but luv.c includes it unconditionally.
add_library(luv_lua STATIC ${VENDOR}/luv/luv.c)
target_include_directories(luv_lua PRIVATE
  ${LUA_SRC}
  ${VENDOR}/luv
  ${VENDOR}/libuv/include)
# PUBLIC on uv_a so CMake orders the static archives correctly at the final
# link -- luv.c is nothing but undefined uv_* references.
target_link_libraries(luv_lua PRIVATE boggart_quiet PUBLIC uv_a)

# ---- voice input: whisper.cpp + miniaudio (opt-in) -------------------------
# Native speech-to-text ("speak and/or type"). The whole stack -- whisper.cpp,
# GGML, and the miniaudio capture header -- is heavy (a multi-minute cold build
# and a GGML backend per platform), so it is opt-in behind BOGGART_VOICE and OFF
# by default: a normal build and CI never fetch it. src/lvoice.c is compiled into
# both binaries regardless; without the option it degrades to voice.built()==false
# and the front ends hide the affordance. See src/lvoice.c.
#
# When ON: whisper.cpp is FetchContent'd and linked statically (same mechanism as
# SDL3/curl), and miniaudio is vendored as one implementation TU (like sqlite).
# The model weights are NOT bundled -- voice.model_path() resolves them at run
# time from $BOGGART_WHISPER_MODEL or ~/.boggart/models/ggml-base.en.bin.
option(BOGGART_VOICE "Build native voice input (whisper.cpp + miniaudio)" OFF)

set(VOICE_LIBS "")
set(VOICE_DEFS "")
if(BOGGART_VOICE)
  # whisper.cpp / GGML are C++. The project is declared C-only (project(boggart C)),
  # so turn CXX on for this configuration; it also means the executables that link
  # whisper must be linked with the C++ driver (LINKER_LANGUAGE CXX below) to pull
  # in libc++/libstdc++.
  enable_language(CXX)
  # GGML's Metal backend is Objective-C (.m). GGML enables OBJC itself, but the
  # top-level project must own the compile rules before the studio (SDL) build is
  # generated alongside it, or the generate step fails on a missing
  # CMAKE_OBJC_COMPILE_OBJECT. Enabling it here is harmless off Apple's Metal path.
  if(APPLE)
    enable_language(OBJC)
  endif()
  set(BOGGART_WHISPER_VERSION 1.9.3)
  set(BOGGART_WHISPER_SHA256 1650f884effba487025143bd8facd2f9fb40a83b3737a732803c67a8d659d9c0)

  # Library only: no CLI examples, no server, no tests. GGML picks its backend
  # per platform (Metal on Apple, CUDA where present, CPU otherwise). Embedding
  # the Metal library keeps boggart-studio genuinely one file -- no .metallib to
  # ship beside it.
  set(WHISPER_BUILD_TESTS    OFF CACHE BOOL "" FORCE)
  set(WHISPER_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
  set(WHISPER_BUILD_SERVER   OFF CACHE BOOL "" FORCE)
  if(APPLE)
    set(GGML_METAL_EMBED_LIBRARY ON CACHE BOOL "" FORCE)
  endif()

  include(FetchContent)
  FetchContent_Declare(whisper
    URL https://github.com/ggml-org/whisper.cpp/archive/refs/tags/v${BOGGART_WHISPER_VERSION}.tar.gz
    URL_HASH SHA256=${BOGGART_WHISPER_SHA256}
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
  FetchContent_MakeAvailable(whisper)

  # miniaudio: single-header capture library, compiled once as its own static
  # lib (pattern of sqlite_vendor). Capture-only build flags live in the .c.
  add_library(miniaudio_vendor STATIC ${VENDOR}/miniaudio/miniaudio.c)
  target_include_directories(miniaudio_vendor PUBLIC ${VENDOR}/miniaudio)
  target_link_libraries(miniaudio_vendor PRIVATE boggart_quiet)
  if(APPLE)
    target_link_libraries(miniaudio_vendor PUBLIC
      "-framework CoreAudio" "-framework CoreFoundation" "-framework AudioToolbox")
  elseif(UNIX)
    target_link_libraries(miniaudio_vendor PUBLIC ${CMAKE_DL_LIBS} m pthread)
  endif()

  set(VOICE_LIBS whisper miniaudio_vendor)
  set(VOICE_DEFS BOGGART_VOICE=1)

  # System audio (voice.start{source="system"}) on macOS: a Core Audio process
  # tap, which is an Objective-C API. Built for any deployment target; the
  # code checks for macOS 14.2 at run time. Built with an SDK older than 14.2 it
  # only says that it is not there. Windows uses miniaudio's loopback.
  if(APPLE)
    add_library(voice_systap STATIC src/voice_systap_mac.m)
    target_compile_options(voice_systap PRIVATE -fobjc-arc)
    target_link_libraries(voice_systap PRIVATE boggart_warnings PUBLIC
      "-framework CoreAudio" "-framework Foundation")
    list(APPEND VOICE_LIBS voice_systap)
    list(APPEND VOICE_DEFS BOGGART_SYSTAP=1)
  endif()
endif()

# ---- ZeroMQ: libzmq (default OFF) ------------------------------------------
# src/lzmq.c is the Lua `zmq` module (DEALER/ROUTER/REQ on the uv loop) that
# the LLM Station client and any ZMQ-speaking extension run on. Opt-in on the
# BOGGART_VOICE doctrine: a normal build and CI never fetch libzmq. With
# -DBOGGART_ZMQ=ON libzmq is fetched and linked statically; without it
# zmq.built() is false and every socket entry point answers nil plus why (the
# msgpack codec, src/bmsgpack.c, works in every build). libzmq is C++, so ON
# turns CXX on and the executables link with the C++ driver.
option(BOGGART_ZMQ "Build the ZeroMQ transport (libzmq, static)" OFF)

# The native DEALER client for LLM Station's ZeroMQ daemon protocol
# (src/lstation.c, docs/station-zmq.md) stays opt-in on the BOGGART_VOICE
# doctrine: src/lstation.c is compiled into both binaries regardless, and
# without the option it degrades to station.built()==false (discovery and the
# envelope codec still work). It rides the shared ZMQ plumbing, so it needs
# BOGGART_ZMQ.
option(BOGGART_STATION "Build the native LLM Station ZeroMQ client" OFF)
if(BOGGART_STATION AND NOT BOGGART_ZMQ)
  message(FATAL_ERROR "BOGGART_STATION=ON needs BOGGART_ZMQ=ON")
endif()

set(STATION_LIBS "")
set(STATION_DEFS "")
if(BOGGART_ZMQ)
  enable_language(CXX)
  set(BOGGART_ZMQ_VERSION 4.3.5)
  set(BOGGART_ZMQ_SHA256 6653ef5910f17954861fe72332e68b03ca6e4d9c7160eb3a8de5a5a913bfab43)

  # Static library only: no tests, no perf tools, no draft sockets, no docs.
  set(BUILD_TESTS     OFF CACHE BOOL "" FORCE)
  set(ZMQ_BUILD_TESTS OFF CACHE BOOL "" FORCE)
  set(BUILD_SHARED    OFF CACHE BOOL "" FORCE)
  set(BUILD_STATIC    ON  CACHE BOOL "" FORCE)
  set(WITH_PERF_TOOL  OFF CACHE BOOL "" FORCE)
  set(WITH_DOCS       OFF CACHE BOOL "" FORCE)
  set(ENABLE_DRAFTS   OFF CACHE BOOL "" FORCE)
  set(WITH_LIBSODIUM  OFF CACHE BOOL "" FORCE)

  include(FetchContent)
  FetchContent_Declare(libzmq
    URL https://github.com/zeromq/libzmq/releases/download/v${BOGGART_ZMQ_VERSION}/zeromq-${BOGGART_ZMQ_VERSION}.tar.gz
    URL_HASH SHA256=${BOGGART_ZMQ_SHA256}
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
  # The 4.3.5 release predates CMake's current minimum-version floor; scope
  # the compatibility knob to this fetch so nothing else inherits it.
  set(CMAKE_POLICY_VERSION_MINIMUM 3.5)
  FetchContent_MakeAvailable(libzmq)
  unset(CMAKE_POLICY_VERSION_MINIMUM)

  set(STATION_LIBS libzmq-static)
  set(STATION_DEFS BOGGART_ZMQ=1)
  if(BOGGART_STATION)
    list(APPEND STATION_DEFS BOGGART_STATION=1)
  endif()
endif()

# ---- generated embedded Lua ------------------------------------------------
# Bakes lua/**/*.lua AND lua/**/*.json into a C lookup table. Regenerated
# whenever any embedded source changes; written to the build dir to keep the
# source tree clean. The .json files (models.json) must be in DEPENDS too, or
# editing the catalog seed silently does not re-bake.
file(GLOB_RECURSE LUA_MODULES CONFIGURE_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/lua/*.lua)
file(GLOB_RECURSE EMBED_DATA CONFIGURE_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/lua/*.json)
set(EMBEDDED_C ${CMAKE_CURRENT_BINARY_DIR}/embedded.c)

add_custom_command(
  OUTPUT ${EMBEDDED_C}
  COMMAND ${CMAKE_COMMAND}
          -DLUA_DIR=${CMAKE_CURRENT_SOURCE_DIR}/lua
          -DOUT=${EMBEDDED_C}
          -P ${CMAKE_CURRENT_SOURCE_DIR}/tools/bake_embedded.cmake
  DEPENDS ${LUA_MODULES} ${EMBED_DATA} ${CMAKE_CURRENT_SOURCE_DIR}/tools/bake_embedded.cmake
  COMMENT "Baking lua/ into embedded.c"
  VERBATIM)

# Pinned syntax parsers for process mining. Lua owns indexing and normalization.
add_library(mining_parser_vendor STATIC
  ${VENDOR}/tree-sitter/lib/src/lib.c
  ${VENDOR}/tree-sitter-lua/src/parser.c
  ${VENDOR}/tree-sitter-lua/src/scanner.c)
target_include_directories(mining_parser_vendor PUBLIC
  ${VENDOR}/tree-sitter/lib/include)
target_include_directories(mining_parser_vendor PRIVATE
  ${VENDOR}/tree-sitter/lib/src
  ${VENDOR}/tree-sitter-lua/src)
target_link_libraries(mining_parser_vendor PRIVATE boggart_quiet)

# ---- the executable --------------------------------------------------------
# (An earlier plan had a hand-written src/sysproc_{posix,win32}.c platform
# shim, wired in here by a glob. Vendoring libuv + luv replaced it: uv_spawn
# and uv_pipe_t already provide spawn, non-blocking pipe reads and the Win32
# overlapped-I/O handling, so the shim and its glob are gone.)
# Out-of-tree C modules (docs/extending.md, "Out-of-tree C modules").
# BOGGART_EXTRA_SOURCES lists C files compiled into boggart and the studio;
# BOGGART_EXTRA_MODULES lists name=luaopen_symbol pairs. Both executables walk
# the one generated table, so a module is added without patching
# src/boggart.c and src/bogembed.c in step. Trusted and compile-time only: the
# code runs in-process with everything boggart can do.
set(BOGGART_EXTRA_SOURCES "" CACHE STRING
  "C sources compiled into boggart and boggart-studio (see docs/extending.md)")
set(BOGGART_EXTRA_MODULES "" CACHE STRING
  "name=luaopen_symbol pairs registered in package.preload (see docs/extending.md)")

# Writes OUT: boggart_open_extra_modules(L), which puts each module in
# package.preload. Preload rather than an eager open, like luv: a module costs
# nothing until something requires it. With no modules the function is empty.
function(boggart_gen_extra_modules OUT)
  set(_decls "")
  set(_regs "")
  set(_seen "")
  foreach(_spec IN LISTS ARGN)
    if(NOT _spec MATCHES "^([A-Za-z_][A-Za-z0-9_.]*)=([A-Za-z_][A-Za-z0-9_]*)$")
      message(FATAL_ERROR "BOGGART_EXTRA_MODULES: '${_spec}' is not name=luaopen_symbol")
    endif()
    set(_name ${CMAKE_MATCH_1})
    set(_sym ${CMAKE_MATCH_2})
    if(_name IN_LIST _seen)
      message(FATAL_ERROR "BOGGART_EXTRA_MODULES: module '${_name}' named twice")
    endif()
    list(APPEND _seen ${_name})
    string(APPEND _decls "int ${_sym}(lua_State *L);\n")
    string(APPEND _regs "  lua_pushcfunction(L, ${_sym}); lua_setfield(L, -2, \"${_name}\");\n")
  endforeach()
  set(_body "")
  if(_regs)
    set(_body "  lua_getglobal(L, \"package\");\n  lua_getfield(L, -1, \"preload\");\n${_regs}  lua_pop(L, 2);\n")
  endif()
  file(CONFIGURE OUTPUT "${OUT}" CONTENT
"/* Generated from BOGGART_EXTRA_MODULES; do not edit. */
#include \"lua.h\"
${_decls}
void boggart_open_extra_modules(lua_State *L) {
  (void)L;
${_body}}
" @ONLY)
endfunction()

# Paths in the lists resolve against the core source directory, like
# BOGGART_EXTRA_TESTS.
set(BOGGART_EXTRA_C ${CMAKE_CURRENT_BINARY_DIR}/bog_extra_modules.c)
boggart_gen_extra_modules(${BOGGART_EXTRA_C} ${BOGGART_EXTRA_MODULES})
set(BOGGART_EXTRA_SOURCE_FILES "")
foreach(_src IN LISTS BOGGART_EXTRA_SOURCES)
  get_filename_component(_abs "${_src}" ABSOLUTE BASE_DIR ${CMAKE_CURRENT_SOURCE_DIR})
  if(NOT EXISTS "${_abs}")
    message(FATAL_ERROR "BOGGART_EXTRA_SOURCES: ${_abs} does not exist")
  endif()
  list(APPEND BOGGART_EXTRA_SOURCE_FILES "${_abs}")
endforeach()

# The core is an object library so a second executable can link the same
# objects with a different module table (the extra_c_module test) without
# compiling boggart twice. Every executable built from it supplies
# boggart_open_extra_modules.
add_library(boggart_core OBJECT
  src/boggart.c
  src/bctl.c
  src/bctl_term.c
  src/bctl_layout.c
  src/bctl_browser.c
  src/bctl_team.c
  src/bctl_fleet.c
  src/ljail.c
  src/bogcrash.c
  src/ljson.c
  src/lhash.c
  src/lview.c
  src/lwork.c
  src/lterminal.c src/lterminal_input.c
  src/lchannel.c src/bchannel.c
  src/lhttp.c
  src/lsys.c src/lproctree.c
  src/ldb.c
  src/lrepo.c src/lbb.c
  src/lmining_parser.c
  src/lswarm.c
  src/lmcp.c
  src/lgit.c
  src/jwriter.c
  src/obsring.c
  src/lframe.c
  src/lauth.c
  src/lworker.c
  src/lterm.c
  src/termctl.c
  src/ltermctl.c
  src/bogembed.c
  src/lmem.c
  src/lbus.c src/lbus_ipc.c
  src/lserve.c
  src/lwebpush.c
  src/lvoice.c
  src/lstation.c
  src/lzmq.c src/bmsgpack.c
  src/ltypesafe.c
  src/bext.c src/lextension.c
  src/lplanner.c src/lplanner_obj.c src/plancore.c
  ${EMBEDDED_C})

# include/ holds the stable plugin ABI (boggart_extension.h); src/ is private.
target_include_directories(boggart_core PUBLIC src include)
# Warnings stay PRIVATE: out-of-tree sources are not held to our flags.
target_link_libraries(boggart_core PRIVATE boggart_warnings)
target_link_libraries(boggart_core PUBLIC
  lua_vendor mining_parser_vendor sqlite_vendor cjson_vendor luv_lua uv_a
  isocline_vendor CURL::libcurl ${VOICE_LIBS} ${STATION_LIBS})
target_compile_definitions(boggart_core PRIVATE ${VOICE_DEFS} ${STATION_DEFS})
# dlopen for native extensions (src/bext.c); empty where libc has it.
target_link_libraries(boggart_core PUBLIC ${CMAKE_DL_LIBS})
# Extensions a build loads by default (lua/ext.lua, source "default"): module
# names, ","- or ";"-separated, required at boot like BOGGART_EXTENSIONS. A
# packager that layers its own Lua over the core names its entry points here
# instead of patching lua/boot.lua. Empty by default.
set(BOGGART_DEFAULT_EXTENSIONS "" CACHE STRING
  "Lua extension modules every run of this build loads (see docs/extending.md)")
string(REPLACE ";" "," _boggart_default_ext "${BOGGART_DEFAULT_EXTENSIONS}")
target_compile_definitions(boggart_core PRIVATE "BOGGART_DEFAULT_EXTENSIONS=\"${_boggart_default_ext}\"")
if(APPLE)
  target_link_libraries(boggart_core PUBLIC proc)
endif()
if(NOT WIN32)
  target_link_libraries(boggart_core PUBLIC mbedtls mbedx509 mbedcrypto)
endif()
if(APPLE)
  # src/lauth.c keeps the credential store's master key in the Keychain when
  # asked to (BBONE-148).
  target_link_libraries(boggart_core PUBLIC "-framework Security" "-framework CoreFoundation")
endif()

# Link-time settings every executable built from boggart_core needs.
function(boggart_cli_link_settings t)
  target_link_libraries(${t} PRIVATE boggart_core)
  if(BOGGART_VOICE OR BOGGART_ZMQ)
    # C executable, C++ static deps (whisper/ggml, libzmq): link with the C++
    # driver so libc++/libstdc++ comes along.
    set_target_properties(${t} PROPERTIES LINKER_LANGUAGE CXX)
  endif()
  if(BOGGART_STATIC)
    target_link_options(${t} PRIVATE -static)
  endif()
endfunction()

add_executable(boggart ${BOGGART_EXTRA_C} ${BOGGART_EXTRA_SOURCE_FILES})
boggart_cli_link_settings(boggart)

# Keep ./boggart at the repo root, as the README documents. The per-config
# properties matter only for multi-config generators (Visual Studio, Xcode),
# which would otherwise append a Debug/ or Release/ subdirectory. A SANITIZER
# build writes into its own build tree instead: an instrumented binary must
# never replace the one people run.
if(BOGGART_SANITIZER STREQUAL "none")
  set(BOGGART_OUT_DIR ${CMAKE_CURRENT_SOURCE_DIR})
else()
  set(BOGGART_OUT_DIR ${CMAKE_CURRENT_BINARY_DIR})
endif()
set_target_properties(boggart PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY                ${BOGGART_OUT_DIR}
  RUNTIME_OUTPUT_DIRECTORY_DEBUG          ${BOGGART_OUT_DIR}
  RUNTIME_OUTPUT_DIRECTORY_RELEASE        ${BOGGART_OUT_DIR}
  RUNTIME_OUTPUT_DIRECTORY_RELWITHDEBINFO ${BOGGART_OUT_DIR}
  RUNTIME_OUTPUT_DIRECTORY_MINSIZEREL     ${BOGGART_OUT_DIR})

# The linker ad-hoc signs, but a stale or invalid signature is what makes macOS
# SIGKILL an arm64 binary at exec time. Re-sign explicitly so it always runs.
if(APPLE)
  add_custom_command(TARGET boggart POST_BUILD
    COMMAND codesign -f -s - $<TARGET_FILE:boggart>
    COMMENT "Ad-hoc signing boggart")
endif()

# ---- boggart-studio: the desktop app ---------------------------------------
# rxi's lite (MIT) as the editor shell, with boggart embedded as the agent
# engine. One process and one lua_State: lite's SDL loop owns the program and
# pumps boggart's scheduler once per frame, which is the same inversion the
# swarm dashboard already uses (lua/dash.lua) and for the same reason -- the
# thing that owns the frame must never be the thing that blocks.
#
# Sharing the interpreter is the point rather than an economy: the agent can
# already rewrite its own harness, and in one state it can rewrite the editor
# too -- add a command, bind a key, write a syntax mode for the file it is
# looking at. That is the capability neither Goose nor Codex can have.
#
# Optional: configure with -DBOGGART_BUILD_APP=OFF to skip.
option(BOGGART_BUILD_APP "Build the boggart-studio desktop app" ON)

# ---- SDL3 -------------------------------------------------------------------
# Built from source and linked statically, so boggart-studio is genuinely one
# file. Same reasoning and the same mechanism as the Windows libcurl above:
# FetchContent, pinned by release tarball + SHA256, everything optional off.
#
# The system package cannot do this job on macOS, and not for a packaging
# reason. Homebrew's `sdl2` is `sdl2-compat`, a shim whose libSDL2 dlopens
# SDL3 from an absolute Cellar path -- verified with DYLD_PRINT_LIBRARIES. So a
# binary linked against it reaches into /opt/homebrew at run time even after
# install_name_tool has been pointed at a bundled copy, and it is not SDL2 that
# ends up running either. Building the real SDL3 and linking it statically is
# the only way to know what is in the binary.
#
# Cost: two or three minutes on a cold build, cached afterwards, and a version
# pin someone has to bump. In exchange, the studio has no runtime dependency on
# SDL at all -- no `brew install sdl3`, no SDL3.dll beside the exe, no
# libsdl3-0 package -- on any platform.
#
# -DBOGGART_SDL_FROM_SOURCE=OFF falls back to whatever SDL3 the system has,
# which is the right choice for a distribution package: a distro wants to own
# and patch its own SDL, and it is not shipping our binary anyway.
option(BOGGART_SDL_FROM_SOURCE
  "Build SDL3 from source and link it statically (self-contained binary)" ON)

if(BOGGART_BUILD_APP AND BOGGART_SDL_FROM_SOURCE)
  set(BOGGART_SDL_VERSION 3.4.14)
  set(BOGGART_SDL_SHA256 30d4aa2b3037718142b32dffd4e72f917ebb6cc5227150e7bb9c45efb2153aeb)

  set(SDL_SHARED        OFF CACHE BOOL "" FORCE)
  set(SDL_STATIC        ON  CACHE BOOL "" FORCE)
  set(SDL_TEST_LIBRARY  OFF CACHE BOOL "" FORCE)
  set(SDL_TESTS         OFF CACHE BOOL "" FORCE)
  set(SDL_EXAMPLES      OFF CACHE BOOL "" FORCE)
  set(SDL_INSTALL       OFF CACHE BOOL "" FORCE)
  # The studio draws into a window and reads keyboard, mouse and window
  # events. It has never opened an audio device, a joystick, a camera or a
  # sensor, so those subsystems are dead weight in the binary and dead code
  # paths in a threat model. Video and the 2D renderer stay on: they are the
  # GPU backend. The low-level SDL_GPU API is left at SDL's default so the
  # renderer can use it as one of its backends.
  set(SDL_AUDIO         OFF CACHE BOOL "" FORCE)
  set(SDL_CAMERA        OFF CACHE BOOL "" FORCE)
  set(SDL_HAPTIC        OFF CACHE BOOL "" FORCE)
  set(SDL_JOYSTICK      OFF CACHE BOOL "" FORCE)
  set(SDL_HIDAPI        OFF CACHE BOOL "" FORCE)
  set(SDL_SENSOR        OFF CACHE BOOL "" FORCE)
  set(SDL_POWER         OFF CACHE BOOL "" FORCE)
  set(SDL_DIALOG        OFF CACHE BOOL "" FORCE)
  set(SDL_TRAY          OFF CACHE BOOL "" FORCE)

  include(FetchContent)
  FetchContent_Declare(sdl3
    URL https://github.com/libsdl-org/SDL/releases/download/release-${BOGGART_SDL_VERSION}/SDL3-${BOGGART_SDL_VERSION}.tar.gz
    URL_HASH SHA256=${BOGGART_SDL_SHA256})
  FetchContent_MakeAvailable(sdl3)

  # SDL3::SDL3-static carries its own interface include dirs and the platform
  # libraries a static build needs (the macOS frameworks, dl/pthread/m on
  # Linux, the Win32 import libraries), so nothing below has to know them.
  set(SDL3_FOUND TRUE)
  set(BOGGART_SDL_TARGET SDL3::SDL3-static)
elseif(BOGGART_BUILD_APP)
  find_package(SDL3 QUIET CONFIG COMPONENTS SDL3)
  if(NOT SDL3_FOUND)
    find_package(PkgConfig QUIET)
    if(PkgConfig_FOUND)
      pkg_check_modules(SDL3 QUIET sdl3)
    endif()
  endif()
endif()

# ---- FreeType ---------------------------------------------------------------
# The text rasteriser. Same mechanism and the same reasoning as the SDL3 block
# above: FetchContent, pinned by release tarball + SHA256, optional
# dependencies either disabled or pinned, linked statically, so `otool -L boggart-studio`
# still lists nothing but system libraries.
#
# It replaces stb_truetype, which was a single vendored header and cost
# nothing. What that header cannot do is hint: it scales the outline and
# rasterises wherever it lands, so small text is uniformly soft. That is the
# whole legibility gap, and it is not closable downstream of the rasteriser.
# See the comment at the top of studio/src/fontglyph.c.
#
# Cost, measured on an M-series mac: 680 KB of binary (5.14 MB -> 5.82 MB) and
# five seconds of single-threaded compile, cached after -- next to SDL3's two
# to three minutes it is not the expensive fetch here.
#
# PNG and zlib decode color-emoji bitmap strikes through pinned static targets.
# Bzip2, Brotli and FreeType/HarfBuzz autohint interop remain disabled.
# The separate OpenType shaper supplies positioned glyph IDs.
#
# Guarded on SDL3_FOUND as well as BOGGART_BUILD_APP so that a machine without
# SDL3, which builds the CLI and skips the studio, does not download a
# rasteriser it will not link.
if(BOGGART_BUILD_APP AND SDL3_FOUND)
  set(BOGGART_FREETYPE_VERSION 2.14.3)
  set(BOGGART_FREETYPE_SHA256 e61b31ab26358b946e767ed7eb7f4bb2e507da1cfefeb7a8861ace7fd5c899a1)

  set(BUILD_SHARED_LIBS   OFF  CACHE BOOL "" FORCE)
  set(FT_DISABLE_BZIP2    TRUE CACHE BOOL "" FORCE)
  set(FT_DISABLE_HARFBUZZ TRUE CACHE BOOL "" FORCE)
  set(FT_DISABLE_BROTLI   TRUE CACHE BOOL "" FORCE)
  set(SKIP_INSTALL_ALL    TRUE CACHE BOOL "" FORCE)

  include(FetchContent)
  include(cmake/EmojiDependencies.cmake)
  FetchContent_Declare(freetype
    # savannah first, SourceForge if it is down; URL_HASH pins the content
    URL https://download.savannah.gnu.org/releases/freetype/freetype-${BOGGART_FREETYPE_VERSION}.tar.gz
        https://downloads.sourceforge.net/project/freetype/freetype2/${BOGGART_FREETYPE_VERSION}/freetype-${BOGGART_FREETYPE_VERSION}.tar.gz
    URL_HASH SHA256=${BOGGART_FREETYPE_SHA256}
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
  FetchContent_MakeAvailable(freetype)
endif()

if(BOGGART_BUILD_APP AND SDL3_FOUND)
  # Upstream's supported amalgamation, static OpenType backend only. This avoids
  # its CMake auto-enabling FreeType interop when our freetype target exists.
  # Our C calls shape owned bytes; the existing FreeType alone rasterizes IDs.
  include(FetchContent)
  FetchContent_Declare(harfbuzz
    URL https://github.com/harfbuzz/harfbuzz/releases/download/14.4.0/harfbuzz-14.4.0.tar.xz
    URL_HASH SHA256=2357ed966c6ced7bfa720b0640c0231065af01158fbea215093ffa15aed44371
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    SOURCE_SUBDIR boggart-amalgamation-only)
  FetchContent_MakeAvailable(harfbuzz)
  enable_language(CXX)
  add_library(boggart_harfbuzz STATIC ${harfbuzz_SOURCE_DIR}/src/harfbuzz.cc)
  target_compile_features(boggart_harfbuzz PRIVATE cxx_std_11)
  target_include_directories(boggart_harfbuzz PUBLIC ${harfbuzz_SOURCE_DIR}/src)
  target_compile_definitions(boggart_harfbuzz PRIVATE
    HB_NO_GETENV HB_NO_BUFFER_SERIALIZE HB_NO_BUFFER_VERIFY HB_NO_DRAW HB_NO_PAINT
    HB_NO_COLOR HB_NO_OT_FONT_GLYPH_NAMES HB_NO_SUBSET_DEPEND
    HB_BUFFER_MAX_LEN_FACTOR=4 HB_BUFFER_MAX_LEN_MIN=256
    HB_BUFFER_MAX_OPS_FACTOR=1024 HB_BUFFER_MAX_OPS_MIN=65536)
  target_link_libraries(boggart_harfbuzz PRIVATE boggart_quiet)
endif()

if(BOGGART_BUILD_APP AND SDL3_FOUND)
  # lite's own C. Deliberately NOT lite's vendored Lua: the studio shares one
  # interpreter with boggart, and that interpreter is the vendored 5.4. lite
  # needs exactly one change for it.
  file(GLOB APP_SOURCES CONFIGURE_DEPENDS
    ${CMAKE_CURRENT_SOURCE_DIR}/studio/src/*.c
    ${CMAKE_CURRENT_SOURCE_DIR}/studio/src/api/*.c)

  # ---- generated embedded studio assets ------------------------------------
  # studio/data -- sixty-odd Lua files and three fonts -- baked into the binary
  # the same way lua/ already is, so boggart-studio is one file rather than a
  # file plus a directory that has to travel with it. studio/src/assets.c reads
  # the table; an on-disk data/ still wins, so a checkout runs its working copy.
  set(STUDIO_ASSETS_C ${CMAKE_CURRENT_BINARY_DIR}/studio_assets.c)
  file(GLOB_RECURSE STUDIO_DATA CONFIGURE_DEPENDS
    ${CMAKE_CURRENT_SOURCE_DIR}/studio/data/*)
  add_custom_command(
    OUTPUT ${STUDIO_ASSETS_C}
    COMMAND ${CMAKE_COMMAND}
            -DDATA_DIR=${CMAKE_CURRENT_SOURCE_DIR}/studio/data
            -DOUT=${STUDIO_ASSETS_C}
            -P ${CMAKE_CURRENT_SOURCE_DIR}/tools/bake_assets.cmake
    DEPENDS ${STUDIO_DATA} ${CMAKE_CURRENT_SOURCE_DIR}/tools/bake_assets.cmake
    COMMENT "Baking studio/data into studio_assets.c")

  add_executable(boggart-studio
    ${APP_SOURCES}
    src/bogcrash.c
    src/ljson.c
    src/lhash.c
    src/lview.c
    src/lwork.c
    src/lterminal.c src/lterminal_input.c
    src/lchannel.c src/bchannel.c
    ${STUDIO_ASSETS_C}
    src/lhttp.c
    src/lsys.c src/lproctree.c
    src/ljail.c
    src/ldb.c
    src/lrepo.c src/lbb.c
    src/lmining_parser.c
    src/lswarm.c
    src/lmcp.c
    src/lgit.c
    src/jwriter.c
    src/obsring.c
    src/lframe.c
    src/lauth.c
    src/lworker.c
    src/bogembed.c
  src/lmem.c
  src/lbus.c src/lbus_ipc.c
  src/lserve.c
  src/lwebpush.c
  src/lvoice.c
  src/lstation.c
  src/lzmq.c src/bmsgpack.c
  src/ltypesafe.c
  src/bext.c src/lextension.c
  src/lplanner.c src/lplanner_obj.c src/plancore.c
    ${EMBEDDED_C}
    ${BOGGART_EXTRA_C} ${BOGGART_EXTRA_SOURCE_FILES})

  target_include_directories(boggart-studio PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/src
    ${CMAKE_CURRENT_SOURCE_DIR}/include
    ${CMAKE_CURRENT_SOURCE_DIR}/studio/src
    ${VENDOR}/stb
    ${SDL3_INCLUDE_DIRS})
  target_compile_definitions(boggart-studio PRIVATE BOGGART_STUDIO=1 ${VOICE_DEFS} ${STATION_DEFS})
  target_compile_definitions(boggart-studio PRIVATE "BOGGART_DEFAULT_EXTENSIONS=\"${_boggart_default_ext}\"")
  if(APPLE)
    target_link_libraries(boggart-studio PRIVATE proc)
  endif()
  target_link_libraries(boggart-studio PRIVATE
    boggart_warnings
    lua_vendor mining_parser_vendor sqlite_vendor cjson_vendor luv_lua uv_a isocline_vendor
    CURL::libcurl freetype boggart_harfbuzz ${VOICE_LIBS} ${STATION_LIBS} ${CMAKE_DL_LIBS})
  if(BOGGART_VOICE OR BOGGART_ZMQ)
    set_target_properties(boggart-studio PROPERTIES LINKER_LANGUAGE CXX)
  endif()
  if(NOT WIN32)
    target_link_libraries(boggart-studio PRIVATE mbedtls mbedx509 mbedcrypto)
  endif()
  if(APPLE)
    target_link_libraries(boggart-studio PRIVATE "-framework Security" "-framework CoreFoundation")
  endif()
  # forkpty/openpty for the embedded terminal (studio/src/api/pty.c) live in
  # libutil on Linux (glibc < 2.34); on macOS they are in libSystem already.
  if(UNIX AND NOT APPLE)
    target_link_libraries(boggart-studio PRIVATE util)
  endif()
  # Three spellings, because SDL3 arrives three ways: our own static build sets
  # BOGGART_SDL_TARGET, a system SDL3Config.cmake gives the SDL3::SDL3 target,
  # and pkg-config gives bare library names and directories. Installed SDL3
  # CMake files no longer set SDL3_INCLUDE_DIRS; the imported target carries
  # them.
  if(BOGGART_SDL_TARGET)
    target_link_libraries(boggart-studio PRIVATE ${BOGGART_SDL_TARGET})
  elseif(SDL3_LIBRARIES)
    target_link_libraries(boggart-studio PRIVATE ${SDL3_LIBRARIES})
    target_link_directories(boggart-studio PRIVATE ${SDL3_LIBRARY_DIRS})
  else()
    target_link_libraries(boggart-studio PRIVATE SDL3::SDL3)
  endif()
  # SDL3 removed the SDLmain library. Windows still rewrites main() to
  # SDL_main via SDL_main.h, which studio/src/main.c includes; the rewrite
  # is header-only now, so there is nothing extra to link.
  # The editor core came from rxi's lite and still warns; ours build clean.
  set_source_files_properties(${APP_SOURCES} PROPERTIES COMPILE_OPTIONS "-w")
  set_target_properties(boggart-studio PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY ${BOGGART_OUT_DIR})
  if(APPLE)
    add_custom_command(TARGET boggart-studio POST_BUILD
      COMMAND codesign -f -s - $<TARGET_FILE:boggart-studio>
      COMMENT "Ad-hoc signing boggart-studio")
  endif()
  # `ninja ui-check` renders the studio with representative content, asserts
  # the agent panel is attached and non-zero, and writes a screenshot to look
  # at. Not a ctest: it needs a window server, and CI has none. It exists
  # because the two panel-attachment bugs it catches were invisible to every
  # headless test of the view -- the view was correct in isolation both times.
  # `ninja ui-bench` guards the frame-rate invariants: drawing bounded by the
  # viewport rather than the transcript, the layout cache actually caching, and
  # streaming not re-laying-out settled entries. Also not a ctest -- it needs a
  # window server, and a headless machine cannot measure a frame.
  # `ninja core-parity` proves the terminal agent and the desktop application
  # are one engine: same version, same API surface, same prompt, same limits,
  # same tools bar the window-only ones. See tools/parity.cmake.
  add_custom_target(core-parity
    COMMAND ${CMAKE_COMMAND}
      -DCLI=$<TARGET_FILE:boggart> -DGUI=$<TARGET_FILE:boggart-studio>
      -DFP=${CMAKE_CURRENT_SOURCE_DIR}/tools/fingerprint.lua
      -DFPGUI=${CMAKE_CURRENT_SOURCE_DIR}/tools/fingerprint_studio.lua
      -DCMAKE_CURRENT_BINARY_DIR=${CMAKE_CURRENT_BINARY_DIR}
      -P ${CMAKE_CURRENT_SOURCE_DIR}/tools/parity.cmake
    DEPENDS boggart boggart-studio
    COMMENT "Checking the CLI and the studio share one core"
    USES_TERMINAL)

  add_custom_target(ui-bench
    COMMAND ${CMAKE_COMMAND} -E env
      BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tools/uibench.lua
      $<TARGET_FILE:boggart-studio> ${CMAKE_CURRENT_SOURCE_DIR}
    DEPENDS boggart-studio
    COMMENT "Checking boggart-studio's frame-rate invariants"
    USES_TERMINAL)

  add_custom_target(ui-check
    COMMAND ${CMAKE_COMMAND} -E env
      BOGGART_STUDIO_LEGACY=1
      BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tools/uishot.lua
      BOGGART_STUDIO_SHOT=${CMAKE_CURRENT_BINARY_DIR}/studio-shot.bmp
      $<TARGET_FILE:boggart-studio> ${CMAKE_CURRENT_SOURCE_DIR}
    DEPENDS boggart-studio
    COMMENT "Rendering the legacy studio composition and checking the agent panel"
    USES_TERMINAL)

  # `ninja ui-tracker` renders the tracker tab (list, selection, board) to
  # studio-tracker-*.bmp. Needs tracker data in the store (`/tracker import`).
  add_custom_target(ui-tracker
    COMMAND ${CMAKE_COMMAND} -E env
      BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tools/uitracker.lua
      BOGGART_STUDIO_SHOT=${CMAKE_CURRENT_BINARY_DIR}/studio-tracker.bmp
      $<TARGET_FILE:boggart-studio> ${CMAKE_CURRENT_SOURCE_DIR}
    DEPENDS boggart-studio
    COMMENT "Rendering the tracker tab"
    USES_TERMINAL)

  # `ninja ui-overlay` guards the dirty-rect/overlay invariant: a menu dropdown
  # must survive a frame in which only the content *under* it was damaged. The
  # empty-clip-is-not-no-clip bug (renderer.c) made an unrelated view paint over
  # the whole target on exactly those frames, which is what "the menus flicker"
  # was. Needs the shell composition (the menu bar), so not ui-check's legacy one.
  add_custom_target(ui-overlay
    COMMAND ${CMAKE_COMMAND} -E env
      BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tools/uioverlay.lua
      BOGGART_STUDIO_SHOT=${CMAKE_CURRENT_BINARY_DIR}/studio-overlay.bmp
      $<TARGET_FILE:boggart-studio> ${CMAKE_CURRENT_SOURCE_DIR}
    DEPENDS boggart-studio
    COMMENT "Checking an overlay survives a partially damaged frame"
    USES_TERMINAL)

  # `ninja ui-discover` guards findability: no menu row pointing at a command
  # that does not exist, and no product-surface command without a menu home.
  # Written after a measurement -- 248 commands, 76 in menus -- because "some
  # features are too hard to find" is a bug with a number attached.
  add_custom_target(ui-discover
    COMMAND ${CMAKE_COMMAND} -E env
      BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tools/uidiscover.lua
      $<TARGET_FILE:boggart-studio> ${CMAKE_CURRENT_SOURCE_DIR}
    DEPENDS boggart-studio
    COMMENT "Checking every studio feature can be found from a menu"
    USES_TERMINAL)

  add_custom_target(studio-start
    COMMAND ${CMAKE_COMMAND} -E env
      BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tools/uistart.lua
      $<TARGET_FILE:boggart-studio> ${CMAKE_CURRENT_SOURCE_DIR}
    DEPENDS boggart-studio
    COMMENT "Starting boggart-studio and checking the first paint"
    USES_TERMINAL)
elseif(BOGGART_BUILD_APP)
  message(STATUS "SDL3 not found -- skipping boggart-studio (the CLI still builds)")
endif()

# ---- tests -----------------------------------------------------------------
# Each suite runs against a throwaway HOME so it never touches ~/.boggart.
# Windows spells that %USERPROFILE%, so set both -- sysproc.h's sysfs_home()
# reads USERPROFILE there and HOME everywhere else.
#
# %LOCALAPPDATA% has to move with it. The path policy in src/lsys.c resolves a
# new install to %LOCALAPPDATA%\boggart on Windows, ahead of the home
# directory, so setting HOME and USERPROFILE alone leaves every suite sharing
# one real directory in the runner's (or the developer's) profile: state
# leaking from suite to suite, and a "first run" that is only ever first once.
# Overriding the platform variable rather than BOGGART_HOME keeps the platform
# rule itself under test -- it still resolves %LOCALAPPDATA%, that just now
# points somewhere disposable.
enable_testing()
# Every tests/*.lua is a registered suite or listed in tests/HELPERS.txt, and the
# Lua suites get LABELS and SKIP_RETURN_CODE 77: boggart_finish_lua_suites at
# the end of this file (BTEST-3, docs/testrun.md).
include(${CMAKE_CURRENT_SOURCE_DIR}/cmake/TestRegistration.cmake)
# BBONE-70: the out-of-tree C module hook, end to end. boggart-extra-test is
# boggart_core plus a table generated from a fixture module, the way a
# packager's BOGGART_EXTRA_SOURCES/BOGGART_EXTRA_MODULES build would be; the
# suite also checks the default binary carries no such module.
set(_extra_test_c ${CMAKE_CURRENT_BINARY_DIR}/bog_extra_modules_test.c)
boggart_gen_extra_modules(${_extra_test_c} "hello=luaopen_hello")
add_executable(boggart-extra-test ${_extra_test_c}
  ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/extra_c/hello.c)
boggart_cli_link_settings(boggart-extra-test)
if(APPLE)
  add_custom_command(TARGET boggart-extra-test POST_BUILD
    COMMAND codesign -f -s - $<TARGET_FILE:boggart-extra-test>
    COMMENT "Ad-hoc signing boggart-extra-test")
endif()
# With no modules configured, the suite also reads the generated default table
# and the size of its object, which is all the hook adds to a default binary.
set(_extra_default_env)
if(BOGGART_EXTRA_MODULES STREQUAL "")
  set(_extra_default_env BOGGART_EXTRA_C=${BOGGART_EXTRA_C}
    BOGGART_EXTRA_OBJ=${CMAKE_CURRENT_BINARY_DIR}/CMakeFiles/boggart.dir/bog_extra_modules.c${CMAKE_C_OUTPUT_EXTENSION})
endif()
add_test(NAME extra_c_module COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/extra_c_module BOGGART_TEST_BIN=$<TARGET_FILE:boggart> ${_extra_default_env} $<TARGET_FILE:boggart-extra-test> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/extra_c_module.lua)
set_tests_properties(extra_c_module PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
# BRAIN-38: the native extension ABI (include/boggart_extension.h). Fixture
# plugins are built from that header alone, as a third party's would be; the
# mismatch fixtures carry an ABI word the host must refuse before init.
function(boggart_native_fixture name src)
  add_library(${name} MODULE ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/native/${src})
  target_include_directories(${name} PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/include)
  set_target_properties(${name} PROPERTIES PREFIX "" C_VISIBILITY_PRESET hidden)
  if(ARGN)
    target_compile_definitions(${name} PRIVATE ${ARGN})
  endif()
endfunction()
boggart_native_fixture(bogext_ok ok.c)
boggart_native_fixture(bogext_crashy crashy.c)
boggart_native_fixture(bogext_major mismatch.c "FIXTURE_ABI=0x00630000u")
boggart_native_fixture(bogext_minor mismatch.c "FIXTURE_ABI=0x00010063u")
add_test(NAME native_extensions COMMAND ${CMAKE_COMMAND} -E env
  BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/native_extensions
  BOGEXT_OK=$<TARGET_FILE:bogext_ok> BOGEXT_CRASHY=$<TARGET_FILE:bogext_crashy>
  BOGEXT_MAJOR=$<TARGET_FILE:bogext_major> BOGEXT_MINOR=$<TARGET_FILE:bogext_minor>
  $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/native_extensions.lua)
set_tests_properties(native_extensions PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
  TIMEOUT 120)
add_test(NAME cell_partition COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/cell_partition $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/cell_partition.lua)
set_tests_properties(cell_partition PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
add_test(NAME fleet COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/fleet $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/fleet.lua)
set_tests_properties(fleet PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
add_test(NAME compact_long_turn COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/compact_long_turn $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/compact_long_turn.lua)
set_tests_properties(compact_long_turn PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
add_test(NAME reply_limit COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/reply_limit $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/reply_limit.lua)
set_tests_properties(reply_limit PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
add_test(NAME child_limits COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/child_limits $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/child_limits.lua)
set_tests_properties(child_limits PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
add_test(NAME runflags COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/runflags BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/runflags.lua)
set_tests_properties(runflags PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
add_test(NAME max_rounds COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/max_rounds BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/max_rounds.lua)
set_tests_properties(max_rounds PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 240)
add_test(NAME headless COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/headless BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/headless.lua)
# headless runs over a dozen scripted unattended turns, each a full boot
# waiting on its subprocess; the jail cases (BSWARM-34) and mcp_add (BSWARM-24)
# each add more, so 120 and then 180 s left no room.
set_tests_properties(headless PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 240)
# swarm_resume: kill a real `boggart swarm` in a worker's turn and resume it
# (BSWARM-112), and the exit code of a coordinator that fails (BSWARM-113).
add_test(NAME swarm_resume COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/swarm_resume BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/swarm_resume.lua)
set_tests_properties(swarm_resume PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 240)
# `boggart update` / `uninstall` against a file:// feed (lua/update.lua,
# BMUX-173): install, check, refuse tampered releases, update, roll back.
add_test(NAME update_e2e COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/update_e2e BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/update_e2e.lua)
set_tests_properties(update_e2e PROPERTIES TIMEOUT 300)
# Packaging (BMUX-58): the app bundle, SHA256SUMS, feed and cask from
# tools/release_pack.lua, `boggart update` installing that feed, and the
# opt-in check at launch.
add_test(NAME release_pack COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/release_pack BOGGART_TEST_BIN=$<TARGET_FILE:boggart> BOGGART_SOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR} $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/release_pack.lua)
set_tests_properties(release_pack PROPERTIES TIMEOUT 300)
# BTEAM-55: `boggart auth github` checks a token from stdin against a stand-in
# GitHub API, stores it sealed in the "github" slot bound to that API, and
# doctor names the login; a 401 stores nothing and no output carries the token.
add_test(NAME github_auth COMMAND ${CMAKE_COMMAND} -E env BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/github_auth.lua)
set_tests_properties(github_auth PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# MCP OAuth for upstream HTTP servers (BBONE-151): sign-in, refresh under a
# claim, device grant, and no token in any output or file.
add_test(NAME mcp_oauth COMMAND ${CMAKE_COMMAND} -E env BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/mcp_oauth.lua)
set_tests_properties(mcp_oauth PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 180 SKIP_RETURN_CODE 77)
# BTEAM-69: role bundles -- a bitset over a stable catalog index; a session
# run as a role (-p --role, /role) is offered and may dispatch only the
# role's set; the JSON result names the role (real binary, stand-in API).
add_test(NAME roles_bundles COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/roles_bundles BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/roles_bundles BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/roles_bundles.lua)
set_tests_properties(roles_bundles PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# BMUX-136: a turn that arrives over `boggart serve` is checkpointed, titled
# and kept across restarts (real binary on a unix socket, stand-in model API).
add_test(NAME serve_persist COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/serve_persist BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/serve_persist.lua)
set_tests_properties(serve_persist PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# serve_fixture_orphan: a killed suite on tests/serve_fixture.lua leaves no serve (BMUX-293)
add_test(NAME serve_fixture_orphan COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/serve_fixture_orphan BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/serve_fixture_orphan.lua)
set_tests_properties(serve_fixture_orphan PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 300)
# The whole thread loop end to end (BMUX-154): temp repo + bare remote, thread
# worktree, a scripted turn against the stand-in Messages API, review, commit,
# push, a serve restart. Steps whose module or route is not built yet print
# 'SKIP <step>: blocked by <ticket>'. scripts/demo-t3-loop.sh runs the same file.
add_test(NAME t3_loop_e2e COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/t3_loop_e2e BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/t3_loop_e2e.lua)
set_tests_properties(t3_loop_e2e PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 180)
# ctui_title: the real cTUI's tab title says Working / Needs approval (BMUX-223)
add_test(NAME ctui_title COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/ctui_title $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/ctui_title.lua)
set_tests_properties(ctui_title PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# ctui_cards: thinking collapse, per-card expand and transcript search in the real cTUI (BMUX-324)
add_test(NAME ctui_cards COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/ctui_cards $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/ctui_cards.lua)
set_tests_properties(ctui_cards PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# ctui_signals: the real cTUI takes SIGWINCH/SIGTERM on its loop and exits 143
# with the session saved; --background lowers the priority (BSWARM-90)
add_test(NAME ctui_signals COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/ctui_signals $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/ctui_signals.lua)
set_tests_properties(ctui_signals PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# repl_commands: a slash line typed in the real line REPL goes through bog.handle_command (BBONE-43, BBONE-95)
add_test(NAME repl_commands COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/repl_commands $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/repl_commands.lua)
set_tests_properties(repl_commands PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# readline_clock: a timer begun after a pause at the prompt gets its full time (the loop's clock is refreshed)
add_test(NAME readline_clock COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/readline_clock $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/readline_clock.lua)
set_tests_properties(readline_clock PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# ctui_paste_attach: a paste over 32 KiB in the real cTUI's composer is a file attachment chip (BMUX-219)
add_test(NAME ctui_paste_attach COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/ctui_paste_attach $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/ctui_paste_attach.lua)
set_tests_properties(ctui_paste_attach PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# The OS jail (BSWARM-32/33/34): `boggart jail` itself (Seatbelt, Landlock), then the bash tool and
# generated sys.exec inside it. Both re-exec the binary; both skip (77) where
# the build has no jail backend.
# exec_jail_cwd: a bash call's cwd never moves or shrinks what the jail lets it write.
# verify_sandbox: a verify command (a skill's, a job's, a build's) is held to the same jail.
foreach(suite jail_macos jail_linux exec_jail exec_jail_cwd verify_sandbox)
  add_test(NAME ${suite} COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/${suite} BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/${suite}.lua)
  set_tests_properties(${suite} PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
endforeach()
# browser (BMUX-7): the CDP browser tool. A stand-in browser (this binary on
# fds 3/4) covers the pipe everywhere; a real Chrome/Chromium/Edge/Brave, where
# installed, runs the P6 gate flow against a local page.
add_test(NAME browser COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/browser BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/browser.lua)
set_tests_properties(browser PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# browser_ctl (BMUX-50): the browser verbs on the control socket, `boggart ctl
# browser` and the /browser routes, against the stand-in browser.
add_test(NAME browser_ctl COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/browser_ctl $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/browser_ctl.lua)
set_tests_properties(browser_ctl PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# browser_split (BMUX-50): a script in a cTUI terminal pane opens a browser pane
# beside itself and drives its page by element reference, in one run.
add_test(NAME browser_split COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/browser_split $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/browser_split.lua)
set_tests_properties(browser_split PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 600) # above its 90 s hang bounds
# browser_live (BMUX-48, BMUX-49): the page as pictures and a person's pointer and
# keys, over the /browser routes: a viewer that is slow, one that goes away, none.
add_test(NAME browser_live COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/browser_live $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/browser_live.lua)
set_tests_properties(browser_live PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 300)
# teamhub: a serve as a team hub (invitations, per-principal keys, artifact
# push/pull by watermark) and session shares with followers (BTEAM-22,
# BTEAM-31); members and followers are other boggart processes.
add_test(NAME teamhub COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/teamhub BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/teamhub.lua)
set_tests_properties(teamhub PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 180)
# teamhub_drill: a second machine joins by link and syncs while the hub is
# killed mid-pull and mid-push; both sides end complete (BTEAM-25)
add_test(NAME teamhub_drill COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/teamhub_drill BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/teamhub_drill.lua)
set_tests_properties(teamhub_drill PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 600 SKIP_RETURN_CODE 77)
# team_rollout_drill: a hub is upgraded, rolled back and restored from a backup
# while two members go on using it. BOGGART_DRILL_OLD names an older program.
add_test(NAME team_rollout_drill COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/team_rollout_drill BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/team_rollout_drill.lua)
set_tests_properties(team_rollout_drill PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 600 SKIP_RETURN_CODE 77)
# team_roles_drill: two machines, two teams, a shared role and a private skill;
# each sees exactly its intersection, and two edits are both kept (BTEAM-77).
# Then both serves work: who may answer an ask, the hub gone and back, a key
# taken away
add_test(NAME team_roles_drill COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/team_roles_drill BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/team_roles_drill.lua)
set_tests_properties(team_roles_drill PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 600 SKIP_RETURN_CODE 77)
# swarm_alone: a swarm of the real binary with no hub, serve or daemon: one
# process, connected to the model alone
add_test(NAME swarm_alone COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/swarm_alone BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/swarm_alone.lua)
set_tests_properties(swarm_alone PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 600 SKIP_RETURN_CODE 77)
# team_skill_pin: a skill from a hub keeps its version while a run uses it, says
# where it came from, and is refused when it is not what its author published
add_test(NAME team_skill_pin COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/team_skill_pin BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/team_skill_pin.lua)
set_tests_properties(team_skill_pin PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 600 SKIP_RETURN_CODE 77)
# team_handoffs: a handoff travels between two machines through a hub as a
# team artifact; the answer comes back; forged answers are ignored (BTEAM-78)
add_test(NAME team_handoffs COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/team_handoffs BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/team_handoffs.lua)
set_tests_properties(team_handoffs PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 180)
# BMUX-171: store.open() copies an older store before migrating it in place
# (store_snapshot, with the Lua suites), and `boggart store snapshots | restore` brings one back,
# refused while another process holds the store (store_restore).
add_test(NAME store_restore COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/store_restore BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/store_restore.lua)
set_tests_properties(store_restore PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120 SKIP_RETURN_CODE 77)
# first_run: the quickstart in docs/first-run.md, run from the page in a new
# home with no key, daemon or network; its policy recipe and links (BRAIN-40)
add_test(NAME first_run COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/first_run BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/first_run.lua)
set_tests_properties(first_run PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 600 SKIP_RETURN_CODE 77)

# claims_xproc: file claims shared between processes through the store
# (BSWARM-53); it backgrounds a second boggart, so it gets the binary's path.
add_test(NAME claims_xproc COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/claims_xproc BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/claims_xproc.lua)
set_tests_properties(claims_xproc PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# bb_xproc: the blackboard's facts, work items and TTL claims shared between
# processes through the store (BSWARM-74); it backgrounds children too.
add_test(NAME bb_xproc COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/bb_xproc BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/bb_xproc.lua)
set_tests_properties(bb_xproc PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# htn_xproc: an HTN plan's unordered subtasks taken and run by worker
# processes through the blackboard's work queue (BSWARM-81/82).
add_test(NAME htn_xproc COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/htn_xproc BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/htn_xproc.lua)
set_tests_properties(htn_xproc PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
# Graph memory: these two run the binary again (the export helper, a headless
# run that must stop on an uninstalled memory backend), so they get its path.
foreach(suite ctxgraph_export ctxgraph_memory)
  add_test(NAME ${suite} COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/${suite} BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/${suite}.lua)
  set_tests_properties(${suite} PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
endforeach()
# BBENCH-30: /export and `boggart sessions export` (Markdown, JSON); runs a real
# -p session and exports it from a shell, so it gets the binary's path.
add_test(NAME session_export COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/session_export BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/session_export BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/session_export.lua)
set_tests_properties(session_export PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
add_test(NAME route_override COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/route_override BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/route_override BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/route_override.lua)
set_tests_properties(route_override PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
add_test(NAME effort_plumbing COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/effort_plumbing BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/effort_plumbing $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/effort_plumbing.lua)
set_tests_properties(effort_plumbing PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
add_test(NAME no_color COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/no_color BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/no_color BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/no_color.lua)
set_tests_properties(no_color PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 180)
# version_parity (BMUX-169): --version, --version --json, boggart.build,
# /health and doctor agree; the Studio prints what the CLI prints.
set(_version_parity_env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/version_parity
    BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/version_parity BOGGART_TEST_BIN=$<TARGET_FILE:boggart>)
if(TARGET boggart-studio)
  list(APPEND _version_parity_env BOGGART_STUDIO_BIN=$<TARGET_FILE:boggart-studio>)
endif()
if(BOGGART_VERSION_SUFFIX STREQUAL "" AND BOGGART_BUILD_COMMIT STREQUAL "")
  list(APPEND _version_parity_env BOGGART_EXPECT_DEFAULT_SUFFIX=1)
endif()
add_test(NAME version_parity COMMAND ${CMAKE_COMMAND} -E env ${_version_parity_env}
  $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/version_parity.lua)
set_tests_properties(version_parity PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 60)
add_test(NAME help COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/help BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/help BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/help.lua)
set_tests_properties(help PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
# Per-mode help (BMUX-176): the suite points the binary at a missing
# BOGGART_HOME itself, since help must answer without a data directory.
add_test(NAME cli_help COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/cli_help BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/cli_help BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/cli_help.lua)
set_tests_properties(cli_help PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
# `boggart ssh HOST` (BMUX-56): the whole route against tests/fixtures/fake_ssh.py
# (this machine with another HOME), so no sshd; it starts a real serve.
add_test(NAME ssh_route COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/ssh_route BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/ssh_route BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/ssh_route.lua)
set_tests_properties(ssh_route PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 180)
# Extension hooks (lua/ext.lua, lua/modes.lua): run the real binary with
# private homes, so they need BOGGART_TEST_BIN like help above.
foreach(suite ext_boot modes_registry cli_namespace ext_lifecycle ext_packs codemode_pack)
  add_test(NAME ${suite} COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/${suite} BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/${suite} BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/${suite}.lua)
  set_tests_properties(${suite} PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
endforeach()
add_test(NAME run_turn_session COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/run_turn_session BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/run_turn_session $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/run_turn_session.lua)
set_tests_properties(run_turn_session PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
add_test(NAME session_status COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/session_status BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/session_status BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/session_status.lua)
set_tests_properties(session_status PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 180)
# session_end (BBONE-193): finishers run once per session at headless, TUI,
# REPL and serve-thread ends; runs one -p turn against a stand-in API.
add_test(NAME session_end COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/session_end BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/session_end BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/session_end.lua)
set_tests_properties(session_end PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 60)
# thread_reap (BSWARM-39): a session a dead process left 'running' is reaped as
# 'interrupted' at store open and serve start; runs a child and a serve.
add_test(NAME thread_reap COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/thread_reap BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/thread_reap BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/thread_reap.lua)
set_tests_properties(thread_reap PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
add_test(NAME fork_repl COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/fork_repl BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/fork_repl BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/fork_repl.lua)
set_tests_properties(fork_repl PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120)
add_library(boggart_unicode STATIC src/bunicode.c src/bunorm.c src/bubidi.c)
target_include_directories(boggart_unicode PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/src)
add_executable(unicode_test tests/c/unicode.c)
target_link_libraries(unicode_test PRIVATE boggart_unicode)
add_test(NAME unicode COMMAND unicode_test
  ${CMAKE_CURRENT_SOURCE_DIR}/THIRD_PARTY/unicode/16.0.0/auxiliary/GraphemeBreakTest.txt
  ${CMAKE_CURRENT_SOURCE_DIR}/THIRD_PARTY/unicode/16.0.0/auxiliary/WordBreakTest.txt
  ${CMAKE_CURRENT_SOURCE_DIR}/THIRD_PARTY/unicode/16.0.0/NormalizationTest.txt
  ${CMAKE_CURRENT_SOURCE_DIR}/THIRD_PARTY/unicode/16.0.0/BidiTest.txt
  ${CMAKE_CURRENT_SOURCE_DIR}/THIRD_PARTY/unicode/16.0.0/BidiCharacterTest.txt)
if(UNIX)
  add_executable(agent_channel_test tests/c/agent_channel.c src/bchannel.c)
  target_include_directories(agent_channel_test PRIVATE src)
  target_link_libraries(agent_channel_test PRIVATE uv_a boggart_warnings)
  boggart_apply_sanitizer(agent_channel_test)
  add_test(NAME agent_channel COMMAND agent_channel_test)
endif()
# Embed the sources actually compiled into this terminal backend. Benchmarks
# reject a stale executable instead of attributing it to current disk contents.
set(BMUX_TERMINAL_SOURCE_FILES src/bchannel.c src/bchannel.h src/lchannel.c src/lchannel.h src/bpty.c src/bpty.h src/lvt.c src/vt_table.h src/lstyle.c src/llink.c src/lpage.c src/lpage_resize.c src/lpage_layout.c src/lpage_layout.h src/lidmap.c src/lidmap.h src/lbitmap.c src/lbitmap.h
  src/bterm.c src/bterm_input_batch.c src/bterm_dispatch.c src/bterm_sgr.c src/bosc.c src/bmouse.c src/bkey.c src/bpaste.c src/bterm_osc.c src/bterm_color.c src/bterm_image.c src/bterm_placeholder.c src/bterm_checksum.c src/binflate.c src/binflate.h src/bpng.c src/bpng.h src/lterminal.c src/lterminal_input.c src/lterminal.h
  src/lvt.h src/lstyle.h src/llink.h src/lpage.h src/lpage_internal.h src/bosc.h src/bmouse.h src/bkey.h src/bpaste.h src/bterm.h src/bterm_internal.h
  src/bunicode.c src/bunorm.c src/bubidi.c src/bunicode.h src/bunicode_data.h src/bunicode_word_data.h src/bunicode_norm_data.h src/bunicode_bidi_data.h src/btunicode.c src/btunicode.h src/btunicode_data.h src/lgrapheme.c src/lgrapheme.h)
set(_terminal_source_header "/* Generated build identity; do not edit. */\nstatic const struct { const char *path, *sha256; } terminal_source_files[] = {\n")
foreach(_source IN LISTS BMUX_TERMINAL_SOURCE_FILES)
  file(SHA256 "${CMAKE_CURRENT_SOURCE_DIR}/${_source}" _sha)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/${_source}")
  string(APPEND _terminal_source_header "  {\"${_source}\", \"${_sha}\"},\n")
endforeach()
string(APPEND _terminal_source_header "};\n")
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/terminal-source.h" CONTENT "${_terminal_source_header}" @ONLY)
target_include_directories(boggart_core PRIVATE ${CMAKE_CURRENT_BINARY_DIR})
if(TARGET boggart-studio)
  target_include_directories(boggart-studio PRIVATE ${CMAKE_CURRENT_BINARY_DIR})
  set(_renderer_source_header "/* Generated renderer build identity. */\nstatic const struct { const char *path, *sha256; } terminalrender_source_files[] = {\n")
  foreach(_source CMakeLists.txt cmake/EmojiDependencies.cmake studio/src/renderer.c studio/src/renderer.h studio/src/fontglyph.c studio/src/fontglyph.h studio/src/fontcolr.c studio/src/fontcolr.h studio/src/fontfallback.c studio/src/fontfallback.h
      studio/src/gridtext.c studio/src/clusterdraw.c studio/src/fontshape.c studio/src/fontshape.h studio/src/fontcluster.c studio/src/fontcluster.h studio/src/glyphcache.c studio/src/glyphcache.h studio/src/rencache.c studio/src/rencache.h
      studio/src/termgrid.c studio/src/termgrid.h studio/src/termrender.c studio/src/termrender.h studio/src/fontatlas.c studio/src/fontatlas.h studio/src/boxdraw.c studio/src/boxdraw.h
      studio/src/api/renderer.c studio/src/api/renderer_font.c studio/src/api/terminalrender.c
      studio/src/api/terminalimage.c studio/src/api/terminalimage.h)
    file(SHA256 "${CMAKE_CURRENT_SOURCE_DIR}/${_source}" _sha)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/${_source}")
    string(APPEND _renderer_source_header "  {\"${_source}\", \"${_sha}\"},\n")
  endforeach()
  string(APPEND _renderer_source_header "};\n")
  file(WRITE ${CMAKE_CURRENT_BINARY_DIR}/terminalrender_source.h "${_renderer_source_header}")
endif()
add_library(boggart_vt STATIC src/lvt.c src/lstyle.c src/llink.c src/lpage.c src/lpage_resize.c src/lpage_layout.c src/lidmap.c src/lbitmap.c src/lgrapheme.c src/btunicode.c
  src/bterm.c src/bterm_input_batch.c src/bterm_dispatch.c src/bterm_sgr.c src/bosc.c src/bmouse.c src/bkey.c src/bpaste.c src/bterm_osc.c src/bterm_color.c src/bterm_image.c src/bterm_placeholder.c src/bterm_checksum.c src/binflate.c src/bpng.c)
target_include_directories(boggart_vt PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/src)
target_link_libraries(boggart_vt PUBLIC boggart_unicode)
# kitty t=s images use shm_open, which glibc before 2.34 keeps in librt (an
# empty stub on later glibc and on musl, so linking it is always safe).
if(UNIX AND NOT APPLE)
  target_link_libraries(boggart_vt PUBLIC rt)
endif()
add_library(boggart_pty STATIC src/bpty.c src/bpty_win.c src/bpty_winargs.c)
target_include_directories(boggart_pty PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/src)
target_link_libraries(boggart_pty PUBLIC boggart_vt uv_a)
if(UNIX AND NOT APPLE)
  target_link_libraries(boggart_pty PUBLIC util)
endif()
target_link_libraries(boggart_core PUBLIC boggart_pty)
if(TARGET boggart-studio)
  target_link_libraries(boggart-studio PRIVATE boggart_pty)
endif()
# The ConPTY backend's quoting/environment rules run everywhere: there is no
# Windows runner, and a broken argv there would otherwise ship unseen.
add_executable(pty_winargs_test tests/c/pty_winargs.c)
target_link_libraries(pty_winargs_test PRIVATE boggart_pty)
add_test(NAME pty_winargs COMMAND pty_winargs_test)
# Compile guard for the Windows-only transport from a non-Windows host. zig cc
# ships the MinGW headers; without it this test is not registered.
if(NOT WIN32)
  find_program(BOGGART_ZIG zig)
  if(BOGGART_ZIG)
    add_test(NAME pty_windows_compile COMMAND ${BOGGART_ZIG} cc -target x86_64-windows-gnu -std=c11
      -Wall -Wextra -Werror -I${CMAKE_CURRENT_SOURCE_DIR}/src -I${VENDOR}/libuv/include
      -c ${CMAKE_CURRENT_SOURCE_DIR}/src/bpty_win.c -o ${CMAKE_CURRENT_BINARY_DIR}/bpty_win_check.o)
    set_tests_properties(pty_windows_compile PROPERTIES TIMEOUT 120)
    # A compile does not show an unresolved symbol. This links the transport,
    # the terminal core and Windows libuv into the runtime test below. Nothing
    # runs it here: a pass says it links, not that it works. The two -Wno are
    # for vendored libuv, which is not warning-clean.
    file(GLOB _uv_windows_sources CONFIGURE_DEPENDS ${VENDOR}/libuv/src/*.c ${VENDOR}/libuv/src/win/*.c)
    add_test(NAME pty_windows_link COMMAND ${BOGGART_ZIG} cc -target x86_64-windows-gnu -std=gnu11
      -Wall -Wextra -Werror -Wno-unused-parameter -Wno-incompatible-pointer-types-discards-qualifiers
      -DWIN32_LEAN_AND_MEAN -D_CRT_DECLARE_NONSTDC_NAMES=0
      -Isrc -I${VENDOR}/libuv/include -I${VENDOR}/libuv/src
      tests/c/pty_windows.c
      "$<TARGET_PROPERTY:boggart_pty,SOURCES>" "$<TARGET_PROPERTY:boggart_vt,SOURCES>"
      "$<TARGET_PROPERTY:boggart_unicode,SOURCES>" ${_uv_windows_sources}
      -lpsapi -luser32 -ladvapi32 -liphlpapi -luserenv -lws2_32 -ldbghelp -lole32 -lshell32
      -o ${CMAKE_CURRENT_BINARY_DIR}/pty_windows_check.exe
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} COMMAND_EXPAND_LISTS)
    # A cold zig cache builds the MinGW runtime too.
    set_tests_properties(pty_windows_link PROPERTIES TIMEOUT 900)
  endif()
endif()
if(WIN32)
  add_executable(pty_windows_test tests/c/pty_windows.c)
  target_link_libraries(pty_windows_test PRIVATE boggart_pty)
  add_test(NAME pty_windows COMMAND pty_windows_test)
  set_tests_properties(pty_windows PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endif()
if(APPLE)
  # The FSEvents drop patch in vendored libuv (BTEST-43). It compiles that file
  # into the test to call its stream callback, so libuv's own copy is not linked.
  add_executable(fsevents_drop_test tests/c/fsevents_drop.c)
  target_include_directories(fsevents_drop_test PRIVATE ${VENDOR}/libuv/include ${VENDOR}/libuv/src)
  target_compile_definitions(fsevents_drop_test PRIVATE _DARWIN_UNLIMITED_SELECT=1 _DARWIN_USE_64_BIT_INODE=1)
  target_link_libraries(fsevents_drop_test PRIVATE uv_a)
  add_test(NAME fsevents_drop COMMAND fsevents_drop_test)
  set_tests_properties(fsevents_drop PROPERTIES TIMEOUT 60)
endif()
if(UNIX)
  add_executable(pty_transport_test tests/c/pty_transport.c)
  target_link_libraries(pty_transport_test PRIVATE boggart_pty)
  add_test(NAME pty_transport COMMAND pty_transport_test)
  set_tests_properties(pty_transport PROPERTIES TIMEOUT 30)
endif()
if(TARGET boggart-studio AND UNIX)
  add_executable(studio_uvbridge_test tests/c/studio_uvbridge.c studio/src/uvbridge.c)
  target_include_directories(studio_uvbridge_test PRIVATE studio/src ${SDL3_INCLUDE_DIRS})
  target_link_libraries(studio_uvbridge_test PRIVATE uv_a)
  if(BOGGART_SDL_TARGET)
    target_link_libraries(studio_uvbridge_test PRIVATE ${BOGGART_SDL_TARGET})
  elseif(TARGET SDL3::SDL3)
    target_link_libraries(studio_uvbridge_test PRIVATE SDL3::SDL3)
  else()
    target_link_libraries(studio_uvbridge_test PRIVATE ${SDL3_LIBRARIES})
    target_link_directories(studio_uvbridge_test PRIVATE ${SDL3_LIBRARY_DIRS})
  endif()
  add_test(NAME studio_uvbridge COMMAND studio_uvbridge_test)
  set_tests_properties(studio_uvbridge PROPERTIES TIMEOUT 60)
endif()
target_link_libraries(boggart_core PUBLIC boggart_vt)
if(TARGET boggart-studio)
  target_link_libraries(boggart-studio PRIVATE boggart_vt)
endif()
add_executable(vt_parser_test tests/c/vt_parser.c)
target_link_libraries(vt_parser_test PRIVATE boggart_vt)
add_test(NAME vt_parser COMMAND vt_parser_test)
add_executable(page_storage_test tests/c/page.c)
target_link_libraries(page_storage_test PRIVATE boggart_vt)
add_test(NAME page_storage COMMAND page_storage_test)
add_executable(page_resize_test tests/c/page_resize.c)
target_link_libraries(page_resize_test PRIVATE boggart_vt)
add_test(NAME page_resize COMMAND page_resize_test)
add_executable(page_marks_test tests/c/page_marks.c)
target_link_libraries(page_marks_test PRIVATE boggart_vt)
add_test(NAME page_marks COMMAND page_marks_test)
add_executable(termgrid_test tests/c/termgrid.c)
target_include_directories(termgrid_test PRIVATE studio/src)
target_link_libraries(termgrid_test PRIVATE boggart_vt)
add_test(NAME termgrid COMMAND termgrid_test)
add_executable(terminal_text_width_test tests/c/terminal_text_width.c)
target_link_libraries(terminal_text_width_test PRIVATE boggart_vt)
add_test(NAME terminal_text_width COMMAND terminal_text_width_test)
if(TARGET boggart-studio)
  add_executable(termcache_test tests/c/termcache.c studio/src/termgrid.c)
  target_include_directories(termcache_test PRIVATE studio/src ${SDL3_INCLUDE_DIRS})
  target_link_libraries(termcache_test PRIVATE boggart_vt)
  if(BOGGART_SDL_TARGET)
    target_link_libraries(termcache_test PRIVATE ${BOGGART_SDL_TARGET})
  elseif(TARGET SDL3::SDL3)
    target_link_libraries(termcache_test PRIVATE SDL3::SDL3)
  else()
    target_link_libraries(termcache_test PRIVATE ${SDL3_LIBRARIES})
    target_link_directories(termcache_test PRIVATE ${SDL3_LIBRARY_DIRS})
  endif()
  add_test(NAME termcache COMMAND termcache_test)
  add_executable(renderer_fonts_test tests/c/renderer_fonts.c studio/src/fontcolr.c studio/src/gridtext.c studio/src/clusterdraw.c studio/src/fontshape.c studio/src/fontcluster.c studio/src/glyphcache.c studio/src/fontfallback.c studio/src/fontatlas.c studio/src/termgrid.c studio/src/termrender.c studio/src/boxdraw.c)
  target_include_directories(renderer_fonts_test PRIVATE studio/src ${SDL3_INCLUDE_DIRS})
  target_link_libraries(renderer_fonts_test PRIVATE boggart_vt freetype boggart_harfbuzz uv_a)
  if(UNIX)
    target_link_libraries(renderer_fonts_test PRIVATE m)
  endif()
  if(BOGGART_SDL_TARGET)
    target_link_libraries(renderer_fonts_test PRIVATE ${BOGGART_SDL_TARGET})
  elseif(TARGET SDL3::SDL3)
    target_link_libraries(renderer_fonts_test PRIVATE SDL3::SDL3)
  else()
    target_link_libraries(renderer_fonts_test PRIVATE ${SDL3_LIBRARIES})
    target_link_directories(renderer_fonts_test PRIVATE ${SDL3_LIBRARY_DIRS})
  endif()
  if(APPLE)
    target_link_libraries(renderer_fonts_test PRIVATE "-framework CoreText" "-framework CoreFoundation")
  endif()
  add_test(NAME renderer_fonts COMMAND renderer_fonts_test ${CMAKE_CURRENT_SOURCE_DIR}/studio/data/fonts/monospace.ttf ${CMAKE_CURRENT_BINARY_DIR}/renderer_fonts_styles)
  add_executable(renderer_clusters_test tests/c/renderer_clusters.c studio/src/fontcolr.c studio/src/gridtext.c studio/src/clusterdraw.c studio/src/fontshape.c studio/src/fontcluster.c studio/src/glyphcache.c studio/src/fontfallback.c studio/src/fontatlas.c studio/src/termgrid.c studio/src/termrender.c studio/src/boxdraw.c)
  target_include_directories(renderer_clusters_test PRIVATE studio/src ${SDL3_INCLUDE_DIRS})
  target_link_libraries(renderer_clusters_test PRIVATE boggart_vt freetype boggart_harfbuzz uv_a)
  if(UNIX)
    target_link_libraries(renderer_clusters_test PRIVATE m)
  endif()
  if(BOGGART_SDL_TARGET)
    target_link_libraries(renderer_clusters_test PRIVATE ${BOGGART_SDL_TARGET})
  elseif(TARGET SDL3::SDL3)
    target_link_libraries(renderer_clusters_test PRIVATE SDL3::SDL3)
  else()
    target_link_libraries(renderer_clusters_test PRIVATE ${SDL3_LIBRARIES})
    target_link_directories(renderer_clusters_test PRIVATE ${SDL3_LIBRARY_DIRS})
  endif()
  if(APPLE)
    target_link_libraries(renderer_clusters_test PRIVATE "-framework CoreText" "-framework CoreFoundation")
  endif()
  add_test(NAME renderer_clusters COMMAND ${CMAKE_COMMAND} -E env SDL_VIDEODRIVER=dummy $<TARGET_FILE:renderer_clusters_test> ${CMAKE_CURRENT_SOURCE_DIR}/studio/data/fonts/monospace.ttf ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/fonts/NotoSansDevanagari.ttf)
  add_test(NAME renderer_emoji COMMAND ${CMAKE_COMMAND} -E env SDL_VIDEODRIVER=dummy BOGGART_STUDIO_FONTS=${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/fonts/NotoColorEmoji-subset.ttf $<TARGET_FILE:renderer_clusters_test> ${CMAKE_CURRENT_SOURCE_DIR}/studio/data/fonts/monospace.ttf ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/fonts/NotoSansDevanagari.ttf ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/fonts/NotoColorEmoji-subset.ttf)
  add_executable(renderer_atlas_test tests/c/renderer_atlas.c studio/src/fontcolr.c studio/src/fontshape.c studio/src/fontcluster.c studio/src/fontfallback.c)
  target_include_directories(renderer_atlas_test PRIVATE studio/src ${SDL3_INCLUDE_DIRS})
  target_link_libraries(renderer_atlas_test PRIVATE boggart_vt freetype boggart_harfbuzz uv_a)
  if(BOGGART_SDL_TARGET)
    target_link_libraries(renderer_atlas_test PRIVATE ${BOGGART_SDL_TARGET})
  elseif(TARGET SDL3::SDL3)
    target_link_libraries(renderer_atlas_test PRIVATE SDL3::SDL3)
  else()
    target_link_libraries(renderer_atlas_test PRIVATE ${SDL3_LIBRARIES})
    target_link_directories(renderer_atlas_test PRIVATE ${SDL3_LIBRARY_DIRS})
  endif()
  if(UNIX)
    target_link_libraries(renderer_atlas_test PRIVATE m)
  endif()
  if(APPLE)
    target_link_libraries(renderer_atlas_test PRIVATE "-framework CoreText" "-framework CoreFoundation")
  endif()
  add_test(NAME renderer_atlas COMMAND ${CMAKE_COMMAND} -E env SDL_VIDEODRIVER=dummy $<TARGET_FILE:renderer_atlas_test> ${CMAKE_CURRENT_SOURCE_DIR}/studio/data/fonts/monospace.ttf)
  # BMUX-332: COLRv1 colour glyphs drawn from their paint graph, pixel by pixel
  # against a generated fixture (tests/fixtures/fonts/make_colrv1_font.py).
  add_executable(font_colr_test tests/c/font_colr.c studio/src/fontcolr.c studio/src/gridtext.c studio/src/clusterdraw.c studio/src/fontshape.c studio/src/fontcluster.c studio/src/glyphcache.c studio/src/fontfallback.c studio/src/fontatlas.c studio/src/termgrid.c studio/src/termrender.c studio/src/boxdraw.c)
  target_include_directories(font_colr_test PRIVATE studio/src ${SDL3_INCLUDE_DIRS})
  target_link_libraries(font_colr_test PRIVATE boggart_vt freetype boggart_harfbuzz uv_a)
  if(UNIX)
    target_link_libraries(font_colr_test PRIVATE m)
  endif()
  if(BOGGART_SDL_TARGET)
    target_link_libraries(font_colr_test PRIVATE ${BOGGART_SDL_TARGET})
  elseif(TARGET SDL3::SDL3)
    target_link_libraries(font_colr_test PRIVATE SDL3::SDL3)
  else()
    target_link_libraries(font_colr_test PRIVATE ${SDL3_LIBRARIES})
    target_link_directories(font_colr_test PRIVATE ${SDL3_LIBRARY_DIRS})
  endif()
  if(APPLE)
    target_link_libraries(font_colr_test PRIVATE "-framework CoreText" "-framework CoreFoundation")
  endif()
  add_test(NAME font_colr COMMAND font_colr_test ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/fonts/colrv1-test.ttf)
endif()
add_executable(page_layout_test tests/c/page_layout.c)
target_link_libraries(page_layout_test PRIVATE boggart_vt)
add_test(NAME page_layout COMMAND page_layout_test)
add_executable(bitmap_test tests/c/bitmap.c)
target_include_directories(bitmap_test PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src)
add_test(NAME bitmap COMMAND bitmap_test)
add_executable(idmap_test tests/c/idmap.c)
target_include_directories(idmap_test PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src)
add_test(NAME idmap COMMAND idmap_test)
add_executable(idmap_scalar_test tests/c/idmap.c)
target_compile_definitions(idmap_scalar_test PRIVATE LIDMAP_FORCE_SCALAR=1)
target_include_directories(idmap_scalar_test PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src)
add_test(NAME idmap_scalar COMMAND idmap_scalar_test)
add_executable(resize_failure_test tests/c/resize_failure.c)
target_link_libraries(resize_failure_test PRIVATE boggart_vt)
add_test(NAME resize_failure COMMAND resize_failure_test)
add_executable(wide_cells_test tests/c/wide_cells.c)
target_link_libraries(wide_cells_test PRIVATE boggart_vt)
add_test(NAME wide_cells COMMAND wide_cells_test)
add_executable(grapheme_cells_test tests/c/grapheme_cells.c)
target_link_libraries(grapheme_cells_test PRIVATE boggart_vt)
add_test(NAME grapheme_cells COMMAND grapheme_cells_test)
add_executable(terminal_dispatch_test tests/c/terminal.c)
target_link_libraries(terminal_dispatch_test PRIVATE boggart_vt)
add_test(NAME terminal_dispatch COMMAND terminal_dispatch_test)
add_executable(terminal_runs_test tests/c/terminal_runs.c)
target_link_libraries(terminal_runs_test PRIVATE boggart_vt)
add_test(NAME terminal_runs COMMAND terminal_runs_test)
add_executable(osc_commands_test tests/c/osc.c)
target_link_libraries(osc_commands_test PRIVATE boggart_vt)
add_test(NAME osc_commands COMMAND osc_commands_test)
add_executable(terminal_events_test tests/c/terminal_events.c)
target_link_libraries(terminal_events_test PRIVATE boggart_vt)
add_test(NAME terminal_events COMMAND terminal_events_test)
add_executable(terminal_links_test tests/c/links.c)
target_link_libraries(terminal_links_test PRIVATE boggart_vt)
add_test(NAME terminal_links COMMAND terminal_links_test)
add_executable(mouse_encode_test tests/c/mouse.c)
target_link_libraries(mouse_encode_test PRIVATE boggart_vt)
add_test(NAME mouse_encode COMMAND mouse_encode_test)
add_executable(terminal_mouse_test tests/c/terminal_mouse.c)
target_link_libraries(terminal_mouse_test PRIVATE boggart_vt)
add_test(NAME terminal_mouse COMMAND terminal_mouse_test)
add_executable(key_encode_test tests/c/key.c)
target_link_libraries(key_encode_test PRIVATE boggart_vt)
add_test(NAME key_encode COMMAND key_encode_test)
add_executable(terminal_key_test tests/c/terminal_key.c)
target_link_libraries(terminal_key_test PRIVATE boggart_vt)
add_test(NAME terminal_key COMMAND terminal_key_test)
add_executable(paste_encode_test tests/c/paste.c)
target_link_libraries(paste_encode_test PRIVATE boggart_vt)
add_test(NAME paste_encode COMMAND paste_encode_test)
add_executable(terminal_input_test tests/c/terminal_input.c)
target_link_libraries(terminal_input_test PRIVATE boggart_vt)
add_test(NAME terminal_input COMMAND terminal_input_test)
add_executable(terminal_image_media_test tests/c/terminal_image_media.c)
target_link_libraries(terminal_image_media_test PRIVATE boggart_vt)
add_test(NAME terminal_image_media COMMAND terminal_image_media_test)
add_executable(terminal_unicode_test tests/c/terminal_unicode.c)
target_link_libraries(terminal_unicode_test PRIVATE boggart_vt)
add_test(NAME terminal_unicode COMMAND terminal_unicode_test)

# Headless native parse/grid throughput. The floors are about 0.6 of what the
# slowest machine of the landing gate reaches, so that losing half the speed fails
# there: a 2013 Mac Pro for x86_64, Apple Silicon for arm64. The file has both and
# the tool takes the ones of the machine it runs on. docs/termbench.md has the
# measurements. A machine nobody measured names a file of its own.
set(BOGGART_TERMBENCH_BUDGETS "" CACHE STRING "Throughput floors, relative to the source tree (empty: ci-budgets.json)")
set(_termbench_budgets "${BOGGART_TERMBENCH_BUDGETS}")
if(NOT _termbench_budgets)
  set(_termbench_budgets tools/termbench/ci-budgets.json)
endif()
add_custom_target(termbench
  COMMAND ${CMAKE_COMMAND} -E env
    BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/termbench-home
    $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tools/termbench.lua --
      --bytes 1048576 --samples 25 --chunk 4096 --cols 80 --rows 24
      --require-features
      --budgets ${CMAKE_CURRENT_SOURCE_DIR}/${_termbench_budgets}
      --output ${CMAKE_CURRENT_BINARY_DIR}/termbench-ci-report.json
  DEPENDS boggart
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
  COMMENT "Measuring terminal parse throughput and stream fragmentation"
  USES_TERMINAL)

# The same budgets as a ctest gate (BMUX-12), so the landing run enforces them
# rather than a manual target nobody runs. termbench_gate_trips proves the gate
# can fail: a delay injected into one scenario's timed region must fail it,
# naming that scenario (PASS_REGULAR_EXPRESSION ignores the exit code). Both
# time CPU, not wall clock, so a loaded landing machine does not trip them. The
# floors are for optimized code, so Debug and sanitizer builds skip both.
if(BOGGART_SANITIZER STREQUAL "none" AND NOT CMAKE_BUILD_TYPE STREQUAL "Debug")
  set(_termbench_args --eval tools/termbench.lua -- --bytes 1048576 --chunk 4096
    --cols 80 --rows 24 --require-features --cpu-clock --budgets ${_termbench_budgets})
  add_test(NAME termbench_gate
    COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/termbench_gate
      $<TARGET_FILE:boggart> ${_termbench_args} --samples 25
      --output ${CMAKE_CURRENT_BINARY_DIR}/termbench-gate-report.json
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  add_test(NAME termbench_gate_trips
    COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/termbench_gate_trips
      BOGGART_TERMBENCH_INJECT_DELAY_MS=1000 BOGGART_TERMBENCH_INJECT_SCENARIO=scroll
      $<TARGET_FILE:boggart> ${_termbench_args} --samples 1
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(termbench_gate PROPERTIES TIMEOUT 120 LABELS "gate;perf" RUN_SERIAL TRUE)
  set_tests_properties(termbench_gate_trips PROPERTIES TIMEOUT 120 LABELS "gate;perf"
    PASS_REGULAR_EXPRESSION "scroll: [0-9.]+ MB/s below [0-9.]+ MB/s budget")
endif()

boggart_declare_lua_suites(termbench_pty termbench_measure termbench_sampler)   # UNIX only
if(UNIX)
  add_executable(termbench_pty tools/termbench/pty_fixture.c)
  set_target_properties(termbench_pty PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED YES)
  boggart_apply_sanitizer(termbench_pty)
  add_test(NAME termbench_pty
    COMMAND ${CMAKE_COMMAND} -E env
      BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/termbench_pty
      BMUX_BENCH_FIXTURE=$<TARGET_FILE:termbench_pty>
      $<TARGET_FILE:boggart> --eval tests/termbench_pty.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(termbench_pty PROPERTIES TIMEOUT 15)
  add_test(NAME termbench_measure
    COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/termbench_measure
      $<TARGET_FILE:boggart> --eval tests/termbench_measure.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
endif()

# BMUX-11: the cmux/Ghostty baseline tools and the ledger they feed. The first
# test runs them against stub apps only. The second opens a stub window on the
# desktop to check the native probe, so it skips unless BOGGART_GUI_TESTS=1.
if(UNIX)
  find_program(BOGGART_TEST_PYTHON3 NAMES python3)
  if(BOGGART_TEST_PYTHON3)
    add_test(NAME termbench_baseline
      COMMAND ${BOGGART_TEST_PYTHON3} ${CMAKE_CURRENT_SOURCE_DIR}/tests/termbench_baseline_test.py)
    set_tests_properties(termbench_baseline PROPERTIES TIMEOUT 180)
  endif()
endif()
if(APPLE)
  enable_language(OBJC)
  add_executable(screen_probe tools/termbench/screen_probe.m)
  target_link_libraries(screen_probe PRIVATE "-framework Cocoa" "-framework ScreenCaptureKit"
    "-framework CoreMedia" "-framework CoreVideo")
  add_executable(termbench_stub_window tools/termbench/stub_window.m)
  target_link_libraries(termbench_stub_window PRIVATE "-framework Cocoa")
  foreach(_probe screen_probe termbench_stub_window)
    target_compile_options(${_probe} PRIVATE -fobjc-arc)
    target_link_libraries(${_probe} PRIVATE boggart_warnings)
  endforeach()
  if(BOGGART_TEST_PYTHON3)
    add_test(NAME termbench_screen_probe
      COMMAND ${BOGGART_TEST_PYTHON3} ${CMAKE_CURRENT_SOURCE_DIR}/tests/termbench_screen_probe_test.py
        $<TARGET_FILE:screen_probe> $<TARGET_FILE:termbench_stub_window>)
    set_tests_properties(termbench_screen_probe PROPERTIES TIMEOUT 180 SKIP_RETURN_CODE 77)
  endif()
endif()

if(APPLE OR CMAKE_SYSTEM_NAME STREQUAL "Linux")
  add_executable(termbench_sample tools/termbench/process_sample.c)
  set_target_properties(termbench_sample PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED YES)
  target_link_libraries(termbench_sample PRIVATE uv_a)
  if(APPLE)
    target_link_libraries(termbench_sample PRIVATE proc)
  endif()
  boggart_apply_sanitizer(termbench_sample)
  add_test(NAME termbench_sample COMMAND termbench_sample --self-test)
  set_tests_properties(termbench_sample PROPERTIES TIMEOUT 10)
  add_test(NAME termbench_sampler
    COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/termbench_sampler
      BMUX_SYSTEM_SAMPLER=$<TARGET_FILE:termbench_sample>
      $<TARGET_FILE:boggart> --eval tests/termbench_sampler.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(termbench_sampler PROPERTIES TIMEOUT 60)
  if(TARGET boggart-studio)
    add_test(NAME termbench_system
      COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/termbench_system
        BMUX_SYSTEM_STUDIO=$<TARGET_FILE:boggart-studio> BMUX_BENCH_FIXTURE=$<TARGET_FILE:termbench_pty>
        BMUX_SYSTEM_SAMPLER=$<TARGET_FILE:termbench_sample> BMUX_SYSTEM_STARTS=1 BMUX_SYSTEM_STARTUP_TRACE=1
        BMUX_SYSTEM_IDLE_SAMPLES=1 BMUX_SYSTEM_IDLE_MS=100 BMUX_SYSTEM_SETTLE_MS=50
        BMUX_SYSTEM_RTT_SAMPLES=3 BMUX_SYSTEM_RTT_WARMUPS=2 SDL_VIDEODRIVER=dummy
        BMUX_SYSTEM_REPORT=${CMAKE_CURRENT_BINARY_DIR}/termbench-system-smoke.json
        $<TARGET_FILE:boggart> --eval tools/termbench/system.lua
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(termbench_system PROPERTIES TIMEOUT 300)
    add_test(NAME termbench_attach_burst
      COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/termbench_attach_burst
        BMUX_SYSTEM_STUDIO=$<TARGET_FILE:boggart-studio> BMUX_BENCH_FIXTURE=$<TARGET_FILE:termbench_pty>
        BMUX_SYSTEM_SAMPLER=$<TARGET_FILE:termbench_sample> BMUX_SYSTEM_STARTS=1 BMUX_SYSTEM_PANES=100
        BMUX_SYSTEM_DIAGNOSTICS=1 BMUX_SYSTEM_ATTACH_DELAY_MS=60
        BMUX_SYSTEM_IDLE_SAMPLES=1 BMUX_SYSTEM_IDLE_MS=100 BMUX_SYSTEM_SETTLE_MS=50
        BMUX_SYSTEM_RTT_SAMPLES=3 BMUX_SYSTEM_RTT_WARMUPS=2 SDL_VIDEODRIVER=dummy
        BMUX_SYSTEM_REPORT=${CMAKE_CURRENT_BINARY_DIR}/termbench-attach-burst-smoke.json
        $<TARGET_FILE:boggart> --eval tools/termbench/system.lua
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(termbench_attach_burst PROPERTIES TIMEOUT 300)
  endif()
endif()

# Explicit test-only oracle. Zig/Ghostty are never product dependencies.
set(BOGGART_GHOSTTY_ORACLE_WORK_ROOT "${CMAKE_CURRENT_BINARY_DIR}/ghostty-oracle"
    CACHE PATH "Scratch directory for the optional pinned Ghostty VT oracle")
add_custom_target(ghostty-oracle
  COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tools/ghostty/build_oracle.py"
    --work-root "${BOGGART_GHOSTTY_ORACLE_WORK_ROOT}"
  COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/ghostty_oracle_cli_test.py"
    --binary "${BOGGART_GHOSTTY_ORACLE_WORK_ROOT}/resize-oracle"
  COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tools/ghostty/capture_resize.py"
    --binary "${BOGGART_GHOSTTY_ORACLE_WORK_ROOT}/resize-oracle" --check
  # BMUX-23: the differential corpus capture must still be what the oracle says.
  COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tools/ghostty/capture_differential.py"
    --binary "${BOGGART_GHOSTTY_ORACLE_WORK_ROOT}/resize-oracle" --check
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
  COMMENT "Building the pinned test oracle and verifying resize and differential fixtures"
  USES_TERMINAL)

# Core Lua suites: tests/<name>.lua, run with HOME=testhome/<name>.
# One name per line so parallel branches append without conflicting.
set(BOGGART_LUA_SUITES)
list(APPEND BOGGART_LUA_SUITES test)
list(APPEND BOGGART_LUA_SUITES integration)
list(APPEND BOGGART_LUA_SUITES swarm)
list(APPEND BOGGART_LUA_SUITES mockwire)
list(APPEND BOGGART_LUA_SUITES context_catalog)
# a provider's "prompt is too long" teaches the window; compact_at_tokens
list(APPEND BOGGART_LUA_SUITES context_learn)
list(APPEND BOGGART_LUA_SUITES usage_accounting)
list(APPEND BOGGART_LUA_SUITES compact_call)
list(APPEND BOGGART_LUA_SUITES compact_size)
# BBENCH-31: an oversize compaction is summarised in chunks, nothing dropped
list(APPEND BOGGART_LUA_SUITES compact_chunked)
list(APPEND BOGGART_LUA_SUITES window_guard)
list(APPEND BOGGART_LUA_SUITES ctxgraph_ingest)
list(APPEND BOGGART_LUA_SUITES ctxgraph_compact)
list(APPEND BOGGART_LUA_SUITES ctxgraph_tools)
list(APPEND BOGGART_LUA_SUITES ctxgraph_backend)
list(APPEND BOGGART_LUA_SUITES ctxgraph_fork)
list(APPEND BOGGART_LUA_SUITES ctxgraph_threads)
list(APPEND BOGGART_LUA_SUITES ctxgraph_live)
list(APPEND BOGGART_LUA_SUITES spawntools)
list(APPEND BOGGART_LUA_SUITES forkspawn)
list(APPEND BOGGART_LUA_SUITES spawn_placers)
# BSWARM-46/47: wall-clock deadline and estimated-USD budget per native spawn
# and per goal (lua/limits.lua)
list(APPEND BOGGART_LUA_SUITES spawn_deadline)
# supervisor_kill_all: a stop takes every agent and the processes they started (BSWARM-110)
list(APPEND BOGGART_LUA_SUITES supervisor_kill_all)
# BCALL-1/2: spawn{skills=} runs the skills' lifecycle; saved paths reach verify
list(APPEND BOGGART_LUA_SUITES spawn_skill_unit)
list(APPEND BOGGART_LUA_SUITES spawn_budget_usd)
list(APPEND BOGGART_LUA_SUITES mcp)
list(APPEND BOGGART_LUA_SUITES effect_idempotency)
# BBONE-113: OpenAPI import as tools, provider generations, recipe catalog;
# YAML, basic/query/OAuth auth, multipart, MCP recipes, tools across a reload
list(APPEND BOGGART_LUA_SUITES api_import)
# BBONE-113: basic and query credentials and multipart bodies on the wire,
# against tests/fixtures/http/echo_server.py
list(APPEND BOGGART_LUA_SUITES api_import_http)
# BPROJ-13: a dead MCP server reconnects (backoff 1/5/30 s), tools/list_changed
# re-lists; BSWARM-75: server instructions in the prompt; BSWARM-79: legacy SSE
list(APPEND BOGGART_LUA_SUITES mcp_reconnect)
list(APPEND BOGGART_LUA_SUITES mcp_instructions)
list(APPEND BOGGART_LUA_SUITES mcp_sse)
# BBONE-127: MCP tool results carry structuredContent; failures are typed
# {kind, message, status, data} with the "Tool error:" text unchanged
list(APPEND BOGGART_LUA_SUITES mcp_tool_result)
# BPROJ-14: a server's resources (mcp_resource) and prompts (/mcp:<server>:<prompt>);
# BSWARM-80: the client's roots, sampling (behind an approval) and elicitation
list(APPEND BOGGART_LUA_SUITES mcp_resources_prompts)
list(APPEND BOGGART_LUA_SUITES mcp_client_requests)
# mcp_call_deadline: a mute stdio server's call ends at its 60 s deadline in a
# process where nothing else happens (slow: it waits that out)
list(APPEND BOGGART_LUA_SUITES mcp_call_deadline)
list(APPEND BOGGART_LUA_SUITES swarmfeed)
list(APPEND BOGGART_LUA_SUITES sysfs)
list(APPEND BOGGART_LUA_SUITES bus)
list(APPEND BOGGART_LUA_SUITES fabric)
# BSWARM-102: ipc:// cross-process bus transport (spawns peer boggart processes)
list(APPEND BOGGART_LUA_SUITES bus_ipc)
list(APPEND BOGGART_LUA_SUITES trace)
list(APPEND BOGGART_LUA_SUITES supervisor)
list(APPEND BOGGART_LUA_SUITES supervisor_steer)
list(APPEND BOGGART_LUA_SUITES wire)
list(APPEND BOGGART_LUA_SUITES openai_reasoning)

# A reply the connection dropped part-way is retried, never kept as an answer.
list(APPEND BOGGART_LUA_SUITES cut_reply)
# BBENCH-40: the Responses wire sends encrypted reasoning items back
list(APPEND BOGGART_LUA_SUITES responses_reasoning)
list(APPEND BOGGART_LUA_SUITES jwriter)
list(APPEND BOGGART_LUA_SUITES worker)
# the credential registry is asked through each thread's own store connection
list(APPEND BOGGART_LUA_SUITES auth_store_threads)
# BSWARM-94: per-thread observation rings, drained by the journal writer
list(APPEND BOGGART_LUA_SUITES obsring)
# BSWARM-95: actor lifecycle (init/tick/stop) and a jobs pool on lworker
list(APPEND BOGGART_LUA_SUITES worker_actor)
# BSWARM-96: frames coalesce to one render per loop iteration via uv_check
list(APPEND BOGGART_LUA_SUITES frame_sched)
list(APPEND BOGGART_LUA_SUITES proc)
list(APPEND BOGGART_LUA_SUITES sandbox)
list(APPEND BOGGART_LUA_SUITES scopes)
list(APPEND BOGGART_LUA_SUITES errors)
list(APPEND BOGGART_LUA_SUITES studio)
list(APPEND BOGGART_LUA_SUITES events)
list(APPEND BOGGART_LUA_SUITES lifecycle)
list(APPEND BOGGART_LUA_SUITES presets_mode)
# presets: the merged read-only catalog, and /model asking the endpoint first
list(APPEND BOGGART_LUA_SUITES presets)
list(APPEND BOGGART_LUA_SUITES plan)
list(APPEND BOGGART_LUA_SUITES goap)
# BSWARM-81/82: HTN methods, backtracking, replan, unordered work items
list(APPEND BOGGART_LUA_SUITES htn)
# BSWARM-103: the C planner core (src/plancore.c, src/lplanner.c, src/lplanner_obj.c) matches the Lua planner, and is faster
list(APPEND BOGGART_LUA_SUITES planner_c)
list(APPEND BOGGART_LUA_SUITES plansup)
list(APPEND BOGGART_LUA_SUITES claims)
# BSWARM-74: the shared blackboard (versioned facts, TTL claims, work items)
list(APPEND BOGGART_LUA_SUITES bb)
# BTEST-36: bb.lua again under a clock that ticks a second per read (a loaded run)
list(APPEND BOGGART_LUA_SUITES bb_slow_clock)
list(APPEND BOGGART_LUA_SUITES principals)
# principal_standing: suspend, expiry and agent keys, at every place that checks a
# principal; provider_accounts: whose key a model request is made with (BBONE-150)
list(APPEND BOGGART_LUA_SUITES principal_standing)
list(APPEND BOGGART_LUA_SUITES provider_accounts)
# ci_home: the shipped CI workflow (examples/ci/boggart.yml) runs commands and
# options this binary has, and carries its state in artifacts (BTEAM-15)
list(APPEND BOGGART_LUA_SUITES ci_home)
list(APPEND BOGGART_LUA_SUITES handoff)
# BTEAM-33: the Slack surface: signed deliveries, bot identity, summons, progress, handoff accept
list(APPEND BOGGART_LUA_SUITES slack)
# BTEAM-85: the same on Telegram (its API a stand-in over HTTP) and DingTalk
list(APPEND BOGGART_LUA_SUITES telegram)
list(APPEND BOGGART_LUA_SUITES dingtalk)
# moot: team artifacts and the .boggart/team file/git binding; two clones
# exchange skills through git (BTEAM-9, BTEAM-17, BTEAM-73)
list(APPEND BOGGART_LUA_SUITES moot)
# team_readalong: a share's live stream and the reader over it: replay then
# live, reconnect from the cursor, revocation, limits (BTEAM-32)
list(APPEND BOGGART_LUA_SUITES team_readalong)
# team_compacted: a share's followers go on across a compaction, and one made
# from now on is shown nothing from before it.
list(APPEND BOGGART_LUA_SUITES team_compacted)
# team_memory: a memory shared as a team artifact reaches recall on another
# machine over git and over a hub, and goes when it is withdrawn (BTEAM-30)
add_test(NAME team_memory COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/team_memory BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/team_memory.lua)
set_tests_properties(team_memory PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 300 SKIP_RETURN_CODE 77)
# access: teams and visible-iff-teams-intersect at load, offer and dispatch
# (BTEAM-70)
list(APPEND BOGGART_LUA_SUITES access)
# team_secrets: a team secret reaches a member's MCP server and nobody
# else's; sealed at rest, never in Lua (BTEAM-75)
list(APPEND BOGGART_LUA_SUITES team_secrets)
list(APPEND BOGGART_LUA_SUITES prompt)
list(APPEND BOGGART_LUA_SUITES tools)
list(APPEND BOGGART_LUA_SUITES toolprofile)
list(APPEND BOGGART_LUA_SUITES skills)
list(APPEND BOGGART_LUA_SUITES agentmodel)
list(APPEND BOGGART_LUA_SUITES skillrouter)
list(APPEND BOGGART_LUA_SUITES complete)
list(APPEND BOGGART_LUA_SUITES termrender)
# BMUX-327: light/dark palettes, --plain, composer brace matching
list(APPEND BOGGART_LUA_SUITES termtheme)
list(APPEND BOGGART_LUA_SUITES goal)
# BSWARM-13/15: a stored goal resumes, replans and navigates to its workers
list(APPEND BOGGART_LUA_SUITES goal_resume)
# goal_foreign_worker: a backend=claude child as a goal's worker: prompt,
# progress, result, honest refusal of steering, interrupt and resume (BSWARM-14)
list(APPEND BOGGART_LUA_SUITES goal_foreign_worker)
# BSWARM-15: one selection over a goal across the REPL, the bmux pane and Studio
list(APPEND BOGGART_LUA_SUITES goal_nav)
list(APPEND BOGGART_LUA_SUITES loop)
list(APPEND BOGGART_LUA_SUITES tui_input)
list(APPEND BOGGART_LUA_SUITES tui_edit)
list(APPEND BOGGART_LUA_SUITES tui_agents)
# tui_retry_notice: a retried request says so in the chat's activity strip
if(NOT WIN32)
  list(APPEND BOGGART_LUA_SUITES tui_retry_notice)
  # tui_typed_ahead: commands and messages typed while a turn runs
  list(APPEND BOGGART_LUA_SUITES tui_typed_ahead)
endif()
list(APPEND BOGGART_LUA_SUITES agentbridge)
list(APPEND BOGGART_LUA_SUITES agentcontrol)
list(APPEND BOGGART_LUA_SUITES fleetworkers)
list(APPEND BOGGART_LUA_SUITES grapheme_edit)
# BMUX-332: sys.normalize (UAX #15), sys.word_class and sys.bidi (UAX #9)
list(APPEND BOGGART_LUA_SUITES unicode_normalize unicode_bidi)
list(APPEND BOGGART_LUA_SUITES vim)
# BMUX-326: macros, marks and the jumplist in the shared grammar (lua/vim.lua)
list(APPEND BOGGART_LUA_SUITES vim_core)
# BMUX-331: the studio editor (DocView) on lua/vim.lua through core/vimdoc.lua
list(APPEND BOGGART_LUA_SUITES vim_docview)
# BMUX-216: the keybindings overlay file for the studio and bmux
list(APPEND BOGGART_LUA_SUITES keyfile)
# BMUX-216: `boggart keys list`, the studio snapshot and the bmux map
list(APPEND BOGGART_LUA_SUITES keys_list)
list(APPEND BOGGART_LUA_SUITES luatool)
# toolsave: tools.save keeps a function a program wrote as a tool; expected
# revisions, runs pinned at admission, saved tools in tools.search (BBONE-110)
list(APPEND BOGGART_LUA_SUITES toolsave)
# toolshare: private -> shared publish through owner review and the harden
# evidence gate, pinned at admission; shared dependency protection (BBONE-139/140)
list(APPEND BOGGART_LUA_SUITES toolshare)
list(APPEND BOGGART_LUA_SUITES codemode_floor)
# BBONE-119: no shell, agent start or full-trust skill body from code mode
list(APPEND BOGGART_LUA_SUITES codemode_noexec)
list(APPEND BOGGART_LUA_SUITES exec_budgets)
list(APPEND BOGGART_LUA_SUITES sandbox_escape)
# mcp_code_mode: `boggart mcp --profile code` exec/wait/cancel/end_task/show_required_actions,
# declared successes, result shapes, notifications/cancelled, runs between calls (BBONE-108)
list(APPEND BOGGART_LUA_SUITES mcp_code_mode)
# exec_pool: code-mode programs run in pooled `boggart exec-worker` children;
# crossings admitted in the parent, deadline kills, crash and parent-loss (BBONE-120)
list(APPEND BOGGART_LUA_SUITES exec_pool)
# cpu_tools: a tool marked `cpu` computes on that pool, a bounded number at once,
# with the results it has in-process; the loop turns meanwhile (BSWARM-104)
list(APPEND BOGGART_LUA_SUITES cpu_tools)
list(APPEND BOGGART_LUA_SUITES llmstation)
list(APPEND BOGGART_LUA_SUITES zplugin)
list(APPEND BOGGART_LUA_SUITES zmq_reconnect)
list(APPEND BOGGART_LUA_SUITES dispatch)
list(APPEND BOGGART_LUA_SUITES gitcmd)
list(APPEND BOGGART_LUA_SUITES review)
list(APPEND BOGGART_LUA_SUITES ship)
list(APPEND BOGGART_LUA_SUITES choose)
list(APPEND BOGGART_LUA_SUITES front)
list(APPEND BOGGART_LUA_SUITES voice)
# voiceprefs: /voice device|language and the Settings fields for dictation
# and read aloud (BVOICE-4, BVOICE-12)
list(APPEND BOGGART_LUA_SUITES voiceprefs)
list(APPEND BOGGART_LUA_SUITES codesearch)
# gitignore: the index's walk leaves out what git ignores, held against git's own list
list(APPEND BOGGART_LUA_SUITES gitignore)
list(APPEND BOGGART_LUA_SUITES perm)
# perm_bash_rules: bash rules over every command of a line, and a cwd outside the workspace
list(APPEND BOGGART_LUA_SUITES perm_bash_rules)
# tool_effects: every built-in declares its effect; docs/policy.md's table
# matches the registry (BSWARM-27)
list(APPEND BOGGART_LUA_SUITES tool_effects)
list(APPEND BOGGART_LUA_SUITES control)
# control_integrations: /health and /integrations report MCP, station and
# tracker status without env/header/token values (BPROJ-15)
list(APPEND BOGGART_LUA_SUITES control_integrations)
list(APPEND BOGGART_LUA_SUITES control_static)
list(APPEND BOGGART_LUA_SUITES serve_lifecycle)
list(APPEND BOGGART_LUA_SUITES triggers)
list(APPEND BOGGART_LUA_SUITES structured)
list(APPEND BOGGART_LUA_SUITES route)
list(APPEND BOGGART_LUA_SUITES catalog)
list(APPEND BOGGART_LUA_SUITES roles)
list(APPEND BOGGART_LUA_SUITES sessions)
list(APPEND BOGGART_LUA_SUITES projects)
# BTEAM-84: projects sync to a second machine, install carried skills, and team projects
list(APPEND BOGGART_LUA_SUITES project_sync)
list(APPEND BOGGART_LUA_SUITES station)
list(APPEND BOGGART_LUA_SUITES callable)
list(APPEND BOGGART_LUA_SUITES equivalence)
list(APPEND BOGGART_LUA_SUITES costledger)
list(APPEND BOGGART_LUA_SUITES domainpack)
list(APPEND BOGGART_LUA_SUITES typesafe)
list(APPEND BOGGART_LUA_SUITES judge)
list(APPEND BOGGART_LUA_SUITES judge_local)
list(APPEND BOGGART_LUA_SUITES ladder)
list(APPEND BOGGART_LUA_SUITES toolroute)
list(APPEND BOGGART_LUA_SUITES toolsearch)
list(APPEND BOGGART_LUA_SUITES toolsearch_eval)
list(APPEND BOGGART_LUA_SUITES speak)
# talk: a person's words apart from the reply being read aloud (BVOICE-15)
list(APPEND BOGGART_LUA_SUITES talk)
list(APPEND BOGGART_LUA_SUITES imagegen)
list(APPEND BOGGART_LUA_SUITES ladder_sites)
list(APPEND BOGGART_LUA_SUITES harden)
list(APPEND BOGGART_LUA_SUITES policy)
list(APPEND BOGGART_LUA_SUITES quota)
list(APPEND BOGGART_LUA_SUITES invoke)
list(APPEND BOGGART_LUA_SUITES capability)
list(APPEND BOGGART_LUA_SUITES context)
list(APPEND BOGGART_LUA_SUITES workflow)
list(APPEND BOGGART_LUA_SUITES evidence)
list(APPEND BOGGART_LUA_SUITES runstore)
list(APPEND BOGGART_LUA_SUITES runstore_budget)
list(APPEND BOGGART_LUA_SUITES waitpoint)
list(APPEND BOGGART_LUA_SUITES imports)
list(APPEND BOGGART_LUA_SUITES evidence_retention)
# BPROJ-33: a deleted conversation leaves no record and its id is not reused
list(APPEND BOGGART_LUA_SUITES session_delete)
# BSWARM-40: the event-sourced session log written at every turn checkpoint
list(APPEND BOGGART_LUA_SUITES sessionlog)
# sessionlog_turns: a turn on a worker adds only its own messages to the log; a kill at each checkpoint
list(APPEND BOGGART_LUA_SUITES sessionlog_turns)
# BBONE-114: per-invocation args/results log, 30-day retention, training export
list(APPEND BOGGART_LUA_SUITES invocation_log)
# BBONE-156: code-mode exec tasks record goal, outcome and feedback
list(APPEND BOGGART_LUA_SUITES exec_task_log)
# BBENCH-35 / BBONE-158: opt-in OTLP/HTTP export of turn, tool, invocation and run spans
list(APPEND BOGGART_LUA_SUITES otlp_export)
list(APPEND BOGGART_LUA_SUITES secretscan)
list(APPEND BOGGART_LUA_SUITES aibywire)
list(APPEND BOGGART_LUA_SUITES memory)
# recall_scoring: relevance + recency + importance, per-tier decay,
# promotion by use and consolidation (BTEAM-28, BTEAM-29)
list(APPEND BOGGART_LUA_SUITES recall_scoring)
# memory_consolidate: expired working memories become an episodic one, with a
# scripted model and a moved clock, and on a serve's own timer (BTEAM-29)
add_test(NAME memory_consolidate COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/memory_consolidate BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/memory_consolidate.lua)
set_tests_properties(memory_consolidate PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 300)
list(APPEND BOGGART_LUA_SUITES mining_ast)
list(APPEND BOGGART_LUA_SUITES mining_recognition)
list(APPEND BOGGART_LUA_SUITES mining_compile)
list(APPEND BOGGART_LUA_SUITES mining_compile_flow)
list(APPEND BOGGART_LUA_SUITES mining_jobs)
list(APPEND BOGGART_LUA_SUITES learning_evaluate)
list(APPEND BOGGART_LUA_SUITES learning_promote)
# BRAIN-39: the whole cycle, its failure probes and its cost report
list(APPEND BOGGART_LUA_SUITES process_e2e process_bench_model)
list(APPEND BOGGART_LUA_SUITES learning_runtime)
list(APPEND BOGGART_LUA_SUITES learning_route)
list(APPEND BOGGART_LUA_SUITES learning_monitor)
list(APPEND BOGGART_LUA_SUITES learning_inspect)
list(APPEND BOGGART_LUA_SUITES workflow_slack)
list(APPEND BOGGART_LUA_SUITES workflow_novel)
list(APPEND BOGGART_LUA_SUITES workflow_triggers)
# BRAIN-35: declared workflow bindings, rebound by the host at start
list(APPEND BOGGART_LUA_SUITES workflow_bindings)
# BSWARM-73: cron, RRULE and weekday trigger schedules
list(APPEND BOGGART_LUA_SUITES workflow_schedules)
# BSWARM-99: DST from TZif footer rules; bundled rules where no zoneinfo exists
list(APPEND BOGGART_LUA_SUITES trigger_timezone)
# BSWARM-93: wall-clock deadlines stop running and parked workflows
list(APPEND BOGGART_LUA_SUITES workflow_deadline)
list(APPEND BOGGART_LUA_SUITES searchroute)
list(APPEND BOGGART_LUA_SUITES tracker)
# tracker_mcp: the `mcp` tracker backend against tests/mock_tracker_mcp.py --
# pass-through, down is an error, remote writes ask in smart; and the tracker
# views drawn from the server's tables (BPROJ-16, BPROJ-17)
list(APPEND BOGGART_LUA_SUITES tracker_mcp)
# BTEST-18: criteria results carry who recorded them; strict closes ignore agents; tracker prove
list(APPEND BOGGART_LUA_SUITES tracker_provenance)
# tracker_sync: two-way sync of an imported project with a peer tracker --
# both ways, conflicts, new tickets, the close gate kept (BPROJ-28)
list(APPEND BOGGART_LUA_SUITES tracker_sync)
# tracker_sync_station: the same sync with LLM Station's tracker as the peer,
# read and written in the text Station prints, over the ZMQ link (BPROJ-28)
list(APPEND BOGGART_LUA_SUITES tracker_sync_station)
# fleet_roster: one GET /fleet over Fleet processes, the serve session and the
# scheduler's actors, with thread ids and parents; registered sources (BMUX-161)
list(APPEND BOGGART_LUA_SUITES fleet_roster)
# fleet_source_commands: POST /fleet/commands reaches rows a source lists
# through the source's command handler (BBONE-205)
list(APPEND BOGGART_LUA_SUITES fleet_source_commands)
# fleet_cost: a goal's pre-run estimate and each Fleet row's spend (BMUX-338)
list(APPEND BOGGART_LUA_SUITES fleet_cost)
list(APPEND BOGGART_LUA_SUITES story)
list(APPEND BOGGART_LUA_SUITES story_model)
# story_structure: scenes and beats checked against the planned world, the tiered
# context inspector, and prose anchors back to plan lines (BSTORY-3, story model M3)
list(APPEND BOGGART_LUA_SUITES story_structure)
list(APPEND BOGGART_LUA_SUITES story_geo)
list(APPEND BOGGART_LUA_SUITES story_geosql)
list(APPEND BOGGART_LUA_SUITES story_style)
list(APPEND BOGGART_LUA_SUITES story_kb)
# story_views: the bible, a character as of t, timeline, scenes, findings and
# proposals as one view model for /story and the studio's Story tab (BSTORY-7, M6)
list(APPEND BOGGART_LUA_SUITES story_views)
# story_bench: detector recall on injected contradictions, slop and degradation (BSTORY-8, M7)
list(APPEND BOGGART_LUA_SUITES story_bench)
# story_canon: planning docs -> entities and facts with file:line, idempotent (BSTORY-5)
list(APPEND BOGGART_LUA_SUITES story_canon)
# story_pass: named edit passes, a reviewable diff, apply + log (BSTORY-6)
list(APPEND BOGGART_LUA_SUITES story_pass)
# story_cut: a reply that stopped at the token limit is refused by every part of the story tool
list(APPEND BOGGART_LUA_SUITES story_cut)
# story_dialogue: per-speaker dialogue distinctness and voice data in drafting (BSTORY-10)
list(APPEND BOGGART_LUA_SUITES story_dialogue)
# story_play: play a planned scene as one character; canon only by proposal (BSTORY-9)
list(APPEND BOGGART_LUA_SUITES story_play)
# story_talk: what was agreed in a spoken conversation, as proposals (BVOICE-15)
list(APPEND BOGGART_LUA_SUITES story_talk)
# story_edit: paragraph anchors, edit/lengthen span ops with model constraints, detectors (BSTORY-2)
list(APPEND BOGGART_LUA_SUITES story_edit)
# story_lengthen: a longer chapter: the plan and its cost, passages as span edits, stop and go on, continuity
list(APPEND BOGGART_LUA_SUITES story_lengthen)
# story_export: the book as an EPUB and a Word file: the text whole and escaped, working material out, valid parts
list(APPEND BOGGART_LUA_SUITES story_export)
# story_extract: one anchor store, anchored extraction after writes, diff vs plan and canon, import (BSTORY-4)
list(APPEND BOGGART_LUA_SUITES story_extract)
list(APPEND BOGGART_LUA_SUITES voice_build)
list(APPEND BOGGART_LUA_SUITES auth_file auth_sealed)
list(APPEND BOGGART_LUA_SUITES looplag)
# memtags: per-subsystem memory tags (BSWARM-86). Tagging is chosen when the
# state is created, so the switch goes in the environment; the suite re-runs
# itself without it to check the untagged path.
add_test(NAME memtags COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/memtags BOGGART_MEMTAGS=1 BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/memtags.lua)
set_tests_properties(memtags PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 60)
list(APPEND BOGGART_LUA_SUITES http_body)
# worker_http_close: a finished, stopped or killed worker leaves no connection open
list(APPEND BOGGART_LUA_SUITES worker_http_close)
# stream_idle: an agent waiting on a slow reply sleeps; http and https only
list(APPEND BOGGART_LUA_SUITES stream_idle)
# linked_libs: on macOS the binary loads only the system's libraries
list(APPEND BOGGART_LUA_SUITES linked_libs)
list(APPEND BOGGART_LUA_SUITES web)
# BBENCH-26/27: web_fetch and server-side web_search through a whole -p turn
# against the stand-in Messages API; runs the binary, so it gets its path.
add_test(NAME web_e2e COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/web_e2e BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/web_e2e BOGGART_TEST_BIN=$<TARGET_FILE:boggart> $<TARGET_FILE:boggart> --eval ${CMAKE_CURRENT_SOURCE_DIR}/tests/web_e2e.lua)
set_tests_properties(web_e2e PROPERTIES WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} TIMEOUT 120 SKIP_RETURN_CODE 77)
# BBONE-152: fetches a model chose: private addresses refused, allow list,
# per-session override, proxy variables ignored, optional run header
list(APPEND BOGGART_LUA_SUITES egress)
# BBONE-142: the persisted per-tool Allow/Ask/Block table keyed
# (scope, provider, tool), its precedence in perm, and its editors
list(APPEND BOGGART_LUA_SUITES toolpolicy)
# voice_download: `/voice download` against the local server (BVOICE-11)
list(APPEND BOGGART_LUA_SUITES voice_download)
list(APPEND BOGGART_LUA_SUITES stream_timeouts)
list(APPEND BOGGART_LUA_SUITES retry_after)
# model:request / model:usage / credential providers (BBONE-80, BBONE-149)
list(APPEND BOGGART_LUA_SUITES model_hooks)
list(APPEND BOGGART_LUA_SUITES json_c)
list(APPEND BOGGART_LUA_SUITES store_save)
# BMUX-171: store.open() copies an older store before migrating it in place
list(APPEND BOGGART_LUA_SUITES store_snapshot)
# BSWARM-50: ldb.c keeps prepared statements per connection, keyed by SQL text
list(APPEND BOGGART_LUA_SUITES ldb_stmt_cache)
# BBONE-191: store path, ldb serialize, toolfs seam, persisted swarm stash
list(APPEND BOGGART_LUA_SUITES core_seams)
list(APPEND BOGGART_LUA_SUITES hash_c)
list(APPEND BOGGART_LUA_SUITES fileview)
# BSWARM-49/72: sys.work -- file reads, writes and hashes on the threadpool
list(APPEND BOGGART_LUA_SUITES sys_work)
# BSWARM-48: git ops on the threadpool when called from an actor
list(APPEND BOGGART_LUA_SUITES lgit_async)
# BSWARM-51: sys.watch file watchers
list(APPEND BOGGART_LUA_SUITES sys_watch)
# BSWARM-51: presets.json edits show in a running serve's GET /models and
# reach clients as models:changed, from a watcher the serve closes on stop.
list(APPEND BOGGART_LUA_SUITES serve_models_live)
# BMUX-45: a pane shell's cwd, descendants and listening ports from the kernel
list(APPEND BOGGART_LUA_SUITES proc_tree)
list(APPEND BOGGART_LUA_SUITES termbench)
list(APPEND BOGGART_LUA_SUITES terminal)
list(APPEND BOGGART_LUA_SUITES terminal_input_route)
list(APPEND BOGGART_LUA_SUITES terminal_process)
list(APPEND BOGGART_LUA_SUITES terminal_process_shutdown)
# a closed terminal is kept until its program has ended (macOS)
list(APPEND BOGGART_LUA_SUITES terminal_reuse)
list(APPEND BOGGART_LUA_SUITES terminal_graphemes)
list(APPEND BOGGART_LUA_SUITES terminal_images)
# BMUX-330: kitty animation and Unicode placeholders
list(APPEND BOGGART_LUA_SUITES terminal_image_kitty)
list(APPEND BOGGART_LUA_SUITES terminal_attach_images)
list(APPEND BOGGART_LUA_SUITES terminal_resize)
list(APPEND BOGGART_LUA_SUITES terminal_resize_cached)
list(APPEND BOGGART_LUA_SUITES terminal_resize_api)
list(APPEND BOGGART_LUA_SUITES terminal_resize_large)
# BMUX-23: the native core against libghostty-vt on a recorded corpus
list(APPEND BOGGART_LUA_SUITES terminal_differential)
# esctest and vttest on a PTY whose terminal is the native core. The two that
# run them are opt-in: they exit 77 without BOGGART_CONFORMANCE_DIR (a
# tools/conformance/fetch.sh checkout, environment or cache variable).
list(APPEND BOGGART_LUA_SUITES conformance_host conformance_esctest conformance_vttest)
list(APPEND BOGGART_LUA_SUITES ghostty_page_growth)
# BMUX-54: a Ghostty config read into terminal font, colors and keybinds
list(APPEND BOGGART_LUA_SUITES ghostty_config_import)
list(APPEND BOGGART_LUA_SUITES ghostty_bitmap)
list(APPEND BOGGART_LUA_SUITES verify_cmd verify_runner)
# BCALL-5: the perf skills, run as units on a scratch repository
list(APPEND BOGGART_LUA_SUITES perf_skills)
list(APPEND BOGGART_LUA_SUITES perm_base)
list(APPEND BOGGART_LUA_SUITES perm_thread_mode)
# BMUX-243..247: bash always stays in the workspace, a thread's workspace is its
# worktree, choose run actions are gated, always widens one thread, an approved
# write re-resolves its target
list(APPEND BOGGART_LUA_SUITES perm_holes)
# BBONE-146: an ask that goes out with git's or gh's login says which
list(APPEND BOGGART_LUA_SUITES git_login)
# BMUX-146/147: the git, file and search tools work in the calling agent's root
list(APPEND BOGGART_LUA_SUITES agent_root_git)
list(APPEND BOGGART_LUA_SUITES agent_root_tools)
# BSWARM-25/59/61/62: tool-name globs in policies, config.* writes ask, wider
# credential list, FIFOs refused and an ask's diff read from the thread's cwd
list(APPEND BOGGART_LUA_SUITES perm_hardening)
# perm_providers: approval providers for hookless turns, perm.gate/ungate,
# and prompt frame contributors (BBONE-66, BBONE-184)
list(APPEND BOGGART_LUA_SUITES perm_providers)
# perm_claims: a provider that decides asks a front end shows, and a handler
# that refuses `/trust full`
list(APPEND BOGGART_LUA_SUITES perm_claims)
# BBENCH-28: multi_edit and apply_patch are all or nothing, judged as edits
# path by path, and ask once with every hunk
list(APPEND BOGGART_LUA_SUITES multi_edit)
list(APPEND BOGGART_LUA_SUITES apply_patch)
list(APPEND BOGGART_LUA_SUITES threads_store)
list(APPEND BOGGART_LUA_SUITES thread_auto_settle)
# BMUX-210: thread search over title, branch, PR number and message text (FTS5)
list(APPEND BOGGART_LUA_SUITES threads_search)
# BBENCH-29: images on the anthropic, openai and responses wires; read returns
# an image block; a provider without images gets a placeholder; over 5 MB refused
list(APPEND BOGGART_LUA_SUITES wire_images)
list(APPEND BOGGART_LUA_SUITES images_store)
# BMUX-299: a marker resolves only for the session that produced it; stored
# sessions keep image references, not base64; image attachments up to 5 MB
list(APPEND BOGGART_LUA_SUITES images_sessions)
# BSTUD-99: LaTeX maths rendered as Unicode for the chat transcript
list(APPEND BOGGART_LUA_SUITES texmath)
# BMUX-214: triggers target a thread, a new thread per firing, or a thread-less session
list(APPEND BOGGART_LUA_SUITES triggers_target)
# BTEST-32: cmake_minimum_required covers the newest CMake feature the build uses
list(APPEND BOGGART_LUA_SUITES cmake_minimum)
list(APPEND BOGGART_LUA_SUITES testrun_env)
list(APPEND BOGGART_LUA_SUITES testrun_manifest)
list(APPEND BOGGART_LUA_SUITES testrun_exec)
list(APPEND BOGGART_LUA_SUITES testrun_exec_slow)
list(APPEND BOGGART_LUA_SUITES testrun_adapters)
list(APPEND BOGGART_LUA_SUITES testrun_adapter_ctest)
list(APPEND BOGGART_LUA_SUITES testrun_adapter_pytest)
# BTEST-15: adapters wave 2 (go, nextest, cargo, vitest, jest, busted); the real go run
list(APPEND BOGGART_LUA_SUITES testrun_adapters_wave2)
list(APPEND BOGGART_LUA_SUITES testrun_adapter_go)
list(APPEND BOGGART_LUA_SUITES testrun_verdict)
# BTEST-30: every manifest field is enforced or stamped unenforced in the verdict
list(APPEND BOGGART_LUA_SUITES testrun_enforce)
list(APPEND BOGGART_LUA_SUITES testrun_protect)
list(APPEND BOGGART_LUA_SUITES testrun_baseline)
list(APPEND BOGGART_LUA_SUITES testrun_tamper)
list(APPEND BOGGART_LUA_SUITES testrun_quarantine)
list(APPEND BOGGART_LUA_SUITES testrun_limits)
list(APPEND BOGGART_LUA_SUITES testrun_events)
list(APPEND BOGGART_LUA_SUITES testrun_confine testrun_floor)
list(APPEND BOGGART_LUA_SUITES testrun_cgroup)
list(APPEND BOGGART_LUA_SUITES testrun_cache testrun_matrix testkit)
list(APPEND BOGGART_LUA_SUITES testrun_cli)
list(APPEND BOGGART_LUA_SUITES testrun_infer)
list(APPEND BOGGART_LUA_SUITES swarmbench)
# BTEST-10: the runner in the exit contract, the test_run permission class, testrun.remote
list(APPEND BOGGART_LUA_SUITES testrun_contract)
# A scripted agent held by the runner's verdict, on a C and a Python project
list(APPEND BOGGART_LUA_SUITES testrun_demo_c testrun_demo_py)
# BSWARM-70: the watchdog names stalled latch/io waits and CPU spins
list(APPEND BOGGART_LUA_SUITES watchdog_liveness)
# BSWARM-71: Phase 5 prove-it bench -- spin, never-answered wait, stalled worker
list(APPEND BOGGART_LUA_SUITES liveness_bench)
# BSWARM-83: Phase 4 first slice -- a coordinator turn on a worker actor, main loop stays responsive
list(APPEND BOGGART_LUA_SUITES coordinator_actor)
# BSWARM-83: swarm/MCP tools from an actor coordinator run back on the main thread
list(APPEND BOGGART_LUA_SUITES coordinator_swarm)
# BSWARM-83: spawned children on actors; the no-turn-on-main guard
list(APPEND BOGGART_LUA_SUITES coordinator_children)
# coordinator_tools: an agent is offered the same tools on the main loop and on a worker
list(APPEND BOGGART_LUA_SUITES coordinator_tools)
# coordinator_identity: what an agent does on a worker is recorded as that agent's
list(APPEND BOGGART_LUA_SUITES coordinator_identity)
# BSWARM-107: saved tools load at every start; code tools run for agents on actors
list(APPEND BOGGART_LUA_SUITES saved_tools_actors)
# BSWARM-83: grandchildren from a child on an actor; pause/resume reach its actor
list(APPEND BOGGART_LUA_SUITES coordinator_grandchildren)
# BSWARM-83: worktree and pack-pinned children on actors
list(APPEND BOGGART_LUA_SUITES coordinator_worktree)
# coordinator_sandbox: bash in a turn on a worker thread is held to the process's
# sandbox, the unattended default and the agent's own (skips with no jail backend)
list(APPEND BOGGART_LUA_SUITES coordinator_sandbox)
# thread_sandbox: a thread's own sandbox, for each way work can leave its turn
list(APPEND BOGGART_LUA_SUITES thread_sandbox)
# BSWARM-83: children with an interactive approver or policy scopes on actors; asks cross to main
list(APPEND BOGGART_LUA_SUITES coordinator_approvals)
# BSWARM-83: swarm-mode coordinator, main-gated chains and approval providers off main
list(APPEND BOGGART_LUA_SUITES coordinator_offmain)
# BSWARM-83: serve jobs run their turn on a worker actor, main-gated
list(APPEND BOGGART_LUA_SUITES serve_actor_turns)
# BSWARM-83: REPL/cTUI/studio/loop turns cross to a worker actor; hooks relayed
list(APPEND BOGGART_LUA_SUITES actor_front_turns)
list(APPEND BOGGART_LUA_SUITES git_missing)
# many open files: the limit is raised at start, and none left is an error, not a crash
list(APPEND BOGGART_LUA_SUITES open_files)
# BSWARM-83: agent_free_main on by default; handoff views, dispatch, plain callers cross; exemptions
list(APPEND BOGGART_LUA_SUITES agent_free_main)
list(APPEND BOGGART_LUA_SUITES bench_control_unix)
list(APPEND BOGGART_LUA_SUITES ctxgraph_fresh)
list(APPEND BOGGART_LUA_SUITES provider_claude_loader)
# BRAIN-37 / BSWARM-12: versioned packs; runs and skills pinned by revision
list(APPEND BOGGART_LUA_SUITES extensions)
# BTEST-31: the platform qualification record (scripts/qualify/)
list(APPEND BOGGART_LUA_SUITES qualify)
# BBONE-192: the step core natively, and built to WASM under the node host
list(APPEND BOGGART_LUA_SUITES stepcore wasm_core)
# BBONE-71: the Gestalt client is off unless GESTALT_URL is set
list(APPEND BOGGART_LUA_SUITES gestalt_optin)
# BBONE-71: the same, live: the built binary booted in an isolated home
list(APPEND BOGGART_LUA_SUITES gestalt_optin_live)
# BBONE-48: plan_new and tracker create consult an installed context provider
list(APPEND BOGGART_LUA_SUITES context_hook)
# BBONE-13: one versioned pack skill shared with worker threads by pin
list(APPEND BOGGART_LUA_SUITES pack_share)
# BBONE-76 / BTEAM-47: public docs match the code; removed plan docs stay removed
list(APPEND BOGGART_LUA_SUITES docs_truth)
# BMUX-114: bmux docs call no landed ticket remaining and state the real limits
list(APPEND BOGGART_LUA_SUITES bmux_docs)
# skillpack: skill packs exported from the skills table, signed per
# principal, capability manifest held at activation (BTEAM-18)
list(APPEND BOGGART_LUA_SUITES skillpack)
# packtrust: a pack signed by someone else runs held to its capability manifest
# until a person blesses it (BTEAM-19)
list(APPEND BOGGART_LUA_SUITES packtrust)
# packtrust_routes: the ways round it: functions in data files, signatures made
# for an agent, laundering by export, other paths and other bytes (BTEAM-19)
list(APPEND BOGGART_LUA_SUITES packtrust_routes)
# domainpack_share: signed domain-packs through moot between two principals
# (BCALL-4)
list(APPEND BOGGART_LUA_SUITES domainpack_share)
foreach(suite IN LISTS BOGGART_LUA_SUITES)
  set(_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/${suite})
  if(WIN32)
    set(_home_env HOME=${_home} USERPROFILE=${_home}
                  LOCALAPPDATA=${_home}/AppData/Local)
  else()
    set(_home_env HOME=${_home})
  endif()
  # The terminal palettes adapt to a light background (lua/termtheme.lua);
  # suites that pin colours must not depend on the terminal running ctest.
  add_test(NAME ${suite}
    COMMAND ${CMAKE_COMMAND} -E env --unset=COLORFGBG --unset=BOGGART_BACKGROUND ${_home_env}
      $<TARGET_FILE:boggart> --eval tests/${suite}.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
endforeach()

# test_registration: every tests/*.lua is a suite or a listed helper, and the
# Lua suites carry LABELS and SKIP_RETURN_CODE 77 (BTEST-3). It reads this build
# tree with ctest --show-only and configures a scratch project in testtmp/.
set(_treg_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/test_registration)
set(_treg_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/test_registration)
file(MAKE_DIRECTORY ${_treg_home} ${_treg_tmp})
if(WIN32)
  set(_treg_env HOME=${_treg_home} USERPROFILE=${_treg_home} LOCALAPPDATA=${_treg_home}/AppData/Local)
else()
  set(_treg_env HOME=${_treg_home})
endif()
add_test(NAME test_registration
  COMMAND ${CMAKE_COMMAND} -E env ${_treg_env}
    CMAKE_COMMAND=${CMAKE_COMMAND} CTEST_COMMAND=${CMAKE_CTEST_COMMAND}
    BOGGART_BUILD_DIR=${CMAKE_CURRENT_BINARY_DIR} BOGGART_TEST_TMP=${_treg_tmp}
    BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
    $<TARGET_FILE:boggart> --eval tests/test_registration.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(test_registration PROPERTIES TIMEOUT 180)

# testrun_env runs env/pwd/sh and exits 77 on Windows (BTEST-2).
set_tests_properties(testrun_env PROPERTIES SKIP_RETURN_CODE 77)

# gitws: lgit against a real throwaway repo (BMUX-129). Its own TMPDIR, so the
# "no temp index left behind" count is not disturbed by suites running in
# parallel, with git discovery capped there (the build tree sits inside a repo);
# skips (77) when git is not on PATH.
set(_gitws_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/gitws)
set(_gitws_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/gitws)
file(MAKE_DIRECTORY ${_gitws_home} ${_gitws_tmp})
if(WIN32)
  set(_gitws_env HOME=${_gitws_home} USERPROFILE=${_gitws_home}
                 LOCALAPPDATA=${_gitws_home}/AppData/Local TMP=${_gitws_tmp} TEMP=${_gitws_tmp})
else()
  set(_gitws_env HOME=${_gitws_home} TMPDIR=${_gitws_tmp})
endif()
add_test(NAME gitws
  COMMAND ${CMAKE_COMMAND} -E env ${_gitws_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_gitws_tmp}
    $<TARGET_FILE:boggart> --eval tests/gitws.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(gitws PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)

# gitwatch: branch/dirty/ahead/diff size kept current by file events, the
# workspace sidebar's git source (BMUX-44). Same isolation as gitws.
set(_gw_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/gitwatch)
set(_gw_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/gitwatch)
file(MAKE_DIRECTORY ${_gw_home} ${_gw_tmp})
if(WIN32)
  set(_gw_env HOME=${_gw_home} USERPROFILE=${_gw_home}
              LOCALAPPDATA=${_gw_home}/AppData/Local TMP=${_gw_tmp} TEMP=${_gw_tmp})
else()
  set(_gw_env HOME=${_gw_home} TMPDIR=${_gw_tmp})
endif()
add_test(NAME gitwatch
  COMMAND ${CMAKE_COMMAND} -E env ${_gw_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_gw_tmp}
    $<TARGET_FILE:boggart> --eval tests/gitwatch.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(gitwatch PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 600)

# gitplant: git run in a directory an agent can write starts none of the
# programs the repository's config, attributes or hooks name. As gitwatch.
add_test(NAME gitplant
  COMMAND ${CMAKE_COMMAND} -E env ${_gw_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_gw_tmp}
    $<TARGET_FILE:boggart> --eval tests/gitplant.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(gitplant PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 600)

# thread_worktree: managed threads (worktree + branch + row + turn-0 + project
# root) against a real throwaway repo (BMUX-138). Same isolation as gitws.
set(_twt_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/thread_worktree)
set(_twt_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/thread_worktree)
file(MAKE_DIRECTORY ${_twt_home} ${_twt_tmp})
if(WIN32)
  set(_twt_env HOME=${_twt_home} USERPROFILE=${_twt_home}
               LOCALAPPDATA=${_twt_home}/AppData/Local TMP=${_twt_tmp} TEMP=${_twt_tmp})
else()
  set(_twt_env HOME=${_twt_home} TMPDIR=${_twt_tmp})
endif()
add_test(NAME thread_worktree
  COMMAND ${CMAKE_COMMAND} -E env ${_twt_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_twt_tmp}
    $<TARGET_FILE:boggart> --eval tests/thread_worktree.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
# The thread suites' TIMEOUTs here and below are hang bounds. They spawn git
# hundreds of times, and under ctest -j beside an outside VM they ran 3-4x
# their quiet time with no hang, past 60/120/180 s caps (BTEST-40).
set_tests_properties(thread_worktree PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)

# thread_worktree_modes (BSWARM-89): copy-on-write clone, sparse and
# submodule checkouts of a thread's worktree. Same isolation as thread_worktree.
set(_twm_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/thread_worktree_modes)
set(_twm_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/thread_worktree_modes)
file(MAKE_DIRECTORY ${_twm_home} ${_twm_tmp})
if(WIN32)
  set(_twm_env HOME=${_twm_home} USERPROFILE=${_twm_home}
               LOCALAPPDATA=${_twm_home}/AppData/Local TMP=${_twm_tmp} TEMP=${_twm_tmp})
else()
  set(_twm_env HOME=${_twm_home} TMPDIR=${_twm_tmp})
endif()
add_test(NAME thread_worktree_modes
  COMMAND ${CMAKE_COMMAND} -E env ${_twm_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_twm_tmp}
    $<TARGET_FILE:boggart> --eval tests/thread_worktree_modes.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(thread_worktree_modes PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 300)

# worktree_race: agents that start at once in one repository, each with a
# worktree of its own. Same isolation as thread_worktree.
string(REPLACE thread_worktree_modes worktree_race _wrace_env "${_twm_env}")
file(MAKE_DIRECTORY ${CMAKE_CURRENT_BINARY_DIR}/testhome/worktree_race ${CMAKE_CURRENT_BINARY_DIR}/testtmp/worktree_race)
add_test(NAME worktree_race
  COMMAND ${CMAKE_COMMAND} -E env ${_wrace_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${CMAKE_CURRENT_BINARY_DIR}/testtmp/worktree_race
    $<TARGET_FILE:boggart> --eval tests/worktree_race.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(worktree_race PROPERTIES TIMEOUT 300)

# thread_remove (BMUX-139), thread_landed (BMUX-151), thread_bootstrap
# (BMUX-152): the ends of a managed thread's life, against throwaway repos
# with a bare origin (tests/thread_fixture.lua). thread_lifehard: the slice 2
# review follow-ups (BMUX-248..258): head moved, bound, revert lease, pre-revert
# archive, gh env, run-job child identity, plan accept, auto cleanup.
# thread_pr: a PR's status, checks, poll, failing-check prompt and merge guards
# against a fake gh (BMUX-46, BMUX-199, BMUX-201). integrate: thread branches
# merged in a scratch worktree, conflicts reported per branch, the guarded
# apply (BSWARM-22). thread_terminal: a server terminal per thread in its
# worktree, listed on the thread, closed when the thread ends (BMUX-203).
# thread_offloop: the thread routes that need git answer from a background
# actor (a deferred reply) while the loop keeps turning, with a deadline
# (BMUX-237). thread_multirepo: one thread, a worktree in each of several
# repositories; diff, commit, revert and removal per repository (BMUX-221).
if(NOT WIN32)
  foreach(_tlc thread_remove thread_landed thread_bootstrap thread_lifehard thread_pr integrate thread_terminal
      thread_offloop thread_multirepo)
    set(_tlc_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/${_tlc})
    set(_tlc_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/${_tlc})
    file(MAKE_DIRECTORY ${_tlc_home} ${_tlc_tmp})
    add_test(NAME ${_tlc}
      COMMAND ${CMAKE_COMMAND} -E env HOME=${_tlc_home} TMPDIR=${_tlc_tmp} GIT_CONFIG_NOSYSTEM=1
        GIT_CEILING_DIRECTORIES=${_tlc_tmp}
        $<TARGET_FILE:boggart> --eval tests/${_tlc}.lua
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(${_tlc} PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  endforeach()
endif()
# review_cmd: `boggart review <pr>` against a bare origin carrying
# refs/pull/7/head, a fake gh and a fixture model -- findings on added lines
# as line comments, one COMMENT review, nothing left behind (BTEAM-13).
if(NOT WIN32)
  set(_rc_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/review_cmd)
  set(_rc_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/review_cmd)
  file(MAKE_DIRECTORY ${_rc_home} ${_rc_tmp})
  add_test(NAME review_cmd
    COMMAND ${CMAKE_COMMAND} -E env HOME=${_rc_home} BOGGART_HOME=${_rc_home} TMPDIR=${_rc_tmp}
      GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES=${_rc_tmp} BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/review_cmd.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(review_cmd PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
endif()
# build_cmd: `boggart build <issue>` against a bare origin, a fake gh whose
# CI answers for the pushed head and a scripted agent -- issue to PR, a failed
# CI fixed without human input, every step journaled (BTEAM-14).
if(NOT WIN32)
  set(_bc_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/build_cmd)
  set(_bc_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/build_cmd)
  file(MAKE_DIRECTORY ${_bc_home} ${_bc_tmp})
  add_test(NAME build_cmd
    COMMAND ${CMAKE_COMMAND} -E env HOME=${_bc_home} BOGGART_HOME=${_bc_home} TMPDIR=${_bc_tmp}
      GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES=${_bc_tmp} BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/build_cmd.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(build_cmd PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
endif()

# runjob: a headless coding job on a managed thread -- worktree, agent child
# against a stand-in model, verify, collect, commit, cancel (lua/runjob.lua).
set(_rj_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/runjob)
file(MAKE_DIRECTORY ${_rj_home})
add_test(NAME runjob
  COMMAND ${CMAKE_COMMAND} -E env HOME=${_rj_home} GIT_CONFIG_NOSYSTEM=1
    BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
    $<TARGET_FILE:boggart> --eval tests/runjob.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(runjob PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 360)

# runjob trace context: the coding-run child's spans hang under the caller's
# span, against a stub collector (lua/otlp.lua, BBONE-96).
set(_rjt_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/runjob_trace)
file(MAKE_DIRECTORY ${_rjt_home})
add_test(NAME runjob_trace
  COMMAND ${CMAKE_COMMAND} -E env HOME=${_rjt_home} GIT_CONFIG_NOSYSTEM=1
    BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
    $<TARGET_FILE:boggart> --eval tests/runjob_trace.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(runjob_trace PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)

# runjob idempotency: a repeated idempotency_key / task_id is replayed or
# joined, never run twice (the e2e "e2e-1" case); retention (BBONE-29).
set(_rji_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/runjob_idempotent)
file(MAKE_DIRECTORY ${_rji_home})
add_test(NAME runjob_idempotent
  COMMAND ${CMAKE_COMMAND} -E env HOME=${_rji_home} GIT_CONFIG_NOSYSTEM=1
    BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
    $<TARGET_FILE:boggart> --eval tests/runjob_idempotent.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(runjob_idempotent PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 360)

# threadops: the thread loop (open, bind, diff, commit/push through perm with the
# default-branch guard, history, a job's session bound at turn start) against a
# real throwaway repo and a bare origin. Same isolation as thread_worktree.
set(_tops_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/threadops)
set(_tops_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/threadops)
file(MAKE_DIRECTORY ${_tops_home} ${_tops_tmp})
if(WIN32)
  set(_tops_env HOME=${_tops_home} USERPROFILE=${_tops_home}
                LOCALAPPDATA=${_tops_home}/AppData/Local TMP=${_tops_tmp} TEMP=${_tops_tmp})
else()
  set(_tops_env HOME=${_tops_home} TMPDIR=${_tops_tmp})
endif()
add_test(NAME threadops
  COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_tops_tmp}
    $<TARGET_FILE:boggart> --eval tests/threadops.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(threadops PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
# BMUX-141: revert turn N safely -- refused while running, over a hand edit
# (force) or a compaction (files_only); the REPL's /turns and /revert
add_test(NAME turn_revert
  COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_tops_tmp}
    $<TARGET_FILE:boggart> --eval tests/turn_revert.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(turn_revert PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 60)
# BMUX-205: fork a thread at turn N -- a new thread whose worktree is that
# turn's checkpoint and whose transcript is cut there; the source untouched
add_test(NAME thread_fork
  COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_tops_tmp}
    $<TARGET_FILE:boggart> --eval tests/thread_fork.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(thread_fork PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 300)
# BMUX-215: .boggart/project.json thread defaults over the user's, the
# perm_mode that only narrows, and `boggart config explain`
add_test(NAME project_settings
  COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_tops_tmp} BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
    $<TARGET_FILE:boggart> --eval tests/project_settings.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(project_settings PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 300)
# BMUX-140/BMUX-145: per-turn checkpoints (refs + thread_turns rows), exact
# turn diffs, revert of files and conversation together, and a store reopen.
add_test(NAME turn_checkpoint
  COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_tops_tmp}
    $<TARGET_FILE:boggart> --eval tests/turn_checkpoint.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(turn_checkpoint PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
# driving_docs: the routes, commands and links docs/driving.md and
# docs/threads.md name all exist (BMUX-180, BMUX-150)
add_test(NAME driving_docs
  COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/driving_docs
    BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
    $<TARGET_FILE:boggart> --eval tests/driving_docs.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(driving_docs PROPERTIES TIMEOUT 180)
# BPROJ-24/25: per-turn checkpoints for a plain session (turn:end hook) and
# the `history` tool over refs/boggart/, against a real throwaway repo.
add_test(NAME session_checkpoint
  COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_tops_tmp}
    $<TARGET_FILE:boggart> --eval tests/session_checkpoint.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(session_checkpoint PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 60)
# BPROJ-26: the git-free checkpoint backend (lua/snapshot.lua) in a folder
# with no repo, and the capability detection that picks it.
add_test(NAME snapshot_files
  COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_tops_tmp}
    $<TARGET_FILE:boggart> --eval tests/snapshot_files.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(snapshot_files PROPERTIES TIMEOUT 60)
# BMUX-153: a foreign agent's Stop hook in a thread's terminal is that
# thread's next turn checkpoint; its revert is files-only.
add_test(NAME foreign_checkpoint
  COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
    GIT_CEILING_DIRECTORIES=${_tops_tmp}
    $<TARGET_FILE:boggart> --eval tests/foreign_checkpoint.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(foreign_checkpoint PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 60)
# BMUX-185 over the real daemon: a queued prompt runs in the session it names,
# inside that session's thread worktree (serve on a unix socket, stand-in API).
if(NOT WIN32)
  add_test(NAME serve_threads
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_threads.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_threads PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 120)
  # The /threads contract (docs/serve-threads-api.md) over real HTTP: every
  # route, auth, traversal, one active turn, approvals, cancel, commit and push
  # to a bare origin, the protected-branch refusal, and a serve restart.
  add_test(NAME serve_threads_api
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_threads_api.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_threads_api PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # BMUX-194/195/197 over HTTP: a mode per thread (accept-edits, the project
  # default), plan mode and its accept, the agent's parked questions
  add_test(NAME serve_thread_modes
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_thread_modes.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_thread_modes PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # a thread's own sandbox over HTTP: its turns, the agents and threads they
  # make, a fork, a move and a restart are held to it
  add_test(NAME serve_thread_sandbox
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_thread_sandbox.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_thread_sandbox PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  # serve_sandbox_owner: a sandboxed command is not the owner of its serve, on TCP and on a socket
  add_test(NAME serve_sandbox_owner
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_sandbox_owner.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_sandbox_owner PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 300)
  # serve_testrun_sandbox: and what test_run starts in the serve's process for its turn
  add_test(NAME serve_testrun_sandbox
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_testrun_sandbox.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_testrun_sandbox PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  # goal_sandbox: the same for a goal run as tasks, its agents and its verify command
  add_test(NAME goal_sandbox
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/goal_sandbox.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(goal_sandbox PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  # BMUX-194 #6212: a repository's project.json perm_mode is capped at the
  # serve's mode and never owns a turn's mode (it narrows, never widens)
  add_test(NAME serve_thread_project_mode
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_thread_project_mode.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_thread_project_mode PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # BMUX-204/205 over HTTP: a model per thread on one serve (a stand-in API
  # records each request's model and wire), a switch to another wire with a
  # capped handoff summary and the full history kept, fork over HTTP and the CLI
  add_test(NAME serve_thread_model
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_thread_model.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_thread_model PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  # BMUX-140/BMUX-145 over HTTP: turns, exact turn diffs, revert refused while
  # a turn runs, a restart, revert of files and history together, resume
  add_test(NAME serve_threads_revert
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_threads_revert.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_threads_revert PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # review depth over HTTP and the CLI: show after a restart (BMUX-242),
  # reject a file or hunk (BMUX-160), review comments (BMUX-211), the diff off
  # the loop with a slow git (BMUX-130)
  add_test(NAME serve_threads_review
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_threads_review.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_threads_review PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  # BMUX-145/BMUX-140/BMUX-192/BMUX-237 over HTTP: create with a prompt, two
  # parallel threads, POST /prompt {cwd|thread}, a spawned child adds no
  # checkpoint row, the diff modes, DELETE dirty/discard dropping hidden refs
  # BMUX-210/214/219/220, BBENCH-29 over HTTP: GET /threads?q= and thread list
  # --q agree, prompt attachments stored under the thread, @thread and #N
  # references (fake gh), an image attachment on the wire, a trigger into a thread
  add_test(NAME threads_breadth
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/threads_breadth.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(threads_breadth PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 300)
  add_test(NAME threads_routes_write
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/threads_routes_write.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(threads_routes_write PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # BMUX-46/199/201 over HTTP: the PR poll, a slow gh, watch and fix, the CLI's
  # pr status/checks/merge, merge guards, merge then cleanup (fake gh)
  add_test(NAME thread_pr_routes
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/thread_pr_routes.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(thread_pr_routes PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  # BMUX-200/202/167 over HTTP and the CLI: a thread from an open PR (its head
  # branch, linked; a push updates it), from a GitHub issue (seeded prompt,
  # Fixes #N) and from a tracker ticket (branch <key>-<slug>, criteria in the
  # first prompt, task_key on the row); fake gh, bare origin, stand-in model
  # thread_from_*: threads from a PR, an issue, a ticket (BMUX-200/202/167);
  # serve_thread_children: child threads, the stop cascade, labelled child
  # asks, the await deadline, queued and steered follow-ups (BMUX-206/196);
  # spawn_worktree: spawn{worktree=true} children on their own branches (BMUX-148)
  # thread_resume: an interrupted thread resumed, dangling calls answered by
  # case, a corrupt session log falls back to the blob (BSWARM-41);
  # thread_resume_busy: a thread is resumed while another thread's turn runs;
  # serve_thread_place: each thread's prompt names its own repository;
  # serve_two_repos: and has that repository's project tools and their counts;
  # serve_drain: SIGTERM drains (503 draining, interrupted/shutdown, parked
  # approvals kept, resume_on_start) within 25 s (BSWARM-55);
  # waitpoint_reenter: a turn suspends its thread with wait_for; the answer,
  # given after a serve restart or expired while none ran, re-enters it (BSWARM-42)
  # serve_pair: one-time pairing links, scoped and revocable tokens (BMUX-217)
  # mcp_serve: `boggart mcp` over stdio (allow-list, both eras, pure stdout,
  # boggart_run/sessions/transcript) and serve's bearer-gated /mcp (BTEAM-57/58)
  # mcp_code_inbox: a gated call of a code-mode program on POST /mcp/code parks
  # in the approval inbox and the run goes on through wait (BBONE-173)
  # mcp_code_program: no event, record or log of a serve carries such a program
  # except redacted and cut, as the inbox shows it (BBONE-225)
  # openapi_spec: docs/openapi.json against the route table both ways, GET
  # /openapi.json, and sdk/python driving /prompt and /threads (BTEAM-83)
  # connect: `boggart connect` over a socket and TCP (BTEAM-21)
  # thread_move: a thread moved between two serves with two homes, commits,
  # edits and transcript in a hashed bundle; the source marked moved (BMUX-225)
  # service_cli: `boggart service` units, dry runs and the token file, against
  # stand-in launchctl/systemctl and a scratch HOME (BMUX-218)
  # spawn_foreign_backend: spawn{backend=claude|codex} through stand-in CLIs: argv,
  # permission mapping, deliverables, deadline and budget kills (BSWARM-14/38)
  # spawn_foreign_ask: in smart mode an edit-capable foreign spawn parks an
  # approval first; deny runs nothing, allow runs it with no allow list
  # spawn_foreign_where: such a child starts in the calling agent's own worktree
  # when its rules allow that and nothing else, and not outside it (BBONE-225)
  # usage_route: GET /usage and /usage over a seeded store and a live turn (BMUX-212)
  # thread_tool_output: a thread bash call streams tool:output and reports its exit code (BMUX-223)
  # thread_commands: project commands through the trust gate and perm, in a worktree terminal (BMUX-53)
  # thread_reuse_worktree: POST /threads {base} on the prefixed branch, and
  # {reuse_worktree_of} in another thread's worktree, 409 while it runs (BMUX-208)
  # tracker_routes: GET /tracker/projects, /tracker/tasks?project&status and
  # /tracker/tasks/:key with its criteria, read-only (BMUX-166); under the mcp
  # backend the same routes from the tracker server, 503 when it is down (BPROJ-17)
  # fleet_actions: Fleet diff, commit (Boggart-Agent trailer, perm gate, no
  # model call) and push run by the server in the agent's cwd; busy and
  # scoped-token refusals (BMUX-158)
  # serve_overlay_rules: $BOGGART_HOME/lua/permissions.lua applies at boot: its
  # git push and gh pr create denies are 403 forbidden over HTTP (BPROJ-21)
  # thread_held_prompt: a prompt behind an older stored one is run or kept,
  # and every client follows its own turn
  # serve_sessions: POST /prompt {session: "new"|id}, session_id on the reply and
  # the events, 404 and 400 up front (BMUX-177, BTEAM-63)
  # serve_token_log: a serve whose output is a log names its token file, never
  # the token (BBONE-222)
  # spawn_machine: spawn{placement={machine=}} runs the child on another serve;
  # asks come here, the work comes back as a branch, a stop reaches it (BBONE-221)
  # spawn_split: one goal in three parts, one here and one on each of two other
  # serves, merged and checked here; BOGGART_DRILL_MACHINES names real machines
  # goal_split: one goal as two tasks at once, each reviewed, merged on the goal's
  # branch and verified there; stop, retry and a serve restart (BSWARM-11)
  # goal_conflict: two tasks change one file: the merge is laid out for the next attempt
  # goal_bench: tools/goal_bench.lua, one agent against several on the same goal;
  # goal_station: a split goal with LLM Station absent, there, down and failing (BSWARM-17)
  # trigger_github: a signed webhook starts `boggart review` or `boggart build`;
  # who may set it, which deliveries, the ask, the bounds, a restart (BTEAM-16)
  # embedsource: vectors from a local server or a model file, indexed by a serve
  # in steps and across a restart (BBONE-133)
  # spawn_shared: a child with no worktree works in its parent's, also when the
  # parent is a worktree child itself, and when another thread takes a turn
  # build_workers: `boggart build --workers`: two agents at once, a review that sends
  # work back, a conflict, a verify that fails, one agent after all, what a worker may
  # not do, limits and a stop (BTEAM-14)
  foreach(_tfs thread_from_pr thread_from_issue thread_from_ticket serve_thread_children spawn_worktree spawn_shared
          thread_resume thread_resume_busy serve_thread_place serve_two_repos serve_drain waitpoint_reenter serve_pair mcp_serve mcp_code_inbox mcp_code_program openapi_spec connect thread_move service_cli spawn_foreign_backend
          spawn_foreign_ask spawn_foreign_where usage_route thread_tool_output thread_commands tracker_routes fleet_actions
          thread_reuse_worktree serve_overlay_rules serve_sessions thread_held_prompt
          serve_token_log spawn_machine spawn_split goal_split goal_conflict goal_bench goal_station trigger_github embedsource build_workers)
    add_test(NAME ${_tfs}
      COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
        BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
        $<TARGET_FILE:boggart> --eval tests/${_tfs}.lua
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(${_tfs} PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  endforeach()
  # mcp_config_import: MCP servers imported from ~/.claude.json and Claude
  # plugins, precedence, ${VAR}, sanitising, sse, exclude, import=off, down
  # servers within the deadline, named secrets (BPROJ-11, BMUX-224);
  # mcp_project_approval: a repository's .mcp.json behind a one-time approval,
  # nothing spawned before it, -p included; project.json switches a server
  # off for that project's turns (BPROJ-12, BMUX-224); skills_claude_discovery:
  # Claude Code skills from ~/.claude/skills, .claude/skills and plugins (BPROJ-19);
  # export_round_trip: `boggart export --role` writes SKILL.md, AGENTS.md and a
  # secret-free .mcp.json that import back (BTEAM-71); mcp_teams: a server
  # tagged for team A is not connected, offered or exported for a principal
  # only in team B (BTEAM-72). Each has its own HOME.
  foreach(_mcpi mcp_config_import mcp_project_approval skills_claude_discovery export_round_trip mcp_teams)
    add_test(NAME ${_mcpi}
      COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/${_mcpi}
        --unset=BOGGART_HOME --unset=CLAUDE_CONFIG_DIR GIT_CONFIG_NOSYSTEM=1
        BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
        $<TARGET_FILE:boggart> --eval tests/${_mcpi}.lua
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(${_mcpi} PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  endforeach()
  # a parked approval is bounded and never holds the serial serve queue
  add_test(NAME serve_threads_liveness
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_threads_liveness.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_threads_liveness PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 120)
  # one approval inbox over real HTTP: BOGGART_HEADLESS_POLICY=inbox parks a
  # serve job's and a thread turn's gated calls in GET /approvals, /events
  # carries approval:new/resolved, a parked ask survives a serve restart and
  # approving it creates the file, asks expire, -p exits 3 (BMUX-163/165,
  # BSWARM-43)
  add_test(NAME headless_inbox
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/headless_inbox.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(headless_inbox PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # several serves on one BOGGART_HOME: a live serve's parked ask is its own,
  # an orphan answered by two serves runs once (compare-and-set), a decision
  # recorded with no serve up is applied by the next (BSWARM-43, BMUX-163)
  add_test(NAME serve_two_inbox
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_two_inbox.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_two_inbox PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # the inbox's security and resume edges: "always" for write never widens
  # the workspace (a dangling link or '../' write still asks), an ask approved
  # after a restart resumes its turn, a queued replay survives a stop
  # (BMUX-240, BMUX-241, BMUX-235, BMUX-238)
  add_test(NAME serve_inbox_security
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_inbox_security.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_inbox_security PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  # the permission holes of slice 2 over HTTP: a thread's bash runs in its
  # worktree, bash "always" stays inside the workspace, "always" widens one
  # thread (also across a restart), an approved write re-resolves its target
  # (BMUX-243, BMUX-244, BMUX-246, BMUX-247)
  add_test(NAME serve_perm_holes
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_perm_holes.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_perm_holes PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 240)
  # serve ignores the persisted interactive mode; POST /permissions stays in
  # the process (BSWARM-29)
  add_test(NAME serve_perm_mode
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env}
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_perm_mode.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_perm_mode PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 60)
  # approval providers in a live serve (BBONE-66): a headless thread turn's
  # write is refused with no provider, runs with an approving extension, and a
  # refusing one's reason reaches the tool_result
  add_test(NAME serve_perm_provider
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/serve_perm_provider.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_perm_provider PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # `boggart thread` (BMUX-190): the CLI in-process, over a socket serve and
  # over a TCP serve found by its token file, with its exit codes
  add_test(NAME thread_cli
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/thread_cli.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(thread_cli PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 900)
  # `boggart thread` mode, plan/accept/reject, questions/answer (BMUX-194/195/197)
  add_test(NAME thread_cli_modes
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      $<TARGET_FILE:boggart> --eval tests/thread_cli_modes.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(thread_cli_modes PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # a serve that ran many agents has no more files open than one that ran a few
  add_test(NAME serve_open_files
    COMMAND python3 tests/serve_open_files.py $<TARGET_FILE:boggart>
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(serve_open_files PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 600)
  # `boggart acp` (BTEAM-59/60): an ACP client on a pipe -- initialize, two
  # sessions in two cwds, permission asks, a cancel, session/load replay,
  # session/list, models, and the t3code-order fixture
  add_test(NAME acp
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      python3 tests/acp_e2e.py
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(acp PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 300)
  # `boggart acp` sessions (BTEAM-79/80/81): resume, fork and delete; the
  # client's MCP servers, image and audio prompts, reads through the client's
  # file system, and choose questions answered by the client
  add_test(NAME acp_sessions
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
      python3 tests/acp_sessions_e2e.py
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(acp_sessions PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 300)
  # the VS Code extension (BTEAM-82, editors/vscode): a stand-in vscode
  # module, the real `boggart acp`: chat, diff before approval, allow/deny
  find_program(BOGGART_NODE node)
  if(BOGGART_NODE)
    add_test(NAME vscode_extension
      COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
        BOGGART_TEST_BIN=$<TARGET_FILE:boggart>
        ${BOGGART_NODE} editors/vscode/test/run.js
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(vscode_extension PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 300)
  endif()
  # acp prompt() in-process against a fake thread connection (BTEAM-66): the
  # thread-row poll and CANCEL_GRACE_S fallbacks, a parent swapped for a link
  # during a diff read, and the ask's forwarded hunk
  set(_ap_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/acp_prompt)
  set(_ap_tmp ${CMAKE_CURRENT_BINARY_DIR}/testtmp/acp_prompt)
  file(MAKE_DIRECTORY ${_ap_home} ${_ap_tmp})
  add_test(NAME acp_prompt
    COMMAND ${CMAKE_COMMAND} -E env HOME=${_ap_home} BOGGART_HOME=${_ap_home} TMPDIR=${_ap_tmp}
      $<TARGET_FILE:boggart> --eval tests/acp_prompt.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(acp_prompt PROPERTIES TIMEOUT 60)
  # the bmux thread client over serve --socket: diff, commit, PR through a
  # fake gh, protected-branch refusal, remove with discard (BMUX-158, BTEAM-54)
  add_test(NAME bmux_threads_client
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env} GIT_CONFIG_NOSYSTEM=1
      $<TARGET_FILE:boggart> --eval tests/bmux_threads_client.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(bmux_threads_client PROPERTIES TIMEOUT 300)
  # the Threads home in the bmux cTUI, driven through tmux send-keys and
  # capture-pane: thread, prompt (stand-in model), approve, diff, commit, push
  # to a bare origin, PR against a fake gh. Skips (77) without tmux.
  add_test(NAME bmux_threads_tmux
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env}
      sh tests/bmux_threads_tmux.sh $<TARGET_FILE:boggart>
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(bmux_threads_tmux PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # modes, plan and questions in the bmux threads home through tmux
  # (BMUX-194, BMUX-195, BMUX-197)
  add_test(NAME bmux_thread_modes_tmux
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env}
      sh tests/bmux_thread_modes_tmux.sh $<TARGET_FILE:boggart>
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(bmux_thread_modes_tmux PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # the approval inbox in the bmux cTUI through tmux: two pending asks from two
  # threads (one parked before a serve restart), a approves, r denies (BMUX-164)
  add_test(NAME bmux_inbox_tmux
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env}
      sh tests/bmux_inbox_tmux.sh $<TARGET_FILE:boggart>
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(bmux_inbox_tmux PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
  # review depth in the bmux threads home through tmux: D discards a hunk of
  # the diff, C comments on a line, S sends the comments (BMUX-160, BMUX-211)
  add_test(NAME bmux_review_tmux
    COMMAND ${CMAKE_COMMAND} -E env ${_tops_env}
      sh tests/bmux_review_tmux.sh $<TARGET_FILE:boggart>
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(bmux_review_tmux PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 180)
endif()

# bmux and terminal-server suites: tests/<name>.lua, run with
# BOGGART_HOME=testhome/<name> and a 20s default timeout. One name per line.
set(BOGGART_BMUX_SUITES)
list(APPEND BOGGART_BMUX_SUITES bmux_tree)
list(APPEND BOGGART_BMUX_SUITES bmux_local_probe)
list(APPEND BOGGART_BMUX_SUITES bmux_layout)
# bmux_browser_pane: the browser view kind, its address bar and the cTUI pane over a stand-in browser (BMUX-49)
list(APPEND BOGGART_BMUX_SUITES bmux_browser_pane)
list(APPEND BOGGART_BMUX_SUITES bmux_checkpoint)
list(APPEND BOGGART_BMUX_SUITES bmux_rehydrate)
list(APPEND BOGGART_BMUX_SUITES bmux_journal_native)
list(APPEND BOGGART_BMUX_SUITES bmux_journal)
list(APPEND BOGGART_BMUX_SUITES bmux_recovery)
list(APPEND BOGGART_BMUX_SUITES bmux_recovery_client)
list(APPEND BOGGART_BMUX_SUITES bmux_session_transfer)
list(APPEND BOGGART_BMUX_SUITES bmux_session_files)
# bmux_named_sessions: boggart bmux ls | rename | kill under the owner claim (BMUX-325)
list(APPEND BOGGART_BMUX_SUITES bmux_named_sessions)
list(APPEND BOGGART_BMUX_SUITES bmux_session_restart)
list(APPEND BOGGART_BMUX_SUITES bmux_layout_server)
list(APPEND BOGGART_BMUX_SUITES bmux_snapshot)
list(APPEND BOGGART_BMUX_SUITES bmux_layout_client)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui)
# bmux_ctui_history: find past the attached tail and clear scrollback in the real cTUI (BMUX-27)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_history)
# bmux_palette: command palette, keys.json rebinding and live reload (BMUX-53)
list(APPEND BOGGART_BMUX_SUITES bmux_palette)
# bmux_ctui_panes: copy mode/yank, rename, swap, resize, kill, remove, per-pane detach (BMUX-323/325)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_panes)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_rejoin)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_resize)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_sessions)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_fleet)
# BMUX-57: agent-teams mode, swarm rows with parent_id, splits on spawn, close cancels
list(APPEND BOGGART_BMUX_SUITES bmux_agent_team)
# BMUX-43..45: the workspace sidebar: one view model, the cTUI end to end
list(APPEND BOGGART_BMUX_SUITES bmux_workspace_view)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_sidebar)
# BMUX-43 P5 gate: 100 idle panes, sidebar open, serve and cTUI at 0% CPU
list(APPEND BOGGART_BMUX_SUITES bmux_idle_cpu)
# bmux_ctui_tracker: Ctrl-B K, the read-only tracker pane over GET /tracker (BMUX-166)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_tracker)
# bmux_ctui_follow: Ctrl-B F, a session shared by another serve read along
# with, live (BTEAM-32)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_follow)
# bmux_ctui_runs: Ctrl-B R, the live code-mode runs over GET /runs, and cancel (BBONE-174)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_runs)
# bmux_ctui_saved: Ctrl-B L, saved tools and publishing through the inbox (BBONE-180)
list(APPEND BOGGART_BMUX_SUITES bmux_ctui_saved)
# bmux_trace: the invocation log as a call tree, from Threads, inbox, Fleet and Runs (BBONE-181)
list(APPEND BOGGART_BMUX_SUITES bmux_trace)
# bmux_thread_followups: child threads nested under their parent and child-labelled
# asks in the inbox (BMUX-206); the queue/steer composer, Q, send now and remove (BMUX-196)
list(APPEND BOGGART_BMUX_SUITES bmux_thread_followups)
# bmux_thread_repos: the repository switcher and per-repository commit report (BMUX-221)
list(APPEND BOGGART_BMUX_SUITES bmux_thread_repos)
list(APPEND BOGGART_BMUX_SUITES bmux_threadview)
list(APPEND BOGGART_BMUX_SUITES bmux_server_agents)
# bmux_fleet_threads: Fleet launch in a worktree or thread, its lease and session,
# agent ids kept across a restart and the thread:<id> alias (BMUX-142/143)
list(APPEND BOGGART_BMUX_SUITES bmux_fleet_threads)
# bmux_fleet_sandbox: a Boggart agent launched with a sandbox runs its commands,
# and they are held to its folder.
list(APPEND BOGGART_BMUX_SUITES bmux_fleet_sandbox)
# fleet_attach_tui: a TUI started by hand in a server pane joins Fleet as an
# attached agent, takes a Fleet prompt, leaves within 2 s of exiting, and
# stays out with bmux.join off (BMUX-162)
list(APPEND BOGGART_BMUX_SUITES fleet_attach_tui)
# studio_fleet_attach: Studio's embedded agent view joins the server's Fleet
# over its control socket (no pane), takes Fleet prompts into its composer
# queue, approvals and interrupts, and leaves on detach (BMUX-162)
list(APPEND BOGGART_BMUX_SUITES studio_fleet_attach)
list(APPEND BOGGART_BMUX_SUITES bmux_server_ctl)
# bmux_ctl_terminal: ctl send-text/send-keys/read-screen/wait-for and completion (BMUX-38)
list(APPEND BOGGART_BMUX_SUITES bmux_ctl_terminal)
# bmux_ctl_layout: ctl layout/launch verbs and the no-GUI gate script (BMUX-37, BMUX-38 #1453)
list(APPEND BOGGART_BMUX_SUITES bmux_ctl_layout)
# ctl_fleet: prompt, interrupt, approve, stop and sessions on one command client per socket (BMUX-39)
list(APPEND BOGGART_BMUX_SUITES ctl_fleet)
# bmux_fleet_remove: ended agents leave Fleet for good, by route, ctl and key
list(APPEND BOGGART_BMUX_SUITES bmux_fleet_remove)
list(APPEND BOGGART_BMUX_SUITES bmux_scrollfind)
# bmux_prompt_marks: OSC 133 row marks in the grid, the wire row and Ctrl-B { } jumps (BMUX-27)
list(APPEND BOGGART_BMUX_SUITES bmux_prompt_marks)
list(APPEND BOGGART_BMUX_SUITES bmux_fleet_client)
list(APPEND BOGGART_BMUX_SUITES bmux_fleet_source)
# BMUX-337: a provider CLI started in a pane without the wrapper is listed
list(APPEND BOGGART_BMUX_SUITES bmux_fleet_discover)
# bmux_team_panes: the tmux an agent team's lead is given, over a real serve
list(APPEND BOGGART_BMUX_SUITES bmux_team_panes)
# mcp_pane: an MCP client in a server pane, its code-mode token and its end (BBONE-176)
list(APPEND BOGGART_BMUX_SUITES mcp_pane)
list(APPEND BOGGART_BMUX_SUITES agent_channel_watch)
list(APPEND BOGGART_BMUX_SUITES control_unix)
list(APPEND BOGGART_BMUX_SUITES control_perm_mode)
list(APPEND BOGGART_BMUX_SUITES approvals_inbox)
list(APPEND BOGGART_BMUX_SUITES perm_waitpoint)
list(APPEND BOGGART_BMUX_SUITES serve_kill_turn)
list(APPEND BOGGART_BMUX_SUITES manualfleet)
list(APPEND BOGGART_BMUX_SUITES terminal_environment)
list(APPEND BOGGART_BMUX_SUITES agenthooks)
# ctl_hooks_setup: persistent agent wrappers, idempotent and reversible (BMUX-47)
list(APPEND BOGGART_BMUX_SUITES ctl_hooks_setup)
list(APPEND BOGGART_BMUX_SUITES providerevents)
list(APPEND BOGGART_BMUX_SUITES provider_notify)
# bmux_notify: OS notification on a needs-you edge, debounced, silent while focused (BMUX-42)
list(APPEND BOGGART_BMUX_SUITES bmux_notify)
# webpush: subscriptions over HTTP, the push itself against a stand-in service
list(APPEND BOGGART_BMUX_SUITES webpush)
# inbox_link: bmux://inbox/<id> opens an ask and never answers it (BBONE-179)
list(APPEND BOGGART_BMUX_SUITES inbox_link)
# bmux_attention: one attention state per Fleet row, computed on the server (BMUX-41)
list(APPEND BOGGART_BMUX_SUITES bmux_attention)
list(APPEND BOGGART_BMUX_SUITES actionfocus)
list(APPEND BOGGART_BMUX_SUITES terminal_registry)
list(APPEND BOGGART_BMUX_SUITES terminal_server)
# terminal_history: find past the attached tail and clear scrollback (BMUX-27)
list(APPEND BOGGART_BMUX_SUITES terminal_history)
list(APPEND BOGGART_BMUX_SUITES terminal_attachments)
# terminal_signals: OSC title/bell/notification/clipboard leave a pane (BMUX-318/319/40)
list(APPEND BOGGART_BMUX_SUITES terminal_signals)
list(APPEND BOGGART_BMUX_SUITES terminal_watch)
list(APPEND BOGGART_BMUX_SUITES terminal_observers)
list(APPEND BOGGART_BMUX_SUITES serve_streams)
# control_ws: RFC 6455 WebSocket routes on the serve listener, TCP and UDS (BBONE-68)
list(APPEND BOGGART_BMUX_SUITES control_ws)
list(APPEND BOGGART_BMUX_SUITES terminal_push)
list(APPEND BOGGART_BMUX_SUITES terminal_transport)
list(APPEND BOGGART_BMUX_SUITES terminal_replica)
list(APPEND BOGGART_BMUX_SUITES terminal_client)
list(APPEND BOGGART_BMUX_SUITES terminal_input_events)
list(APPEND BOGGART_BMUX_SUITES terminal_attach_queue)
# terminal_pacer/terminal_flood: frame pacing under a flooded pane (BMUX-28)
list(APPEND BOGGART_BMUX_SUITES terminal_pacer)
list(APPEND BOGGART_BMUX_SUITES terminal_flood)
# terminal_burst: a stalled or slow viewer keeps its stream through a burst (BMUX-313)
list(APPEND BOGGART_BMUX_SUITES terminal_burst)
# bmux_fleet_sections: extensions add cTUI Fleet sections through a registry (BMUX-340)
list(APPEND BOGGART_BMUX_SUITES bmux_fleet_sections)
# bmux_fleet_git: the cTUI Fleet diff paints clean text; commit and push warn on
# a row that reports no turns (BMUX-308, BMUX-309)
list(APPEND BOGGART_BMUX_SUITES bmux_fleet_git)
foreach(suite IN LISTS BOGGART_BMUX_SUITES)
  add_test(NAME ${suite}
    COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/${suite}
      $<TARGET_FILE:boggart> --eval tests/${suite}.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(${suite} PROPERTIES TIMEOUT 60)
endforeach()
# Their in-suite deadlines allow for a loaded machine (ctest -j8 beside other
# work); these bounds sit above them (BTEST-33).
set_tests_properties(terminal_server PROPERTIES TIMEOUT 180)
set_tests_properties(control_unix PROPERTIES TIMEOUT 90)
set_tests_properties(terminal_history PROPERTIES TIMEOUT 60)
set_tests_properties(terminal_flood PROPERTIES TIMEOUT 60)
set_tests_properties(terminal_burst PROPERTIES TIMEOUT 60)
# Ran out twice at 120 s with the machine at load 200, every wait still inside
# its own 30 s deadline (BMUX-317).
set_tests_properties(bmux_thread_followups PROPERTIES TIMEOUT 300)
set_tests_properties(bmux_thread_repos PROPERTIES TIMEOUT 300)
set_tests_properties(bmux_prompt_marks PROPERTIES TIMEOUT 60)
add_test(NAME terminal_transport_shutdown
  COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/terminal_transport_shutdown
    $<TARGET_FILE:boggart> --eval tests/terminal_transport_shutdown.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(terminal_transport_shutdown PROPERTIES TIMEOUT 60)
add_test(NAME terminal_transport_workers
  COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/terminal_transport_workers
    $<TARGET_FILE:boggart> --eval tests/terminal_transport_workers.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(terminal_transport_workers PROPERTIES TIMEOUT 60)
add_test(NAME control_unix_burst
  COMMAND ${CMAKE_COMMAND} -E env BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/control_unix_burst
    $<TARGET_FILE:boggart> --eval tests/control_unix_burst.lua
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
set_tests_properties(control_unix_burst PROPERTIES TIMEOUT 60)
set_tests_properties(bmux_ctui bmux_ctui_sidebar bmux_idle_cpu bmux_ctui_history bmux_palette bmux_ctui_panes bmux_ctui_rejoin bmux_ctui_resize bmux_ctui_sessions bmux_ctui_fleet bmux_agent_team bmux_ctui_tracker bmux_session_restart bmux_session_transfer PROPERTIES TIMEOUT 60)
set_tests_properties(bmux_ctui_follow PROPERTIES TIMEOUT 170)
# its waits are 30 s hang bounds; 60 s was too short once a loaded machine
# stretched the whole run (BTEST-33)
set_tests_properties(bmux_ctui_fleet PROPERTIES TIMEOUT 120)
# the same for the sidebar's and the agent team's waits (BTEST-40)
set_tests_properties(bmux_ctui_sidebar bmux_agent_team PROPERTIES TIMEOUT 120)
set_tests_properties(bmux_browser_pane PROPERTIES TIMEOUT 300) # above its 60 s hang bounds
set_tests_properties(bmux_ctui_runs PROPERTIES TIMEOUT 300) # the same
set_tests_properties(bmux_ctui_saved PROPERTIES TIMEOUT 300) # and here
set_tests_properties(mcp_pane PROPERTIES TIMEOUT 300)
set_tests_properties(bmux_server_agents PROPERTIES TIMEOUT 60)
set_tests_properties(fleet_attach_tui PROPERTIES TIMEOUT 90)
set_tests_properties(studio_fleet_attach PROPERTIES TIMEOUT 60)
set_tests_properties(bmux_fleet_threads PROPERTIES TIMEOUT 90)
# BMUX-182: structured Fleet rows for foreign Claude Code / Codex (stand-in
# CLIs, the test's own HOME): prompt, interrupt, approve refused 409.
if(NOT WIN32)
  add_test(NAME bmux_fleet_foreign_structured
    COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/bmux_fleet_foreign_structured
      BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/bmux_fleet_foreign_structured/.boggart
      FOREIGN_STUB_LOG=${CMAKE_CURRENT_BINARY_DIR}/testhome/bmux_fleet_foreign_structured.stub.jsonl
      $<TARGET_FILE:boggart> --eval tests/bmux_fleet_foreign_structured.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(bmux_fleet_foreign_structured PROPERTIES TIMEOUT 90)
  # BMUX-334: a codex row over `codex app-server` (opt-in) answers Codex's
  # approval requests from Fleet; stand-in CLI, the test's own HOME
  add_test(NAME bmux_fleet_codex_appserver
    COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/bmux_fleet_codex_appserver
      BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/bmux_fleet_codex_appserver/.boggart
      BOGGART_CODEX_PROTOCOL=app-server
      BOGGART_CODEX_BIN=${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/foreign/codex
      FOREIGN_STUB_LOG=${CMAKE_CURRENT_BINARY_DIR}/testhome/bmux_fleet_codex_appserver.stub.jsonl
      $<TARGET_FILE:boggart> --eval tests/bmux_fleet_codex_appserver.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(bmux_fleet_codex_appserver PROPERTIES TIMEOUT 90)
  # BMUX-335: a server agent comes back after a restart with its id and resumes
  add_test(NAME bmux_fleet_resume
    COMMAND ${CMAKE_COMMAND} -E env HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/bmux_fleet_resume
      BOGGART_HOME=${CMAKE_CURRENT_BINARY_DIR}/testhome/bmux_fleet_resume/.boggart
      FOREIGN_STUB_LOG=${CMAKE_CURRENT_BINARY_DIR}/testhome/bmux_fleet_resume.stub.jsonl
      $<TARGET_FILE:boggart> --eval tests/bmux_fleet_resume.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(bmux_fleet_resume PROPERTIES TIMEOUT 90)
endif()
set_tests_properties(process_e2e process_bench_model PROPERTIES TIMEOUT 400)
set_tests_properties(bmux_server_ctl PROPERTIES TIMEOUT 180)
set_tests_properties(bmux_ctl_terminal PROPERTIES TIMEOUT 90)
set_tests_properties(bmux_ctl_layout PROPERTIES TIMEOUT 120)
set_tests_properties(bmux_team_panes PROPERTIES TIMEOUT 180)
set_tests_properties(ctl_fleet PROPERTIES TIMEOUT 300)
set_tests_properties(bmux_fleet_remove PROPERTIES TIMEOUT 300) # above its 60 s hang bounds

set(_pane_suites studio_ghostty_import studio_terminal_image studio_terminal_inline_images studio_terminal_prompts studio_terminal_select studio_title studio_paste_attach studio_mcp_servers studio_mcp_asks studio_library_actions studio_roles studio_packs studio_terminal_remote studio_terminal_attached studio_terminal_native studio_terminal_shutdown studio_terminal_render studio_terminal_clusters studio_grid_text studio_box_glyphs studio_terminal_ligatures studio_attention studio_text_blend studio_agent_clusters studio_color_emoji studio_grapheme_edit studio_composer_motion studio_dictation studio_talk studio_voice_settings studio_bmux studio_bmux_tree studio_bmux_layout studio_browser_pane studio_browser_real studio_bmux_sessions studio_server_agents studio_fleet_agents studio_agent_control studio_fleet_workers studio_manual_agents studio_agent_hooks studio_provider_events studio_fleet_keyboard studio_fleet_board)
set(_pane_suites_tail studio_bmux_sidebar studio_chooser studio_present_probe studio_transport_shutdown studio_project_scan studio_onboarding studio_chat_find studio_review_find studio_typing studio_thread_mru studio_thread_store studio_thread_popout
  studio_chat_images studio_composer_markdown studio_agent_panes studio_layout studio_worker_panes studio_service_url studio_story
  studio_tracker_mcp)
# Studio suites exist only when boggart-studio builds; some need UNIX, vim or
# htop/less/tmux too. Declared so the registration check accepts them anyway.
# Studio over the serve's threads (BSTUD-81/82/85, BMUX-160/211/167): each
# runs `boggart serve --socket`, the stand-in model and a scratch repo.
# studio_thread_followups: child threads under their parent, prompt/queue/steer,
# the Queue tab (edit, remove, send now) and Cancel (BMUX-206, BMUX-196)
# studio_thread_asks: the Asks tab, a thread's and its children's approvals (BMUX-206)
# studio_inbox: the cross-agent approval Inbox, two structured Claude Code
# stand-ins' asks and a local one (BMUX-164, BMUX-334)
# studio_bmux_resume: Resume on a joined server lists its sessions (BSTUD-84);
# studio_goals: the Goals tab moves a goal's shared selection by key and click,
# and follows a move made in bmux (BSWARM-15)
# studio_readalong: the Read along tab over another serve's share (BTEAM-32)
set(_thread_suites studio_threads studio_review studio_timeline studio_thread_from_ticket studio_thread_followups
  studio_thread_asks studio_inbox studio_goals studio_readalong studio_bmux_resume)
boggart_declare_lua_suites(${_pane_suites} ${_pane_suites_tail} studio_terminal_vim
  terminal_process_studio studio_default_extensions studio_terminal_apps studio_bmux_autostart ${_thread_suites})
if(TARGET boggart-studio)
  if(UNIX)
    set(_latency_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/studio_termbench_latency)
    add_test(NAME studio_termbench_latency
      COMMAND ${CMAKE_COMMAND} -E env HOME=${_latency_home}
        BOGGART_HOME=${_latency_home}/.boggart SHELL=/bin/sh SDL_VIDEODRIVER=dummy
        BMUX_BENCH_FIXTURE=$<TARGET_FILE:termbench_pty>
        BMUX_LATENCY_SAMPLES=3 BMUX_LATENCY_WARMUPS=2
        BMUX_LATENCY_REPORT=${CMAKE_CURRENT_BINARY_DIR}/termbench-latency-smoke.json
        BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tools/termbench/studio_latency.lua
        $<TARGET_FILE:boggart-studio> .
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(studio_termbench_latency PROPERTIES TIMEOUT 120)
    # The flood mode end to end (BMUX-28). A dummy display cannot decide the
    # gate, so this checks that a run measures and says so, never how fast.
    set(_flood_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/studio_termbench_flood)
    add_test(NAME studio_termbench_flood
      COMMAND ${CMAKE_COMMAND} -E env HOME=${_flood_home}
        BOGGART_HOME=${_flood_home}/.boggart SHELL=/bin/sh SDL_VIDEODRIVER=dummy
        BMUX_BENCH_FIXTURE=$<TARGET_FILE:termbench_pty>
        BMUX_LATENCY_SAMPLES=3 BMUX_LATENCY_WARMUPS=2 BMUX_LATENCY_FPS=120
        BMUX_LATENCY_FLOOD=1 BMUX_FLOOD_MIN_MS=200 BMUX_FLOOD_CAT_MB=1 BMUX_FLOOD_REQUIRE=invalid
        BMUX_LATENCY_REPORT=${CMAKE_CURRENT_BINARY_DIR}/termbench-flood-smoke.json
        BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tools/termbench/studio_latency.lua
        $<TARGET_FILE:boggart-studio> .
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(studio_termbench_flood PROPERTIES TIMEOUT 180)
  endif()
  set(_process_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/terminal_process_studio)
  add_test(NAME terminal_process_studio
    COMMAND ${CMAKE_COMMAND} -E env HOME=${_process_home} USERPROFILE=${_process_home}
      LOCALAPPDATA=${_process_home}/AppData/Local BOGGART_HOME=${_process_home}/.boggart
      SDL_VIDEODRIVER=dummy BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tests/terminal_process_studio.lua
      $<TARGET_FILE:boggart-studio> .
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(terminal_process_studio PROPERTIES TIMEOUT 120)
  set(_ext_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/studio_default_extensions)
  add_test(NAME studio_default_extensions
    COMMAND ${CMAKE_COMMAND} -E env HOME=${_ext_home} USERPROFILE=${_ext_home}
      LOCALAPPDATA=${_ext_home}/AppData/Local BOGGART_HOME=${_ext_home}/.boggart
      SDL_VIDEODRIVER=dummy "BUILD_EXTENSIONS=${_boggart_default_ext}"
      BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tests/studio_default_extensions.lua
      $<TARGET_FILE:boggart-studio> .
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(studio_default_extensions PROPERTIES TIMEOUT 60)
  if(UNIX AND EXISTS /usr/bin/vim)
    list(APPEND _pane_suites studio_terminal_vim)
  endif()
  list(APPEND _pane_suites ${_pane_suites_tail})
  foreach(_pane_suite IN LISTS _pane_suites)
    set(_pane_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/${_pane_suite})
    set(_pane_shell_env)
    if(_pane_suite STREQUAL "studio_bmux_sessions" OR _pane_suite STREQUAL "studio_bmux_layout" OR _pane_suite STREQUAL "studio_server_agents")
      list(APPEND _pane_shell_env SHELL=/bin/sh)
    endif()
    if(_pane_suite STREQUAL "studio_browser_real")
      list(APPEND _pane_shell_env BOGGART_SCALE=2) # two pixels a point, as on a Retina screen
    endif()
    if(_pane_suite STREQUAL "studio_color_emoji" OR _pane_suite STREQUAL "studio_terminal_image")
      list(APPEND _pane_shell_env BOGGART_STUDIO_FONTS=${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/fonts/NotoColorEmoji-subset.ttf)
    endif()
    if(_pane_suite STREQUAL "studio_bmux" OR _pane_suite STREQUAL "studio_fleet_agents" OR _pane_suite STREQUAL "studio_agent_control" OR _pane_suite STREQUAL "studio_fleet_workers" OR _pane_suite STREQUAL "studio_manual_agents" OR _pane_suite STREQUAL "studio_agent_hooks" OR _pane_suite STREQUAL "studio_provider_events" OR _pane_suite STREQUAL "studio_fleet_keyboard")
      # Test interactive input without inheriting a user's shell startup scripts.
      set(_pane_shell_env SHELL=/bin/sh)
    endif()
    add_test(NAME ${_pane_suite}
      COMMAND ${CMAKE_COMMAND} -E env HOME=${_pane_home} USERPROFILE=${_pane_home}
        LOCALAPPDATA=${_pane_home}/AppData/Local BOGGART_HOME=${_pane_home}/.boggart
        ${_pane_shell_env}
        SDL_VIDEODRIVER=dummy BMUX_RENDER_DIR=${_pane_home} BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tests/${_pane_suite}.lua
        $<TARGET_FILE:boggart-studio> .
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    # Most of these run in about a second, but each starts Studio, loads fonts
    # and writes screenshots: under ctest -j8 beside other builds that went
    # past a 15 s cap with no hang (studio_terminal_clusters in BTEST-33,
    # studio_terminal_image and studio_terminal_render in BTEST-38). The cap
    # only bounds a hang, so it is set for a loaded machine.
    # The agent and bmux suites start fresh scripts, which macOS can hold for
    # over 10 s before their first line when busy; each wait in them allows 45 s
    # (BTEST-40), so the cap leaves room for several.
    set_tests_properties(${_pane_suite} PROPERTIES TIMEOUT 180)
  endforeach()
  if(UNIX)
    find_program(BOGGART_TEST_PYTHON3 python3)
    if(BOGGART_TEST_PYTHON3)
      foreach(_thread_suite IN LISTS _thread_suites)
        set(_thread_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/${_thread_suite})
        add_test(NAME ${_thread_suite}
          COMMAND ${CMAKE_COMMAND} -E env HOME=${_thread_home} BOGGART_HOME=${_thread_home}/.boggart
            SHELL=/bin/sh SDL_VIDEODRIVER=dummy
            BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tests/${_thread_suite}.lua
            $<TARGET_FILE:boggart-studio> .
          WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
        set_tests_properties(${_thread_suite} PROPERTIES TIMEOUT 180)
      endforeach()
    endif()
    # studio_manual_agents with bmux_server=true (BMUX-179): the wrapper in a
    # pane owned by `boggart serve`, Studio joined to that server.
    set(_manual_server_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/studio_manual_agents_server)
    add_test(NAME studio_manual_agents_server
      COMMAND ${CMAKE_COMMAND} -E env HOME=${_manual_server_home} BOGGART_HOME=${_manual_server_home}/.boggart
        SHELL=/bin/sh SDL_VIDEODRIVER=dummy BMUX_MANUAL_SERVER=1
        BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tests/studio_manual_agents.lua
        $<TARGET_FILE:boggart-studio> .
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(studio_manual_agents_server PROPERTIES TIMEOUT 180)
    # Optional real-application compatibility gate. Keep ordinary builds
    # independent of these packages, but exercise their actual PTYs when the
    # TUI programs are installed on a developer or CI host.
    find_program(BMUX_TEST_HTOP htop)
    find_program(BMUX_TEST_LESS less)
    find_program(BMUX_TEST_TMUX tmux)
    find_program(BMUX_TEST_VIM vim)
    if(BMUX_TEST_HTOP AND BMUX_TEST_LESS AND BMUX_TEST_TMUX AND BMUX_TEST_VIM)
      set(_apps_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/studio_terminal_apps)
      file(MAKE_DIRECTORY ${_apps_home}/.boggart)
      add_test(NAME studio_terminal_apps
        COMMAND ${CMAKE_COMMAND} -E env HOME=${_apps_home} USERPROFILE=${_apps_home}
          BOGGART_HOME=${_apps_home}/.boggart BOGGART_AGENT_HOOKS=0 SHELL=/bin/sh
          SDL_VIDEODRIVER=dummy BMUX_TEST_HTOP=${BMUX_TEST_HTOP}
          BMUX_TEST_LESS=${BMUX_TEST_LESS} BMUX_TEST_TMUX=${BMUX_TEST_TMUX}
          BMUX_TEST_VIM=${BMUX_TEST_VIM}
          BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tests/studio_terminal_apps.lua
          $<TARGET_FILE:boggart-studio> .
        WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
      set_tests_properties(studio_terminal_apps PROPERTIES TIMEOUT 90)
    endif()
    # the script gives each run a home of its own with a short path
    set(_bmux_autostart_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/studio_bmux_autostart)
    add_test(NAME studio_bmux_autostart
      COMMAND ${CMAKE_COMMAND} -E env HOME=${_bmux_autostart_home}
        USERPROFILE=${_bmux_autostart_home} LOCALAPPDATA=${_bmux_autostart_home}/AppData/Local
        BOGGART_HOME=${_bmux_autostart_home}/data SHELL=/bin/sh SDL_VIDEODRIVER=dummy
        BOGGART_STUDIO_BIN=$<TARGET_FILE:boggart-studio>
        BOGGART_STUDIO_SCRIPT=${CMAKE_CURRENT_SOURCE_DIR}/tests/studio_bmux_autostart.lua
        BMUX_AUTOSTART_PROJECT=${CMAKE_CURRENT_SOURCE_DIR}
        sh tests/run_studio_bmux_autostart.sh
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
    set_tests_properties(studio_bmux_autostart PROPERTIES TIMEOUT 180)
  endif()
endif()

# termctl (B0 of the cTUI, docs/cli-plan.md): the dependency-free full-screen
# terminal layer. Compiled standalone and smoke-tested here so it stays
# build-verified and regression-guarded before the cTUI that consumes it exists.
# The smoke test degrades gracefully with no tty, so </dev/null it self-exits 0.
add_executable(termctl_smoke src/termctl.c src/termctl_test.c)
target_include_directories(termctl_smoke PRIVATE src ${VENDOR}/libuv/include)
target_link_libraries(termctl_smoke PRIVATE uv_a boggart_vt)
add_test(NAME termctl COMMAND sh -c "$<TARGET_FILE:termctl_smoke> </dev/null")

# BOG-6: the credential code under concurrency (8 threads reading headers while
# the file is rewritten). Run under BOGGART_SANITIZER=thread for the race check.
add_executable(auth_threads_test tests/c/auth_threads.c src/lauth.c src/lhash.c)
target_include_directories(auth_threads_test PRIVATE src ${VENDOR}/libuv/include ${VENDOR}/sqlite)
target_link_libraries(auth_threads_test PRIVATE uv_a sqlite_vendor lua_vendor)
if(NOT WIN32)
  target_link_libraries(auth_threads_test PRIVATE mbedcrypto)
endif()
if(APPLE)
  target_link_libraries(auth_threads_test PRIVATE "-framework Security" "-framework CoreFoundation")
endif()
add_test(NAME auth_threads COMMAND auth_threads_test)

# The RFC 8291 example, and the browser's side of a push for tests/webpush.lua.
add_executable(webpush_test tests/c/webpush.c src/lwebpush.c)
target_include_directories(webpush_test PRIVATE src ${VENDOR}/libuv/include)
target_link_libraries(webpush_test PRIVATE uv_a lua_vendor)
if(NOT WIN32)
  target_link_libraries(webpush_test PRIVATE mbedcrypto)
endif()
add_test(NAME webpush_crypto COMMAND webpush_test)

# BOG-8: always-on asserts trap at the call site with condition and file:line.
if(NOT WIN32)
  add_executable(assert_trap_test tests/c/assert_trap.c)
  target_include_directories(assert_trap_test PRIVATE src)
  target_link_libraries(assert_trap_test PRIVATE lua_vendor)
  add_test(NAME assert_trap COMMAND assert_trap_test)

  # BOG-9: a crash writes a report with C and Lua stacks, keeps the default action.
  add_executable(crash_handler_test tests/c/crash_handler.c src/bogcrash.c)
  target_include_directories(crash_handler_test PRIVATE src)
  target_link_libraries(crash_handler_test PRIVATE lua_vendor)
  add_test(NAME crash_handler COMMAND crash_handler_test)
  # The patches to the vendored Lua C library (liolib.c, lauxlib.c).
  add_executable(lua_patches_test tests/c/lua_patches.c)
  target_link_libraries(lua_patches_test PRIVATE lua_vendor)
  add_test(NAME lua_patches COMMAND lua_patches_test)
endif()

# Sanitizers on boggart's own code and the C tests (BOG-10); the vendored
# interpreter and JSON lib too, so a misuse inside them is attributed. Every
# *_test program is in it by its name: one that links an instrumented library
# without the flags does not link.
get_property(_san_targets DIRECTORY PROPERTY BUILDSYSTEM_TARGETS)
list(FILTER _san_targets INCLUDE REGEX "_test$")
boggart_apply_sanitizer(boggart_core boggart boggart-extra-test boggart-studio termctl_smoke lua_vendor cjson_vendor luv_lua boggart_vt boggart_pty freetype png_static zlibstatic boggart_unicode
                        ${_san_targets})
if(BOG_TSAN_LUA)
  target_compile_options(lua_vendor PRIVATE ${BOG_TSAN_LUA})
endif()
if(BOG_SAN_FLAGS)
  # two checks measure the program from outside, where the sanitizer shows
  foreach(_t browser_live linked_libs)
    if(TEST ${_t})
      set_property(TEST ${_t} APPEND PROPERTY ENVIRONMENT "BOGGART_TEST_SANITIZER=${BOGGART_SANITIZER}")
    endif()
  endforeach()
endif()

# Extra test directories (docs/extending.md, "Extra test directories").
# BOGGART_EXTRA_TESTS is a ;-separated list of directories outside the core
# suite lists. Each directory registers its <name>.lua files as Lua suites run
# exactly like the core ones: `boggart --eval <abs path>`, HOME=testhome/<name>,
# from the core source directory. An optional <dir>/suites.cmake appends the
# names to register to BOGGART_EXTRA_SUITE_NAMES (default: every <dir>/*.lua);
# a *.lua that is neither registered nor named in <dir>/HELPERS.txt fails configure;
# an optional <dir>/tests.cmake is included after registration to set
# properties (TIMEOUT, SKIP_RETURN_CODE, RUN_SERIAL, ...). Both see the
# directory as BOGGART_EXTRA_TEST_DIR. BOGGART_EXTRA_LUA_PATH is a ;-separated
# list of module directories that the extra suites find through LUA_PATH.
set(BOGGART_EXTRA_TESTS "" CACHE STRING
    "Directories of extra Lua test suites to register (;-separated)")
set(BOGGART_EXTRA_LUA_PATH "" CACHE STRING
    "Lua module directories prepended to package.path for the extra suites (;-separated)")
set(_extra_lua_env)
if(BOGGART_EXTRA_LUA_PATH)
  set(_extra_lua_path "")
  foreach(_dir IN LISTS BOGGART_EXTRA_LUA_PATH)
    get_filename_component(_dir "${_dir}" ABSOLUTE BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
    string(APPEND _extra_lua_path "${_dir}/?.lua$<SEMICOLON>${_dir}/?/init.lua$<SEMICOLON>")
  endforeach()
  # The trailing ";;" keeps Lua's default path after the extra directories.
  string(APPEND _extra_lua_path "$<SEMICOLON>")
  # Lua 5.5 reads LUA_PATH_5_5 ahead of LUA_PATH; set both so neither an
  # inherited versioned variable nor a future version bump hides the hook.
  set(_extra_lua_env "LUA_PATH_5_5=${_extra_lua_path}" "LUA_PATH=${_extra_lua_path}")
endif()
foreach(_extra_dir IN LISTS BOGGART_EXTRA_TESTS)
  get_filename_component(_extra_dir "${_extra_dir}" ABSOLUTE BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
  if(NOT IS_DIRECTORY "${_extra_dir}")
    message(FATAL_ERROR "BOGGART_EXTRA_TESTS: not a directory: ${_extra_dir}")
  endif()
  set(BOGGART_EXTRA_TEST_DIR "${_extra_dir}")
  set(BOGGART_EXTRA_SUITE_NAMES)
  include("${_extra_dir}/suites.cmake" OPTIONAL RESULT_VARIABLE _extra_listed)
  if(NOT _extra_listed)
    file(GLOB _extra_files CONFIGURE_DEPENDS "${_extra_dir}/*.lua")
    list(SORT _extra_files)
    boggart_read_helpers("${_extra_dir}/HELPERS.txt" _extra_helpers)
    foreach(_file IN LISTS _extra_files)
      get_filename_component(_base "${_file}" NAME)
      get_filename_component(_name "${_file}" NAME_WE)
      if(NOT _base IN_LIST _extra_helpers)
        list(APPEND BOGGART_EXTRA_SUITE_NAMES ${_name})
      endif()
    endforeach()
  endif()
  foreach(suite IN LISTS BOGGART_EXTRA_SUITE_NAMES)
    set(_file "${_extra_dir}/${suite}.lua")
    if(NOT EXISTS "${_file}")
      message(FATAL_ERROR "BOGGART_EXTRA_TESTS: ${_extra_dir} lists ${suite} but ${_file} does not exist")
    endif()
    if(TEST ${suite})
      message(FATAL_ERROR "BOGGART_EXTRA_TESTS: suite ${suite} in ${_extra_dir} clashes with an existing test")
    endif()
    set(_home ${CMAKE_CURRENT_BINARY_DIR}/testhome/${suite})
    if(WIN32)
      set(_home_env HOME=${_home} USERPROFILE=${_home}
                    LOCALAPPDATA=${_home}/AppData/Local)
    else()
      set(_home_env HOME=${_home})
    endif()
    add_test(NAME ${suite}
      COMMAND ${CMAKE_COMMAND} -E env ${_home_env} ${_extra_lua_env}
        $<TARGET_FILE:boggart> --eval ${_file}
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  endforeach()
  include("${_extra_dir}/tests.cmake" OPTIONAL)
  boggart_check_extra_suites("${_extra_dir}")
endforeach()
unset(BOGGART_EXTRA_TEST_DIR)
unset(BOGGART_EXTRA_SUITE_NAMES)

# The demos' negative controls: one file, one entry a case.
boggart_declare_lua_suites(testrun_controls)
foreach(_case empty_dir no_ctest_tests no_api_key zero_failed makefile long_suite)
  set(_name testrun_control_${_case})
  add_test(NAME ${_name} COMMAND $<TARGET_FILE:boggart> --eval tests/testrun_controls.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(${_name} PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 300 LABELS "quick;gate"
    ENVIRONMENT "TESTRUN_CONTROL=${_case};BOGGART_TEST_CMAKE=${CMAKE_COMMAND}")
  _boggart_isolate_home(${_name} ${CMAKE_CURRENT_BINARY_DIR}/testhome/${_name})
endforeach()
set_tests_properties(testrun_control_long_suite PROPERTIES LABELS slow TIMEOUT 400)

# ---- Lua test registration (BTEST-3) ----------------------------------------
# Fails configure when a tests/*.lua is neither registered nor listed in
# tests/HELPERS.txt, and labels every Lua suite: quick;gate by default, gate
# alone for slow ones, live for probes that need a network, a key or an
# installed program (`ctest -L quick` stays hermetic). Exit 77 = Skipped.
# Never run a bare `ctest -L <label>` as a gate: no match exits 0.
# leftovers: a run leaves no process and no temporary file behind; every test
# is given the fixture and a TMPDIR of its own at the end of this file.
if(UNIX)
  foreach(_t leftovers_begin leftovers)
    add_test(NAME ${_t} COMMAND $<TARGET_FILE:boggart> --eval tests/leftovers.lua
      WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
  endforeach()
  # leftovers_check: the same file on a root of its own, with a process and a file left on purpose
  add_test(NAME leftovers_check COMMAND $<TARGET_FILE:boggart> --eval tests/leftovers_check.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
else()
  boggart_declare_lua_suites(leftovers leftovers_check)
endif()
boggart_finish_lua_suites(
  TESTS_DIR ${CMAKE_CURRENT_SOURCE_DIR}/tests
  HELPERS ${CMAKE_CURRENT_SOURCE_DIR}/tests/HELPERS.txt
  HOMES ${CMAKE_CURRENT_BINARY_DIR}/testhome
  LIVE provider_claude_loader testrun_adapter_pytest testrun_adapter_go
  GATE bench_control_unix proc stream_timeouts retry_after
  SLOW testrun_exec_slow mcp_call_deadline conformance_esctest conformance_vttest
  FRESH control
  # what fails when the run itself is in a sandbox. To find them again (measured on macOS):
  # BOGGART_SANDBOX=workspace-write BOGGART_SANDBOX_NETWORK=loopback ./boggart test --profile quick
  HOST bmux_ctui_follow bmux_fleet_sandbox bmux_idle_cpu bmux_server_agents build_cmd build_workers control git_login goal_split
    goal_bench goal_conflict goal_station headless headless_inbox leftovers_check mcp mcp_pane mcp_project_approval no_color perm_hardening prompt
    runjob serve_drain serve_pair serve_perm_holes session_status spawn_machine spawn_split ssh_route
    studio_readalong swarm_alone thread_bootstrap thread_resume thread_tool_output tracker_routes trigger_github)
# testrun_exec_slow waits out a real 60 s timeout and a 125 s suite (BTEST-5).
set_tests_properties(testrun_exec_slow PROPERTIES TIMEOUT 400)
# Hundreds of esctest cases, each a dozen round trips; above the suites' own hang limits.
set_tests_properties(conformance_esctest conformance_vttest PROPERTIES TIMEOUT 7200)
set(BOGGART_CONFORMANCE_DIR "" CACHE PATH "Pinned esctest and vttest checkouts (tools/conformance/fetch.sh)")
if(BOGGART_CONFORMANCE_DIR)
  set_property(TEST conformance_esctest conformance_vttest APPEND PROPERTY
    ENVIRONMENT "BOGGART_CONFORMANCE_DIR=${BOGGART_CONFORMANCE_DIR}")
endif()
# The ctest adapter runs this build's own cmake and ctest on fixture projects;
# the pytest one exits 77 when pytest is not installed (BTEST-6).
# APPEND, not set: boggart_finish_lua_suites already put the isolated HOME there.
set_property(TEST testrun_adapter_ctest APPEND PROPERTY
  ENVIRONMENT "BOGGART_TEST_CTEST=${CMAKE_CTEST_COMMAND}" "BOGGART_TEST_CMAKE=${CMAKE_COMMAND}")
set_tests_properties(testrun_adapter_ctest PROPERTIES TIMEOUT 300)
# wasm_core exits 77 when there is no WASM core or no node (BBONE-192).
find_program(BOGGART_TEST_NODE NAMES node nodejs)
set_property(TEST wasm_core APPEND PROPERTY ENVIRONMENT
  "BOGGART_WASM_CORE=${BOGGART_WASM_CORE}" "BOGGART_TEST_NODE=${BOGGART_TEST_NODE}")
# webpush opens what it is sent with the browser's side of the C test.
set_property(TEST webpush APPEND PROPERTY ENVIRONMENT "BOGGART_WEBPUSH_TOOL=$<TARGET_FILE:webpush_test>")
# testrun_infer runs `boggart test` on a clean CMake fixture with this build's cmake (BTEST-9).
set_property(TEST testrun_infer testrun_demo_c APPEND PROPERTY ENVIRONMENT "BOGGART_TEST_CMAKE=${CMAKE_COMMAND}")
set_tests_properties(testrun_infer testrun_demo_c PROPERTIES TIMEOUT 300)
find_program(BOGGART_TEST_PYTHON3 NAMES python3)
set(_pytest_path "")
if(BOGGART_TEST_PYTHON3)
  execute_process(
    COMMAND ${BOGGART_TEST_PYTHON3} -c "import os, pytest; print(os.path.dirname(os.path.dirname(pytest.__file__)))"
    OUTPUT_VARIABLE _pytest_path OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET RESULT_VARIABLE _pytest_rc)
  if(NOT _pytest_rc EQUAL 0)
    set(_pytest_path "")
  endif()
  set_tests_properties(testrun_adapter_pytest PROPERTIES
    ENVIRONMENT "BOGGART_TEST_PYTHON=${BOGGART_TEST_PYTHON3};BOGGART_TEST_PYTEST_PATH=${_pytest_path}")
endif()
set_tests_properties(testrun_adapter_pytest PROPERTIES TIMEOUT 300)
# The go adapter runs a real go test on tests/fixtures/testrun/go_project; it
# exits 77 when no go is installed (BTEST-15).
find_program(BOGGART_TEST_GO_BIN NAMES go)
if(BOGGART_TEST_GO_BIN)
  set_property(TEST testrun_adapter_go APPEND PROPERTY ENVIRONMENT "BOGGART_TEST_GO=${BOGGART_TEST_GO_BIN}")
endif()
set_tests_properties(testrun_adapter_go PROPERTIES TIMEOUT 300)
# No test pops a real OS notification on the machine running it (BMUX-42,
# lua/notifier.lua); tests that check notifications inject their own sink.
# Last in the file, so it reaches every test added above.
get_property(_boggart_all_tests DIRECTORY PROPERTY TESTS)
if(_boggart_all_tests)
  set_property(TEST ${_boggart_all_tests} APPEND PROPERTY ENVIRONMENT "BOGGART_NOTIFY=off")
  # serve writes its token only to a terminal (BBONE-222); suites read it from
  # the output they captured. serve_token_log turns this off again.
  set_property(TEST ${_boggart_all_tests} APPEND PROPERTY ENVIRONMENT "BOGGART_SERVE_PRINT_TOKEN=1")
endif()
# The Lua suites got their labels above. A test of any other kind (a C test, a
# script, the shipped program run on a fixture) is quick, or in `gate` only when
# it takes seconds; without a label neither `-L gate` nor `boggart test` runs it.
set(_gate_only termbench_baseline termbench_system termbench_attach_burst acp acp_sessions vscode_extension
  bmux_threads_tmux bmux_thread_modes_tmux bmux_inbox_tmux bmux_review_tmux
  studio_termbench_latency studio_termbench_flood studio_manual_agents_server)
foreach(_t IN LISTS _boggart_all_tests)
  get_test_property(${_t} LABELS _labels)
  if(_labels)
  elseif(_t IN_LIST _gate_only)
    set_tests_properties(${_t} PROPERTIES LABELS gate)
  else()
    set_tests_properties(${_t} PROPERTIES LABELS "quick;gate")
  endif()
endforeach()
# `threads` as well: the suites whose code hands work between threads, agents
# above all. The thread sanitizer runs these (docs/perf-hardening-plan.md). By
# name, so a new one is in it without being listed.
foreach(_t IN LISTS _boggart_all_tests)
  get_test_property(${_t} LABELS _labels)
  if("quick" IN_LIST _labels OR _t STREQUAL "proc")
    if(_t MATCHES "worker|swarm|spawn|agent|goal|offloop|actor|steer|^team|_kill|kill_|race|async|_pool|watch|^bus|^proc$|jwriter|sys_work|http|^json_c$|^auth_|looplag|stream_idle|serve_open_files")
      set_property(TEST ${_t} APPEND PROPERTY LABELS threads)
    endif()
  endif()
endforeach()
# A ctest TIMEOUT only ends a hang; what a suite measures it checks itself. On a
# loaded machine suites reached 50 to 100% of caps set for an idle one
# (gitwatch 120 of 120 s, thread_lifehard 161 of 180, terminal_client 16 of 20:
# BTEST-40), so no cap is below five minutes.
foreach(_t IN LISTS _boggart_all_tests)
  get_test_property(${_t} TIMEOUT _cap)
  if(_cap AND _cap LESS 300)
    set_tests_properties(${_t} PROPERTIES TIMEOUT 300)
  endif()
endforeach()
# It waits up to 120 s for each of its slow passes; 300 s ended a run that was
# still moving at load 100.
if(TEST thread_lifehard)
  set_tests_properties(thread_lifehard PROPERTIES TIMEOUT 600)
endif()
# It slows every git call on purpose: 94 s on a loaded Mac, and past 300 s in a
# translated x86-64 container beside other work.
if(TEST thread_offloop)
  set_tests_properties(thread_offloop PROPERTIES TIMEOUT 900)
endif()
# A TMPDIR per test, /tmp/bt-<build>/<test>: short enough for a Unix socket
# however long the one ctest was started with, and removed with everything in it
# by the leftovers test (tests/leftovers.lua) after the last test of a run.
if(UNIX)
  string(MD5 _lo_id "${CMAKE_CURRENT_BINARY_DIR}")
  string(SUBSTRING "${_lo_id}" 0 8 _lo_id)
  set(_lo_root /tmp/bt-${_lo_id})
  list(REMOVE_ITEM _boggart_all_tests leftovers_begin leftovers)
  # BOGGART_TEST_SHORT_TMP is a second one, /tmp/bt-<build>/<number>, for the
  # sockets of a serve deep below it (tests/scratch_guard.lua).
  set(_lo_dirs "")
  set(_lo_n 0)
  foreach(_t IN LISTS _boggart_all_tests)
    math(EXPR _lo_n "${_lo_n} + 1")
    set_property(TEST ${_t} APPEND PROPERTY ENVIRONMENT "TMPDIR=${_lo_root}/${_t}"
      "BOGGART_TEST_SHORT_TMP=${_lo_root}/${_lo_n}")
    list(APPEND _lo_dirs ${_t} ${_lo_n})
  endforeach()
  set_property(TEST ${_boggart_all_tests} APPEND PROPERTY FIXTURES_REQUIRED leftovers)
  list(JOIN _lo_dirs "\n" _lo_names)
  file(WRITE ${CMAKE_CURRENT_BINARY_DIR}/leftovers.names "${_lo_names}\n")
  set_property(TEST leftovers_begin leftovers APPEND PROPERTY ENVIRONMENT
    "BOGGART_LEFTOVERS_ROOT=${_lo_root}" "BOGGART_LEFTOVERS_NAMES=${CMAKE_CURRENT_BINARY_DIR}/leftovers.names"
    "BOGGART_LEFTOVERS_BIN=$<TARGET_FILE:boggart>" "BOGGART_LEFTOVERS_TESTTMP=${CMAKE_CURRENT_BINARY_DIR}/testtmp")
  set_property(TEST leftovers_begin APPEND PROPERTY ENVIRONMENT BOGGART_LEFTOVERS=begin)
  _boggart_isolate_home(leftovers_begin ${CMAKE_CURRENT_BINARY_DIR}/testhome/leftovers)
  set_tests_properties(leftovers_begin PROPERTIES FIXTURES_SETUP leftovers LABELS "quick;gate")
  set_tests_properties(leftovers PROPERTIES FIXTURES_CLEANUP leftovers)
endif()
