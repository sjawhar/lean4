#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-source.sh

# K9, local compile: B's source directory `T/Sub` is a symbolic link. A's compile points the link at
# another directory after Lake hashed B, so Lean compiles another B, and that B points the link back
# before Lean exits. Neither source file changes and A's own path does not move, so A keeps an ordinary
# usage key. Lake cannot verify B's source identity through the link: B must get no usage key, and
# after an unused edit of A, B must compile again to the `.olean` of a fresh compile of its own source.
if [ "$OS" = Windows_NT ]; then
  echo 'usageCutoffSourceParentLink: not run (Lean follows links in symlinkMetadata on Windows)'
  exit 0
fi

tree="$W/tree"
make_pkg "$tree"
write_a "$tree"
cat >> "$tree/T/A.lean" <<LEAN
#eval show IO Unit from do
  if ← System.FilePath.pathExists r#"$tree/armed"# then
    IO.FS.removeFile r#"$tree/armed"#
    IO.FS.rename r#"$tree/T/Sub.switch"# r#"$tree/T/Sub"#
LEAN
mkdir -p "$tree/Sub.original" "$tree/Sub.other"
cat > "$tree/Sub.original/B.lean" <<'LEAN'
import T.A
/-! B's own source. -/
def b : Nat := a + 1
#eval IO.println "original B"
LEAN
cat > "$tree/Sub.other/B.lean" <<LEAN
import T.A
/-! Another source, which Lean reads only while it compiles B. -/
def b : Nat := a + 2
#eval IO.println "rewritten B"
#eval IO.FS.rename r#"$tree/T/Sub.restore"# r#"$tree/T/Sub"#
LEAN
ln -s ../Sub.original "$tree/T/Sub"
ln -s ../Sub.other "$tree/T/Sub.switch"
ln -s ../Sub.original "$tree/T/Sub.restore"
touch "$tree/armed"

build_at raced "$tree" T.Sub.B
match_text 'rewritten B' "$W/raced.out"
test_exp ! -e "$tree/armed"
test_exp -L "$tree/T/Sub"
test_exp "$(readlink "$tree/T/Sub")" = ../Sub.original
# A's key isolates the case: B's closure is trusted, so only B's own source can refuse B's key.
test_cmd usepack_has "$tree/$OUT/A.usepack" k
assert_no_source_key "$tree/$OUT/Sub/B"

unused_edit "$tree"
build_at after "$tree" -v T.Sub.B
match_text 'Built T.Sub.B' "$W/after.out"
no_match_text 'Replayed T.Sub.B' "$W/after.out"

fresh="$W/fresh"
make_pkg "$fresh"
mkdir -p "$fresh/T/Sub"
cp "$tree/T/A.lean" "$fresh/T/A.lean"
cp "$tree/Sub.original/B.lean" "$fresh/T/Sub/B.lean"
LAKE_CACHE_DIR="$W/fresh-cache" build_at fresh "$fresh" T.Sub.B
test_cmd cmp "$tree/$OUT/Sub/B.olean" "$fresh/$OUT/Sub/B.olean"
