-- a program that goes on until it is stopped (tests/leftovers_check.lua)
io.stdout:setvbuf("no"); print("asleep")
require("uv").sleep(180000)
