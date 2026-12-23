#!/usr/bin/env bash
set -euo pipefail

# Ensure this runs from the lake test directory
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

# `nix develop` exports the stdenv's attributes. Unexported here, a test's own assignment to one of these names cannot
# reach a later `lake`, whose resident key covers the environment. The Lake `add_test` in tests/CMakeLists.txt, which
# CTest runs instead of this script, unexports the same list: keep the two identical.
export -n builder out outputs name system src shell stdenv phases patches

# Build `LAKE` from this directory or use the provided one
LAKE=${LAKE:-$(lake query lake)}

# Run the test
TEST_DIR="$1"; shift
CMD1="cd \"$TEST_DIR\" && ./test.sh"
CMD2='rc=$?; echo "EXIT: $rc"; exit $rc'
$LAKE env bash -c "$CMD1; $CMD2"
