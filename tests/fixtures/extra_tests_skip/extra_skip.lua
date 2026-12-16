-- extra_skip.lua -- fixture for the BOGGART_EXTRA_TESTS hook: exits 77, which
-- this directory's tests.cmake maps to Skipped via SKIP_RETURN_CODE.
print("skipping: fixture always skips")
os.exit(77)
