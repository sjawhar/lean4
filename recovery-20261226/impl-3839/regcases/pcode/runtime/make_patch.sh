#!/bin/bash
# Usage: make_patch.sh <tree> <out> [<ref>]: the diff of <tree> against <ref> (default base/) for patch-02's files that
# <tree> has, as a git patch. A row patch is a mutation tree against the patch-02 tree it was copied from.
tree=$1
out=$2
ref=${3:-base}
here=/legion/scratch/tmp/impl-3839/regcases/pcode/runtime
cd "$here" || exit 1
: > "$out"
for f in src/lake/Lake/Build/ReservationTable.lean src/lake/Lake/Build/Reservations.lean tests/lake/tests/storeOnceNames/Test.lean; do
  [ -f "$tree/$f" ] || continue
  git diff --no-index --no-prefix "$ref/$f" "$tree/$f" | sed -e "s#^--- $ref/#--- a/#" -e "s#^+++ $tree/#+++ b/#" \
    -e "s#^diff --git $ref/\(.*\) $tree/\(.*\)#diff --git a/\1 b/\2#" >> "$out"
done
sha256sum "$out"
