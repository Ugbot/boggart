-- A test file that does not use bog.test: its exit code is all there is.
assert(os.getenv("HOME") and os.getenv("TEST_REPORT"))
io.write("plain\n")
