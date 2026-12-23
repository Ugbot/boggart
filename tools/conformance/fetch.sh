#!/bin/sh
# Check out esctest and vttest at their pins (pins.txt) and build vttest.
#   tools/conformance/fetch.sh DIR
# Then: BOGGART_CONFORMANCE_DIR=DIR ctest --test-dir build -R conformance_
# Needs git, a C compiler and make. DIR is yours to delete.
set -eu
[ $# -eq 1 ] || { echo "usage: $0 DIR" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"
dir=$(cd "$1" && pwd)
grep -v '^#' "$here/pins.txt" | while read -r name commit url; do
  # By commit, not by branch: a branch moves and a tag can.
  [ -d "$dir/$name/.git" ] || git init -q "$dir/$name"
  if [ "$(git -C "$dir/$name" rev-parse -q --verify HEAD || true)" != "$commit" ]; then
    git -C "$dir/$name" fetch -q --depth 1 "$url" "$commit"
    git -C "$dir/$name" checkout -q --detach "$commit"
  fi
  echo "$name $commit"
done
# Out of tree, so the checkout stays clean.
mkdir -p "$dir/vttest-build"
cd "$dir/vttest-build"
[ -f makefile ] || ../vttest/configure > configure.log 2>&1 || { tail -20 configure.log >&2; exit 1; }
make > make.log 2>&1 || { tail -20 make.log >&2; exit 1; }
echo "vttest built: $dir/vttest-build/vttest"
