#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-source.sh

# S-6: a plain copy restores the bytes but changes the modification time.
(
  echo 'S-6: local source restored with a different mtime'
  export LAKE_CACHE_DIR="$W/S-6.cache"
  tree="$W/S-6"
  make_import_race "$tree"
  status=0
  build_at S-6 "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'T/B.lean: source file was modified during the build' "$W/S-6.out"
  test_exp ! -e "$tree/armed"
  test_cmd cmp "$tree/B.first" "$tree/T/B.lean"
  assert_no_source_key "$tree/$OUT/B"
)

# S-7: the same bytes and mtime are back when Lean exits, but the changed
# status-change time must prevent Lake from writing a reusable key.
(
  echo 'S-7: local source restored with the same mtime'
  export LAKE_CACHE_DIR="$W/S-7.cache"
  tree="$W/S-7"
  make_import_race "$tree" -p
  build_at S-7 "$tree" T.B:elabArts
  assert_no_source_key "$tree/$OUT/B"
  match_text 'compiled rewritten B' "$W/S-7.out"
  test_exp ! -e "$tree/armed"
  check_preserved_source "$tree"
  unused_edit "$tree"
  build_at S-7-edit "$tree" -v T.B:elabArts
  match_text 'Built T.B' "$W/S-7-edit.out"
  no_match_text 'Replayed T.B' "$W/S-7-edit.out"
  reference="$W/S-7-reference"
  copy_source_reference "$tree" "$reference"
  LAKE_CACHE_DIR="$reference.cache" build_at S-7-reference "$reference" T.B:elabArts
  test_cmd cmp "$tree/$OUT/B.olean" "$reference/$OUT/B.olean"
)

# S-9: swap the source link after Lake hashes B, then restore its target
# during B's compile without touching either target file.
(
  if [ "$OS" = Windows_NT ]; then
    echo 'S-9: skipped (Lean follows links in symlinkMetadata on Windows)'
    exit 0
  fi
  echo 'S-9: local source link switched and restored'
  export LAKE_CACHE_DIR="$W/S-9.cache"
  tree="$W/S-9"
  make_source_race "$tree"
  rm "$tree/T/B.lean"
  ln -s ../B.first "$tree/T/B.lean"
  ln -s ../B.rewritten "$tree/T/B.switch"
  ln -s ../B.first "$tree/T/B.restore"
  before=$(source_stamp "$tree/T/B.lean")
  cat >> "$tree/T/A.lean" <<LEAN
#eval show IO Unit from do
  let armed : System.FilePath := r#"$tree/armed"#
  if ← armed.pathExists then
    IO.FS.removeFile armed
    IO.FS.rename r#"$tree/T/B.switch"# r#"$tree/T/B.lean"#
LEAN
  cat >> "$tree/B.rewritten" <<LEAN
#eval IO.FS.rename r#"$tree/T/B.restore"# r#"$tree/T/B.lean"#
LEAN
  touch "$tree/armed"
  build_at S-9 "$tree" T.B:elabArts
  match_text 'compiled rewritten B' "$W/S-9.out"
  test_exp ! -e "$tree/armed"
  test_exp -L "$tree/T/B.lean"
  after=$(source_stamp "$tree/T/B.lean")
  test_exp "$after" = "$before"
  stem="$tree/$OUT/B"
  usepack_alone "$stem"
  usepack_has "$stem.usepack" u
  usepack_has "$stem.usepack" v
  assert_no_source_key "$stem"
  unused_edit "$tree"
  build_at S-9-edit "$tree" -v T.B:elabArts
  match_text 'Built T.B' "$W/S-9-edit.out"
  no_match_text 'Replayed T.B' "$W/S-9-edit.out"
  reference="$W/S-9-reference"
  copy_source_reference "$tree" "$reference"
  LAKE_CACHE_DIR="$reference.cache" build_at S-9-reference "$reference" T.B:elabArts
  test_cmd cmp "$stem.olean" "$reference/$OUT/B.olean"
)
