#!/usr/bin/env bash
# Build boggart-studio for a browser page with Emscripten, to see what a page
# can and cannot run. A probe, not a product: nothing in the build uses it and
# no test runs it. What it showed on 31 December 2026 is in
# docs/research/2026-12-31-studio-in-a-browser.md.
#
#   source <emsdk>/emsdk_env.sh
#   tools/studio_web/build.sh [frame|asyncify|jspi|threads] [OUT] [cmake args...]
#
# frame     the browser calls one frame at a time; no suspension (web_main.c)
# asyncify  studio/src/main.c as it is, its blocking loop suspended by Asyncify
# jspi      the same, suspended by JavaScript Promise Integration
# threads   frame, with pthreads; the page then needs COOP and COEP headers
#
# The page is OUT/page (default build-studio-web/<mode>/page). JOBS sets the
# number of compile jobs (default 6). See drive.mjs for opening it headless.
set -euo pipefail
MODE=${1:-frame}
SRC=$(cd "$(dirname "$0")/../.." && pwd); HERE=$SRC/tools/studio_web
OUT=${2:-$SRC/build-studio-web/$MODE}; [ $# -ge 2 ] && shift 2 || shift $#
command -v emcc >/dev/null || { echo "build.sh: emcc is not on PATH (source emsdk_env.sh)" >&2; exit 2; }
mkdir -p "$OUT/obj" "$OUT/page" "$OUT/proj"; OUT=$(cd "$OUT" && pwd); TREE=$OUT/tree; UV=$SRC/src/vendor/libuv

# libuv has no Emscripten entry: give its loop the poll(2) backend's fields.
# _GNU_SOURCE makes musl declare the pthread name functions libuv calls.
C="-D_GNU_SOURCE -include $UV/include/uv/posix.h"; CXX=""; LINK="-O2"
case $MODE in
  frame) ;;
  asyncify) LINK="$LINK -sASYNCIFY=1 -sASYNCIFY_STACK_SIZE=1048576" ;;
  # wasm longjmp and exceptions: a JavaScript frame on the stack (how Emscripten
  # does both by default) cannot be suspended by JSPI
  jspi) C="$C -sSUPPORT_LONGJMP=wasm"; CXX="-fwasm-exceptions"; LINK="$LINK -sJSPI=1 -sSUPPORT_LONGJMP=wasm $CXX" ;;
  threads) C="$C -pthread -sSUPPORT_LONGJMP=wasm"; CXX="-pthread -fwasm-exceptions"
    LINK="$LINK -sPTHREAD_POOL_SIZE=8 -sPTHREAD_POOL_SIZE_STRICT=0 -sSUPPORT_LONGJMP=wasm $CXX" ;;
  *) echo "build.sh: unknown mode $MODE" >&2; exit 2 ;;
esac

[ -f "$TREE/build.ninja" ] || emcmake cmake -S "$SRC" -B "$TREE" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DBOGGART_WASM=OFF "-DCMAKE_C_FLAGS=$C" "-DCMAKE_CXX_FLAGS=$CXX" "$@"

# src/lserve.c is expected to fail (its peer check has no Emscripten branch) and
# web_stubs.c stands in for it. Any other failure is news.
ninja -C "$TREE" -k 0 -j "${JOBS:-6}" boggart-studio > "$OUT/compile.log" 2>&1 || true
NEW=$(grep '^FAILED' "$OUT/compile.log" | grep -v 'src/lserve\.c' || true)
[ -z "$NEW" ] || { echo "$NEW" >&2; echo "build.sh: see $OUT/compile.log" >&2; exit 1; }

SDL=$(sed -n 's/^SDL3_SOURCE_DIR:STATIC=//p' "$TREE/CMakeCache.txt")
INC="-I$UV/include -I$UV/src -I$SRC/src/vendor/lua/src -I$SRC/src -I$SRC/studio/src -I$TREE -I$SDL/include"
OWN="$UV/src/unix/posix-poll.c $UV/src/unix/no-fsevents.c $UV/src/unix/no-proctitle.c $UV/src/unix/posix-hrtime.c $HERE/web_stubs.c"
OBJS=$(find "$TREE/CMakeFiles/boggart-studio.dir" -name '*.o' ! -name 'lserve.c.o')
case $MODE in frame|threads)
  OWN="$OWN $HERE/web_main.c $HERE/web_fetch.c"
  OBJS=$(echo "$OBJS" | grep -v 'studio/src/main\.c\.o$')
  LINK="$LINK -sDEFAULT_LIBRARY_FUNCS_TO_INCLUDE=\$stringToNewUTF8" ;;
esac
for f in $OWN; do emcc -O2 -w $C $INC -c "$f" -o "$OUT/obj/$(basename "$f" .c).o"; EXTRA="${EXTRA:-} $OUT/obj/$(basename "$f" .c).o"; done

printf 'local M = {}\nfunction M.greet(name)\n  -- say hello\n  return "hello " .. name\nend\nreturn M\n' > "$OUT/proj/hello.lua"
LIBS=$(ninja -C "$TREE" -t commands boggart-studio | tail -1 | tr ' ' '\n' | grep '\.a$' | sort -u)
(cd "$TREE" && em++ $OBJS $EXTRA -Wl,--start-group $LIBS -Wl,--end-group -o "$OUT/studio.js" $LINK \
  -sALLOW_MEMORY_GROWTH=1 -sINITIAL_MEMORY=64mb -sSTACK_SIZE=1mb -sMIN_WEBGL_VERSION=2 -sMAX_WEBGL_VERSION=2 \
  -sEXPORTED_RUNTIME_METHODS=ENV,FS,ccall,HEAPU8 \
  -sINCOMING_MODULE_JS_API=canvas,arguments,preRun,print,printErr,onAbort,onExit,wasmBinary \
  --embed-file "$OUT/proj@/proj" --embed-file "$HERE/transport_web.lua@/web/transport_web.lua")

# In parts: a static mount of `boggart serve` refuses a file over 4 MiB.
split -b 4000000 "$OUT/studio.wasm" "$OUT/page/studio.wasm."
cp "$OUT/studio.js" "$HERE/index.html" "$OUT/page/"
(cd "$OUT/page" && printf 'window.parts = [%s]\n' "$(ls studio.wasm.* | sed 's/.*/"&"/' | paste -sd, -)" > parts.js)
echo "$OUT/page: studio.wasm $(wc -c < "$OUT/studio.wasm" | tr -d ' ') bytes, $(gzip -9 -c "$OUT/studio.wasm" | wc -c | tr -d ' ') gzipped"
