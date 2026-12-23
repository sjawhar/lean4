#!/usr/bin/env bash
# CI runs the Lake tests inside `nix develop`, which exports the stdenv's attributes, `builder`, `out` and `name`
# among them. A test script that assigns one of them outside a `local` changes the environment of every later `lake`
# in that script, so in CI those builds compute another resident key and start new processes where they reuse one
# elsewhere. This test fails on each such assignment in the scripts of tests/lake/tests, naming its file and line.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
names='builder|out|outputs|name|system|src|shell|stdenv|phases|patches'
found=$(cd .. && find . -name '*.sh' -print0 | sort -z | xargs -0 awk -v names="$names" -f exportedNames/scan.awk)
if [ -n "$found" ]; then
  printf 'FAIL: an assignment outside a local to a name that nix develop exports:\n%s\n' "$found"
  exit 1
fi
echo "no test script assigns a name that nix develop exports outside a local"
