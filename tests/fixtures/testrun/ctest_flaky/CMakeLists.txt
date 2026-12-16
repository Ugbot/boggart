cmake_minimum_required(VERSION 3.21)
project(fxflaky NONE)
enable_testing()
# Fails on its first run in a build dir and passes on every run after: a
# flake that ctest's own --repeat until-pass would hide.
add_test(NAME flaky COMMAND sh -c "if [ -f flaky.seen ]; then exit 0; fi; : > flaky.seen; exit 1"
  WORKING_DIRECTORY ${CMAKE_BINARY_DIR})
