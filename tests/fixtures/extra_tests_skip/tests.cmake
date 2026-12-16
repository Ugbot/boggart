# Properties for the suites in this directory, included by the core
# CMakeLists.txt after they are registered (docs/extending.md).
set_tests_properties(extra_skip PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 20)
