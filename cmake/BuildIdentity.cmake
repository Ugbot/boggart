# BuildIdentity.cmake -- which build this is, baked in at configure time
# (BMUX-169, docs/extending.md "Build identity").
#
# Writes ${CMAKE_CURRENT_BINARY_DIR}/boggart-build.h, which src/version.h
# includes. The CLI and the Studio both print BOGGART_VERSION from it, so
# `boggart --version` and `boggart-studio --version` cannot disagree.
#
# Cache variables (all optional):
#   BOGGART_BUILD_COMMIT   the core commit (full SHA). Default: HEAD of the
#                          source tree when the source directory is the top of
#                          its own git work tree, else empty (a tarball or an
#                          exported tree: pass it explicitly).
#   BOGGART_BUILD_DIRTY    ON/OFF: tracked files differ from that commit.
#                          Default: computed from git alongside the commit.
#   BOGGART_VERSION_SUFFIX appended to the base version. Default:
#                          +<commit7>[-dirty] when the commit is known, else
#                          nothing. A packager that assembles a build from
#                          several trees passes its own (e.g. +<a7>.<b7>).
#
# The values are read when CMake configures. A commit re-runs the configure
# (HEAD and the ref it names are configure dependencies), so the SHA follows
# the checkout; the dirty flag is only as fresh as the last configure.
set(BOGGART_BUILD_COMMIT "" CACHE STRING "Core commit baked into --version (default: git HEAD)")
set(BOGGART_BUILD_DIRTY "" CACHE STRING "ON when the core tree differs from BOGGART_BUILD_COMMIT (default: from git)")
set(BOGGART_VERSION_SUFFIX "" CACHE STRING "Suffix appended to the version (default: +<commit7>[-dirty])")

set(_bi_commit "${BOGGART_BUILD_COMMIT}")
set(_bi_dirty "${BOGGART_BUILD_DIRTY}")

if(_bi_commit STREQUAL "")
  find_package(Git QUIET)
  if(GIT_FOUND)
    # Only this tree's own repository counts: an exported core inside some
    # other checkout (a packager's build directory) must not report the
    # packager's commit as the core's.
    execute_process(COMMAND "${GIT_EXECUTABLE}" rev-parse --show-toplevel
      WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
      OUTPUT_VARIABLE _bi_top OUTPUT_STRIP_TRAILING_WHITESPACE
      RESULT_VARIABLE _bi_rc ERROR_QUIET)
    if(_bi_rc EQUAL 0)
      file(REAL_PATH "${_bi_top}" _bi_top)
      file(REAL_PATH "${CMAKE_CURRENT_SOURCE_DIR}" _bi_src)
    endif()
    if(_bi_rc EQUAL 0 AND _bi_top STREQUAL _bi_src)
      execute_process(COMMAND "${GIT_EXECUTABLE}" rev-parse HEAD
        WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
        OUTPUT_VARIABLE _bi_commit OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
      if(_bi_dirty STREQUAL "")
        execute_process(COMMAND "${GIT_EXECUTABLE}" status --porcelain --untracked-files=no
          WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
          OUTPUT_VARIABLE _bi_status OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
        if(_bi_status STREQUAL "")
          set(_bi_dirty OFF)
        else()
          set(_bi_dirty ON)
        endif()
      endif()
      # Re-configure when HEAD moves (a commit, a checkout).
      execute_process(COMMAND "${GIT_EXECUTABLE}" rev-parse --absolute-git-dir
        WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
        OUTPUT_VARIABLE _bi_gitdir OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
      execute_process(COMMAND "${GIT_EXECUTABLE}" symbolic-ref -q HEAD
        WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
        OUTPUT_VARIABLE _bi_ref OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
      foreach(_bi_dep "${_bi_gitdir}/HEAD" "${_bi_gitdir}/${_bi_ref}" "${_bi_gitdir}/packed-refs")
        if(EXISTS "${_bi_dep}" AND NOT IS_DIRECTORY "${_bi_dep}")
          set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_bi_dep}")
        endif()
      endforeach()
    endif()
  endif()
endif()

if(_bi_dirty)
  set(_bi_dirty_c 1)
else()
  set(_bi_dirty_c 0)
endif()

set(_bi_suffix "${BOGGART_VERSION_SUFFIX}")
if(_bi_suffix STREQUAL "" AND NOT _bi_commit STREQUAL "")
  string(SUBSTRING "${_bi_commit}" 0 7 _bi_short)
  set(_bi_suffix "+${_bi_short}")
  if(_bi_dirty)
    string(APPEND _bi_suffix "-dirty")
  endif()
endif()

# The store schema this build reads and writes, so `--version --json` can
# report it without booting the Lua harness (lua/store.lua is the source).
file(STRINGS "${CMAKE_CURRENT_SOURCE_DIR}/lua/store.lua" _bi_schema_line
  REGEX "^M\\.SCHEMA_VERSION *= *[0-9]+" LIMIT_COUNT 1)
string(REGEX MATCH "[0-9]+" _bi_schema "${_bi_schema_line}")
if(_bi_schema STREQUAL "")
  message(FATAL_ERROR "BuildIdentity: no 'M.SCHEMA_VERSION = <n>' line in lua/store.lua")
endif()
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/lua/store.lua")

foreach(_bi_v _bi_commit _bi_suffix)
  if("${${_bi_v}}" MATCHES "[\"\\\\]")
    message(FATAL_ERROR "BuildIdentity: ${_bi_v} contains a quote or backslash: ${${_bi_v}}")
  endif()
endforeach()

set(BOGGART_BUILD_IDENTITY_COMMIT "${_bi_commit}")
set(BOGGART_BUILD_IDENTITY_SUFFIX "${_bi_suffix}")
set(BOGGART_BUILD_IDENTITY_DIRTY ${_bi_dirty_c})
set(BOGGART_BUILD_IDENTITY_SCHEMA ${_bi_schema})
# file(CONFIGURE) rewrites the header only when its content changes, so an
# unchanged identity does not rebuild the front ends.
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/boggart-build.h" CONTENT
"/* Generated by cmake/BuildIdentity.cmake; do not edit. */
#ifndef BOGGART_BUILD_H
#define BOGGART_BUILD_H
#define BOGGART_VERSION_SUFFIX \"@BOGGART_BUILD_IDENTITY_SUFFIX@\"
#define BOGGART_BUILD_COMMIT \"@BOGGART_BUILD_IDENTITY_COMMIT@\"
#define BOGGART_BUILD_DIRTY @BOGGART_BUILD_IDENTITY_DIRTY@
#define BOGGART_SCHEMA_VERSION @BOGGART_BUILD_IDENTITY_SCHEMA@
#endif
" @ONLY)
message(STATUS "boggart build identity: ${_bi_suffix} (commit '${_bi_commit}', dirty ${_bi_dirty_c}, schema ${_bi_schema})")
