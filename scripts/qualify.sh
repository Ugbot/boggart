#!/bin/sh
# scripts/qualify.sh -- qualify this checkout on Linux or macOS (BTEST-31).
#
#   scripts/qualify.sh [new-build-dir]
#
# Configures and builds every target in a build directory that must not exist
# yet (a qualification is a fresh build, never an incremental one; note the
# build replaces ./boggart at the repository root, as every build does), then runs
# scripts/qualify/run.lua with the binary it built: full ctest with a JUnit
# report, a scripted agent session, and Studio window interaction (ui-check)
# when the Studio is built and a window server is available.
#
# The record goes to docs/research/qualification/<date>-<os>-<sha>.md; commit
# it, and ticket every line under "Failures to ticket". Exit 0 only when the
# verdict is "pass".
#
# Environment: QUALIFY_CMAKE_ARGS (extra configure arguments, word-split),
# QUALIFY_JOBS (ctest -j, default 1), QUALIFY_STUDIO=off, QUALIFY_OUT_DIR,
# QUALIFY_NOTE (printed under "Environment": say so when the machine is a
# container, a VM or has no real display).
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
cd "$here" || exit 2
sha=$(git rev-parse --short=10 HEAD 2>/dev/null || echo unknown)
build=${1:-$here/build-qualify-$sha-$(date +%s)}
case $build in /*) ;; *) build=$here/$build ;; esac
if [ -e "$build" ]; then
  echo "qualify: $build exists; a qualification needs a fresh build directory" >&2
  exit 2
fi
for need in cmake ctest git; do
  command -v "$need" >/dev/null 2>&1 || { echo "qualify: needs $need" >&2; exit 2; }
done
generator=
command -v ninja >/dev/null 2>&1 && generator="-G Ninja"
mkdir -p "$build" || exit 2
log=$build/qualify-build.log
started=$(date +%s)
# shellcheck disable=SC2086 # QUALIFY_CMAKE_ARGS and generator are word lists
{ cmake -S "$here" -B "$build" $generator -DCMAKE_BUILD_TYPE=Release ${QUALIFY_CMAKE_ARGS:-} &&
  cmake --build "$build"; } >"$log" 2>&1
status=$?
seconds=$(( $(date +%s) - started ))
# The build writes ./boggart at the repository root (as the README documents)
# unless it is a sanitizer build, which keeps its binary in the build tree.
bin=$here/boggart
[ -x "$build/boggart" ] && bin=$build/boggart
if [ $status -ne 0 ] || [ ! -x "$bin" ]; then
  # No binary means run.lua cannot write the record, so the failed build is
  # recorded here, in the same place and shape.
  out=${QUALIFY_OUT_DIR:-$here/docs/research/qualification}
  mkdir -p "$out" || exit 2
  record=$out/$(date -u +%Y-%m-%d)-$(uname -s | tr 'A-Z' 'a-z')-$sha.md
  {
    echo "# $(uname -sr) qualification, $(date -u +%Y-%m-%d)"
    echo
    echo "Verdict: **fail**. Source \`$(git rev-parse HEAD)\`."
    echo
    [ -n "${QUALIFY_NOTE:-}" ] && { printf '%s\n' "$QUALIFY_NOTE"; echo; }
    echo "## Failures to ticket"
    echo
    echo "- fresh build: exit $status after ${seconds}s; log $log -- ticket: "
    echo
    echo "Last lines of the build log:"
    echo
    echo '```'
    tail -n 30 "$log"
    echo '```'
  } >"$record"
  echo "qualify: fail (build); record written to $record" >&2
  exit 1
fi
QUALIFY_SOURCE=$here QUALIFY_BUILD_DIR=$build QUALIFY_BIN=$bin \
QUALIFY_BUILD_SECONDS=$seconds "$bin" --eval "$here/scripts/qualify/run.lua" </dev/null
