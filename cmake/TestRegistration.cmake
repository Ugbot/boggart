# TestRegistration.cmake -- every Lua file in the tests directory is either a
# registered ctest suite or a named helper, and every Lua suite carries LABELS
# and SKIP_RETURN_CODE 77 (BTEST-3, docs/testrun.md "Registering Lua suites").
#
# A test file that nothing runs is a test that cannot fail. This check makes
# configure fail on one, naming the file, so it is registered or listed as a
# helper in the same change that adds it.
#
#   boggart_declare_lua_suites(<name>...)
#       Names of Lua suites that are registered only on some hosts or builds
#       (Studio present, UNIX only, a program installed). A declared name
#       counts as registered when this configure did not add it.
#
#   boggart_finish_lua_suites(TESTS_DIR <dir> [HELPERS <file>] [HOMES <dir>]
#                             [LIVE <name>...] [GATE <name>...] [SLOW <name>...]
#                             [FRESH <name>...] [HOST <name>...])
#       Call once, after every suite is added. For each <dir>/<name>.lua:
#         - listed in HELPERS (one file name per line, '#' starts a comment):
#           a helper, and it must not also be a registered test;
#         - a registered test called <name>: gets SKIP_RETURN_CODE 77 and
#           LABELS "live" (LIVE: needs a network, a key or an installed
#           program; never in quick or gate), "gate" (GATE: correct but slow),
#           "slow" (SLOW: minutes of wall time; never in quick or gate)
#           or "quick;gate" (everything else: hermetic and fast);
#         - not LIVE and HOMES given: runs with HOME=<HOMES>/<name> (and
#           USERPROFILE, LOCALAPPDATA on Windows) unless it already sets HOME
#           in its ENVIRONMENT property, and with CLAUDE_CONFIG_DIR empty.
#           A suite whose command sets HOME itself (cmake -E env) still wins,
#           since that env applies after ctest's. Without this, a suite that
#           sets only BOGGART_HOME reads the developer's ~/.claude.json and
#           plugins, connects their MCP servers, and fails when one of them is
#           slow (BMUX-124): a hermetic suite must not see the host's config.
#           For the same reason ANTHROPIC_BASE_URL is unset (unless the suite's
#           ENVIRONMENT property sets it): it overrides every stored endpoint,
#           and route and route_override failed in a shell that exports it.
#           So is BOGGART_HOME: exported, it beats HOME, and every suite of
#           the run shares one store (control, lifecycle, BTEST-46). On Linux
#           XDG_DATA_HOME does the same, and `boggart test` always sets it;
#         - HOST: has the label "host" as well. It cannot pass inside a sandbox,
#           because it starts one of its own, reads the process list, or
#           writes files a sandbox protects (.env, sign-in files, hooks);
#         - FRESH (needs HOMES): <HOMES>/<name> is emptied before every run by a
#           setup test, <name>_fresh_home (FIXTURES_SETUP <name>_home). The
#           build keeps testhome/ between runs, so a suite whose assertions
#           depend on an empty store sees whatever its last run saved: the
#           session the control suite's fired 'narrow' trigger creates was
#           still there next run, and '/sessions encodes zero rows' failed on
#           the second run in one build dir (BTEST-30);
#         - declared with boggart_declare_lua_suites: accepted;
#         - otherwise: unregistered, and configure fails.
#       A HELPERS, LIVE, GATE, SLOW, FRESH or declared name with no file fails too, so the
#       lists cannot rot.

#
#   boggart_read_helpers(<file> <out>)
#       The file names a helpers list names; empty when there is no such file.
#
#   boggart_check_extra_suites(<dir>)
#       The same check for a BOGGART_EXTRA_TESTS directory, after its suites
#       are registered: each <dir>/*.lua is a registered test, a declared name
#       or in <dir>/HELPERS.txt, else configure fails and names it (BBENCH-20).

function(boggart_declare_lua_suites)
  set_property(GLOBAL APPEND PROPERTY BOGGART_DECLARED_LUA_SUITES ${ARGN})
endfunction()

# Live probes are left alone: they may need the developer's keys and config.
function(_boggart_isolate_home name home)
  get_test_property("${name}" ENVIRONMENT _env)
  set(_add "CLAUDE_CONFIG_DIR=")
  if(NOT _env MATCHES "(^|;)HOME=")
    list(APPEND _add "HOME=${home}")
    if(WIN32)
      list(APPEND _add "USERPROFILE=${home}" "LOCALAPPDATA=${home}/AppData/Local")
    endif()
  endif()
  set_property(TEST "${name}" APPEND PROPERTY ENVIRONMENT ${_add})
  foreach(_var ANTHROPIC_BASE_URL BOGGART_HOME TEST_REPORT TEST_TIMEOUT
      XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME)
    if(NOT _env MATCHES "(^|;)${_var}=")
      set_property(TEST "${name}" APPEND PROPERTY ENVIRONMENT_MODIFICATION "${_var}=unset:")
    endif()
  endforeach()
endfunction()

# ctest pulls a required fixture's setup test in on its own, so `ctest -R
# <name>` and `ctest -L quick` both start from an empty home.
function(_boggart_fresh_home name home labels)
  add_test(NAME "${name}_fresh_home"
    COMMAND "${CMAKE_COMMAND}" -E rm -rf "${home}")
  set_tests_properties("${name}_fresh_home" PROPERTIES
    FIXTURES_SETUP "${name}_home" LABELS "${labels}")
  set_property(TEST "${name}" APPEND PROPERTY FIXTURES_REQUIRED "${name}_home")
endfunction()

