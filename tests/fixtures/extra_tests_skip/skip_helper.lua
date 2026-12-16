-- Not a suite: suites.cmake in this directory lists only extra_skip, so this
-- file is never registered. If it ever runs as a test, it fails.
error("skip_helper.lua is not a suite and must not be registered")
