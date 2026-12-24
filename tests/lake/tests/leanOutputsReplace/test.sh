#!/usr/bin/env bash
# `lean` replaces its `.ilean`, `.qtrace` and `.qcontrib` outputs by new files, never changing the file a name already
# has: after a second compile of a changed source, a hard link made to each first output still holds the first bytes,
# and the name holds a new inode with other bytes (the control that the change reached each output).
source ../common.sh
./clean.sh
mkdir -p work
cd work
ID=$(printf 'a%.0s' $(seq 64))
compile() {
  lean -o X.olean -i X.ilean --qtrace=X.qtrace --qcontrib=X.qcontrib --qtrace-identity="$ID" X.lean
}
printf 'def x : Nat := 1\n' > X.lean
compile
for ext in ilean qtrace qcontrib; do
  cp X.$ext first.$ext
  ln X.$ext link.$ext
done
printf 'def x : Nat := 1\ndef y : Nat := x + 1\n' > X.lean
compile
for ext in ilean qtrace qcontrib; do
  if cmp -s X.$ext first.$ext; then
    echo "UNKNOWN: X.$ext has the same bytes after the source changed, so this row cannot see an in-place write"
    exit 1
  fi
  if ! cmp -s link.$ext first.$ext; then
    echo "FAILURE: X.$ext was written in place: the link to the first file now holds other bytes"
    exit 1
  fi
  test_exp "$(stat -c %i X.$ext)" != "$(stat -c %i link.$ext)"
  echo "X.$ext: a new file; the first one kept its bytes"
done