function(boggart_read_helpers file out)
  set(_names)
  if(file AND EXISTS "${file}")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${file}")
    file(STRINGS "${file}" _lines)
    foreach(_line IN LISTS _lines)
      string(REGEX REPLACE "#.*$" "" _line "${_line}")
      string(STRIP "${_line}" _line)
      if(NOT _line STREQUAL "")
        list(APPEND _names "${_line}")
      endif()
    endforeach()
  endif()
  set(${out} "${_names}" PARENT_SCOPE)
endfunction()

function(boggart_check_extra_suites dir)
  boggart_read_helpers("${dir}/HELPERS.txt" _helpers)
  get_property(_declared GLOBAL PROPERTY BOGGART_DECLARED_LUA_SUITES)
  file(GLOB _files LIST_DIRECTORIES false CONFIGURE_DEPENDS RELATIVE "${dir}" "${dir}/*.lua")
  list(SORT _files)
  set(_problems)
  foreach(_h IN LISTS _helpers)
    if(NOT EXISTS "${dir}/${_h}")
      list(APPEND _problems "  ${_h}: listed in ${dir}/HELPERS.txt but there is no such file")
    endif()
  endforeach()
  foreach(_file IN LISTS _files)
    string(REGEX REPLACE "\\.lua$" "" _name "${_file}")
    if(_file IN_LIST _helpers)
      if(TEST "${_name}")
        list(APPEND _problems "  ${_file}: listed as a helper but also registered as test ${_name}")
      endif()
    elseif(NOT TEST "${_name}" AND NOT _name IN_LIST _declared)
      list(APPEND _problems "  ${_file}: not registered as a test and not listed in ${dir}/HELPERS.txt")
    endif()
  endforeach()
  if(_problems)
    list(JOIN _problems "\n" _text)
    message(FATAL_ERROR "Lua test registration (${dir}):\n${_text}\n"
      "Add each suite to suites.cmake, or list a file that is not a suite in HELPERS.txt, both in that directory. "
      "See docs/extending.md, \"Extra test directories\".")
  endif()
endfunction()

function(boggart_finish_lua_suites)
  cmake_parse_arguments(PARSE_ARGV 0 _bf "" "TESTS_DIR;HELPERS;HOMES" "LIVE;GATE;SLOW;FRESH;HOST")
  if(NOT _bf_TESTS_DIR)
    message(FATAL_ERROR "boggart_finish_lua_suites: TESTS_DIR is required")
  endif()
  set(_dir "${_bf_TESTS_DIR}")
  file(GLOB _files LIST_DIRECTORIES false CONFIGURE_DEPENDS RELATIVE "${_dir}" "${_dir}/*.lua")
  list(SORT _files)

  boggart_read_helpers("${_bf_HELPERS}" _helpers)
  get_property(_declared GLOBAL PROPERTY BOGGART_DECLARED_LUA_SUITES)

  set(_problems)
  foreach(_h IN LISTS _helpers)
    if(NOT EXISTS "${_dir}/${_h}")
      list(APPEND _problems "  ${_h}: listed in ${_bf_HELPERS} but there is no such file")
    endif()
  endforeach()
  if(_bf_FRESH AND NOT _bf_HOMES)
    list(APPEND _problems "  FRESH needs HOMES: there is no per-suite home to empty")
  endif()
  foreach(_kind LIVE GATE SLOW FRESH HOST)
    foreach(_n IN LISTS _bf_${_kind})
      if(NOT EXISTS "${_dir}/${_n}.lua")
        list(APPEND _problems "  ${_n}: named ${_kind} but ${_n}.lua does not exist")
      endif()
    endforeach()
  endforeach()
  foreach(_n IN LISTS _declared)
    if(NOT EXISTS "${_dir}/${_n}.lua")
      list(APPEND _problems "  ${_n}: declared with boggart_declare_lua_suites but ${_n}.lua does not exist")
    endif()
  endforeach()

  set(_unregistered)
  foreach(_file IN LISTS _files)
    string(REGEX REPLACE "\\.lua$" "" _name "${_file}")
    if(_file IN_LIST _helpers)
      if(TEST "${_name}")
        list(APPEND _problems "  ${_file}: listed as a helper but also registered as test ${_name}")
      endif()
    elseif(TEST "${_name}")
      if(_name IN_LIST _bf_LIVE)
        set(_labels live)
      elseif(_name IN_LIST _bf_GATE)
        set(_labels gate)
      elseif(_name IN_LIST _bf_SLOW)
        set(_labels slow)
      else()
        set(_labels quick gate)
      endif()
      if(_name IN_LIST _bf_HOST)
        list(APPEND _labels host)
      endif()
      set_tests_properties("${_name}" PROPERTIES SKIP_RETURN_CODE 77 LABELS "${_labels}")
      if(_bf_HOMES AND NOT _labels STREQUAL "live")
        _boggart_isolate_home("${_name}" "${_bf_HOMES}/${_name}")
      endif()
      if(_bf_HOMES AND _name IN_LIST _bf_FRESH)
        _boggart_fresh_home("${_name}" "${_bf_HOMES}/${_name}" "${_labels}")
      endif()
    elseif(NOT _name IN_LIST _declared)
      list(APPEND _unregistered "${_file}")
    endif()
  endforeach()

  foreach(_file IN LISTS _unregistered)
    list(APPEND _problems "  ${_file}: not registered as a test and not listed in ${_bf_HELPERS}")
  endforeach()
  if(_problems)
    list(JOIN _problems "\n" _text)
    message(FATAL_ERROR "Lua test registration (${_dir}):\n${_text}\n"
      "Register each suite with add_test (one name per line in BOGGART_LUA_SUITES is the usual way), "
      "or list a file that is not a suite (a fixture, a shared helper) in the helpers file. "
      "See docs/testrun.md, \"Registering Lua suites\".")
  endif()
endfunction()
